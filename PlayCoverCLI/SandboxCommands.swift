import Darwin
import Foundation

struct SandboxCLIOptions {
    var bundleId: String?
    var sandbox: String?
    var appPath: String?
    var relaunch = false
    var spoofBundleId: Bool?
    var gputrace: Bool?
    var hudLog = false
    var force = false
    var newDeviceId = false
    var timeout: Double?
}

private enum SandboxLockState {
    case unlocked
    case locked(pid: Int32?)
}

enum SandboxCommands {
    private static var sandboxesRootDir: URL {
        SessionDiscovery.playCoverContainerRoot.appendingPathComponent("Sandboxes", isDirectory: true)
    }

    private static var containersRootDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers", isDirectory: true)
    }

    // MARK: - Subcommands

    static func runLaunch(_ opts: SandboxCLIOptions) {
        let canonicalName = requireCanonicalSandboxName(opts.sandbox)
        let resolvedApp = AppBundleLocator.resolveAppBundle(
            bundleId: opts.bundleId,
            appPath: opts.appPath,
            commandName: "sandbox launch"
        )
        let bundleId = resolvedApp.bundleId
        guard SandboxValidation.isValidBundleId(bundleId) else {
            CLIOutput.fail(code: "invalid_bundle_id", message: "Invalid bundleId '\(bundleId)'.")
        }

        let sandboxDir = sandboxDirectory(bundleId: bundleId, canonicalName: canonicalName)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: sandboxDir, withIntermediateDirectories: true)
        } catch {
            CLIOutput.fail(code: "sandbox_create_failed", message: error.localizedDescription)
        }

        withCLILock(sandboxDir: sandboxDir, bundleId: bundleId, canonicalName: canonicalName) {
            let cloneBundleId = SandboxValidation.cloneBundleId(original: bundleId, canonicalName: canonicalName)
            let containerURL = containersRootDir.appendingPathComponent(cloneBundleId, isDirectory: true)
            let clonedAppURL = sandboxAppURL(sandboxDir: sandboxDir, sourceAppURL: resolvedApp.url)

            let activeTarget = detectActiveSandboxTarget(bundleId: bundleId, canonicalName: canonicalName, sandboxDir: sandboxDir)
            if activeTarget.isActive {
                if !opts.relaunch {
                    var extra: [String: Any] = [
                        "bundleId": bundleId,
                        "sandbox": canonicalName,
                        "sandboxRoot": sandboxDir.path
                    ]
                    if let pid = activeTarget.pid {
                        extra["pid"] = Int(pid)
                    }
                    if let port = activeTarget.port {
                        extra["port"] = port
                    }
                    CLIOutput.fail(
                        code: "sandbox_already_running",
                        message: "Sandbox '\(canonicalName)' for '\(bundleId)' is already running. Pass --relaunch to restart it.",
                        extra: extra
                    )
                }

                guard let stopPID = waitForLockPID(bundleId: bundleId, canonicalName: canonicalName, sandboxDir: sandboxDir) ?? activeTarget.pid else {
                    CLIOutput.fail(
                        code: "pid_unverifiable",
                        message: "Sandbox '\(canonicalName)' appears active/locked, but no valid PID could be verified to relaunch."
                    )
                }
                terminateSandboxProcess(
                    pid: stopPID,
                    expectedAppPrefix: clonedAppURL.path,
                    sandboxDir: sandboxDir
                )
            }

            let existingMeta = readMeta(sandboxDir: sandboxDir)
            let currentFingerprint = computeAppFingerprint(appURL: resolvedApp.url)
            let needsSync = !fm.fileExists(atPath: clonedAppURL.path)
                || existingMeta?.baseAppFingerprint != currentFingerprint
                || existingMeta?.cloneBundleId != cloneBundleId

            if needsSync {
                syncClonedApp(
                    sourceAppURL: resolvedApp.url,
                    destinationAppURL: clonedAppURL,
                    originalBundleId: bundleId,
                    cloneBundleId: cloneBundleId,
                    canonicalName: canonicalName
                )
            }

            let nowISO = ISO8601DateFormatter().string(from: Date())
            let idfvUUID = existingMeta?.idfvUUID ?? UUID().uuidString
            let effectiveSpoof = opts.spoofBundleId ?? existingMeta?.spoofBundleId ?? false
            let meta = SandboxMeta(
                schemaVersion: 1,
                name: canonicalName,
                bundleId: bundleId,
                cloneBundleId: cloneBundleId,
                idfvUUID: idfvUUID,
                spoofBundleId: effectiveSpoof,
                baseAppFingerprint: currentFingerprint,
                createdAt: existingMeta?.createdAt ?? nowISO,
                lastLaunchedAt: nowISO
            )
            writeMeta(meta, sandboxDir: sandboxDir)

            let launchId = UUID().uuidString
            var openArgs = [
                "-n", "-F",
                "--env", "PLAYCOVER_SANDBOX_NAME=\(canonicalName)",
                "--env", "PLAYCOVER_SANDBOX_ROOT=\(sandboxDir.path)",
                "--env", "PLAYCOVER_SANDBOX_IDFV=\(meta.idfvUUID)",
                "--env", "PLAYCOVER_SANDBOX_LAUNCH_ID=\(launchId)",
                "--env", "PLAYCOVER_SANDBOX_SPOOF_BUNDLE_ID=\(meta.spoofBundleId ? "1" : "0")"
            ]

            if opts.gputrace == true {
                openArgs += [
                    "--env", "PLAYTOOLS_ENABLE_GPUTRACE=1",
                    "--env", "MTL_CAPTURE_ENABLED=1",
                    "--env", "METAL_CAPTURE_ENABLED=1"
                ]
            } else if opts.gputrace == false {
                openArgs += ["--env", "PLAYTOOLS_DISABLE_GPUTRACE=1"]
            }

            if opts.hudLog {
                openArgs += [
                    "--env", "PLAYTOOLS_ENABLE_HUD_LOG=1",
                    "--env", "MTL_HUD_ENABLED=1",
                    "--env", "MTL_HUD_LOG_ENABLED=1",
                    "--env", "MTL_HUD_LOG_SHADER_ENABLED=1"
                ]
            }

            openArgs.append(clonedAppURL.path)

            let openOut = ProcessRunner.run(executable: "/usr/bin/open", arguments: openArgs, timeout: 12.0)
            if openOut.timedOut || openOut.exitCode != 0 {
                CLIOutput.fail(
                    code: "launch_failed",
                    message: openOut.timedOut
                        ? "Timed out launching sandboxed app at \(clonedAppURL.path)"
                        : openOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                    extra: ["appPath": clonedAppURL.path, "exitCode": Int(openOut.exitCode)]
                )
            }

            let launchTimeout = min(60.0, max(3.0, opts.timeout ?? 15.0))
            let readySession = waitForLaunchedSession(
                bundleId: bundleId,
                canonicalName: canonicalName,
                launchId: launchId,
                timeout: launchTimeout
            )

            guard let session = readySession else {
                CLIOutput.fail(
                    code: "agent_timeout",
                    message: "Launched sandbox '\(canonicalName)' for '\(bundleId)', but Agent session with launchId did not become ready within \(launchTimeout)s.",
                    extra: [
                        "bundleId": bundleId,
                        "sandbox": canonicalName,
                        "appPath": clonedAppURL.path
                    ]
                )
            }

            var gpuSupported = false
            var gpuStatusPayload: [String: Any]?
            if case .success(let gpuResp) = HTTPClient.request(
                method: "GET",
                port: session.record.port,
                path: "/v1/gputrace/status",
                timeout: 3.0
            ), gpuResp.statusCode == 200 {
                gpuSupported = gpuResp.json["supported"] as? Bool ?? false
                gpuStatusPayload = gpuResp.json
            }

            let requestedGPUTraceMissing = (opts.gputrace == true && !gpuSupported)
            var result: [String: Any] = [
                "ok": !requestedGPUTraceMissing,
                "bundleId": bundleId,
                "cloneBundleId": cloneBundleId,
                "sandbox": canonicalName,
                "sandboxRoot": sandboxDir.path,
                "containerPath": containerURL.path,
                "appPath": clonedAppURL.path,
                "pid": Int(session.record.pid),
                "port": session.record.port,
                "launchId": launchId,
                "idfvUUID": meta.idfvUUID,
                "spoofBundleId": meta.spoofBundleId,
                "gputraceEnabled": gpuSupported,
                "clonedOrSynced": needsSync
            ]
            if let gpuStatusPayload {
                result["gputrace"] = gpuStatusPayload
            }
            if requestedGPUTraceMissing {
                result["error"] = "gputrace_not_enabled"
                result["message"] = "Sandbox '\(canonicalName)' launched, but Metal capture layer is inactive."
            }
            CLIOutput.printJSON(result)
            if requestedGPUTraceMissing {
                exit(1)
            }
        }
    }

    static func runList(_ opts: SandboxCLIOptions) {
        let fm = FileManager.default
        if let filterBid = opts.bundleId, !filterBid.isEmpty, !SandboxValidation.isValidBundleId(filterBid) {
            CLIOutput.fail(code: "invalid_bundle_id", message: "Invalid bundleId '\(filterBid)'.")
        }

        let liveSessions = SessionDiscovery.discoverLiveSessions(includeWindow: false)
        var items: [[String: Any]] = []

        let bundleDirs: [URL]
        if let filterBid = opts.bundleId, !filterBid.isEmpty {
            let dir = sandboxesRootDir.appendingPathComponent(filterBid, isDirectory: true)
            bundleDirs = fm.fileExists(atPath: dir.path) ? [dir] : []
        } else {
            bundleDirs = ((try? fm.contentsOfDirectory(
                at: sandboxesRootDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []).filter { isDirectory($0) }
        }

        for bundleDir in bundleDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let bundleId = bundleDir.lastPathComponent
            let entries = ((try? fm.contentsOfDirectory(
                at: bundleDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []).filter { isDirectory($0) }

            for sandboxDir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let info = buildSandboxStatusDictionary(
                    bundleId: bundleId,
                    canonicalName: sandboxDir.lastPathComponent,
                    sandboxDir: sandboxDir,
                    liveSessions: liveSessions
                )
                items.append(info)
            }
        }

        CLIOutput.printJSON([
            "ok": true,
            "count": items.count,
            "sandboxes": items
        ])
    }

    static func runStatus(_ opts: SandboxCLIOptions) {
        let canonicalName = requireCanonicalSandboxName(opts.sandbox)
        let bundleId = requireBundleId(opts)
        let sandboxDir = sandboxDirectory(bundleId: bundleId, canonicalName: canonicalName)
        guard FileManager.default.fileExists(atPath: sandboxDir.path) else {
            CLIOutput.fail(
                code: "sandbox_not_found",
                message: "Sandbox '\(canonicalName)' not found for '\(bundleId)'."
            )
        }

        let liveSessions = SessionDiscovery.discoverLiveSessions(includeWindow: true)
        var status = buildSandboxStatusDictionary(
            bundleId: bundleId,
            canonicalName: canonicalName,
            sandboxDir: sandboxDir,
            liveSessions: liveSessions
        )
        status["ok"] = true
        CLIOutput.printJSON(status)
    }

    static func runStop(_ opts: SandboxCLIOptions) {
        let canonicalName = requireCanonicalSandboxName(opts.sandbox)
        let bundleId = requireBundleId(opts)
        let sandboxDir = sandboxDirectory(bundleId: bundleId, canonicalName: canonicalName)
        guard FileManager.default.fileExists(atPath: sandboxDir.path) else {
            CLIOutput.fail(
                code: "sandbox_not_found",
                message: "Sandbox '\(canonicalName)' not found for '\(bundleId)'."
            )
        }

        let active = detectActiveSandboxTarget(bundleId: bundleId, canonicalName: canonicalName, sandboxDir: sandboxDir)
        guard active.isActive else {
            CLIOutput.printJSON([
                "ok": true,
                "bundleId": bundleId,
                "sandbox": canonicalName,
                "wasRunning": false
            ])
            return
        }

        guard let targetPID = waitForLockPID(bundleId: bundleId, canonicalName: canonicalName, sandboxDir: sandboxDir) ?? active.pid else {
            CLIOutput.fail(
                code: "pid_unverifiable",
                message: "Sandbox '\(canonicalName)' is locked/active, but no verifiable PID could be read."
            )
        }

        let appPrefix = sandboxDir.appendingPathComponent("App", isDirectory: true).path
        terminateSandboxProcess(pid: targetPID, expectedAppPrefix: appPrefix, sandboxDir: sandboxDir)

        CLIOutput.printJSON([
            "ok": true,
            "bundleId": bundleId,
            "sandbox": canonicalName,
            "wasRunning": true,
            "stoppedPid": Int(targetPID)
        ])
    }

    static func runReset(_ opts: SandboxCLIOptions) {
        let canonicalName = requireCanonicalSandboxName(opts.sandbox)
        let bundleId = requireBundleId(opts)
        let sandboxDir = sandboxDirectory(bundleId: bundleId, canonicalName: canonicalName)
        guard FileManager.default.fileExists(atPath: sandboxDir.path) else {
            CLIOutput.fail(
                code: "sandbox_not_found",
                message: "Sandbox '\(canonicalName)' not found for '\(bundleId)'."
            )
        }

        withCLILock(sandboxDir: sandboxDir, bundleId: bundleId, canonicalName: canonicalName) {
            ensureStoppedOrFail(
                bundleId: bundleId,
                canonicalName: canonicalName,
                sandboxDir: sandboxDir,
                force: opts.force,
                action: "reset"
            )

            // Always derive container identity deterministically; never trust untrusted meta.json.
            let expectedCloneId = SandboxValidation.cloneBundleId(original: bundleId, canonicalName: canonicalName)
            let containerURL = validatedContainerURL(expectedCloneBundleId: expectedCloneId)
            let clearResult = clearContainerData(containerURL: containerURL, cloneBundleId: expectedCloneId)

            let fm = FileManager.default
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let dbPath = sandboxDir.appendingPathComponent("PlayChain.db\(suffix)")
                if fm.fileExists(atPath: dbPath.path) {
                    try? fm.removeItem(at: dbPath)
                }
            }

            var newIDFV: String?
            if var meta = readMeta(sandboxDir: sandboxDir) {
                if opts.newDeviceId {
                    meta.idfvUUID = UUID().uuidString
                }
                newIDFV = meta.idfvUUID
                writeMeta(meta, sandboxDir: sandboxDir)
            }

            var payload: [String: Any] = [
                "ok": true,
                "bundleId": bundleId,
                "sandbox": canonicalName,
                "cloneBundleId": expectedCloneId,
                "clearedItems": clearResult.removedItems,
                "removedContainerRoot": clearResult.removedContainerRoot,
                "containerPath": containerURL.path
            ]
            if let newIDFV {
                payload["idfvUUID"] = newIDFV
            }
            CLIOutput.printJSON(payload)
        }
    }

    static func runDelete(_ opts: SandboxCLIOptions) {
        let canonicalName = requireCanonicalSandboxName(opts.sandbox)
        let bundleId = requireBundleId(opts)
        let sandboxDir = sandboxDirectory(bundleId: bundleId, canonicalName: canonicalName)
        guard FileManager.default.fileExists(atPath: sandboxDir.path) else {
            CLIOutput.fail(
                code: "sandbox_not_found",
                message: "Sandbox '\(canonicalName)' not found for '\(bundleId)'."
            )
        }

        withCLILock(sandboxDir: sandboxDir, bundleId: bundleId, canonicalName: canonicalName) {
            ensureStoppedOrFail(
                bundleId: bundleId,
                canonicalName: canonicalName,
                sandboxDir: sandboxDir,
                force: opts.force,
                action: "delete"
            )

            let expectedCloneId = SandboxValidation.cloneBundleId(original: bundleId, canonicalName: canonicalName)
            let containerURL = validatedContainerURL(expectedCloneBundleId: expectedCloneId)
            let clearResult = clearContainerData(containerURL: containerURL, cloneBundleId: expectedCloneId)

            let fm = FileManager.default
            do {
                try fm.removeItem(at: sandboxDir)
            } catch {
                CLIOutput.fail(code: "delete_failed", message: error.localizedDescription)
            }

            let parentBundleDir = sandboxDir.deletingLastPathComponent()
            if let remaining = try? fm.contentsOfDirectory(atPath: parentBundleDir.path), remaining.isEmpty {
                try? fm.removeItem(at: parentBundleDir)
            }

            CLIOutput.printJSON([
                "ok": true,
                "bundleId": bundleId,
                "sandbox": canonicalName,
                "cloneBundleId": expectedCloneId,
                "clearedItems": clearResult.removedItems,
                "removedContainerRoot": clearResult.removedContainerRoot,
                "deletedSandboxRoot": sandboxDir.path,
                "containerPath": containerURL.path
            ])
        }
    }

    // MARK: - Helpers: Argument & Path Validation

    private static func requireCanonicalSandboxName(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else {
            CLIOutput.fail(code: "invalid_arguments", message: "Specify --sandbox <name>.")
        }
        switch SandboxValidation.canonicalizeName(raw, allowReservedDefault: false) {
        case .success(let canonical):
            return canonical
        case .failure(let error):
            CLIOutput.fail(code: "invalid_sandbox_name", message: error.message)
        }
    }

    private static func requireBundleId(_ opts: SandboxCLIOptions) -> String {
        if let bid = opts.bundleId, !bid.isEmpty {
            guard SandboxValidation.isValidBundleId(bid) else {
                CLIOutput.fail(code: "invalid_bundle_id", message: "Invalid bundleId '\(bid)'.")
            }
            return bid
        }
        if let appPath = opts.appPath, !appPath.isEmpty {
            let resolved = AppBundleLocator.resolveAppBundle(
                bundleId: nil,
                appPath: appPath,
                commandName: "sandbox"
            )
            guard SandboxValidation.isValidBundleId(resolved.bundleId) else {
                CLIOutput.fail(code: "invalid_bundle_id", message: "Invalid bundleId '\(resolved.bundleId)'.")
            }
            return resolved.bundleId
        }
        CLIOutput.fail(code: "invalid_arguments", message: "Specify --bundle-id <id>.")
    }

    private static func sandboxDirectory(bundleId: String, canonicalName: String) -> URL {
        sandboxesRootDir
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent(canonicalName, isDirectory: true)
    }

    private static func sandboxAppURL(sandboxDir: URL, sourceAppURL: URL) -> URL {
        sandboxDir
            .appendingPathComponent("App", isDirectory: true)
            .appendingPathComponent(sourceAppURL.lastPathComponent, isDirectory: true)
    }

    private static func validatedContainerURL(expectedCloneBundleId: String) -> URL {
        let candidate = containersRootDir.appendingPathComponent(expectedCloneBundleId, isDirectory: true)
        guard SandboxValidation.validateContainerPath(
            containerURL: candidate,
            containersRoot: containersRootDir,
            expectedCloneBundleId: expectedCloneBundleId
        ) else {
            CLIOutput.fail(
                code: "invalid_container_layout",
                message: "Refusing container cleanup outside validated path '\(candidate.path)'."
            )
        }
        return candidate
    }

    // MARK: - Helpers: APFS Clone, Info.plist & Entitlements Signing

    private static func syncClonedApp(
        sourceAppURL: URL,
        destinationAppURL: URL,
        originalBundleId: String,
        cloneBundleId: String,
        canonicalName: String
    ) {
        let fm = FileManager.default
        let appDir = destinationAppURL.deletingLastPathComponent()
        let stagingDir = appDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let stagedAppURL = stagingDir.appendingPathComponent(sourceAppURL.lastPathComponent, isDirectory: true)

        defer {
            try? fm.removeItem(at: stagingDir)
        }

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            CLIOutput.fail(code: "clone_failed", message: error.localizedDescription)
        }

        let cpOut = ProcessRunner.run(
            executable: "/bin/cp",
            arguments: ["-cR", sourceAppURL.path, stagedAppURL.path],
            timeout: 30.0
        )
        if cpOut.timedOut || cpOut.exitCode != 0 {
            try? fm.removeItem(at: stagedAppURL)
            let fallbackOut = ProcessRunner.run(
                executable: "/bin/cp",
                arguments: ["-R", sourceAppURL.path, stagedAppURL.path],
                timeout: 60.0
            )
            if fallbackOut.timedOut || fallbackOut.exitCode != 0 {
                CLIOutput.fail(
                    code: "clone_failed",
                    message: fallbackOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                    extra: ["sourceApp": sourceAppURL.path]
                )
            }
        }

        patchClonedInfoPlist(
            appURL: stagedAppURL,
            originalBundleId: originalBundleId,
            cloneBundleId: cloneBundleId,
            canonicalName: canonicalName
        )

        let entsURL = stagingDir.appendingPathComponent("entitlements.plist")
        buildSandboxEntitlements(sourceAppURL: sourceAppURL, to: entsURL)

        let signOut = ProcessRunner.run(
            executable: "/usr/bin/codesign",
            arguments: [
                "--force",
                "--sign", "-",
                "--timestamp=none",
                "--entitlements", entsURL.path,
                stagedAppURL.path
            ],
            timeout: 30.0
        )
        if signOut.timedOut || signOut.exitCode != 0 {
            CLIOutput.fail(
                code: "codesign_failed",
                message: signOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                extra: ["appPath": stagedAppURL.path]
            )
        }

        let verifyOut = ProcessRunner.run(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", stagedAppURL.path],
            timeout: 15.0
        )
        if verifyOut.timedOut || verifyOut.exitCode != 0 {
            CLIOutput.fail(
                code: "codesign_verify_failed",
                message: verifyOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                extra: ["appPath": stagedAppURL.path]
            )
        }

        do {
            try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationAppURL.path) {
                try fm.removeItem(at: destinationAppURL)
            }
            try fm.moveItem(at: stagedAppURL, to: destinationAppURL)
        } catch {
            CLIOutput.fail(code: "clone_install_failed", message: error.localizedDescription)
        }
    }

    private static func patchClonedInfoPlist(
        appURL: URL,
        originalBundleId: String,
        cloneBundleId: String,
        canonicalName: String
    ) {
        let infoURL = locateInfoPlistURL(appURL: appURL)
        guard let data = try? Data(contentsOf: infoURL),
              var dict = (try? PropertyListSerialization.propertyList(
                  from: data,
                  options: .mutableContainersAndLeaves,
                  format: nil
              )) as? [String: Any] else {
            CLIOutput.fail(code: "invalid_app_bundle", message: "Failed to read Info.plist at \(infoURL.path)")
        }

        let baseDisplayName = (dict["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (dict["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? originalBundleId

        dict["CFBundleIdentifier"] = cloneBundleId
        dict["CFBundleDisplayName"] = "\(baseDisplayName) [\(canonicalName)]"
        dict["CFBundleName"] = "\(baseDisplayName) [\(canonicalName)]"
        dict["PlayCoverOriginalBundleID"] = originalBundleId
        dict["PlayCoverSandboxName"] = canonicalName
        dict.removeValue(forKey: "LSMultipleInstancesProhibited")

        do {
            let outData = try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml,
                options: 0
            )
            try outData.write(to: infoURL, options: .atomic)
        } catch {
            CLIOutput.fail(code: "info_plist_write_failed", message: error.localizedDescription)
        }
    }

    private static func buildSandboxEntitlements(sourceAppURL: URL, to destURL: URL) {
        let dumpOut = ProcessRunner.run(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", "-", "--xml", sourceAppURL.path],
            timeout: 10.0
        )

        var dict: [String: Any] = [:]
        if dumpOut.exitCode == 0, let xmlRange = dumpOut.stdout.range(of: "<?xml") {
            let xmlSlice = String(dumpOut.stdout[xmlRange.lowerBound...])
            if let data = xmlSlice.data(using: .utf8),
               let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                dict = parsed
            }
        }

        // Always enforce App Sandbox and strip cross-app sharing groups for clones.
        dict["com.apple.security.app-sandbox"] = true
        if dict["com.apple.security.network.client"] == nil {
            dict["com.apple.security.network.client"] = true
        }
        if dict["com.apple.security.network.server"] == nil {
            dict["com.apple.security.network.server"] = true
        }
        dict.removeValue(forKey: "com.apple.security.application-groups")
        dict.removeValue(forKey: "keychain-access-groups")

        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let playCoverPath = "\(homePath)/Library/Containers/io.playcover.PlayCover"
        let playCoverRule = "(allow file* file-read* file-write* file-write-data file-read-metadata file-ioctl (subpath \"\(playCoverPath)\"))"
        let playToolsPath = "\(homePath)/Library/Frameworks/PlayTools.framework"
        let playToolsRule = "(allow file* file-read* file-read-metadata file-ioctl (subpath \"\(playToolsPath)\"))"

        var sbpl = dict["com.apple.security.temporary-exception.sbpl"] as? [String] ?? []
        if !sbpl.contains(where: { $0.contains("io.playcover.PlayCover") && $0.contains("file-write") }) {
            sbpl.insert(playCoverRule, at: 0)
        }
        if !sbpl.contains(where: { $0.contains("PlayTools.framework") }) {
            sbpl.insert(playToolsRule, at: min(1, sbpl.count))
        }
        dict["com.apple.security.temporary-exception.sbpl"] = sbpl

        do {
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: destURL, options: .atomic)
        } catch {
            CLIOutput.fail(code: "entitlements_write_failed", message: error.localizedDescription)
        }
    }

    private static func locateInfoPlistURL(appURL: URL) -> URL {
        let direct = appURL.appendingPathComponent("Info.plist")
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        let macOS = appURL.appendingPathComponent("Contents/Info.plist")
        if FileManager.default.fileExists(atPath: macOS.path) {
            return macOS
        }
        let wrapped = appURL.appendingPathComponent("Wrapper/Bundle.app/Info.plist")
        if FileManager.default.fileExists(atPath: wrapped.path) {
            return wrapped
        }
        return direct
    }

    private static func resolveExecutableURL(appURL: URL, infoURL: URL, executableName: String) -> URL {
        if infoURL.deletingLastPathComponent().lastPathComponent == "Contents" {
            return infoURL.deletingLastPathComponent()
                .appendingPathComponent("MacOS", isDirectory: true)
                .appendingPathComponent(executableName)
        }
        return infoURL.deletingLastPathComponent().appendingPathComponent(executableName)
    }

    private static func computeAppFingerprint(appURL: URL) -> String {
        let fm = FileManager.default
        let infoURL = locateInfoPlistURL(appURL: appURL)
        var execName = ""
        var shortVersion = ""
        var buildVersion = ""

        if let data = try? Data(contentsOf: infoURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            execName = dict["CFBundleExecutable"] as? String ?? ""
            shortVersion = dict["CFBundleShortVersionString"] as? String ?? ""
            buildVersion = dict["CFBundleVersion"] as? String ?? ""
        }

        let execURL = resolveExecutableURL(appURL: appURL, infoURL: infoURL, executableName: execName)
        let attrs = (try? fm.attributesOfItem(atPath: execURL.path)) ?? [:]
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let cdhashOut = ProcessRunner.run(
            executable: "/usr/bin/codesign",
            arguments: ["-dvvv", appURL.path],
            timeout: 8.0
        )
        var cdhash = ""
        let combined = cdhashOut.stdout + "\n" + cdhashOut.stderr
        for line in combined.components(separatedBy: .newlines) where line.hasPrefix("CDHash=") {
            cdhash = String(line.dropFirst("CDHash=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }

        return "\(Int64(mtime)):\(size):\(shortVersion):\(buildVersion):\(cdhash)"
    }

    // MARK: - Helpers: CLI Lock, Kernel Lock, Process Verification & Termination

    private static func withCLILock(
        sandboxDir: URL,
        bundleId: String,
        canonicalName: String,
        body: () -> Void
    ) {
        let lockURL = sandboxDir.appendingPathComponent(".sandbox.cli.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            CLIOutput.fail(
                code: "sandbox_lock_failed",
                message: "Failed to open CLI lock file at \(lockURL.path): errno=\(errno)"
            )
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            CLIOutput.fail(
                code: "sandbox_operation_in_progress",
                message: "Another sandbox operation is already in progress for '\(canonicalName)' (\(bundleId))."
            )
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        body()
    }

    private static func probeLockState(sandboxDir: URL) -> SandboxLockState {
        let lockURL = sandboxDir.appendingPathComponent(".sandbox.lock")
        guard FileManager.default.fileExists(atPath: lockURL.path) else {
            return .unlocked
        }
        let fd = open(lockURL.path, O_RDONLY)
        guard fd >= 0 else { return .unlocked }
        defer { close(fd) }

        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return .unlocked
        }

        // Lock is actively held by a sandbox process; never treat an unreadable PID as unlocked.
        guard let content = try? String(contentsOf: lockURL, encoding: .utf8) else {
            return .locked(pid: nil)
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pid = Int32(trimmed), pid > 0, isProcessAlive(pid: pid) {
            return .locked(pid: pid)
        }
        return .locked(pid: nil)
    }

    private static func detectActiveSandboxTarget(
        bundleId: String,
        canonicalName: String,
        sandboxDir: URL
    ) -> (isActive: Bool, pid: Int32?, port: Int?) {
        let lockState = probeLockState(sandboxDir: sandboxDir)
        let session = SessionDiscovery.discoverLiveSessions(includeWindow: false).first {
            $0.record.bundleId == bundleId && $0.record.sandbox?.lowercased() == canonicalName
        }

        switch lockState {
        case .locked(let lockPID):
            return (true, lockPID ?? session?.record.pid, session?.record.port)
        case .unlocked:
            if let session {
                return (true, session.record.pid, session.record.port)
            }
            return (false, nil, nil)
        }
    }

    private static func waitForLockPID(
        bundleId: String,
        canonicalName: String,
        sandboxDir: URL
    ) -> Int32? {
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if case .locked(let pid) = probeLockState(sandboxDir: sandboxDir), let pid {
                return pid
            }
            if let session = SessionDiscovery.discoverLiveSessions(includeWindow: false).first(where: {
                $0.record.bundleId == bundleId && $0.record.sandbox?.lowercased() == canonicalName
            }) {
                return session.record.pid
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    private static func ensureStoppedOrFail(
        bundleId: String,
        canonicalName: String,
        sandboxDir: URL,
        force: Bool,
        action: String
    ) {
        let active = detectActiveSandboxTarget(bundleId: bundleId, canonicalName: canonicalName, sandboxDir: sandboxDir)
        guard active.isActive else {
            return
        }

        if !force {
            var extra: [String: Any] = ["bundleId": bundleId, "sandbox": canonicalName]
            if let pid = active.pid {
                extra["pid"] = Int(pid)
            }
            CLIOutput.fail(
                code: "sandbox_running",
                message: "Sandbox '\(canonicalName)' for '\(bundleId)' is currently running. Stop it first or pass --force to \(action).",
                extra: extra
            )
        }

        guard let targetPID = waitForLockPID(bundleId: bundleId, canonicalName: canonicalName, sandboxDir: sandboxDir) ?? active.pid else {
            CLIOutput.fail(
                code: "pid_unverifiable",
                message: "Sandbox '\(canonicalName)' is locked/active, but no verifiable PID could be read."
            )
        }

        let appPrefix = sandboxDir.appendingPathComponent("App", isDirectory: true).path
        terminateSandboxProcess(pid: targetPID, expectedAppPrefix: appPrefix, sandboxDir: sandboxDir)
    }

    private static func verifyPIDBelongsToSandbox(pid: Int32, expectedAppPrefix: String) {
        if !isProcessAlive(pid: pid) {
            return
        }
        guard let actualPath = processExecutablePath(pid: pid), !actualPath.isEmpty else {
            CLIOutput.fail(
                code: "pid_unverifiable",
                message: "Refusing to signal pid \(pid): proc_pidpath failed (errno=\(errno)) while process is alive."
            )
        }
        guard SandboxValidation.isExecutablePathInsideApp(executablePath: actualPath, appPrefix: expectedAppPrefix) else {
            CLIOutput.fail(
                code: "pid_mismatch",
                message: "Refusing to terminate pid \(pid): executable '\(actualPath)' does not belong to sandbox path '\(expectedAppPrefix)'."
            )
        }
    }

    private static func terminateSandboxProcess(
        pid: Int32,
        expectedAppPrefix: String,
        sandboxDir: URL
    ) {
        guard pid > 1 else {
            CLIOutput.fail(code: "invalid_pid", message: "Refusing to signal pid \(pid).")
        }

        verifyPIDBelongsToSandbox(pid: pid, expectedAppPrefix: expectedAppPrefix)
        if isProcessAlive(pid: pid) {
            kill(pid, SIGTERM)
        }

        if !waitForExitAndUnlock(pid: pid, sandboxDir: sandboxDir, timeout: 5.0) {
            if isProcessAlive(pid: pid) {
                verifyPIDBelongsToSandbox(pid: pid, expectedAppPrefix: expectedAppPrefix)
                kill(pid, SIGKILL)
            }
            if !waitForExitAndUnlock(pid: pid, sandboxDir: sandboxDir, timeout: 3.0) {
                CLIOutput.fail(
                    code: "stop_failed",
                    message: "Sandbox process pid \(pid) did not exit and release lock in time."
                )
            }
        }

        let staleSession = SessionDiscovery.sessionsDir.appendingPathComponent("\(pid).json")
        try? FileManager.default.removeItem(at: staleSession)
    }

    private static func waitForExitAndUnlock(pid: Int32, sandboxDir: URL, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let alive = isProcessAlive(pid: pid)
            if case .unlocked = probeLockState(sandboxDir: sandboxDir), !alive {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if case .unlocked = probeLockState(sandboxDir: sandboxDir), !isProcessAlive(pid: pid) {
            return true
        }
        return false
    }

    private static func processExecutablePath(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private static func isProcessAlive(pid: Int32) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != ESRCH
    }

    private static func waitForLaunchedSession(
        bundleId: String,
        canonicalName: String,
        launchId: String,
        timeout: TimeInterval
    ) -> LiveSession? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let sessions = SessionDiscovery.discoverLiveSessions(includeWindow: false)
            if let matched = sessions.first(where: {
                $0.record.bundleId == bundleId &&
                    $0.record.sandbox?.lowercased() == canonicalName &&
                    $0.record.launchId == launchId
            }) {
                return matched
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    // MARK: - Helpers: Metadata & Status

    private static func readMeta(sandboxDir: URL) -> SandboxMeta? {
        let url = sandboxDir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SandboxMeta.self, from: data)
    }

    private static func writeMeta(_ meta: SandboxMeta, sandboxDir: URL) {
        let url = sandboxDir.appendingPathComponent("meta.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(meta)
            try data.write(to: url, options: .atomic)
        } catch {
            CLIOutput.fail(code: "meta_write_failed", message: error.localizedDescription)
        }
    }

    private static func buildSandboxStatusDictionary(
        bundleId: String,
        canonicalName: String,
        sandboxDir: URL,
        liveSessions: [LiveSession]
    ) -> [String: Any] {
        let meta = readMeta(sandboxDir: sandboxDir)
        let cloneBundleId = SandboxValidation.cloneBundleId(original: bundleId, canonicalName: canonicalName)
        let containerURL = containersRootDir.appendingPathComponent(cloneBundleId, isDirectory: true)
        let lockState = probeLockState(sandboxDir: sandboxDir)
        let session = liveSessions.first {
            $0.record.bundleId == bundleId && $0.record.sandbox?.lowercased() == canonicalName
        }

        let lockPID: Int32?
        let isLocked: Bool
        switch lockState {
        case .locked(let pid):
            isLocked = true
            lockPID = pid
        case .unlocked:
            isLocked = false
            lockPID = nil
        }

        let isRunning = isLocked || (session != nil)
        var dict: [String: Any] = [
            "bundleId": bundleId,
            "sandbox": canonicalName,
            "cloneBundleId": cloneBundleId,
            "sandboxRoot": sandboxDir.path,
            "containerPath": containerURL.path,
            "containerExists": FileManager.default.fileExists(atPath: containerURL.path),
            "running": isRunning
        ]
        if let meta {
            dict["meta"] = meta.toDictionary()
            dict["idfvUUID"] = meta.idfvUUID
            dict["spoofBundleId"] = meta.spoofBundleId
        }
        if let pid = lockPID ?? session?.record.pid {
            dict["pid"] = Int(pid)
        }
        if let session {
            dict["port"] = session.record.port
            dict["agent"] = session.toDictionary()
        }
        return dict
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func clearContainerData(
        containerURL: URL,
        cloneBundleId: String
    ) -> (removedItems: Int, removedContainerRoot: Bool) {
        let fm = FileManager.default
        let dataURL = containerURL.appendingPathComponent("Data", isDirectory: true)
        let prefsDir = dataURL.appendingPathComponent("Library/Preferences", isDirectory: true)

        // Flush cfprefsd cache for the sandboxed container domain(s) before deleting plists.
        var domainsToFlush = [cloneBundleId]
        if let prefFiles = try? fm.contentsOfDirectory(
            at: prefsDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey]
        ) {
            for file in prefFiles where file.pathExtension == "plist" {
                let rv = try? file.resourceValues(forKeys: [.isSymbolicLinkKey])
                if rv?.isSymbolicLink == true { continue }
                let domain = file.deletingPathExtension().lastPathComponent
                if !domain.hasPrefix("com.apple."), !domainsToFlush.contains(domain) {
                    domainsToFlush.append(domain)
                }
            }
        }
        for domain in domainsToFlush {
            _ = ProcessRunner.run(
                executable: "/usr/bin/defaults",
                arguments: ["-container", cloneBundleId, "delete", domain],
                timeout: 5.0
            )
        }

        var removedCount = 0
        if fm.fileExists(atPath: dataURL.path) {
            if let topEntries = try? fm.contentsOfDirectory(
                at: dataURL,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]
            ) {
                for entry in topEntries {
                    let values = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                    if values?.isSymbolicLink == true { continue }
                    let name = entry.lastPathComponent
                    if name == "SystemData" { continue }

                    if name == "Library" {
                        removedCount += clearLibraryContents(libraryURL: entry)
                    } else if values?.isDirectory == true {
                        removedCount += removeChildren(of: entry)
                    } else if (try? fm.removeItem(at: entry)) != nil {
                        removedCount += 1
                    }
                }
            }
        }

        let userLib = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        for rel in [
            "Saved Application State/\(cloneBundleId).savedState",
            "HTTPStorages/\(cloneBundleId)",
            "Caches/\(cloneBundleId)",
            "WebKit/\(cloneBundleId)"
        ] {
            let url = userLib.appendingPathComponent(rel)
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }

        var removedRoot = false
        if fm.fileExists(atPath: containerURL.path) {
            if (try? fm.removeItem(at: containerURL)) != nil {
                removedRoot = true
            }
        }

        return (removedCount, removedRoot)
    }

    private static func clearLibraryContents(libraryURL: URL) -> Int {
        let fm = FileManager.default
        var count = 0
        guard let entries = try? fm.contentsOfDirectory(
            at: libraryURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]
        ) else {
            return 0
        }
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                count += removeChildren(of: entry)
            } else if (try? fm.removeItem(at: entry)) != nil {
                count += 1
            }
        }
        return count
    }

    private static func removeChildren(of directoryURL: URL) -> Int {
        let fm = FileManager.default
        var count = 0
        guard let children = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey]
        ) else {
            return 0
        }
        for child in children {
            let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if (try? fm.removeItem(at: child)) != nil {
                count += 1
            }
        }
        return count
    }
}
