/* DESIGN ------------------------------------------------------------------
 * Test della logica di Allowance: lettura di /usage, risposte di Codex, file di
 * sessione, cambio d'account e modifica delle impostazioni di Claude Code.
 *
 * Ho scelto test senza dipendenze, compilati insieme a Allowance.swift: girano in
 * una cartella temporanea (ALLOWANCE_HOME, impostata da run.sh), così non toccano
 * mai i dati veri. Ogni caso viene da un comportamento osservato davvero.
 * ------------------------------------------------------------------------- */

import Foundation

var passed = 0, failed = 0
func check(_ ok: Bool, _ name: String) {
    if ok { passed += 1 } else { failed += 1; print("FALLITO: \(name)") }
}

let now = Date().timeIntervalSince1970
let fm = FileManager.default
try? fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)

func percent(_ json: [String: Any]?, _ window: String) -> Double? {
    (json?[window] as? [String: Any])?["used_percentage"] as? Double
}

// MARK: - /usage di Claude

let usageText = """
You are currently using your subscription to power your Claude Code usage

Current session: 15% used · 2h 50m of 5h · resets Dec 12 at 4:20pm (Europe/Rome)
Current week (all models): 76% used · day 4 of 7 · resets Dec 16 at 2pm (Europe/Rome)
Current week (Fable): 0% used · resets Dec 16 at 2pm (Europe/Rome)
"""
let usage = parseClaudeUsage(usageText)
check(percent(usage, "session") == 15, "sessione letta da /usage")
check(percent(usage, "weekly") == 76, "settimana di tutti i modelli, non quella di un modello solo")
check((usage?["session"] as? [String: Any])?["resets_at"] != nil, "orario di reset della sessione")
check(parseClaudeUsage("Please log in") == nil, "testo senza limiti")
check((parseClaudeUsage("Current session: 0% used")?["session"] as? [String: Any])?["resets_at"] == nil, "sessione non iniziata, senza reset")

var rome = Calendar(identifier: .gregorian)
rome.timeZone = TimeZone(identifier: "Europe/Rome")!
if let d = parseReset("Jan 2 at 10am", zone: "Europe/Rome") {
    let t = d.timeIntervalSince1970
    check(t > now - 86400 && t < now + 367 * 86400, "un reset senza anno cade nei prossimi dodici mesi")
    check(rome.component(.month, from: d) == 1 && rome.component(.hour, from: d) == 10, "reset del 2 gennaio alle 10")
} else {
    check(false, "reset con data e ora senza minuti")
}
if let d = parseReset("11:05pm", zone: "Europe/Rome") {
    check(d.timeIntervalSince1970 > now - 60 && d.timeIntervalSince1970 < now + 86400, "un reset con la sola ora cade entro un giorno")
} else {
    check(false, "reset con la sola ora")
}

// MARK: - Risposte di Codex

func reply(_ id: Int, _ result: Any) -> [String: Any] { ["id": id, "result": result] }
let chatgpt = reply(2, ["account": ["type": "chatgpt", "email": "utente@example.com", "planType": "plus"], "userId": "user-1"])
let windows = reply(3, ["rateLimits": [
    "primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": now + 3600],
    "secondary": ["usedPercent": 40, "windowDurationMins": 10080, "resetsAt": now + 86400],
]])
if case let .limits(d, account) = parseLive(account: chatgpt, limits: windows) {
    check(account == "user-1", "account di Codex dall'id utente")
    check(percent(d, "session") == 12, "finestra di 5 ore come sessione")
    check(percent(d, "weekly") == 40, "finestra di 7 giorni come settimana")
} else {
    check(false, "limiti di Codex riconosciuti")
}
if case let .noLimits(a) = parseLive(account: reply(2, ["account": NSNull()]), limits: nil) {
    check(a == nil, "Codex senza account")
} else {
    check(false, "Codex senza account non ha limiti")
}
if case let .noLimits(a) = parseLive(account: reply(2, ["account": ["type": "apiKey"]]), limits: nil) {
    check(a == nil, "Codex con chiave API")
} else {
    check(false, "Codex con chiave API non ha limiti d'abbonamento")
}
if case .failed = parseLive(account: ["id": 2, "error": ["message": "offline"]], limits: nil) {
    check(true, "errore di Codex")
} else {
    check(false, "un errore di Codex è temporaneo, non un cambiamento")
}
if case let .noLimits(a) = parseLive(account: chatgpt, limits: reply(3, ["rateLimits": [String: Any]()])) {
    check(a == "user-1", "account senza limiti")
} else {
    check(false, "account collegato ma senza limiti")
}

// MARK: - File di sessione di Codex

let rollout = cacheDir + "/rollout-test.jsonl"
let withTime = #"{"timestamp":"2026-12-01T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":30.0,"window_minutes":300,"resets_at":1797000000},"secondary":{"used_percent":50.0,"window_minutes":10080,"resets_at":1797500000}}}}"#
let withoutTime = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":99.0,"window_minutes":300,"resets_at":1797000000}}}}"#
try! (withTime + "\n" + withoutTime + "\n").write(toFile: rollout, atomically: true, encoding: .utf8)
let fromFile = codexLimits(in: rollout)
check(percent(fromFile, "session") == 30, "un evento senza ora viene ignorato")
check(fromFile?["updated"] as? Double == parseDate("2026-12-01T10:00:00.000Z")?.timeIntervalSince1970, "l'età del dato è l'ora dell'evento")

// MARK: - Cambio d'account

func limits(_ s: Double, _ w: Double, updated: Double = now) -> [String: Any] {
    ["session": ["used_percentage": s, "resets_at": now + 3600], "weekly": ["used_percentage": w, "resets_at": now + 86400], "updated": updated]
}
let store = Store()
func saved(_ key: String) -> [String: Any] { readJSON(store.path(key)) ?? [:] }

store.save(limits(80, 50).merging(["account": "A"]) { $1 }, as: "claude")
store.apply(.limits(limits(10, 20), account: "A"), to: "claude")
check(percent(saved("claude"), "session") == 10, "stesso account: dati aggiornati")
check(saved("claude")["observed"] != nil, "il dato dal vivo è segnato come osservato adesso")
store.apply(.failed, to: "claude")
check(percent(saved("claude"), "session") == 10, "errore temporaneo: dati invariati")
store.apply(.limits(["session": ["used_percentage": 3.0], "updated": now], account: "B"), to: "claude")
check(saved("claude")["account"] as? String == "B" && percent(saved("claude"), "weekly") == nil, "account diverso: i dati del vecchio vengono scartati")
store.apply(.noLimits(account: "B"), to: "claude")
check(store.usage["claude"]?.visible == true, "prima conferma senza limiti: ancora visibile")
store.apply(.noLimits(account: "B"), to: "claude")
check(store.usage["claude"]?.visible == false, "seconda conferma senza limiti: nascosto")
store.apply(.limits(limits(5, 6), account: "B"), to: "claude")
check(store.usage["claude"]?.visible == true, "di nuovo con limiti: ricompare")
store.apply(.noLimits(account: nil), to: "claude")
check(store.usage["claude"]?.visible == false, "nessun account: nascosto subito")

store.save(limits(1, 2).merging(["account": "X"]) { $1 }, as: "codex")
store.storeCodex(limits(7, 9, updated: now + 5))
check(percent(saved("codex"), "session") == 7 && saved("codex")["account"] as? String == "X", "dato più recente dai file di Codex, stesso account")
store.storeCodex(limits(99, 99, updated: now - 3600))
check(percent(saved("codex"), "session") == 7, "un dato più vecchio dai file di Codex viene ignorato")

// MARK: - Impostazioni di Claude Code

let script = "/Applications/Allowance.app/Contents/Resources/statusline.sh"
func settings() -> String { (try? String(contentsOfFile: claudeSettings, encoding: .utf8)) ?? "" }
func statusCommand() -> String? { ((readJSON(claudeSettings) ?? [:])["statusLine"] as? [String: Any])?["command"] as? String }
func write(_ text: String) { try! text.write(toFile: claudeSettings, atomically: true, encoding: .utf8) }

try? fm.removeItem(atPath: claudeSettings)
linkStatusLine(script)
check(statusCommand() == script, "file mancante: status line aggiunta")

let original = "{\n  \"model\": \"opus\",\n  \"theme\": \"dark\"\n}\n"
write(original)
linkStatusLine(script)
check(statusCommand() == script && settings().hasPrefix("{\n  \"model\": \"opus\",\n  \"theme\": \"dark\",\n  \"statusLine\""), "aggiunta in fondo, il resto identico")
unlinkStatusLine()
check(settings() == original, "disinstallazione: il file torna com'era")

let someoneElse = "{\"statusLine\":{\"type\":\"command\",\"command\":\"/opt/altra.sh\"}}"
write(someoneElse)
linkStatusLine(script)
check(settings() == someoneElse, "una status line di qualcun altro non viene toccata")
unlinkStatusLine()
check(settings() == someoneElse, "la disinstallazione non tocca quella di qualcun altro")

write("{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"~/.local/share/allowance/statusline.sh\"\n  },\n  \"model\": \"opus\"\n}\n")
linkStatusLine(script)
check(statusCommand() == script && (readJSON(claudeSettings)?["model"] as? String) == "opus", "copia precedente: percorso aggiornato")
unlinkStatusLine()
check(statusCommand() == nil && (readJSON(claudeSettings)?["model"] as? String) == "opus", "disinstallazione con la status line come prima chiave")

write("{}")
linkStatusLine(script)
check(statusCommand() == script, "file vuoto: status line aggiunta")

print("\(passed) test passati, \(failed) falliti")
exit(failed == 0 ? 0 : 1)
