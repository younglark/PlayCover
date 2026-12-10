import Darwin
import Foundation

struct GPUTRaceCLIOptions {
    var bundleId: String?
    var pid: Int32?
    var outputPath: String?
    var appPath: String?
    var frames: Int = 1
    var timeout: Double?
    var hudLog = false
    var relaunch = false
    var openResult = false
    var inspectPath: String?
    var top: Int = 25
}

enum GPUTRaceCommands {
    private static var flagsDir: URL {
        SessionDiscovery.agentRoot.appendingPathComponent("flags", isDirectory: true)
    }

    private static var applicationsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/io.playcover.PlayCover/Applications", isDirectory: true)
    }

    static func runStatus(_ opts: GPUTRaceCLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, pid: opts.pid)
        switch HTTPClient.request(
            method: "GET",
            port: target.record.port,
            path: "/v1/gputrace/status",
            timeout: 5.0
        ) {
        case .success(let resp):
            var payload = resp.json
            payload["pid"] = Int(target.record.pid)
            payload["bundleId"] = target.record.bundleId
            payload["appName"] = target.record.appName
            payload["persistedFlags"] = readFlags(bundleId: target.record.bundleId)
            CLIOutput.printJSON(payload)
            if resp.statusCode != 200 || (resp.json["ok"] as? Bool != true) {
                exit(1)
            }
        case .failure(let error):
            CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
        }
    }

    static func runSetFlag(_ opts: GPUTRaceCLIOptions, enabled: Bool) {
        let bid = resolveBundleIdForFlag(opts)
        let fm = FileManager.default
        try? fm.createDirectory(at: flagsDir, withIntermediateDirectories: true)
        let url = flagsDir.appendingPathComponent("\(bid).json")

        var dict = readFlags(bundleId: bid)
        dict["bundleId"] = bid
        dict["gputraceEnabled"] = enabled
        if enabled && opts.hudLog {
            dict["hudLogEnabled"] = true
        } else if !enabled {
            dict["hudLogEnabled"] = false
        }
        dict["updatedAt"] = ISO8601DateFormatter().string(from: Date())

        do {
            let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        } catch {
            CLIOutput.fail(code: "flag_write_failed", message: error.localizedDescription)
        }

        CLIOutput.printJSON([
            "ok": true,
            "bundleId": bid,
            "gputraceEnabled": enabled,
            "hudLogEnabled": dict["hudLogEnabled"] as? Bool ?? false,
            "flagFilePath": url.path,
            "note": "Takes effect on next app launch (MTL_CAPTURE_ENABLED is read before first MTLCreateSystemDefaultDevice())."
        ])
    }

    static func runLaunch(_ opts: GPUTRaceCLIOptions) {
        let resolvedApp = resolveAppBundle(bundleId: opts.bundleId, appPath: opts.appPath)
        let bundleId = resolvedApp.bundleId
        let appURL = resolvedApp.url
        let launchTimeout = min(60.0, max(3.0, opts.timeout ?? 15.0))

        let existing = SessionDiscovery.discoverLiveSessions(includeWindow: false)
            .filter { $0.record.bundleId == bundleId }

        if let active = existing.first {
            if !opts.relaunch {
                if case .success(let statusResp) = HTTPClient.request(
                    method: "GET",
                    port: active.record.port,
                    path: "/v1/gputrace/status",
                    timeout: 3.0
                ), statusResp.statusCode == 200,
                   statusResp.json["supported"] as? Bool == true {
                    CLIOutput.printJSON([
                        "ok": true,
                        "alreadyRunning": true,
                        "pid": Int(active.record.pid),
                        "bundleId": bundleId,
                        "port": active.record.port,
                        "appPath": appURL.path,
                        "gputrace": statusResp.json
                    ])
                    return
                }
                CLIOutput.fail(
                    code: "already_running_without_gputrace",
                    message: "App '\(bundleId)' (pid \(active.record.pid)) is already running without Metal capture enabled. Pass --relaunch to restart it with MTL_CAPTURE_ENABLED=1.",
                    extra: ["pid": Int(active.record.pid), "bundleId": bundleId]
                )
            }

            // Terminate existing instance and wait briefly for exit
            kill(active.record.pid, SIGTERM)
            let stopDeadline = Date().addingTimeInterval(5.0)
            while Date() < stopDeadline {
                if kill(active.record.pid, 0) != 0 && errno == ESRCH {
                    break
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
            if kill(active.record.pid, 0) == 0 {
                kill(active.record.pid, SIGKILL)
                Thread.sleep(forTimeInterval: 0.3)
            }
            let staleSessionURL = SessionDiscovery.sessionsDir.appendingPathComponent("\(active.record.pid).json")
            try? FileManager.default.removeItem(at: staleSessionURL)
        }

        var openArgs = [
            "--env", "MTL_CAPTURE_ENABLED=1",
            "--env", "METAL_CAPTURE_ENABLED=1"
        ]
        if opts.hudLog {
            openArgs += [
                "--env", "MTL_HUD_ENABLED=1",
                "--env", "MTL_HUD_LOG_ENABLED=1",
                "--env", "MTL_HUD_LOG_SHADER_ENABLED=1"
            ]
        }
        openArgs.append(appURL.path)

        let openOut = ProcessRunner.run(executable: "/usr/bin/open", arguments: openArgs, timeout: 10.0)
        if openOut.timedOut || openOut.exitCode != 0 {
            CLIOutput.fail(
                code: "launch_failed",
                message: openOut.timedOut
                    ? "Timed out launching \(appURL.path)"
                    : openOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                extra: ["appPath": appURL.path, "exitCode": Int(openOut.exitCode)]
            )
        }

        let deadline = Date().addingTimeInterval(launchTimeout)
        var readySession: LiveSession?
        while Date() < deadline {
            let matches = SessionDiscovery.discoverLiveSessions(includeWindow: false)
                .filter { $0.record.bundleId == bundleId }
            if let first = matches.first {
                readySession = first
                break
            }
            Thread.sleep(forTimeInterval: 0.25)
        }

        guard let session = readySession else {
            CLIOutput.fail(
                code: "agent_timeout",
                message: "Launched \(appURL.path) but PlayTools Agent session for '\(bundleId)' did not become ready within \(launchTimeout)s.",
                extra: ["bundleId": bundleId, "appPath": appURL.path]
            )
        }

        switch HTTPClient.request(
            method: "GET",
            port: session.record.port,
            path: "/v1/gputrace/status",
            timeout: 5.0
        ) {
        case .success(let resp):
            CLIOutput.printJSON([
                "ok": resp.statusCode == 200 && (resp.json["supported"] as? Bool == true),
                "alreadyRunning": false,
                "pid": Int(session.record.pid),
                "bundleId": bundleId,
                "port": session.record.port,
                "appPath": appURL.path,
                "gputrace": resp.json
            ])
            if resp.statusCode != 200 || (resp.json["supported"] as? Bool != true) {
                exit(1)
            }
        case .failure(let error):
            CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
        }
    }

    static func runCapture(_ opts: GPUTRaceCLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, pid: opts.pid)
        let frames = min(5, max(1, opts.frames))
        let captureTimeout = min(60.0, max(1.0, opts.timeout ?? 10.0))

        switch HTTPClient.request(
            method: "POST",
            port: target.record.port,
            path: "/v1/gputrace/capture",
            body: ["frames": frames, "timeout": captureTimeout],
            timeout: captureTimeout + 15.0
        ) {
        case .success(let resp):
            var payload = resp.json
            payload["pid"] = Int(target.record.pid)
            payload["bundleId"] = target.record.bundleId

            if resp.statusCode == 200,
               payload["ok"] as? Bool == true,
               let srcPath = payload["path"] as? String {
                var finalPath = srcPath
                if let customOut = opts.outputPath {
                    let expanded = (customOut as NSString).expandingTildeInPath
                    let normalizedDest = expanded.hasSuffix(".gputrace") ? expanded : "\(expanded).gputrace"
                    do {
                        finalPath = try CLIOutput.relocateOutputFile(from: srcPath, to: normalizedDest)
                        payload["path"] = finalPath
                    } catch {
                        CLIOutput.fail(
                            code: "output_write_failed",
                            message: error.localizedDescription,
                            extra: ["sourcePath": srcPath]
                        )
                    }
                }
                if opts.openResult {
                    let openOut = ProcessRunner.run(executable: "/usr/bin/open", arguments: [finalPath], timeout: 5.0)
                    payload["openedInXcode"] = (!openOut.timedOut && openOut.exitCode == 0)
                    if openOut.timedOut || openOut.exitCode != 0 {
                        payload["openError"] = openOut.timedOut
                            ? "open timed out"
                            : openOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                CLIOutput.printJSON(payload)
                return
            }

            CLIOutput.printJSON(payload)
            exit(1)
        case .failure(let error):
            CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
        }
    }

    static func runInspect(_ opts: GPUTRaceCLIOptions) {
        guard let rawPath = opts.inspectPath, !rawPath.isEmpty else {
            CLIOutput.fail(code: "invalid_arguments", message: "Specify a .gputrace path: playcover-ctl gputrace inspect <path.gputrace>")
        }
        let expanded = (rawPath as NSString).expandingTildeInPath
        let rawURL = URL(fileURLWithPath: expanded).standardizedFileURL
        let resolvedBasePath: String = rawURL.path.withCString { cPath in
            guard let rp = realpath(cPath, nil) else { return rawURL.path }
            defer { free(rp) }
            return String(cString: rp)
        }
        let traceURL = URL(fileURLWithPath: resolvedBasePath, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: traceURL.path, isDirectory: &isDir), isDir.boolValue else {
            CLIOutput.fail(code: "not_found", message: "No .gputrace bundle directory found at \(rawURL.path)")
        }

        let metadata = parseMetadataPlist(traceURL: traceURL)
        var files: [[String: Any]] = []
        var totalBytes: UInt64 = 0
        var captureStreamBytes: UInt64 = 0
        var storeBytes: UInt64 = 0
        var textureFileCount = 0
        var bufferFileCount = 0
        var deviceResourceFiles: [[String: Any]] = []
        var labelCandidates: [String] = []
        var seenLabels: Set<String> = []
        let basePrefix = traceURL.path.hasSuffix("/") ? traceURL.path : traceURL.path + "/"

        if let enumerator = fm.enumerator(
            at: traceURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let bytes = UInt64(values?.fileSize ?? 0)
                totalBytes += bytes
                let name = fileURL.lastPathComponent
                let fullPath = fileURL.path
                let relPath = fullPath.hasPrefix(basePrefix)
                    ? String(fullPath.dropFirst(basePrefix.count))
                    : name

                files.append([
                    "name": relPath,
                    "bytes": bytes
                ])

                if name.hasPrefix("MTLTexture-") {
                    textureFileCount += 1
                } else if name.hasPrefix("MTLBuffer-") {
                    bufferFileCount += 1
                }

                if name == "capture" {
                    captureStreamBytes += bytes
                    collectDebugLabels(from: fileURL, seen: &seenLabels, output: &labelCandidates)
                } else if name.hasPrefix("store") {
                    storeBytes += bytes
                } else if name.hasPrefix("device-resources-") {
                    deviceResourceFiles.append(["name": name, "bytes": bytes])
                    collectDebugLabels(from: fileURL, seen: &seenLabels, output: &labelCandidates)
                }
            }
        }

        files.sort {
            ($0["bytes"] as? UInt64 ?? 0) > ($1["bytes"] as? UInt64 ?? 0)
        }

        let topLimit = max(1, opts.top)
        let topFiles = Array(files.prefix(topLimit))
        let totalMB = ((Double(totalBytes) / (1024.0 * 1024.0)) * 100.0).rounded() / 100.0
        CLIOutput.printJSON([
            "ok": true,
            "path": traceURL.path,
            "totalBytes": totalBytes,
            "totalMB": totalMB,
            "fileCount": files.count,
            "textureFileCount": textureFileCount,
            "bufferFileCount": bufferFileCount,
            "filesTruncated": files.count > topFiles.count,
            "captureStreamBytes": captureStreamBytes,
            "storeBytes": storeBytes,
            "deviceResourceFiles": deviceResourceFiles,
            "metadata": metadata,
            "labelHints": labelCandidates,
            "topFiles": topFiles
        ])
    }

    // MARK: - Helpers

    private static func readFlags(bundleId: String) -> [String: Any] {
        let url = flagsDir.appendingPathComponent("\(bundleId).json")
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private static func resolveBundleIdForFlag(_ opts: GPUTRaceCLIOptions) -> String {
        if let bid = opts.bundleId, !bid.isEmpty {
            return bid
        }
        if opts.pid != nil {
            return SessionDiscovery.resolveTarget(bundleId: nil, pid: opts.pid).record.bundleId
        }
        if let appPath = opts.appPath {
            return resolveAppBundle(bundleId: nil, appPath: appPath).bundleId
        }
        let live = SessionDiscovery.discoverLiveSessions(includeWindow: false)
        if live.count == 1 {
            return live[0].record.bundleId
        }
        CLIOutput.fail(
            code: "invalid_arguments",
            message: "Specify --bundle-id <id> (or --app <path> / --pid <pid>) to update gputrace flags."
        )
    }

    private static func resolveAppBundle(bundleId: String?, appPath: String?) -> (bundleId: String, url: URL) {
        let fm = FileManager.default
        if let appPath {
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
        if live.count == 1 {
            return resolveAppBundle(bundleId: live[0].record.bundleId, appPath: nil)
        }
        CLIOutput.fail(
            code: "invalid_arguments",
            message: "Specify --bundle-id <id> or --app <path> for 'gputrace launch'."
        )
    }

    private static func bundleIdentifier(forAppURL appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bid = dict["CFBundleIdentifier"] as? String,
              !bid.isEmpty else {
            let wrapperPlistURL = appURL.appendingPathComponent("Wrapper/Bundle.app/Info.plist")
            if let data = try? Data(contentsOf: wrapperPlistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let bid = dict["CFBundleIdentifier"] as? String,
               !bid.isEmpty {
                return bid
            }
            return nil
        }
        return bid
    }

    private static func parseMetadataPlist(traceURL: URL) -> [String: Any] {
        let metaURL = traceURL.appendingPathComponent("metadata")
        guard let data = try? Data(contentsOf: metaURL),
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return [:]
        }
        var summary: [String: Any] = [:]
        if let uuid = raw["(uuid)"] as? String {
            summary["uuid"] = uuid
        }
        if let frames = raw["DYCaptureEngine.captured_frames_count"] as? NSNumber {
            summary["capturedFramesCount"] = frames.intValue
        }
        if let api = raw["DYCaptureSession.graphics_api"] as? NSNumber {
            summary["graphicsAPI"] = api.intValue
        }
        var unused: [String: Int] = [:]
        for (key, value) in raw where key.hasPrefix("DYCaptureSession.unused") {
            if let num = value as? NSNumber {
                unused[String(key.dropFirst("DYCaptureSession.".count))] = num.intValue
            }
        }
        summary["unusedResources"] = unused
        return summary
    }

    private static func collectDebugLabels(from fileURL: URL, seen: inout Set<String>, output: inout [String]) {
        guard output.count < 30, let handle = try? FileHandle(forReadingFrom: fileURL) else { return }
        defer { try? handle.close() }
        let chunk = handle.readData(ofLength: 2_097_152)
        guard !chunk.isEmpty else { return }

        var current = Data()
        func flushToken() {
            guard current.count >= 6, current.count <= 96 else {
                current.removeAll(keepingCapacity: true)
                return
            }
            if let str = String(data: current, encoding: .utf8) {
                let trimmed = str.trimmingCharacters(in: .whitespaces)
                let looksRelevant = trimmed.contains("Render")
                    || trimmed.contains("Pass")
                    || trimmed.contains("Shader")
                    || trimmed.contains("Pipeline")
                    || trimmed.contains("Camera")
                    || trimmed.contains("Shadow")
                    || trimmed.contains("Opaque")
                    || trimmed.contains("Transparent")
                    || trimmed.contains("URP")
                if looksRelevant, !trimmed.contains("/"), !seen.contains(trimmed), output.count < 30 {
                    seen.insert(trimmed)
                    output.append(trimmed)
                }
            }
            current.removeAll(keepingCapacity: true)
        }

        for byte in chunk {
            if byte >= 0x20 && byte <= 0x7E {
                current.append(byte)
            } else if !current.isEmpty {
                flushToken()
                if output.count >= 30 { break }
            }
        }
        flushToken()
    }
}
