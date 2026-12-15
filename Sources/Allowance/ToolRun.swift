/* DESIGN ------------------------------------------------------------------
 * Every command line tool goes through `ToolRun`. I chose a strict time limit,
 * a single completion on the main queue whatever happens, an output capped
 * while it's read, and `SIGKILL` for a tool that ignores `SIGTERM` (`SIGTERM`
 * is the request to quit, which can be ignored, while `SIGKILL` can't). This
 * way nothing a tool does can block the app or make it quit.
 * ------------------------------------------------------------------------- */

import Foundation

final class ToolRun: @unchecked Sendable {
    // A write to a tool that has already quit must fail as an error instead of closing the app with `SIGPIPE`, the
    // signal the system sends to whoever writes to a pipe nobody reads anymore.
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()
    private let process = Process(), input = Pipe(), output = Pipe()
    private let queue = DispatchQueue(label: "com.simoneamico.allowance.tool")
    private var buffer = Data(), eof = false, status: Int32?, over = false
    private let done: (Data, Int32?) -> Void
    private var timedOut = false
    var onOutput: ((ToolRun, Data) -> Void)?

    init(_ executable: String, _ arguments: [String], environment: [String: String?], cwd: String? = nil,
         interactive: Bool = false, done: @escaping (Data, Int32?) -> Void) {
        _ = ToolRun.ignoreBrokenPipes
        self.done = done
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment { env[key] = value }
        process.environment = env
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.qualityOfService = .utility
        process.standardInput = interactive ? input : FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start(deadline: TimeInterval) -> Bool {
        /*
         * `availableData` raises an Objective-C exception, which Swift can't
         * catch, when the descriptor (the number the system knows an open pipe
         * or file by) fails under it. `read()` reports the same condition as a
         * return value, and the descriptor is never closed while a read may be
         * running: it closes with the pipe, when the `ToolRun` instance goes
         * away.
         */
        let fd = output.fileHandleForReading.fileDescriptor
        var total = 0
        output.fileHandleForReading.readabilityHandler = { handle in
            var bytes = [UInt8](repeating: 0, count: 65_536)
            let n = read(fd, &bytes, bytes.count)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
            // Reading stops here at the end or past the limit, so a flood of output doesn't pile up behind the time limit
            total += max(n, 0)
            if n <= 0 || total > maxToolOutput { handle.readabilityHandler = nil }
            let chunk = n > 0 ? Data(bytes[0..<n]) : Data()
            self.queue.async { self.received(chunk) }
        }
        process.terminationHandler = { p in self.queue.async { self.status = p.terminationStatus; self.check() } }
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            return false
        }
        queue.asyncAfter(deadline: .now() + deadline) { self.timedOut = true; self.end() }
        return true
    }

    func write(_ text: String) { try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
    func closeInput() { try? input.fileHandleForWriting.close() }

    private func received(_ chunk: Data) {
        guard !over else { return }
        if chunk.isEmpty {
            eof = true
            output.fileHandleForReading.readabilityHandler = nil
            check()
            return
        }
        buffer.append(chunk)
        if buffer.count > maxToolOutput { timedOut = true; end(); return }
        onOutput?(self, buffer)
    }

    // A program the tool leaves running in the background can keep the output open after the tool has quit, so once the
    // exit status is in, the output still on its way has 1 second to arrive.
    private func check() {
        if eof && status != nil { end() } else if status != nil { queue.asyncAfter(deadline: .now() + 1) { self.end() } }
    }

    private func end() {
        guard !over else { return }
        over = true
        output.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        onOutput = nil
        closeInput()
        // A tool that ignores `SIGTERM` gets `SIGKILL` after a short margin of 2 seconds, so nothing piles up
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            queue.asyncAfter(deadline: .now() + 2) { if self.process.isRunning { kill(pid, SIGKILL) } }
        }
        let data = buffer, code = timedOut ? nil : status
        DispatchQueue.main.async { self.done(data, code) }
    }
}
