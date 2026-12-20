import Foundation

/// Optional per-event timing log for diagnosing pacing, enabled with `--frame-trace <file.csv>`. Each line is
/// `event,t1,t2,…` in `CACurrentMediaTime` seconds; writes happen off the timing-critical threads.
final class FrameTrace: @unchecked Sendable {
    static let shared: FrameTrace? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--frame-trace"), index + 1 < arguments.count else { return nil }
        return FrameTrace(path: arguments[index + 1])
    }()

    private let queue = DispatchQueue(label: "midframe.trace", qos: .utility)
    private let handle: FileHandle?

    private init(path: String) {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)
    }

    func log(_ event: String, _ values: Double...) {
        let line = ([event] + values.map { String(format: "%.6f", $0) }).joined(separator: ",") + "\n"
        queue.async { [handle] in handle?.write(Data(line.utf8)) }
    }
}
