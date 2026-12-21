import Darwin
import Dispatch
import Foundation
import LightweightCodeRequirements

struct RelayError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

extension RelayError {
    init(localized message: LocalizedStringResource) {
        self.init(message: String(localized: message))
    }
}

struct CommandResult: Sendable {
    let exitCode: Int32
    let output: String

    func requireSuccess(_ operation: String) throws {
        guard exitCode == 0 else {
            throw RelayError(localized: "\(operation) (exit \(String(exitCode))): \(output)")
        }
    }
}

protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String]) throws -> CommandResult
}

struct CommandRunner: CommandRunning {
    private let standardInput: FileHandle
    private let timeout: DispatchTimeInterval?
    private let separateStandardError: Bool
    var launchRequirement: LaunchCodeRequirement?

    init(standardInput: FileHandle = .nullDevice, timeout: DispatchTimeInterval? = nil, separateStandardError: Bool = false) {
        self.standardInput = standardInput
        self.timeout = timeout
        self.separateStandardError = separateStandardError
    }

    func run(_ executable: String, _ arguments: [String]) throws -> CommandResult {
        let process = Process()
        let pipe = Pipe()
        let capture: FileHandle?
        var temporary: UnsafeMutablePointer<FILE>?
        if timeout != nil {
            // An inherited pipe can stay open after the timed command exits. Snapshot
            // its output from an anonymous file without waiting on other processes.
            guard let file = tmpfile() else { throw RelayError(localized: "Cannot create temporary command output file") }
            temporary = file
            capture = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        } else {
            capture = nil
        }
        defer {
            if let temporary { fclose(temporary) }
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.launchRequirement = launchRequirement
        process.arguments = arguments
        process.standardInput = standardInput
        process.standardOutput = capture ?? pipe
        // JSON on stdout must remain parseable when xcrun or the CLI writes diagnostics.
        var diagnostics: UnsafeMutablePointer<FILE>?
        defer { if let diagnostics { fclose(diagnostics) } }
        if separateStandardError {
            guard let file = tmpfile() else { throw RelayError(localized: "Cannot capture command diagnostics") }
            diagnostics = file
            process.standardError = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        } else {
            process.standardError = capture ?? pipe
        }
        if let timeout {
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            try process.run()
            if finished.wait(timeout: .now() + timeout) == .timedOut, process.isRunning {
                process.terminate()
                if finished.wait(timeout: .now() + .seconds(1)) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                throw POSIXError(.ETIMEDOUT)
            }
        } else {
            try process.run()
        }
        var output: Data
        if let capture {
            process.waitUntilExit()
            try capture.seek(toOffset: 0)
            output = try capture.readToEnd() ?? Data()
        } else {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
        }
        if process.terminationStatus != 0, let diagnostics {
            let errors = FileHandle(fileDescriptor: fileno(diagnostics), closeOnDealloc: false)
            try errors.seek(toOffset: 0)
            if let data = try errors.readToEnd() { output.append(data) }
        }
        return CommandResult(exitCode: process.terminationStatus, output: String(decoding: output, as: UTF8.self))
    }
}
