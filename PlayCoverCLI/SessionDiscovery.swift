import Darwin
import Foundation

struct AgentSessionRecord: Codable {
    let pid: Int32
    let bundleId: String
    let appName: String
    let port: Int
    let startedAt: String
}

struct LiveSession {
    let record: AgentSessionRecord
    let health: [String: Any]
    let window: [String: Any]?

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "pid": Int(record.pid),
            "bundleId": record.bundleId,
            "appName": record.appName,
            "port": record.port,
            "startedAt": record.startedAt,
            "isRecording": health["isRecording"] as? Bool ?? false
        ]
        if let window {
            if let windowNumber = window["windowNumber"] { dict["windowId"] = windowNumber }
            if let logicalSize = window["logicalSize"] { dict["logicalSize"] = logicalSize }
            if let contentSize = window["contentSize"] { dict["contentSize"] = contentSize }
            if let isFullScreen = window["isFullScreen"] { dict["isFullScreen"] = isFullScreen }
            if let isMiniaturized = window["isMiniaturized"] { dict["isMiniaturized"] = isMiniaturized }
            if let isOccluded = window["isOccluded"] { dict["isOccluded"] = isOccluded }
        }
        return dict
    }
}

enum SessionDiscovery {
    static var agentRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/io.playcover.PlayCover/Agent", isDirectory: true)
    }

    static var sessionsDir: URL {
        agentRoot.appendingPathComponent("sessions", isDirectory: true)
    }

    static var recordingsDir: URL {
        agentRoot.appendingPathComponent("recordings", isDirectory: true)
    }

    static func discoverLiveSessions(includeWindow: Bool = true) -> [LiveSession] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: sessionsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var live: [LiveSession] = []
        for fileURL in files where fileURL.pathExtension == "json" {
            guard let data = try? Data(contentsOf: fileURL),
                  let rec = try? JSONDecoder().decode(AgentSessionRecord.self, from: data) else {
                continue
            }

            if !isProcessAlive(pid: rec.pid) {
                try? fm.removeItem(at: fileURL)
                continue
            }

            switch HTTPClient.request(method: "GET", port: rec.port, path: "/v1/health", timeout: 1.5) {
            case .success(let resp) where resp.statusCode == 200 && (resp.json["ok"] as? Bool == true):
                var winInfo: [String: Any]?
                if includeWindow {
                    if case .success(let wResp) = HTTPClient.request(
                        method: "GET",
                        port: rec.port,
                        path: "/v1/window",
                        timeout: 1.5
                    ), wResp.statusCode == 200 {
                        winInfo = wResp.json
                    }
                }
                live.append(LiveSession(record: rec, health: resp.json, window: winInfo))
            default:
                continue
            }
        }

        return live.sorted { $0.record.pid < $1.record.pid }
    }

    static func resolveTarget(bundleId: String?, pid: Int32?) -> LiveSession {
        let all = discoverLiveSessions(includeWindow: false)
        if all.isEmpty {
            CLIOutput.fail(
                code: "no_running_app",
                message: "No running PlayCover app with an active Agent session was found. "
                    + "Ensure the app was launched with updated PlayTools."
            )
        }

        var filtered = all
        if let pid {
            filtered = filtered.filter { $0.record.pid == pid }
        }
        if let bundleId, !bundleId.isEmpty {
            filtered = filtered.filter { $0.record.bundleId == bundleId }
        }

        if filtered.isEmpty {
            CLIOutput.fail(
                code: "agent_unreachable",
                message: "No running Agent session matched the requested target.",
                extra: ["available": all.map { $0.toDictionary() }]
            )
        }

        if filtered.count > 1 {
            CLIOutput.fail(
                code: "ambiguous_target",
                message: "Multiple PlayCover apps are running. Specify --bundle-id or --pid.",
                extra: ["candidates": filtered.map { $0.toDictionary() }]
            )
        }

        return filtered[0]
    }

    static func savePendingRecording(bundleId: String, recordingId: String, desiredOutput: String?) {
        let fm = FileManager.default
        try? fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        let metaURL = recordingsDir.appendingPathComponent("\(bundleId).json")
        var dict: [String: Any] = [
            "bundleId": bundleId,
            "recordingId": recordingId
        ]
        if let desiredOutput {
            dict["desiredOutput"] = desiredOutput
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    static func consumePendingOutput(bundleId: String, recordingId: String?) -> String? {
        let metaURL = recordingsDir.appendingPathComponent("\(bundleId).json")
        defer { try? FileManager.default.removeItem(at: metaURL) }

        guard let data = try? Data(contentsOf: metaURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let recordingId,
           let savedId = dict["recordingId"] as? String,
           !savedId.isEmpty,
           savedId != recordingId {
            return nil
        }
        return dict["desiredOutput"] as? String
    }

    private static func isProcessAlive(pid: Int32) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != ESRCH
    }
}
