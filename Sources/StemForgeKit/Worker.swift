import Foundation

/// The analysis/separation worker: a separate process speaking one JSON object
/// per line over stdin/stdout. Its stderr is passed through for logs.
///
///   → {"id": 1, "method": "hello", "params": {}}
///   ← {"id": 1, "event": "progress", "fraction": 0.5}     (any number, optional)
///   ← {"id": 1, "result": {...}}   or   {"id": 1, "error": {"message": "..."}}
public final class WorkerClient: @unchecked Sendable {
    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var nextID = 1
    private var pending = Data()
    private let lock = NSLock()

    /// `python` is the interpreter; `script` the worker entry point.
    public init(python: URL, script: URL) throws {
        process.executableURL = python
        // Use the worker's own environment. Keep generated Python bytecode
        // out of the signed app bundle.
        process.arguments = ["-E", "-s", "-B", script.path]
        var env = ProcessInfo.processInfo.environment
        env["STEMFORGE_REGISTRY_CACHE"] = AppPaths.modelListCache.path
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    /// Sends one request and blocks until its result. Progress events go to
    /// `progress` (fraction, stage), decision-log lines to `log`.
    public var isAlive: Bool { process.isRunning }

    /// Stops the worker at once (cancelling a separation). A call in progress
    /// then fails with "worker exited".
    public func terminate() { if process.isRunning { process.terminate() } }

    public func call(_ method: String, _ params: [String: Any] = [:],
                     progress: ((Double, String?) -> Void)? = nil,
                     log: ((String) -> Void)? = nil, onSent: (() -> Void)? = nil) throws -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let id = nextID
        nextID += 1
        var line = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params],
                                              options: [.sortedKeys])
        line.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: line)
        onSent?()
        while true {
            let message = try readLine()
            guard (message["id"] as? Int) == id else { continue }
            if let event = message["event"] as? String {
                if event == "progress", let f = message["fraction"] as? Double { progress?(f, message["stage"] as? String) }
                if event == "log", let line = message["line"] as? String { log?(line) }
                continue
            }
            if let error = message["error"] as? [String: Any] {
                throw Failure(message: error["message"] as? String ?? "worker error")
            }
            return message["result"] as? [String: Any] ?? [:]
        }
    }

    private func readLine() throws -> [String: Any] {
        while true {
            if let nl = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<nl]
                pending.removeSubrange(pending.startIndex...nl)
                if line.isEmpty { continue }
                guard let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw Failure(message: "worker sent a line that is not a JSON object")
                }
                return obj
            }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { throw Failure(message: "worker exited (status \(process.isRunning ? -1 : process.terminationStatus))") }
            pending.append(chunk)
        }
    }

    /// Finds the worker script and a Python 3 next to the executable or in a
    /// development checkout. STEMFORGE_WORKER / STEMFORGE_PYTHON override.
    public static func locate() throws -> (python: URL, script: URL) {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        var script: URL?
        if let s = env["STEMFORGE_WORKER"] { script = URL(fileURLWithPath: s) }
        if script == nil {
            var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
            let roots = [URL(fileURLWithPath: fm.currentDirectoryPath)] + (0..<6).map { _ -> URL in
                defer { dir = dir.deletingLastPathComponent() }
                return dir
            }
            for root in roots {
                for candidate in ["worker/main.py", "Contents/Resources/worker/main.py",
                                  "../Resources/worker/main.py"] {
                    let u = root.appendingPathComponent(candidate)
                    if fm.fileExists(atPath: u.path) { script = u; break }
                }
                if script != nil { break }
            }
        }
        guard let found = script else { throw Failure(message: "worker/main.py not found; set STEMFORGE_WORKER") }
        // The worker's own pinned environment first (worker/.venv in a
        // checkout, or the installer's one beside the models), then a system
        // Python as a last resort.
        let venv = found.deletingLastPathComponent().appendingPathComponent(".venv/bin/python").path
        let installed = AppPaths.workerEnv.appendingPathComponent("bin/python").path
        let pythons = [env["STEMFORGE_PYTHON"], venv, installed, "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .compactMap { $0 }
        guard let py = pythons.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw Failure(message: "no python3 found; set STEMFORGE_PYTHON")
        }
        return (URL(fileURLWithPath: py), found)
    }
}
