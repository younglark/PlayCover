import Darwin
import Foundation

struct TraceCLIOptions {
    var bundleId: String?
    var sandbox: String?
    var pid: Int32?
    var outputPath: String?
    var profile: String = "gpu"
    var duration: Int = 5
    var top: Int = 15
    var openResult = false
    var inspectPath: String?
}

enum TraceCommands {
    private static var tracesDir: URL {
        SessionDiscovery.agentRoot.appendingPathComponent("traces", isDirectory: true)
    }

    private static let profiles: [String: [String]] = [
        "gpu": ["GPU", "Metal Application", "Hitches"],
        "cpu": ["Time Profiler", "Hitches", "Hangs"],
        "memory": ["Virtual Memory Trace", "Activity Monitor"],
        "full": ["Time Profiler", "GPU", "Metal Application", "Hitches", "Hangs", "os_signpost"]
    ]

    static func runRecord(_ opts: TraceCLIOptions) {
        let profileName = opts.profile.lowercased()
        guard let instruments = profiles[profileName] else {
            CLIOutput.fail(
                code: "invalid_arguments",
                message: "Unknown --profile '\(opts.profile)'. Expected one of: gpu, cpu, memory, full."
            )
        }

        let targetInfo = resolvePID(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        let dur = min(60, max(1, opts.duration))
        let traceURL = resolveOutputURL(explicitPath: opts.outputPath,
                                        bundleId: targetInfo.bundleId,
                                        sandbox: targetInfo.sandbox,
                                        pid: targetInfo.pid,
                                        profile: profileName)

        let fm = FileManager.default
        try? fm.createDirectory(at: traceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: traceURL.path) {
            try? fm.removeItem(at: traceURL)
        }

        var args = ["xctrace", "record"]
        for instrument in instruments {
            args.append("--instrument")
            args.append(instrument)
        }
        args += [
            "--time-limit", "\(dur)s",
            "--attach", String(targetInfo.pid),
            "--output", traceURL.path
        ]

        let recOut = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: args,
            timeout: Double(dur) + 60.0
        )
        if recOut.timedOut {
            try? fm.removeItem(at: traceURL)
            CLIOutput.fail(
                code: "xctrace_timed_out",
                message: "xcrun xctrace record timed out for pid \(targetInfo.pid)."
            )
        }
        if recOut.exitCode != 0 || !fm.fileExists(atPath: traceURL.path) {
            let msg = [recOut.stderr, recOut.stdout]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            CLIOutput.fail(
                code: "xctrace_failed",
                message: msg.isEmpty ? "xcrun xctrace record failed with exit code \(recOut.exitCode)." : msg,
                extra: ["exitCode": Int(recOut.exitCode), "pid": Int(targetInfo.pid)]
            )
        }

        var payload = summarizeTrace(traceURL: traceURL, topLimit: opts.top)
        let tocFailed = (payload["tocError"] != nil)
        payload["ok"] = !tocFailed
        if tocFailed {
            payload["error"] = "toc_export_failed"
        }
        payload["pid"] = Int(targetInfo.pid)
        payload["bundleId"] = targetInfo.bundleId ?? ""
        if let sandbox = targetInfo.sandbox, !sandbox.isEmpty {
            payload["sandbox"] = sandbox
        }
        payload["profile"] = profileName
        payload["instruments"] = instruments
        payload["requestedDurationSeconds"] = dur

        if !tocFailed && opts.openResult {
            let openOut = ProcessRunner.run(executable: "/usr/bin/open", arguments: [traceURL.path], timeout: 5.0)
            payload["openedInInstruments"] = (!openOut.timedOut && openOut.exitCode == 0)
            if openOut.timedOut || openOut.exitCode != 0 {
                payload["openError"] = openOut.timedOut
                    ? "open timed out"
                    : openOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        CLIOutput.printJSON(payload)
        if tocFailed {
            exit(1)
        }
    }

    static func runInspect(_ opts: TraceCLIOptions) {
        guard let rawPath = opts.inspectPath, !rawPath.isEmpty else {
            CLIOutput.fail(
                code: "invalid_arguments",
                message: "Specify a .trace path: playcover-ctl trace inspect <path.trace>"
            )
        }
        let expanded = (rawPath as NSString).expandingTildeInPath
        let rawURL = URL(fileURLWithPath: expanded).standardizedFileURL
        let resolvedPath: String = rawURL.path.withCString { cPath in
            guard let rp = realpath(cPath, nil) else { return rawURL.path }
            defer { free(rp) }
            return String(cString: rp)
        }
        let traceURL = URL(fileURLWithPath: resolvedPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: traceURL.path) else {
            CLIOutput.fail(code: "not_found", message: "No .trace bundle found at \(rawURL.path)")
        }

        var payload = summarizeTrace(traceURL: traceURL, topLimit: opts.top)
        let tocFailed = (payload["tocError"] != nil)
        payload["ok"] = !tocFailed
        if tocFailed {
            payload["error"] = "toc_export_failed"
        }
        CLIOutput.printJSON(payload)
        if tocFailed {
            exit(1)
        }
    }

    // MARK: - Helpers

    private static func resolvePID(bundleId: String?, sandbox: String?, pid: Int32?) -> (pid: Int32, bundleId: String?, sandbox: String?) {
        if let pid, bundleId == nil, sandbox == nil {
            if kill(pid, 0) == 0 || errno != ESRCH {
                let sessions = SessionDiscovery.discoverLiveSessions(includeWindow: false)
                let match = sessions.first(where: { $0.record.pid == pid })
                return (pid, match?.record.bundleId, match?.record.sandbox)
            }
            CLIOutput.fail(code: "process_not_found", message: "No live process found for pid \(pid)")
        }
        let target = SessionDiscovery.resolveTarget(bundleId: bundleId, sandbox: sandbox, pid: pid)
        return (target.record.pid, target.record.bundleId, target.record.sandbox)
    }

    private static func resolveOutputURL(explicitPath: String?,
                                         bundleId: String?,
                                         sandbox: String?,
                                         pid: Int32,
                                         profile: String) -> URL {
        if let explicitPath, !explicitPath.isEmpty {
            let expanded = (explicitPath as NSString).expandingTildeInPath
            let normalized = expanded.hasSuffix(".trace") ? expanded : "\(expanded).trace"
            return URL(fileURLWithPath: normalized).standardizedFileURL
        }
        let folder = (bundleId?.isEmpty == false) ? (bundleId ?? "pid-\(pid)") : "pid-\(pid)"
        let sandboxFolder = (sandbox?.isEmpty == false) ? (sandbox ?? "default") : "default"
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        let name = "\(df.string(from: Date()))_pid\(pid)_\(profile).trace"
        return tracesDir
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(sandboxFolder, isDirectory: true)
            .appendingPathComponent(name)
    }

    private static func directorySizeBytes(_ url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                total += UInt64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Trace Export & Summary

    private static func summarizeTrace(traceURL: URL, topLimit: Int) -> [String: Any] {
        let sizeBytes = directorySizeBytes(traceURL)
        let sizeMB = ((Double(sizeBytes) / (1024.0 * 1024.0)) * 100.0).rounded() / 100.0

        let tocOut = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["xctrace", "export", "--input", traceURL.path, "--toc"],
            timeout: 20.0
        )
        if tocOut.timedOut || tocOut.exitCode != 0 {
            return [
                "path": traceURL.path,
                "sizeBytes": sizeBytes,
                "sizeMB": sizeMB,
                "tocError": tocOut.timedOut
                    ? "toc_timed_out"
                    : tocOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        }

        let tocSummary = TraceTOCParser.parse(xmlText: tocOut.stdout)
        let schemas = Set(tocSummary.schemas)
        let runNumber = tocSummary.runNumber.isEmpty ? "1" : tocSummary.runNumber
        let limit = max(1, topLimit)

        var result: [String: Any] = [
            "path": traceURL.path,
            "sizeBytes": sizeBytes,
            "sizeMB": sizeMB,
            "toc": tocSummary.toDictionary()
        ]

        if schemas.contains("time-profile") {
            result["timeProfiler"] = exportTimeProfile(traceURL: traceURL, runNumber: runNumber, topLimit: limit)
        }

        if schemas.contains("hitches") {
            result["hitches"] = exportGenericTable(
                traceURL: traceURL,
                runNumber: runNumber,
                schema: "hitches",
                sampleLimit: min(10, limit)
            )
        }

        var metalSummary: [String: Any] = [:]
        let metalSchemas = [
            "metal-gpu-intervals",
            "metal-application-intervals",
            "graphics-compiler-activity-intervals",
            "metal-command-buffer-submissions",
            "metal-command-buffer-error"
        ]
        for schema in metalSchemas where schemas.contains(schema) {
            let pidFilter = (schema == "metal-gpu-intervals" && tocSummary.processPID > 0)
                ? tocSummary.processPID
                : nil
            metalSummary[schema] = exportGenericTable(
                traceURL: traceURL,
                runNumber: runNumber,
                schema: schema,
                sampleLimit: min(10, limit),
                filterProcessPID: pidFilter
            )
        }
        if !metalSummary.isEmpty {
            result["metal"] = metalSummary
        }

        var memorySummary: [String: Any] = [:]
        let memorySchemas = [
            "virtual-memory",
            "activity-monitor-process-live",
            "activity-monitor-process-ledger"
        ]
        for schema in memorySchemas where schemas.contains(schema) {
            memorySummary[schema] = exportGenericTable(
                traceURL: traceURL,
                runNumber: runNumber,
                schema: schema,
                sampleLimit: min(10, limit)
            )
        }
        if !memorySummary.isEmpty {
            result["memory"] = memorySummary
        }

        if schemas.contains("time-profile") && (schemas.contains("potential-hangs") || schemas.contains("hang-risks")) {
            result["hangsTriage"] = runHangsTriage(traceURL: traceURL, processName: tocSummary.processName)
        }

        return result
    }

    private static func exportTimeProfile(traceURL: URL, runNumber: String, topLimit: Int) -> [String: Any] {
        let xpath = "/trace-toc/run[@number=\"\(runNumber)\"]/data/table[@schema=\"time-profile\"]"
        let out = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["xctrace", "export", "--input", traceURL.path, "--xpath", xpath],
            timeout: 30.0
        )
        if out.timedOut || out.exitCode != 0 {
            return [
                "error": out.timedOut ? "export_timed_out" : "export_failed",
                "message": out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        }
        return TimeProfileXMLParser.parse(xmlText: out.stdout, topLimit: topLimit)
    }

    private static func exportGenericTable(traceURL: URL,
                                           runNumber: String,
                                           schema: String,
                                           sampleLimit: Int,
                                           filterProcessPID: Int? = nil) -> [String: Any] {
        let xpath = "/trace-toc/run[@number=\"\(runNumber)\"]/data/table[@schema=\"\(schema)\"]"
        let out = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["xctrace", "export", "--input", traceURL.path, "--xpath", xpath],
            timeout: 20.0
        )
        if out.timedOut || out.exitCode != 0 {
            return [
                "error": out.timedOut ? "export_timed_out" : "export_failed",
                "message": out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        }
        return GenericTableXMLParser.parse(xmlText: out.stdout, sampleLimit: sampleLimit, filterProcessPID: filterProcessPID)
    }

    private static func runHangsTriage(traceURL: URL, processName: String) -> [String: Any] {
        var args = ["xctrace", "triage", "--input", traceURL.path, "--style", "hangs", "--limit", "10", "--format", "text"]
        if !processName.isEmpty {
            args += ["--process", processName]
        }
        let out = ProcessRunner.run(executable: "/usr/bin/xcrun", arguments: args, timeout: 20.0)
        if out.timedOut || out.exitCode != 0 {
            return [
                "error": out.timedOut ? "triage_timed_out" : "triage_failed",
                "message": out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        }
        let lines = out.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let hasHangs = !lines.contains("No Data") && lines.count > 4
        return [
            "hasHangs": hasHangs,
            "summaryLines": Array(lines.prefix(30))
        ]
    }
}

// MARK: - TOC XML Parser

private final class TraceTOCParser: NSObject, XMLParserDelegate {
    struct Summary {
        let runNumber: String
        let startDate: String
        let endDate: String
        let durationSeconds: Double
        let endReason: String
        let instrumentsVersion: String
        let templateName: String
        let processName: String
        let processPID: Int
        let schemas: [String]

        func toDictionary() -> [String: Any] {
            [
                "runNumber": runNumber,
                "startDate": startDate,
                "endDate": endDate,
                "durationSeconds": ((durationSeconds * 1000.0).rounded() / 1000.0),
                "endReason": endReason,
                "instrumentsVersion": instrumentsVersion,
                "templateName": templateName,
                "processName": processName,
                "processPID": processPID,
                "tableSchemas": schemas
            ]
        }
    }

    private var runNumber = "1"
    private var startDate = ""
    private var endDate = ""
    private var durationSeconds: Double = 0
    private var endReason = ""
    private var instrumentsVersion = ""
    private var templateName = ""
    private var processName = ""
    private var processPID = 0
    private var schemas: [String] = []
    private var seenSchemas: Set<String> = []

    private var insideRunInfo = false
    private var insideTarget = false
    private var insideSummary = false
    private var currentText = ""

    static func parse(xmlText: String) -> Summary {
        let parserDelegate = TraceTOCParser()
        if let data = xmlText.data(using: .utf8) {
            let parser = XMLParser(data: data)
            parser.delegate = parserDelegate
            parser.parse()
        }
        return Summary(
            runNumber: parserDelegate.runNumber,
            startDate: parserDelegate.startDate,
            endDate: parserDelegate.endDate,
            durationSeconds: parserDelegate.durationSeconds,
            endReason: parserDelegate.endReason,
            instrumentsVersion: parserDelegate.instrumentsVersion,
            templateName: parserDelegate.templateName,
            processName: parserDelegate.processName,
            processPID: parserDelegate.processPID,
            schemas: parserDelegate.schemas
        )
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        switch elementName {
        case "run":
            if let num = attributeDict["number"], !num.isEmpty {
                runNumber = num
            }
        case "info":
            insideRunInfo = true
        case "target":
            if insideRunInfo { insideTarget = true }
        case "summary":
            if insideRunInfo { insideSummary = true }
        case "process":
            if insideTarget, processName.isEmpty {
                processName = attributeDict["name"] ?? ""
                processPID = Int(attributeDict["pid"] ?? "") ?? 0
            }
        case "table":
            if let schema = attributeDict["schema"], !schema.isEmpty {
                if !schema.hasPrefix("kdebug") && schema != "tick" && !seenSchemas.contains(schema) {
                    seenSchemas.insert(schema)
                    schemas.append(schema)
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if insideSummary {
            switch elementName {
            case "start-date": startDate = trimmed
            case "end-date": endDate = trimmed
            case "duration": durationSeconds = Double(trimmed) ?? 0
            case "end-reason": endReason = trimmed
            case "instruments-version": instrumentsVersion = trimmed
            case "template-name": templateName = trimmed
            case "summary": insideSummary = false
            default: break
            }
        } else if elementName == "target" {
            insideTarget = false
        } else if elementName == "info" {
            insideRunInfo = false
        }
    }
}

// MARK: - Time Profiler XML Parser (handles Instruments id/ref deduplication)

private final class TimeProfileXMLParser: NSObject, XMLParserDelegate {
    struct FrameInfo {
        let symbol: String
        let binary: String
    }

    private var binariesById: [String: String] = [:]
    private var framesById: [String: FrameInfo] = [:]
    private var threadsById: [String: String] = [:]
    private var weightsById: [String: Double] = [:]
    private var backtracesById: [String: [FrameInfo]] = [:]

    private var leafWeights: [String: (symbol: String, binary: String, weightMs: Double, samples: Int)] = [:]
    private var inclusiveWeights: [String: (symbol: String, binary: String, weightMs: Double)] = [:]
    private var threadWeights: [String: (thread: String, weightMs: Double, samples: Int)] = [:]

    private var sampleCount = 0
    private var totalWeightMs: Double = 0

    // Per-row state
    private var inRow = false
    private var currentThread = ""
    private var currentWeightMs: Double = 0
    private var currentFrames: [FrameInfo] = []

    // Element parse state
    private var inThreadElement = false
    private var currentThreadId = ""
    private var currentThreadFmt = ""

    private var inWeightElement = false
    private var currentWeightId = ""

    private var inBacktraceElement = false
    private var currentBacktraceId = ""

    private var inFrameElement = false
    private var currentFrameId = ""
    private var currentFrameName = ""
    private var currentFrameBinary = ""

    private var textBuffer = ""

    static func parse(xmlText: String, topLimit: Int) -> [String: Any] {
        let delegate = TimeProfileXMLParser()
        if let data = xmlText.data(using: .utf8) {
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            parser.parse()
        }
        return delegate.buildSummary(topLimit: topLimit)
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        textBuffer = ""
        switch elementName {
        case "row":
            inRow = true
            currentThread = ""
            currentWeightMs = 0
            currentFrames = []

        case "thread":
            guard inRow else { return }
            if let ref = attributeDict["ref"] {
                currentThread = threadsById[ref] ?? ""
            } else {
                inThreadElement = true
                currentThreadId = attributeDict["id"] ?? ""
                currentThreadFmt = attributeDict["fmt"] ?? ""
                currentThread = currentThreadFmt
            }

        case "weight":
            guard inRow else { return }
            if let ref = attributeDict["ref"] {
                currentWeightMs = weightsById[ref] ?? 1.0
            } else {
                inWeightElement = true
                currentWeightId = attributeDict["id"] ?? ""
            }

        case "tagged-backtrace":
            guard inRow else { return }
            if let ref = attributeDict["ref"] {
                currentFrames = backtracesById[ref] ?? []
            } else {
                inBacktraceElement = true
                currentBacktraceId = attributeDict["id"] ?? ""
                currentFrames = []
            }

        case "frame":
            guard inRow, inBacktraceElement else { return }
            if let ref = attributeDict["ref"] {
                if let info = framesById[ref] {
                    currentFrames.append(info)
                }
            } else {
                inFrameElement = true
                currentFrameId = attributeDict["id"] ?? ""
                currentFrameName = attributeDict["name"] ?? (attributeDict["addr"] ?? "unknown")
                currentFrameBinary = ""
            }

        case "binary":
            guard inRow, inFrameElement else { return }
            if let ref = attributeDict["ref"] {
                currentFrameBinary = binariesById[ref] ?? ""
            } else {
                let bName = attributeDict["name"] ?? ""
                currentFrameBinary = bName
                if let bid = attributeDict["id"], !bid.isEmpty {
                    binariesById[bid] = bName
                }
            }

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inWeightElement {
            textBuffer += string
        }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        switch elementName {
        case "thread":
            if inThreadElement {
                if !currentThreadId.isEmpty {
                    threadsById[currentThreadId] = currentThreadFmt
                }
                inThreadElement = false
            }

        case "weight":
            if inWeightElement {
                let ns = Double(textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1_000_000.0
                let ms = ns / 1_000_000.0
                currentWeightMs = ms
                if !currentWeightId.isEmpty {
                    weightsById[currentWeightId] = ms
                }
                inWeightElement = false
            }

        case "frame":
            if inFrameElement {
                let info = FrameInfo(symbol: currentFrameName, binary: currentFrameBinary)
                if !currentFrameId.isEmpty {
                    framesById[currentFrameId] = info
                }
                currentFrames.append(info)
                inFrameElement = false
            }

        case "tagged-backtrace":
            if inBacktraceElement {
                if !currentBacktraceId.isEmpty {
                    backtracesById[currentBacktraceId] = currentFrames
                }
                inBacktraceElement = false
            }

        case "row":
            if inRow {
                recordRow()
                inRow = false
            }

        default:
            break
        }
    }

    private func recordRow() {
        let weight = currentWeightMs > 0 ? currentWeightMs : 1.0
        sampleCount += 1
        totalWeightMs += weight

        let threadKey = currentThread.isEmpty ? "unknown" : currentThread
        if let existing = threadWeights[threadKey] {
            threadWeights[threadKey] = (existing.thread, existing.weightMs + weight, existing.samples + 1)
        } else {
            threadWeights[threadKey] = (threadKey, weight, 1)
        }

        if let leaf = currentFrames.first {
            let key = "\(leaf.binary)|\(leaf.symbol)"
            if let existing = leafWeights[key] {
                leafWeights[key] = (existing.symbol, existing.binary, existing.weightMs + weight, existing.samples + 1)
            } else {
                leafWeights[key] = (leaf.symbol, leaf.binary, weight, 1)
            }
        }

        var seenInStack: Set<String> = []
        for frame in currentFrames {
            let key = "\(frame.binary)|\(frame.symbol)"
            if seenInStack.insert(key).inserted {
                if let existing = inclusiveWeights[key] {
                    inclusiveWeights[key] = (existing.symbol, existing.binary, existing.weightMs + weight)
                } else {
                    inclusiveWeights[key] = (frame.symbol, frame.binary, weight)
                }
            }
        }
    }

    private static let idleLeafSymbols: Set<String> = [
        "start_wqthread",
        "kevent_qos",
        "kevent",
        "kevent_id",
        "__workq_kernreturn",
        "mach_msg2_trap",
        "mach_msg_trap",
        "__psynch_cvwait",
        "semaphore_wait_trap",
        "semaphore_timedwait_trap",
        "semaphore_wait_signal_trap",
        "__semwait_signal",
        "__ulock_wait",
        "__ulock_wait2",
        "poll",
        "__select",
        "__sigsuspend",
        "swtch_pri"
    ]

    private func buildSummary(topLimit: Int) -> [String: Any] {
        let total = totalWeightMs > 0 ? totalWeightMs : 1.0
        func r2(_ v: Double) -> Double { ((v * 100.0).rounded()) / 100.0 }

        let sortedLeaves = leafWeights.values.sorted { $0.weightMs > $1.weightMs }
        let topLeaves = sortedLeaves
            .prefix(topLimit)
            .map { item -> [String: Any] in
                [
                    "symbol": item.symbol,
                    "binary": item.binary,
                    "samples": item.samples,
                    "weightMs": r2(item.weightMs),
                    "percent": r2((item.weightMs / total) * 100.0)
                ]
            }

        let activeLeaves = sortedLeaves.filter { !Self.idleLeafSymbols.contains($0.symbol) }
        let activeTotal = activeLeaves.reduce(0.0) { $0 + $1.weightMs }
        let activeDenom = activeTotal > 0 ? activeTotal : 1.0
        let topActiveLeaves = activeLeaves
            .prefix(topLimit)
            .map { item -> [String: Any] in
                [
                    "symbol": item.symbol,
                    "binary": item.binary,
                    "samples": item.samples,
                    "weightMs": r2(item.weightMs),
                    "activePercent": r2((item.weightMs / activeDenom) * 100.0)
                ]
            }

        let topInclusive = inclusiveWeights.values
            .sorted { $0.weightMs > $1.weightMs }
            .prefix(topLimit)
            .map { item -> [String: Any] in
                [
                    "symbol": item.symbol,
                    "binary": item.binary,
                    "weightMs": r2(item.weightMs),
                    "percent": r2((item.weightMs / total) * 100.0)
                ]
            }

        let topThreads = threadWeights.values
            .sorted { $0.weightMs > $1.weightMs }
            .prefix(min(10, topLimit))
            .map { item -> [String: Any] in
                [
                    "thread": item.thread,
                    "samples": item.samples,
                    "weightMs": r2(item.weightMs),
                    "percent": r2((item.weightMs / total) * 100.0)
                ]
            }

        return [
            "sampleCount": sampleCount,
            "totalWeightMs": r2(totalWeightMs),
            "activeWeightMs": r2(activeTotal),
            "topLeafFunctions": topLeaves,
            "topActiveLeafFunctions": topActiveLeaves,
            "topInclusiveFunctions": topInclusive,
            "topThreads": topThreads
        ]
    }
}

// MARK: - Generic xctrace Table XML Parser

private final class GenericTableXMLParser: NSObject, XMLParserDelegate {
    private var rowCount = 0
    private var totalRawRows = 0
    private var durationCount = 0
    private var totalDurationMs: Double = 0
    private var maxDurationMs: Double = 0
    private var sampleRows: [[String: String]] = []
    private var sampleLimit = 10
    private var filterProcessPID: Int?

    private var elementsById: [String: (text: String, fmt: String)] = [:]

    private var inRow = false
    private var rowDepth = 0
    private var rowMatchesFilter = true
    private var currentRowPrimaryDurationMs: Double?
    private var currentRowFields: [String: String] = [:]
    private var currentColTag = ""
    private var currentColId = ""
    private var currentColFmt = ""
    private var currentColText = ""

    static func parse(xmlText: String, sampleLimit: Int, filterProcessPID: Int? = nil) -> [String: Any] {
        let delegate = GenericTableXMLParser()
        delegate.sampleLimit = max(1, sampleLimit)
        delegate.filterProcessPID = filterProcessPID
        if let data = xmlText.data(using: .utf8) {
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            parser.parse()
        }
        return delegate.buildSummary()
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        if elementName == "row" {
            inRow = true
            rowDepth = 0
            rowMatchesFilter = (filterProcessPID == nil)
            currentRowPrimaryDurationMs = nil
            currentRowFields = [:]
            return
        }
        guard inRow else { return }
        rowDepth += 1

        // Cache nested id/fmt objects (e.g. <process id="450" fmt="GardenMaze (29693)"> inside <formatted-label>)
        if let elemId = attributeDict["id"], !elemId.isEmpty,
           let fmt = attributeDict["fmt"], !fmt.isEmpty {
            elementsById[elemId] = (elementsById[elemId]?.text ?? "", fmt)
        }

        if let pidTarget = filterProcessPID,
           (elementName == "process" || elementName == "formatted-label") {
            let needle = "(\(pidTarget))"
            if let fmt = attributeDict["fmt"], fmt.contains(needle) {
                rowMatchesFilter = true
            } else if let ref = attributeDict["ref"],
                      let saved = elementsById[ref],
                      saved.fmt.contains(needle) {
                rowMatchesFilter = true
            }
        }
        if rowDepth == 1 {
            currentColTag = elementName
            currentColId = attributeDict["id"] ?? ""
            currentColFmt = attributeDict["fmt"] ?? ""
            currentColText = ""
            if let ref = attributeDict["ref"], let saved = elementsById[ref] {
                currentColText = saved.text
                if currentColFmt.isEmpty {
                    currentColFmt = saved.fmt
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inRow && rowDepth == 1 {
            currentColText += string
        }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        if elementName == "row" && inRow {
            totalRawRows += 1
            if rowMatchesFilter {
                rowCount += 1
                if let durMs = currentRowPrimaryDurationMs {
                    durationCount += 1
                    totalDurationMs += durMs
                    if durMs > maxDurationMs { maxDurationMs = durMs }
                }
                if sampleRows.count < sampleLimit && !currentRowFields.isEmpty {
                    sampleRows.append(currentRowFields)
                }
            }
            inRow = false
            return
        }
        guard inRow else { return }
        if rowDepth == 1 && elementName == currentColTag {
            let trimmedText = currentColText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !currentColId.isEmpty {
                elementsById[currentColId] = (trimmedText, currentColFmt)
            }

            let isDurationTag = (currentColTag == "duration" || currentColTag == "frame-duration")
            if isDurationTag && currentRowPrimaryDurationMs == nil && !trimmedText.isEmpty {
                currentRowPrimaryDurationMs = parseDurationMs(raw: trimmedText)
            }

            let display = !currentColFmt.isEmpty ? currentColFmt : trimmedText
            if !display.isEmpty && currentRowFields.count < 8 && currentRowFields[currentColTag] == nil {
                if isDurationTag && !trimmedText.isEmpty {
                    currentRowFields[currentColTag] = trimmedText
                } else {
                    currentRowFields[currentColTag] = display
                }
            }
            currentColTag = ""
        }
        rowDepth = max(0, rowDepth - 1)
    }

    private func parseDurationMs(raw: String) -> Double? {
        if let ns = Double(raw) {
            return ns / 1_000_000.0
        }
        return nil
    }

    private func buildSummary() -> [String: Any] {
        func r2(_ v: Double) -> Double { ((v * 100.0).rounded()) / 100.0 }
        var dict: [String: Any] = [
            "rowCount": rowCount,
            "samples": sampleRows
        ]
        if filterProcessPID != nil {
            dict["systemTotalRowCount"] = totalRawRows
            dict["filteredByProcessPID"] = filterProcessPID
        }
        if durationCount > 0 {
            dict["durationStatsMs"] = [
                "count": durationCount,
                "total": r2(totalDurationMs),
                "avg": r2(totalDurationMs / Double(durationCount)),
                "max": r2(maxDurationMs)
            ]
        }
        return dict
    }
}
