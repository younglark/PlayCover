import Darwin
import Foundation

struct AgentSessionRecord: Codable, SessionRecordMatchable {
    let pid: Int32
    let bundleId: String
    let runtimeBundleId: String?
    let appName: String
    let port: Int
    let startedAt: String
    let sandbox: String?
    let sandboxRoot: String?
    let launchId: String?
}

struct LiveSession: SessionRecordMatchable {
    let record: AgentSessionRecord
    let health: [String: Any]
    let window: [String: Any]?

    var pid: Int32 { record.pid }
    var bundleId: String { record.bundleId }
    var sandbox: String? { record.sandbox }

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "pid": Int(record.pid),
            "bundleId": record.bundleId,
            "appName": record.appName,
            "port": record.port,
            "startedAt": record.startedAt,
            "isRecording": health["isRecording"] as? Bool ?? false
        ]
        if let runtimeBundleId = record.runtimeBundleId, !runtimeBundleId.isEmpty {
            dict["runtimeBundleId"] = runtimeBundleId
        }
        if let sandbox = record.sandbox, !sandbox.isEmpty {
            dict["sandbox"] = sandbox
        }
        if let sandboxRoot = record.sandboxRoot, !sandboxRoot.isEmpty {
            dict["sandboxRoot"] = sandboxRoot
        }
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

enum AppBundleLocator {
    static var applicationsDir: URL {
        SessionDiscovery.playCoverContainerRoot.appendingPathComponent("Applications", isDirectory: true)
    }

    static func resolveAppBundle(
        bundleId: String?,
        appPath: String?,
        commandName: String
    ) -> (bundleId: String, url: URL) {
        let fm = FileManager.default
        if let appPath, !appPath.isEmpty {
            let expanded = (appPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            guard fm.fileExists(atPath: url.path) else {
                CLIOutput.fail(code: "app_not_found", message: "App bundle not found at \(url.path)")
            }
            guard let bid = bundleIdentifier(forAppURL: url) else {
                CLIOutput.fail(code: "invalid_app_bundle", message: "Could not read CFBundleIdentifier from \(url.path)")
            }
            return (bid, url)
        }

        if let bid = bundleId, !bid.isEmpty {
            let direct = applicationsDir.appendingPathComponent("\(bid).app", isDirectory: true)
            if fm.fileExists(atPath: direct.path) {
                return (bid, direct)
            }
            if let entries = try? fm.contentsOfDirectory(at: applicationsDir, includingPropertiesForKeys: nil) {
                for url in entries where url.pathExtension == "app" {
                    if bundleIdentifier(forAppURL: url) == bid {
                        return (bid, url)
                    }
                }
            }
            CLIOutput.fail(
                code: "app_not_found",
                message: "No PlayCover app bundle found for bundleId '\(bid)' under \(applicationsDir.path)"
            )
        }

        let live = SessionDiscovery.discoverLiveSessions(includeWindow: false)
        if live.count == 1, live[0].record.sandbox == nil {
            return resolveAppBundle(bundleId: live[0].record.bundleId, appPath: nil, commandName: commandName)
        }
        CLIOutput.fail(
            code: "invalid_arguments",
            message: "Specify --bundle-id <id> or --app <path> for '\(commandName)'."
        )
    }

    static func bundleIdentifier(forAppURL appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let bid = (dict["PlayCoverOriginalBundleID"] as? String) ?? (dict["CFBundleIdentifier"] as? String),
           !bid.isEmpty {
            return bid
        }
        let wrapperPlistURL = appURL.appendingPathComponent("Wrapper/Bundle.app/Info.plist")
        if let data = try? Data(contentsOf: wrapperPlistURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let bid = dict["CFBundleIdentifier"] as? String,
           !bid.isEmpty {
            return bid
        }
        return nil
    }
}

enum SessionDiscovery {
    static var playCoverContainerRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/io.playcover.PlayCover", isDirectory: true)
    }

    static var agentRoot: URL {
        playCoverContainerRoot.appendingPathComponent("Agent", isDirectory: true)
    }

    static var sessionsDir: URL {
        agentRoot.appendingPathComponent("sessions", isDirectory: true)
    }

    static var recordingsDirOverride: URL?

    static var recordingsDir: URL {
        recordingsDirOverride ?? agentRoot.appendingPathComponent("recordings", isDirectory: true)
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
                if let healthPID = resp.json["pid"] as? Int, healthPID != Int(rec.pid) {
                    try? fm.removeItem(at: fileURL)
                    continue
                }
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

    static func normalizedSandboxFilter(_ sandbox: String?) -> String? {
        switch SessionFilter.parseFilterSandbox(sandbox) {
        case .success(let value):
            return value
        case .failure(let error):
            CLIOutput.fail(code: "invalid_sandbox_name", message: error.message)
        }
    }

    static func resolveTarget(bundleId: String?, sandbox: String? = nil, pid: Int32?) -> LiveSession {
        let canonicalSandbox = normalizedSandboxFilter(sandbox)
        let all = discoverLiveSessions(includeWindow: false)
        if all.isEmpty {
            CLIOutput.fail(
                code: "no_running_app",
                message: "No running PlayCover app with an active Agent session was found. "
                    + "Ensure the app was launched with updated PlayTools."
            )
        }

        let filtered = SessionFilter.filter(
            records: all,
            bundleId: bundleId,
            sandbox: canonicalSandbox,
            pid: pid
        )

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
                message: "Multiple PlayCover app instances are running. Specify --bundle-id, --sandbox <name>|default, or --pid.",
                extra: ["candidates": filtered.map { $0.toDictionary() }]
            )
        }

        return filtered[0]
    }

    static func savePendingRecording(pid: Int32, recordingId: String, desiredOutput: String?) {
        let fm = FileManager.default
        try? fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        let metaURL = recordingsDir.appendingPathComponent("pid-\(pid).json")
        var dict: [String: Any] = [
            "pid": Int(pid),
            "recordingId": recordingId
        ]
        if let desiredOutput {
            dict["desiredOutput"] = desiredOutput
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    static func consumePendingOutput(pid: Int32, recordingId: String?) -> String? {
        let metaURL = recordingsDir.appendingPathComponent("pid-\(pid).json")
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
