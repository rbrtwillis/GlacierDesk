import Foundation
import Darwin

struct CommandResult: Sendable {
    let stdout: String
}

/// Owns AWS CLI process execution, profile pinning, cancellation, and diagnostic redaction.
/// Service-level code supplies AWS operations and does not manage subprocesses directly.
final class AWSCLICommandRunner: @unchecked Sendable {
    private let executableURL: URL
    private let profile: String

    init(executableURL: URL, profile: String) {
        self.executableURL = executableURL
        self.profile = profile
    }

    static func deadline(for arguments: [String]) -> TimeInterval {
        if arguments.first == "configure" { return 30 }
        if arguments.starts(with: ["s3", "cp"]) { return 86400 }
        if arguments.first == "glacier", arguments.count > 1,
           ["get-job-output", "upload-archive", "upload-multipart-part"].contains(arguments[1]) { return 86400 }
        return 300
    }

    func run(_ arguments: [String], environmentOverrides: [String: String] = [:],
             timeout: TimeInterval? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> CommandResult {
        var command = ["--profile", profile, "--no-cli-pager", "--output", "json"] + arguments
        // `configure list-profiles` does not accept output formatting options.
        if arguments.first == "configure" { command = arguments }
        let control = ProcessControl()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let result = try await Task.detached(priority: .utility) { [executableURL, profile] in
                let process = Process()
                process.executableURL = executableURL
                process.arguments = command
                var environment = ProcessInfo.processInfo.environment
                // Prevent inherited credentials, endpoints, or CA overrides from changing identity or destination.
                for name in environment.keys where name.hasPrefix("AWS_") { environment.removeValue(forKey: name) }
                environment["AWS_PROFILE"] = profile
                environment["AWS_CLI_AUTO_PROMPT"] = "off"
                environment["AWS_PAGER"] = ""
                environment.merge(environmentOverrides) { _, new in new }
                process.environment = environment
                let stdout = Pipe(), stderr = Pipe()
                process.standardOutput = stdout
                process.standardError = stderr
                do { try process.run() }
                catch { throw AWSServiceError.launchFailed(error.localizedDescription) }
                control.started(process)
                let limit = timeout ?? Self.deadline(for: arguments)
                let timer = DispatchWorkItem { control.cancel(timeout: true) }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: timer)
                defer { timer.cancel() }
                let outputTask = Task.detached {
                    var output = Data()
                    var progressBuffer = ""
                    try await Self.drain(stdout, control: control) { data in
                        if let progress {
                            progressBuffer += String(decoding: data, as: UTF8.self)
                            if let value = Self.progressFraction(progressBuffer) { progress(value) }
                            if progressBuffer.count > 4096 { progressBuffer = String(progressBuffer.suffix(512)) }
                        } else { output.append(data) }
                    }
                    return output
                }
                let errorTask = Task.detached {
                    var errors = Data()
                    try await Self.drain(stderr, control: control) { chunk in
                        errors.append(chunk.prefix(max(0, 65536 - errors.count)))
                    }
                    return errors
                }
                process.waitUntilExit()
                control.finished()
                timer.cancel()
                let output = await outputTask.result
                let errors = await errorTask.result
                if control.didTimeOut {
                    throw AWSServiceError.commandFailed("AWS CLI timed out. Verify the AWS outcome before retrying.")
                }
                if control.wasCancelled { throw CancellationError() }
                let out = try output.get()
                let err = try errors.get()
                guard process.terminationStatus == 0 else {
                    let message = String(data: err, encoding: .utf8) ?? "AWS CLI command failed."
                    throw AWSServiceError.commandFailed(Self.redact(message).trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return CommandResult(stdout: String(data: out, encoding: .utf8) ?? "")
            }.value
            try Task.checkCancellation()
            return result
        }, onCancel: { control.cancel() })
    }

    // A credential helper or child can inherit a pipe and outlive the CLI.
    private static func drain(_ pipe: Pipe, control: ProcessControl, consume: (Data) -> Void) async throws {
        let handle = pipe.fileHandleForReading
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !control.wasCancelled {
            let finished = control.hasFinished
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 { consume(Data(buffer.prefix(count))) }
            else if count == 0 { return }
            else if errno == EAGAIN {
                if finished { return }
                try await Task.sleep(for: .milliseconds(15))
            } else if errno != EINTR { throw POSIXError(.EIO) }
        }
    }

    private static func progressFraction(_ text: String) -> Double? {
        let pattern = #"Completed\s+([0-9.]+)\s+(Bytes|KiB|MiB|GiB|TiB)/([0-9.]+)\s+(Bytes|KiB|MiB|GiB|TiB)"#
        guard let regex = try? NSRegularExpression(pattern: pattern), let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last else { return nil }
        func value(_ index: Int) -> String { Range(match.range(at: index), in: text).map { String(text[$0]) } ?? "" }
        let units: [String: Double] = ["Bytes": 1, "KiB": 1024, "MiB": 1_048_576, "GiB": 1_073_741_824, "TiB": 1_099_511_627_776]
        guard let done = Double(value(1)), let total = Double(value(3)), total > 0, let a = units[value(2)], let b = units[value(4)] else { return nil }
        return min(1, max(0, done * a / (total * b)))
    }

    private static func redact(_ message: String) -> String {
        let patterns = [
            #"(?i)(aws_access_key_id|aws_secret_access_key|aws_session_token|accesskeyid|secretaccesskey|sessiontoken)\s*[:=]\s*[^\s,;]+"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"(?i)Bearer\s+[A-Za-z0-9._~+/-]+=*"#
        ]
        return patterns.reduce(message) { value, pattern in
            value.replacingOccurrences(of: pattern, with: "[REDACTED]", options: .regularExpression)
        }
    }
}

private final class ProcessControl: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    private var done = false
    var didTimeOut: Bool { lock.withLock { timedOut } }
    var wasCancelled: Bool { lock.withLock { cancelled } }
    var hasFinished: Bool { lock.withLock { done } }

    func started(_ process: Process) {
        lock.withLock {
            self.process = process
            if cancelled { stop(process) }
        }
    }

    func finished() {
        lock.withLock { done = true; process = nil }
    }

    func cancel(timeout: Bool = false) {
        lock.withLock {
            guard !done, !cancelled else { return }
            cancelled = true
            timedOut = timeout
            if let process { stop(process) }
        }
    }

    private func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.process === process, process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
}
