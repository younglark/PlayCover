import Foundation

enum CLIOutput {
    private static let lock = NSLock()

    static func printJSON(_ object: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        let data = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )) ?? Data("{\"ok\":false,\"error\":\"json_encode_failed\"}".utf8)
        if let str = String(data: data, encoding: .utf8) {
            FileHandle.standardOutput.write(Data((str + "\n").utf8))
        }
    }

    static func fail(code: String, message: String, extra: [String: Any] = [:], exitCode: Int32 = 1) -> Never {
        var payload: [String: Any] = [
            "ok": false,
            "error": code,
            "message": message
        ]
        for (key, value) in extra {
            payload[key] = value
        }
        printJSON(payload)
        exit(exitCode)
    }

    static func log(_ message: String) {
        FileHandle.standardError.write(Data(("[playcover-ctl] " + message + "\n").utf8))
    }

    static func relocateOutputFile(from sourcePath: String, to destinationPath: String) throws -> String {
        let expandedDest = (destinationPath as NSString).expandingTildeInPath
        let destURL = URL(fileURLWithPath: expandedDest).standardizedFileURL
        let srcURL = URL(fileURLWithPath: sourcePath).standardizedFileURL

        if srcURL.path == destURL.path {
            return destURL.path
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        do {
            try fm.moveItem(at: srcURL, to: destURL)
        } catch {
            try fm.copyItem(at: srcURL, to: destURL)
            try? fm.removeItem(at: srcURL)
        }
        return destURL.path
    }
}
