import Foundation

/// Lets the window stop a job that runs on another thread, including the program it is waiting for.
final class CancellationState {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        stopProcess()
    }

    fileprivate func started(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        self.process = process
        if cancelled { stopProcess() }
    }

    fileprivate func finished() {
        lock.lock()
        defer { lock.unlock() }
        process = nil
    }

    // Unfinished output is always thrown away, so there is nothing to shut down gently.
    private func stopProcess() {
        guard let process, process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
    }
}

/// Ends a tool if this app crashes or is forced to quit. FFmpeg would otherwise go on for hours, unseen.
/// A shell waits for a line that never comes. When the app is gone, macOS closes the pipe, and the shell stops the tool.
private final class Guardian {
    private let shell = Process()
    private let pipe = Pipe()

    init(of tool: Process) {
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "read line; kill -9 \"$0\"", String(tool.processIdentifier)]
        shell.environment = [:]
        shell.standardInput = pipe
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        // The tool can do its work without a guardian.
        try? shell.run()
    }

    /// Call this once the tool has ended: its number may belong to another program later.
    func dismiss() {
        if shell.isRunning { kill(shell.processIdentifier, SIGKILL) }
    }
}

/// Runs one of the bundled command line tools.
struct Tool {
    struct Result {
        let status: Int32
        let output: Data
        /// The last part of what the tool wrote to standard error.
        let errors: String
    }

    let url: URL

    /// Only the copies inside the app are used, never something else found on the Mac.
    static func bundled(_ name: String) throws -> Tool {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { throw ConverterError.toolMissing(name) }
        return Tool(url: url)
    }

    /// Runs the tool and waits for it. With `onLine`, standard output is handed over line by line instead of collected.
    func run(
        _ arguments: [String],
        cancellation: CancellationState,
        outputLimit: Int = 32 * 1024 * 1024,
        onLine: ((Substring) -> Void)? = nil
    ) throws -> Result {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = url
        process.arguments = arguments
        // A clean environment: FFREPORT, for example, would make FFmpeg write log files.
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(), "LC_ALL": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        cancellation.started(process)
        let guardian = Guardian(of: process)
        defer {
            guardian.dismiss()
            cancellation.finished()
        }

        // Both pipes are read at the same time; a full pipe would stop the tool.
        var errorTail = Data()
        let errorsRead = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            // The pools free each piece at once instead of when the tool has finished.
            while autoreleasepool(invoking: {
                guard let data = Self.read(errorPipe) else { return false }
                errorTail.append(data)
                if errorTail.count > 256 * 1024 { errorTail = Data(errorTail.suffix(64 * 1024)) }
                return true
            }) {}
            errorsRead.signal()
        }

        var output = Data()
        while autoreleasepool(invoking: {
            guard let data = Self.read(outputPipe) else { return false }
            output.append(data)
            if let onLine, let end = output.lastIndex(of: UInt8(ascii: "\n")) {
                String(decoding: output[...end], as: UTF8.self).split(separator: "\n").forEach(onLine)
                output = Data(output[output.index(after: end)...])
            }
            guard output.count <= outputLimit else {
                kill(process.processIdentifier, SIGKILL)
                return false
            }
            return true
        }) {}
        process.waitUntilExit()
        errorsRead.wait()
        let failedLimit = output.count > outputLimit
        return Result(
            status: process.terminationReason == .exit && !failedLimit ? process.terminationStatus : -1,
            output: output,
            errors: String(decoding: errorTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// What is there now, or nil at the end. FileHandle would wait for the full amount, and progress would come too late.
    private static func read(_ pipe: Pipe) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(pipe.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 { return Data(buffer[..<count]) }
            if count < 0, errno == EINTR { continue }
            return nil
        }
    }
}
