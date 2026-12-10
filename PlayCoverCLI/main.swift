import Darwin
import Foundation

private struct CLIOptions {
    var bundleId: String?
    var sandbox: String?
    var pid: Int32?
    var outputPath: String?
    var source: String = "auto"
    var duration: Double?
    var fps: Int = 30
    var maxDuration: Double = 300
    var window: Double?
    var reset = false
    var leaks = false
    var top: Int?
    var last: String = "2m"
    var frames: Int = 1
    var timeout: Double?
    var appPath: String?
    var hudLog = false
    var relaunch = false
    var openResult = false
    var spoofBundleId: Bool?
    var gputrace: Bool?
    var force = false
    var newDeviceId = false
    var profile: String = "gpu"
    var positional: [String] = []
}

private enum CommandParser {
    static let version = "0.5.0"

    static func printHelp() {
        let text = """
        playcover-ctl \(version) — PlayCover zero-TCC Agent CLI

        USAGE:
          playcover-ctl list [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]
          playcover-ctl screenshot [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o <path>] [--source auto|metal|uikit]
          playcover-ctl record --duration <sec> [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o <path>] [--fps 30]
          playcover-ctl record start [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o <path>] [--fps 30] [--max-duration 300]
          playcover-ctl record status [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]
          playcover-ctl record stop [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o <path>]
          playcover-ctl perf [snapshot] [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--window <sec>] [--reset]
          playcover-ctl perf reset [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]
          playcover-ctl perf mem [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--leaks] [--top <n>]
          playcover-ctl perf cpu [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--duration 3] [--top <n>]
          playcover-ctl perf shaders [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--last 2m]
          playcover-ctl gputrace status [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]
          playcover-ctl gputrace enable|disable [--bundle-id <id>] [--hud-log]
          playcover-ctl gputrace launch [--bundle-id <id>] [--sandbox <name>|default] [--app <path>] [--hud-log] [--relaunch] [--timeout 15]
          playcover-ctl gputrace [capture] [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--frames 1] [--timeout 10] [-o <path.gputrace>] [--open]
          playcover-ctl gputrace inspect <path.gputrace> [--top 25]
          playcover-ctl trace [record] [--profile gpu|cpu|memory|full] [--duration 5] [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o <path.trace>] [--top 15] [--open]
          playcover-ctl trace inspect <path.trace> [--top 15]
          playcover-ctl sandbox launch --bundle-id <id> --sandbox <name> [--app <path>] [--relaunch] [--spoof-bundle-id|--no-spoof-bundle-id] [--gputrace|--no-gputrace] [--hud-log] [--timeout 15]
          playcover-ctl sandbox list [--bundle-id <id>]
          playcover-ctl sandbox status --bundle-id <id> --sandbox <name>
          playcover-ctl sandbox stop --bundle-id <id> --sandbox <name>
          playcover-ctl sandbox reset --bundle-id <id> --sandbox <name> [--new-device-id] [--force]
          playcover-ctl sandbox delete --bundle-id <id> --sandbox <name> [--force]
          playcover-ctl --help | --version
        """
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func parseFlags(_ args: [String]) -> CLIOptions {
        var opts = CLIOptions()
        var index = 0

        func nextValue(for flag: String) -> String {
            index += 1
            guard index < args.count else {
                CLIOutput.fail(code: "invalid_arguments", message: "Missing value for \(flag)")
            }
            return args[index]
        }

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--bundle-id":
                opts.bundleId = nextValue(for: arg)
            case "--sandbox":
                opts.sandbox = nextValue(for: arg)
            case "--pid":
                let raw = nextValue(for: arg)
                guard let parsed = Int32(raw), parsed > 0 else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --pid: \(raw)")
                }
                opts.pid = parsed
            case "-o", "--output":
                opts.outputPath = nextValue(for: arg)
            case "--source":
                opts.source = nextValue(for: arg)
            case "--duration":
                let raw = nextValue(for: arg)
                guard let parsed = Double(raw), parsed > 0 else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --duration: \(raw)")
                }
                opts.duration = parsed
            case "--fps":
                let raw = nextValue(for: arg)
                guard let parsed = Int(raw), (1...60).contains(parsed) else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --fps (expected 1..60): \(raw)")
                }
                opts.fps = parsed
            case "--max-duration":
                let raw = nextValue(for: arg)
                guard let parsed = Double(raw), parsed > 0 else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --max-duration: \(raw)")
                }
                opts.maxDuration = parsed
            case "--window":
                let raw = nextValue(for: arg)
                guard let parsed = Double(raw), parsed > 0 else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --window: \(raw)")
                }
                opts.window = parsed
            case "--reset":
                opts.reset = true
            case "--leaks":
                opts.leaks = true
            case "--top":
                let raw = nextValue(for: arg)
                guard let parsed = Int(raw), parsed > 0 else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --top: \(raw)")
                }
                opts.top = parsed
            case "--last":
                opts.last = nextValue(for: arg)
            case "--frames":
                let raw = nextValue(for: arg)
                guard let parsed = Int(raw), (1...5).contains(parsed) else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --frames (expected 1..5): \(raw)")
                }
                opts.frames = parsed
            case "--timeout":
                let raw = nextValue(for: arg)
                guard let parsed = Double(raw), parsed > 0 else {
                    CLIOutput.fail(code: "invalid_arguments", message: "Invalid --timeout: \(raw)")
                }
                opts.timeout = parsed
            case "--app":
                opts.appPath = nextValue(for: arg)
            case "--hud-log":
                opts.hudLog = true
            case "--relaunch":
                opts.relaunch = true
            case "--open":
                opts.openResult = true
            case "--spoof-bundle-id":
                opts.spoofBundleId = true
            case "--no-spoof-bundle-id":
                opts.spoofBundleId = false
            case "--gputrace":
                opts.gputrace = true
            case "--no-gputrace":
                opts.gputrace = false
            case "--force":
                opts.force = true
            case "--new-device-id":
                opts.newDeviceId = true
            case "--profile":
                opts.profile = nextValue(for: arg)
            case "-h", "--help":
                printHelp()
                exit(0)
            default:
                if arg.hasPrefix("-") {
                    CLIOutput.fail(code: "invalid_arguments", message: "Unknown option: \(arg)")
                }
                opts.positional.append(arg)
            }
            index += 1
        }
        return opts
    }
}

private enum Commands {
    static func runList(_ opts: CLIOptions) {
        let canonicalSandbox = SessionDiscovery.normalizedSandboxFilter(opts.sandbox)
        let all = SessionDiscovery.discoverLiveSessions(includeWindow: true)
        let sessions = SessionFilter.filter(
            records: all,
            bundleId: opts.bundleId,
            sandbox: canonicalSandbox,
            pid: opts.pid
        )
        CLIOutput.printJSON([
            "ok": true,
            "count": sessions.count,
            "sessions": sessions.map { $0.toDictionary() }
        ])
    }

    static func runScreenshot(_ opts: CLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        switch HTTPClient.request(
            method: "POST",
            port: target.record.port,
            path: "/v1/screenshot",
            body: ["source": opts.source],
            timeout: 8.0
        ) {
        case .success(let resp):
            var payload = resp.json
            if resp.statusCode == 200, payload["ok"] as? Bool == true {
                if let customOut = opts.outputPath, let srcPath = payload["path"] as? String {
                    do {
                        let finalPath = try CLIOutput.relocateOutputFile(from: srcPath, to: customOut)
                        payload["path"] = finalPath
                    } catch {
                        CLIOutput.fail(
                            code: "output_write_failed",
                            message: error.localizedDescription,
                            extra: ["sourcePath": srcPath]
                        )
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

    static func runRecordStart(_ opts: CLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        switch HTTPClient.request(
            method: "POST",
            port: target.record.port,
            path: "/v1/record/start",
            body: ["fps": opts.fps, "maxDuration": opts.maxDuration],
            timeout: 5.0
        ) {
        case .success(let resp):
            var payload = resp.json
            if resp.statusCode == 200, payload["ok"] as? Bool == true {
                let recId = payload["recordingId"] as? String ?? ""
                SessionDiscovery.savePendingRecording(
                    pid: target.record.pid,
                    recordingId: recId,
                    desiredOutput: opts.outputPath
                )
                if let desired = opts.outputPath {
                    payload["desiredOutput"] = (desired as NSString).expandingTildeInPath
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

    static func runRecordStatus(_ opts: CLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        switch HTTPClient.request(
            method: "GET",
            port: target.record.port,
            path: "/v1/record/status",
            timeout: 5.0
        ) {
        case .success(let resp):
            CLIOutput.printJSON(resp.json)
            if resp.statusCode != 200 || (resp.json["ok"] as? Bool != true) {
                exit(1)
            }
        case .failure(let error):
            CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
        }
    }

    static func runRecordStop(_ opts: CLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        let payload = stopRecording(target: target, explicitOutput: opts.outputPath)
        CLIOutput.printJSON(payload)
        if payload["ok"] as? Bool != true {
            exit(1)
        }
    }

    static func runRecordDuration(_ opts: CLIOptions) {
        guard let duration = opts.duration else {
            CLIOutput.fail(
                code: "invalid_arguments",
                message: "Specify --duration <sec> or a subcommand: record start|status|stop"
            )
        }
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)

        switch HTTPClient.request(
            method: "POST",
            port: target.record.port,
            path: "/v1/record/start",
            body: ["fps": opts.fps, "maxDuration": duration + 15.0],
            timeout: 5.0
        ) {
        case .success(let resp):
            guard resp.statusCode == 200, resp.json["ok"] as? Bool == true else {
                CLIOutput.printJSON(resp.json)
                exit(1)
            }
        case .failure(let error):
            CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
        }

        let stopSem = DispatchSemaphore(value: 0)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        sigInt.setEventHandler { stopSem.signal() }
        sigTerm.setEventHandler { stopSem.signal() }
        sigInt.resume()
        sigTerm.resume()

        let deadline = Date().addingTimeInterval(duration)
        waitLoop: while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            let slice = min(0.5, max(0.01, remaining))
            if stopSem.wait(timeout: .now() + slice) == .success {
                CLIOutput.log("Interrupted, stopping recording cleanly...")
                break waitLoop
            }
            switch HTTPClient.request(
                method: "GET",
                port: target.record.port,
                path: "/v1/record/status",
                timeout: 2.0
            ) {
            case .success(let statusResp):
                if statusResp.json["recording"] as? Bool == false {
                    break waitLoop
                }
            case .failure:
                break waitLoop
            }
        }

        sigInt.cancel()
        sigTerm.cancel()

        let finalPayload = stopRecording(target: target, explicitOutput: opts.outputPath)
        CLIOutput.printJSON(finalPayload)
        if finalPayload["ok"] as? Bool != true {
            exit(1)
        }
    }

    private static func stopRecording(target: LiveSession, explicitOutput: String?) -> [String: Any] {
        switch HTTPClient.request(
            method: "POST",
            port: target.record.port,
            path: "/v1/record/stop",
            body: [:],
            timeout: 15.0
        ) {
        case .success(let resp):
            var payload = resp.json
            let recId = payload["recordingId"] as? String
            let savedOut = SessionDiscovery.consumePendingOutput(
                pid: target.record.pid,
                recordingId: recId
            )
            let desiredOut = explicitOutput ?? savedOut
            if resp.statusCode == 200,
               payload["ok"] as? Bool == true,
               let desiredOut,
               let srcPath = payload["path"] as? String {
                do {
                    payload["path"] = try CLIOutput.relocateOutputFile(from: srcPath, to: desiredOut)
                } catch {
                    return [
                        "ok": false,
                        "error": "output_write_failed",
                        "message": error.localizedDescription,
                        "sourcePath": srcPath
                    ]
                }
            }
            return payload
        case .failure(let error):
            return [
                "ok": false,
                "error": "agent_request_failed",
                "message": error.localizedDescription
            ]
        }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    CommandParser.printHelp()
    exit(0)
}

switch command {
case "-h", "--help", "help":
    CommandParser.printHelp()
case "-v", "--version", "version":
    CLIOutput.printJSON(["ok": true, "version": CommandParser.version])
case "list":
    Commands.runList(CommandParser.parseFlags(Array(args.dropFirst())))
case "screenshot":
    Commands.runScreenshot(CommandParser.parseFlags(Array(args.dropFirst())))
case "record":
    let subArgs = Array(args.dropFirst())
    if let sub = subArgs.first, !sub.hasPrefix("-") {
        let opts = CommandParser.parseFlags(Array(subArgs.dropFirst()))
        switch sub {
        case "start":
            Commands.runRecordStart(opts)
        case "status":
            Commands.runRecordStatus(opts)
        case "stop":
            Commands.runRecordStop(opts)
        default:
            CLIOutput.fail(code: "invalid_arguments", message: "Unknown record subcommand: \(sub)")
        }
    } else {
        Commands.runRecordDuration(CommandParser.parseFlags(subArgs))
    }
case "perf":
    let subArgs = Array(args.dropFirst())
    let sub: String
    let flagArgs: [String]
    if let first = subArgs.first, !first.hasPrefix("-") {
        sub = first
        flagArgs = Array(subArgs.dropFirst())
    } else {
        sub = "snapshot"
        flagArgs = subArgs
    }
    let opts = CommandParser.parseFlags(flagArgs)
    let perfOpts = PerfCLIOptions(
        bundleId: opts.bundleId,
        sandbox: opts.sandbox,
        pid: opts.pid,
        window: opts.window,
        reset: opts.reset,
        leaks: opts.leaks,
        duration: opts.duration.map { max(1, Int($0.rounded())) } ?? 3,
        top: opts.top ?? 15,
        last: opts.last
    )
    switch sub {
    case "snapshot":
        PerfCommands.runSnapshot(perfOpts)
    case "reset":
        PerfCommands.runReset(perfOpts)
    case "mem":
        PerfCommands.runMem(perfOpts)
    case "cpu":
        PerfCommands.runCPU(perfOpts)
    case "shaders":
        PerfCommands.runShaders(perfOpts)
    default:
        CLIOutput.fail(code: "invalid_arguments", message: "Unknown perf subcommand: \(sub)")
    }
case "gputrace":
    let subArgs = Array(args.dropFirst())
    let sub: String
    let flagArgs: [String]
    if let first = subArgs.first, !first.hasPrefix("-") {
        sub = first
        flagArgs = Array(subArgs.dropFirst())
    } else {
        sub = "capture"
        flagArgs = subArgs
    }
    let opts = CommandParser.parseFlags(flagArgs)
    let gpOpts = GPUTRaceCLIOptions(
        bundleId: opts.bundleId,
        sandbox: opts.sandbox,
        pid: opts.pid,
        outputPath: opts.outputPath,
        appPath: opts.appPath,
        frames: opts.frames,
        timeout: opts.timeout,
        hudLog: opts.hudLog,
        relaunch: opts.relaunch,
        openResult: opts.openResult,
        inspectPath: opts.positional.first,
        top: opts.top ?? 25
    )
    switch sub {
    case "status":
        GPUTRaceCommands.runStatus(gpOpts)
    case "enable":
        GPUTRaceCommands.runSetFlag(gpOpts, enabled: true)
    case "disable":
        GPUTRaceCommands.runSetFlag(gpOpts, enabled: false)
    case "launch":
        GPUTRaceCommands.runLaunch(gpOpts)
    case "capture":
        GPUTRaceCommands.runCapture(gpOpts)
    case "inspect":
        GPUTRaceCommands.runInspect(gpOpts)
    default:
        CLIOutput.fail(code: "invalid_arguments", message: "Unknown gputrace subcommand: \(sub)")
    }
case "trace":
    let subArgs = Array(args.dropFirst())
    let sub: String
    let flagArgs: [String]
    if let first = subArgs.first, !first.hasPrefix("-") {
        sub = first
        flagArgs = Array(subArgs.dropFirst())
    } else {
        sub = "record"
        flagArgs = subArgs
    }
    let opts = CommandParser.parseFlags(flagArgs)
    let traceOpts = TraceCLIOptions(
        bundleId: opts.bundleId,
        sandbox: opts.sandbox,
        pid: opts.pid,
        outputPath: opts.outputPath,
        profile: opts.profile,
        duration: opts.duration.map { max(1, Int($0.rounded())) } ?? 5,
        top: opts.top ?? 15,
        openResult: opts.openResult,
        inspectPath: opts.positional.first
    )
    switch sub {
    case "record":
        TraceCommands.runRecord(traceOpts)
    case "inspect":
        TraceCommands.runInspect(traceOpts)
    default:
        CLIOutput.fail(code: "invalid_arguments", message: "Unknown trace subcommand: \(sub)")
    }
case "sandbox":
    let subArgs = Array(args.dropFirst())
    guard let sub = subArgs.first, !sub.hasPrefix("-") else {
        CLIOutput.fail(
            code: "invalid_arguments",
            message: "Specify a sandbox subcommand: launch | list | status | stop | reset | delete"
        )
    }
    let opts = CommandParser.parseFlags(Array(subArgs.dropFirst()))
    let sbOpts = SandboxCLIOptions(
        bundleId: opts.bundleId,
        sandbox: opts.sandbox,
        appPath: opts.appPath,
        relaunch: opts.relaunch,
        spoofBundleId: opts.spoofBundleId,
        gputrace: opts.gputrace,
        hudLog: opts.hudLog,
        force: opts.force,
        newDeviceId: opts.newDeviceId,
        timeout: opts.timeout
    )
    switch sub {
    case "launch":
        SandboxCommands.runLaunch(sbOpts)
    case "list":
        SandboxCommands.runList(sbOpts)
    case "status":
        SandboxCommands.runStatus(sbOpts)
    case "stop":
        SandboxCommands.runStop(sbOpts)
    case "reset":
        SandboxCommands.runReset(sbOpts)
    case "delete":
        SandboxCommands.runDelete(sbOpts)
    default:
        CLIOutput.fail(code: "invalid_arguments", message: "Unknown sandbox subcommand: \(sub)")
    }
default:
    CLIOutput.fail(code: "invalid_arguments", message: "Unknown command: \(command)")
}
