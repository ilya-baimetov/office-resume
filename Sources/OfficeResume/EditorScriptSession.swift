import Foundation
import Darwin

/// A phase owns one osascript child. Synchronous acknowledgements keep the Swift
/// journal between mutations, and closing the input releases the scripting runtime.
final class EditorScriptSession {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(source: String) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source, "session"]
        process.standardInput = input
        process.standardOutput = output
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        // The final command already replied. Foundation reaps the child after EOF.
        // waitUntilExit() can park a cooperative executor even after the child exits.
    }

    func run(_ arguments: [String]) throws -> Data {
        let body = try JSONEncoder().encode(arguments)
        guard process.isRunning, body.count <= 99_999_999 else {
            throw Failure("The editor automation session is unavailable")
        }
        var frame = Data(String(format: "%08d", body.count).utf8)
        frame.append(body)
        try input.fileHandleForWriting.write(contentsOf: frame)
        var response = Data()
        repeat {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw Failure("Editor automation ended before acknowledging the operation") }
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
