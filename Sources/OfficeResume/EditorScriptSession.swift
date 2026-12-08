import Foundation
import Darwin

/// A phase owns one osascript child. Synchronous acknowledgements keep the Swift
/// journal between mutations, and closing the input releases the scripting runtime.
final class EditorScriptSession {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()

    init(source: String) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source, "session"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        // Drain stderr asynchronously so unexpected osascript warnings cannot fill the pipe buffer.
        let errHandle = errors.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { _ = errHandle.readDataToEndOfFile() }
    }

    deinit {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        try? errors.fileHandleForReading.close()
        if process.isRunning { process.terminate() }
    }

    func run(_ arguments: [String], timeout: DispatchTimeInterval = .seconds(20)) throws -> Data {
        let body = try JSONEncoder().encode(arguments)
        guard process.isRunning, body.count <= 99_999_999 else {
            throw Failure("The editor automation session is unavailable")
        }
        let pid = process.processIdentifier
        let lock = NSLock()
        var done = false
        var timedOut = false
        let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        deadline.setEventHandler {
            lock.lock()
            let shouldKill = !done && self.process.isRunning
            if shouldKill { timedOut = true }
            lock.unlock()
            if shouldKill { kill(pid, SIGKILL) }
        }
        deadline.schedule(deadline: .now() + timeout)
        deadline.resume()
        defer {
            lock.lock()
            done = true
            lock.unlock()
            deadline.cancel()
        }
        var frame = Data(String(format: "%08d", body.count).utf8)
        frame.append(body)
        try input.fileHandleForWriting.write(contentsOf: frame)
        var response = Data()
        repeat {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else {
                lock.lock()
                let didTimeout = timedOut
                lock.unlock()
                throw Failure(didTimeout ? "Editor automation timed out" : "Editor automation ended before acknowledging the operation")
            }
            response.append(chunk)
        } while response.last != 10
        guard let pair = try JSONSerialization.jsonObject(with: response) as? [Any], pair.count == 2,
              let ok = pair[0] as? Bool, let value = pair[1] as? String else {
            throw Failure("The editor returned an incomplete acknowledgement")
        }
        guard ok else { throw Failure(value) }
        return Data(value.utf8)
    }
}
