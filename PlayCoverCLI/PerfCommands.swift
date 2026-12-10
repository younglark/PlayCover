import Darwin
import Foundation

struct PerfCLIOptions {
    var bundleId: String?
    var sandbox: String?
    var pid: Int32?
    var window: Double?
    var reset = false
    var leaks = false
    var duration: Int = 3
    var top: Int = 15
    var last: String = "2m"
}

enum ProcessRunner {
    struct Output {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
    }

    static func run(executable: String, arguments: [String], timeout: TimeInterval) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let lock = NSLock()
        var stdoutData = Data()
        var stderrData = Data()
        let readGroup = DispatchGroup()

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            stdoutData = data
            lock.unlock()
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            stderrData = data
            lock.unlock()
            readGroup.leave()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.closeFile()
            stderrPipe.fileHandleForReading.closeFile()
            return Output(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
        }

        let waitSem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            waitSem.signal()
        }

        var didTimeout = false
        if waitSem.wait(timeout: .now() + timeout) == .timedOut {
            didTimeout = true
            process.terminate()
            if waitSem.wait(timeout: .now() + 2.0) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = waitSem.wait(timeout: .now() + 1.0)
            }
        }

        _ = readGroup.wait(timeout: .now() + 3.0)

        lock.lock()
        let outStr = String(data: stdoutData, encoding: .utf8) ?? ""
        let errStr = String(data: stderrData, encoding: .utf8) ?? ""
        lock.unlock()

        return Output(
            exitCode: process.terminationStatus,
            stdout: outStr,
            stderr: errStr,
            timedOut: didTimeout
        )
    }
}

private enum VMMapParser {
    struct RegionRow {
        let name: String
        let virtualBytes: UInt64
        let residentBytes: UInt64
        let dirtyBytes: UInt64
        let swappedBytes: UInt64
        let volatileBytes: UInt64
        let nonVolatileBytes: UInt64
        let emptyBytes: UInt64
        let regionCount: Int
    }

    static func parseByteToken(_ raw: String) -> UInt64? {
        if raw.isEmpty { return nil }
        let upper = raw.uppercased()
        let multiplier: Double
        let numberPart: Substring
        if upper.hasSuffix("K") {
            multiplier = 1024.0
            numberPart = upper.dropLast()
        } else if upper.hasSuffix("M") {
            multiplier = 1024.0 * 1024.0
            numberPart = upper.dropLast()
        } else if upper.hasSuffix("G") {
            multiplier = 1024.0 * 1024.0 * 1024.0
            numberPart = upper.dropLast()
        } else if upper.hasSuffix("T") {
            multiplier = 1024.0 * 1024.0 * 1024.0 * 1024.0
            numberPart = upper.dropLast()
        } else if upper.hasSuffix("B") {
            multiplier = 1.0
            numberPart = upper.dropLast()
        } else {
            multiplier = 1.0
            numberPart = Substring(upper)
        }
        guard let val = Double(numberPart), val >= 0 else { return nil }
        return UInt64((val * multiplier).rounded())
    }

    static func bytesToMB(_ bytes: UInt64) -> Double {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return (mb * 100.0).rounded() / 100.0
    }

    static func parse(summaryText: String, topLimit: Int) -> [String: Any] {
        var physFootprintBytes: UInt64 = 0
        var physFootprintPeakBytes: UInt64 = 0
        var totalRow: RegionRow?
        var regions: [RegionRow] = []
        var mallocZoneTotal: [String: Any]?
        var inRegionTable = false
        var inMallocZoneTable = false

        let lines = summaryText.components(separatedBy: .newlines)
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if inRegionTable { inRegionTable = false }
                if inMallocZoneTable { inMallocZoneTable = false }
                continue
            }

            if trimmed.hasPrefix("Physical footprint (peak):") {
                let token = trimmed.replacingOccurrences(of: "Physical footprint (peak):", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let parsed = parseByteToken(token) {
                    physFootprintPeakBytes = parsed
                }
                continue
            }
            if trimmed.hasPrefix("Physical footprint:") {
                let token = trimmed.replacingOccurrences(of: "Physical footprint:", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let parsed = parseByteToken(token) {
                    physFootprintBytes = parsed
                }
                continue
            }

            if trimmed.hasPrefix("REGION TYPE") {
                inRegionTable = true
                inMallocZoneTable = false
                continue
            }
            if trimmed.hasPrefix("MALLOC ZONE") {
                inMallocZoneTable = true
                inRegionTable = false
                continue
            }
            if trimmed.hasPrefix("====") {
                continue
            }

            if inRegionTable {
                var cleanLine = trimmed
                if let noteRange = cleanLine.range(of: "see MALLOC ZONE") {
                    cleanLine = String(cleanLine[..<noteRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
                let tokens = cleanLine.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if tokens.count >= 9, let regionCount = Int(tokens[tokens.count - 1]) {
                    let sizeIdxStart = tokens.count - 8
                    if let virt = parseByteToken(tokens[sizeIdxStart]),
                       let res = parseByteToken(tokens[sizeIdxStart + 1]),
                       let dirty = parseByteToken(tokens[sizeIdxStart + 2]),
                       let swap = parseByteToken(tokens[sizeIdxStart + 3]),
                       let vol = parseByteToken(tokens[sizeIdxStart + 4]),
                       let nonvol = parseByteToken(tokens[sizeIdxStart + 5]),
                       let empty = parseByteToken(tokens[sizeIdxStart + 6]) {
                        let name = tokens[0..<sizeIdxStart].joined(separator: " ")
                        let row = RegionRow(
                            name: name,
                            virtualBytes: virt,
                            residentBytes: res,
                            dirtyBytes: dirty,
                            swappedBytes: swap,
                            volatileBytes: vol,
                            nonVolatileBytes: nonvol,
                            emptyBytes: empty,
                            regionCount: regionCount
                        )
                        if name == "TOTAL" {
                            totalRow = row
                        } else if !name.hasPrefix("TOTAL,") {
                            regions.append(row)
                        }
                    }
                }
            } else if inMallocZoneTable {
                let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if tokens.first == "TOTAL", tokens.count >= 10 {
                    let fragToken = tokens[tokens.count - 2].replacingOccurrences(of: "%", with: "")
                    let fragPct = Double(fragToken) ?? 0.0
                    let virt = parseByteToken(tokens[1]) ?? 0
                    let res = parseByteToken(tokens[2]) ?? 0
                    let dirty = parseByteToken(tokens[3]) ?? 0
                    let allocCount = Int(tokens[5]) ?? 0
                    let allocated = parseByteToken(tokens[6]) ?? 0
                    let fragBytes = parseByteToken(tokens[7]) ?? 0
                    mallocZoneTotal = [
                        "virtualMB": bytesToMB(virt),
                        "residentMB": bytesToMB(res),
                        "dirtyMB": bytesToMB(dirty),
                        "allocationCount": allocCount,
                        "allocatedMB": bytesToMB(allocated),
                        "fragMB": bytesToMB(fragBytes),
                        "fragPercent": fragPct
                    ]
                }
            }
        }

        var ioAcceleratorDirty: UInt64 = 0
        var ioAcceleratorResident: UInt64 = 0
        var ioSurfaceDirty: UInt64 = 0
        var ioSurfaceResident: UInt64 = 0
        for r in regions {
            let lower = r.name.lowercased()
            if lower.contains("ioaccelerator") {
                ioAcceleratorDirty += r.dirtyBytes
                ioAcceleratorResident += r.residentBytes
            } else if lower.contains("iosurface") {
                ioSurfaceDirty += r.dirtyBytes
                ioSurfaceResident += r.residentBytes
            }
        }

        let sortedRegions = regions.sorted {
            let lhs = $0.dirtyBytes + $0.swappedBytes
            let rhs = $1.dirtyBytes + $1.swappedBytes
            if lhs != rhs { return lhs > rhs }
            return $0.residentBytes > $1.residentBytes
        }

        let topRegions = sortedRegions.prefix(max(1, topLimit)).map { row -> [String: Any] in
            [
                "name": row.name,
                "virtualMB": bytesToMB(row.virtualBytes),
                "residentMB": bytesToMB(row.residentBytes),
                "dirtyMB": bytesToMB(row.dirtyBytes),
                "swappedMB": bytesToMB(row.swappedBytes),
                "regionCount": row.regionCount
            ]
        }

        var result: [String: Any] = [
            "physicalFootprintBytes": physFootprintBytes,
            "physicalFootprintMB": bytesToMB(physFootprintBytes),
            "physicalFootprintPeakBytes": physFootprintPeakBytes,
            "physicalFootprintPeakMB": bytesToMB(physFootprintPeakBytes),
            "gpuMemory": [
                "ioAcceleratorDirtyMB": bytesToMB(ioAcceleratorDirty),
                "ioAcceleratorResidentMB": bytesToMB(ioAcceleratorResident),
                "ioSurfaceDirtyMB": bytesToMB(ioSurfaceDirty),
                "ioSurfaceResidentMB": bytesToMB(ioSurfaceResident)
            ],
            "topRegions": topRegions
        ]
        if let totalRow {
            result["totals"] = [
                "virtualMB": bytesToMB(totalRow.virtualBytes),
                "residentMB": bytesToMB(totalRow.residentBytes),
                "dirtyMB": bytesToMB(totalRow.dirtyBytes),
                "swappedMB": bytesToMB(totalRow.swappedBytes),
                "regionCount": totalRow.regionCount
            ]
        }
        if let mallocZoneTotal {
            result["mallocZones"] = mallocZoneTotal
        }
        return result
    }
}

private enum LeaksParser {
    static func parse(output: String, exitCode: Int32) -> [String: Any] {
        var nodesMalloced = 0
        var mallocedSize = ""
        var leakCount = 0
        var leakedBytes: UInt64 = 0
        var topTypes: [String] = []

        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.contains("nodes malloced for") {
                let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if let idx = tokens.firstIndex(of: "nodes"), idx > 0 {
                    nodesMalloced = Int(tokens[idx - 1]) ?? 0
                }
                if let forRange = trimmed.range(of: "nodes malloced for ") {
                    mallocedSize = String(trimmed[forRange.upperBound...])
                        .trimmingCharacters(in: CharacterSet(charactersIn: ". \t"))
                }
                continue
            }

            if trimmed.contains("total leaked bytes") {
                let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                for i in 0..<tokens.count {
                    if (tokens[i] == "leak" || tokens[i] == "leaks"), i > 0, let val = Int(tokens[i - 1]) {
                        leakCount = val
                    }
                    if tokens[i] == "total", i > 0, let bytes = UInt64(tokens[i - 1]) {
                        leakedBytes = bytes
                    }
                }
                continue
            }

            if trimmed.hasPrefix("Process ") { continue }
            if topTypes.count < 15 {
                topTypes.append(trimmed)
            }
        }

        return [
            "exitCode": Int(exitCode),
            "nodesMalloced": nodesMalloced,
            "mallocedSize": mallocedSize,
            "leakCount": leakCount,
            "leakedBytes": leakedBytes,
            "samples": topTypes
        ]
    }
}

private enum SampleParser {
    struct ThreadSummary {
        let header: String
        let samples: Int
        let dispatchQueue: String
        let topFrames: [String]
    }

    struct HotSymbol {
        let symbol: String
        let module: String
        let samples: Int
        let isIdleWait: Bool
    }

    private static let idleSymbols: Set<String> = [
        "mach_msg2_trap",
        "mach_msg_trap",
        "__psynch_cvwait",
        "kevent",
        "kevent_id",
        "kevent_qos",
        "__semwait_signal",
        "__workq_kernreturn",
        "semaphore_wait_trap",
        "semaphore_timedwait_trap",
        "semaphore_wait_signal_trap",
        "__sigsuspend",
        "__ulock_wait",
        "__ulock_wait2",
        "swtch_pri",
        "poll",
        "__select",
        "__pselect",
        "__accept",
        "__recvfrom"
    ]

    static func parse(sampleText: String, topLimit: Int) -> [String: Any] {
        enum Section {
            case preamble
            case callGraph
            case totalInStack
            case topOfStack
            case binaryImages
        }

        var section: Section = .preamble
        var threads: [ThreadSummary] = []
        var totalInStack: [HotSymbol] = []
        var topOfStack: [HotSymbol] = []

        var currentThreadHeader = ""
        var currentThreadQueue = ""
        var currentThreadSamples = 0
        var currentFrames: [String] = []

        func flushThread() {
            if !currentThreadHeader.isEmpty {
                threads.append(
                    ThreadSummary(
                        header: currentThreadHeader,
                        samples: currentThreadSamples,
                        dispatchQueue: currentThreadQueue,
                        topFrames: currentFrames
                    )
                )
            }
            currentThreadHeader = ""
            currentThreadQueue = ""
            currentThreadSamples = 0
            currentFrames = []
        }

        for rawLine in sampleText.components(separatedBy: .newlines) {
            if rawLine.hasPrefix("Binary Images:") {
                flushThread()
                section = .binaryImages
                break
            }
            if rawLine.hasPrefix("Call graph:") {
                section = .callGraph
                continue
            }
            if rawLine.hasPrefix("Total number in stack") {
                flushThread()
                section = .totalInStack
                continue
            }
            if rawLine.hasPrefix("Sort by top of stack") {
                flushThread()
                section = .topOfStack
                continue
            }

            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            switch section {
            case .callGraph:
                let indent = rawLine.prefix { $0 == " " }.count
                if indent <= 5, trimmed.contains("Thread_") {
                    flushThread()
                    let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
                    currentThreadSamples = Int(parts.first ?? "") ?? 0
                    let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : trimmed
                    currentThreadHeader = rest
                    if let dqRange = rest.range(of: "DispatchQueue_") {
                        currentThreadQueue = String(rest[dqRange.lowerBound...])
                    }
                } else if !currentThreadHeader.isEmpty, currentFrames.count < 5 {
                    let cleaned = cleanFrameLine(trimmed)
                    if !cleaned.isEmpty {
                        currentFrames.append(cleaned)
                    }
                }

            case .totalInStack:
                if let entry = parseLeadingCountSymbol(trimmed) {
                    totalInStack.append(entry)
                }

            case .topOfStack:
                if let entry = parseTrailingCountSymbol(trimmed) {
                    topOfStack.append(entry)
                }

            case .preamble, .binaryImages:
                break
            }
        }
        flushThread()

        let limit = max(1, topLimit)
        let sortedThreads = threads.sorted { $0.samples > $1.samples }
        let totalTopSamples = topOfStack.reduce(0) { $0 + $1.samples }

        let threadDicts = sortedThreads.prefix(limit).map { t -> [String: Any] in
            [
                "thread": t.header,
                "dispatchQueue": t.dispatchQueue,
                "samples": t.samples,
                "topFrames": t.topFrames
            ]
        }

        let topOfStackDicts = topOfStack.prefix(limit).map { item -> [String: Any] in
            let pct = totalTopSamples > 0
                ? ((Double(item.samples) / Double(totalTopSamples)) * 10000.0).rounded() / 100.0
                : 0.0
            return [
                "symbol": item.symbol,
                "module": item.module,
                "samples": item.samples,
                "percent": pct,
                "isIdleWait": item.isIdleWait
            ]
        }

        let activeTop = topOfStack.filter { !$0.isIdleWait }
        let activeTotal = activeTop.reduce(0) { $0 + $1.samples }
        let activeDicts = activeTop.prefix(limit).map { item -> [String: Any] in
            let pct = activeTotal > 0
                ? ((Double(item.samples) / Double(activeTotal)) * 10000.0).rounded() / 100.0
                : 0.0
            return [
                "symbol": item.symbol,
                "module": item.module,
                "samples": item.samples,
                "activePercent": pct
            ]
        }

        let hottestDicts = totalInStack.prefix(limit).map { item -> [String: Any] in
            [
                "symbol": item.symbol,
                "module": item.module,
                "samples": item.samples
            ]
        }

        return [
            "totalThreads": threads.count,
            "totalLeafSamples": totalTopSamples,
            "activeLeafSamples": activeTotal,
            "threads": threadDicts,
            "topOfStack": topOfStackDicts,
            "topActiveOfStack": activeDicts,
            "hottestInStack": hottestDicts
        ]
    }

    private static func cleanFrameLine(_ line: String) -> String {
        var out = line
        if let bracketRange = out.range(of: "  [0x") {
            out = String(out[..<bracketRange.lowerBound])
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private static func splitSymbolAndModule(_ body: String) -> (symbol: String, module: String) {
        if let start = body.range(of: "(in "),
           let end = body[start.upperBound...].firstIndex(of: ")") {
            let symbol = String(body[..<start.lowerBound]).trimmingCharacters(in: .whitespaces)
            let module = String(body[start.upperBound..<end]).trimmingCharacters(in: .whitespaces)
            return (symbol, module)
        }
        return (body.trimmingCharacters(in: .whitespaces), "")
    }

    private static func isIdleSymbol(_ symbol: String) -> Bool {
        if idleSymbols.contains(symbol) { return true }
        let lower = symbol.lowercased()
        return lower.contains("wait") && (lower.hasPrefix("__psynch") || lower.hasPrefix("semaphore_"))
    }

    private static func parseTrailingCountSymbol(_ line: String) -> HotSymbol? {
        let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2, let count = Int(tokens[tokens.count - 1]) else {
            return nil
        }
        let body = tokens.dropLast().joined(separator: " ")
        let (sym, mod) = splitSymbolAndModule(body)
        return HotSymbol(symbol: sym, module: mod, samples: count, isIdleWait: isIdleSymbol(sym))
    }

    private static func parseLeadingCountSymbol(_ line: String) -> HotSymbol? {
        let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2 else { return nil }
        if let count = Int(tokens[0]) {
            let body = tokens.dropFirst().joined(separator: " ")
            let (sym, mod) = splitSymbolAndModule(body)
            return HotSymbol(symbol: sym, module: mod, samples: count, isIdleWait: isIdleSymbol(sym))
        }
        return parseTrailingCountSymbol(line)
    }
}

enum PerfCommands {
    static func runSnapshot(_ opts: PerfCLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)

        if opts.reset || (opts.window ?? 0) > 0 {
            switch HTTPClient.request(method: "POST", port: target.record.port, path: "/v1/metrics/reset", body: [:], timeout: 5.0) {
            case .success(let resetResp):
                guard resetResp.statusCode == 200, resetResp.json["ok"] as? Bool == true else {
                    CLIOutput.printJSON(resetResp.json)
                    exit(1)
                }
            case .failure(let error):
                CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
            }

            if let window = opts.window, window > 0 {
                Thread.sleep(forTimeInterval: window)
            }
        }

        let queryPath = "/v1/metrics/render"

        let metricsResp: HTTPClient.Response
        switch HTTPClient.request(method: "GET", port: target.record.port, path: queryPath, timeout: 5.0) {
        case .success(let resp):
            metricsResp = resp
        case .failure(let error):
            CLIOutput.fail(code: "agent_request_failed", message: error.localizedDescription)
        }

        var payload = metricsResp.json
        var targetDict: [String: Any] = [
            "pid": Int(target.record.pid),
            "bundleId": target.record.bundleId,
            "appName": target.record.appName,
            "port": target.record.port
        ]
        if let sandbox = target.record.sandbox {
            targetDict["sandbox"] = sandbox
        }
        payload["target"] = targetDict

        let vmOut = ProcessRunner.run(
            executable: "/usr/bin/vmmap",
            arguments: ["-summary", String(target.record.pid)],
            timeout: 12.0
        )
        if !vmOut.timedOut, vmOut.exitCode == 0 {
            let parsed = VMMapParser.parse(summaryText: vmOut.stdout, topLimit: 8)
            var compact: [String: Any] = [
                "physicalFootprintMB": parsed["physicalFootprintMB"] ?? 0.0,
                "physicalFootprintPeakMB": parsed["physicalFootprintPeakMB"] ?? 0.0
            ]
            if let gpuMem = parsed["gpuMemory"] {
                compact["gpuMemory"] = gpuMem
            }
            if let mallocZones = parsed["mallocZones"] {
                compact["mallocZones"] = mallocZones
            }
            if let topRegions = parsed["topRegions"] {
                compact["topDirtyRegions"] = topRegions
            }
            payload["hostMemory"] = compact
        } else {
            payload["hostMemory"] = [
                "error": vmOut.timedOut ? "vmmap_timed_out" : "vmmap_failed",
                "exitCode": Int(vmOut.exitCode),
                "message": vmOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        }

        CLIOutput.printJSON(payload)
        if metricsResp.statusCode != 200 || (payload["ok"] as? Bool != true) {
            exit(1)
        }
    }

    static func runReset(_ opts: PerfCLIOptions) {
        let target = SessionDiscovery.resolveTarget(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        switch HTTPClient.request(
            method: "POST",
            port: target.record.port,
            path: "/v1/metrics/reset",
            body: [:],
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

    static func runMem(_ opts: PerfCLIOptions) {
        let targetInfo = resolvePID(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)

        let vmOut = ProcessRunner.run(
            executable: "/usr/bin/vmmap",
            arguments: ["-summary", String(targetInfo.pid)],
            timeout: 15.0
        )
        if vmOut.timedOut {
            CLIOutput.fail(code: "vmmap_timed_out", message: "vmmap -summary timed out for pid \(targetInfo.pid)")
        }
        if vmOut.exitCode != 0 {
            CLIOutput.fail(
                code: "vmmap_failed",
                message: vmOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                extra: ["exitCode": Int(vmOut.exitCode), "pid": Int(targetInfo.pid)]
            )
        }

        var payload: [String: Any] = [
            "ok": true,
            "pid": Int(targetInfo.pid),
            "bundleId": targetInfo.bundleId ?? ""
        ]
        if let sandbox = targetInfo.sandbox, !sandbox.isEmpty {
            payload["sandbox"] = sandbox
        }
        for (k, v) in VMMapParser.parse(summaryText: vmOut.stdout, topLimit: opts.top) {
            payload[k] = v
        }

        if opts.leaks {
            let leaksOut = ProcessRunner.run(
                executable: "/usr/bin/leaks",
                arguments: ["--nostacks", "--groupByType", "-q", String(targetInfo.pid)],
                timeout: 30.0
            )
            if leaksOut.timedOut {
                payload["leaks"] = ["error": "leaks_timed_out"]
            } else if leaksOut.exitCode == 0 || leaksOut.exitCode == 1 {
                payload["leaks"] = LeaksParser.parse(output: leaksOut.stdout, exitCode: leaksOut.exitCode)
            } else {
                payload["leaks"] = [
                    "error": "leaks_failed",
                    "exitCode": Int(leaksOut.exitCode),
                    "message": leaksOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                ]
            }
        }

        CLIOutput.printJSON(payload)
    }

    static func runCPU(_ opts: PerfCLIOptions) {
        let targetInfo = resolvePID(bundleId: opts.bundleId, sandbox: opts.sandbox, pid: opts.pid)
        let dur = min(30, max(1, opts.duration))

        let sampleOut = ProcessRunner.run(
            executable: "/usr/bin/sample",
            arguments: [String(targetInfo.pid), String(dur), "-file", "/dev/stdout"],
            timeout: Double(dur) + 20.0
        )
        if sampleOut.timedOut {
            CLIOutput.fail(code: "sample_timed_out", message: "sample timed out for pid \(targetInfo.pid)")
        }
        if sampleOut.exitCode != 0 {
            CLIOutput.fail(
                code: "sample_failed",
                message: sampleOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                extra: ["exitCode": Int(sampleOut.exitCode), "pid": Int(targetInfo.pid)]
            )
        }

        var payload: [String: Any] = [
            "ok": true,
            "pid": Int(targetInfo.pid),
            "bundleId": targetInfo.bundleId ?? "",
            "durationSeconds": dur
        ]
        if let sandbox = targetInfo.sandbox, !sandbox.isEmpty {
            payload["sandbox"] = sandbox
        }
        for (k, v) in SampleParser.parse(sampleText: sampleOut.stdout, topLimit: opts.top) {
            payload[k] = v
        }
        CLIOutput.printJSON(payload)
    }

    static func runShaders(_ opts: PerfCLIOptions) {
        guard isValidDurationToken(opts.last) else {
            CLIOutput.fail(
                code: "invalid_arguments",
                message: "Invalid --last duration '\(opts.last)'. Expected format like 30s, 2m, 1h."
            )
        }

        let canonicalSandbox = SessionDiscovery.normalizedSandboxFilter(opts.sandbox)
        var targetPID: Int32? = opts.pid
        var targetBundleId: String? = opts.bundleId
        var targetSandbox: String? = canonicalSandbox
        if targetPID == nil {
            let live = SessionDiscovery.discoverLiveSessions(includeWindow: false)
            let filtered = SessionFilter.filter(
                records: live,
                bundleId: opts.bundleId,
                sandbox: canonicalSandbox,
                pid: nil
            )
            if filtered.count > 1 {
                CLIOutput.fail(
                    code: "ambiguous_target",
                    message: "Multiple PlayCover app instances matched. Specify --bundle-id, --sandbox <name>|default, or --pid.",
                    extra: ["candidates": filtered.map { $0.toDictionary() }]
                )
            }
            if let match = filtered.first {
                targetPID = match.record.pid
                targetBundleId = match.record.bundleId
                targetSandbox = match.record.sandbox
            } else if canonicalSandbox != nil {
                CLIOutput.fail(
                    code: "agent_unreachable",
                    message: "No running Agent session matched sandbox '\(canonicalSandbox ?? "")'.",
                    extra: ["available": live.map { $0.toDictionary() }]
                )
            }
        }

        let logOut = ProcessRunner.run(
            executable: "/usr/bin/log",
            arguments: [
                "show",
                "--last", opts.last,
                "--style", "compact",
                "--predicate", "subsystem == \"com.apple.metal.hud\""
            ],
            timeout: 20.0
        )
        if logOut.timedOut {
            CLIOutput.fail(code: "log_timed_out", message: "log show timed out querying Metal HUD logs.")
        }
        if logOut.exitCode != 0 {
            CLIOutput.fail(
                code: "log_failed",
                message: logOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                extra: ["exitCode": Int(logOut.exitCode)]
            )
        }

        var totalCompiles = 0
        var uncachedCompiles = 0
        var cachedCompiles = 0
        var totalHUDLines = 0
        var recentUncached: [String] = []
        let pidFilter = targetPID.map { "[\($0):" }

        for rawLine in logOut.stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("Timestamp") { continue }
            if let pidFilter, !line.contains(pidFilter) { continue }
            totalHUDLines += 1

            if line.contains("CompileShader") {
                totalCompiles += 1
                if line.contains("cached: 0") || line.contains("cached:0") {
                    uncachedCompiles += 1
                    if recentUncached.count < 20 {
                        recentUncached.append(line)
                    }
                } else {
                    cachedCompiles += 1
                }
            }
        }

        var result: [String: Any] = [
            "ok": true,
            "last": opts.last,
            "bundleId": targetBundleId ?? "",
            "matchedLogLines": totalHUDLines,
            "totalCompiles": totalCompiles,
            "uncachedCompiles": uncachedCompiles,
            "cachedCompiles": cachedCompiles,
            "recentUncached": recentUncached,
            "note": "Requires MTL_HUD_LOG_ENABLED=1 & MTL_HUD_LOG_SHADER_ENABLED=1 before first MTLCreateSystemDefaultDevice() to populate Metal HUD shader logs."
        ]
        if let targetPID {
            result["pid"] = Int(targetPID)
        }
        if let targetSandbox {
            result["sandbox"] = targetSandbox
        }
        CLIOutput.printJSON(result)
    }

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

    private static func isValidDurationToken(_ value: String) -> Bool {
        guard value.count >= 2, let unit = value.last, ["s", "m", "h", "d"].contains(unit) else {
            return false
        }
        let digits = value.dropLast()
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }
}
