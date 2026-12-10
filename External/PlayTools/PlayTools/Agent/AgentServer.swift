//
//  AgentServer.swift
//  PlayTools
//

import Foundation
import Network
import UIKit

final class AgentServer {
    static let shared = AgentServer()

    private let listenerQueue = DispatchQueue(label: "io.playcover.agent.server", qos: .userInitiated)
    private let requestQueue = DispatchQueue(label: "io.playcover.agent.requests",
                                             qos: .userInitiated,
                                             attributes: .concurrent)
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var port: UInt16 = 0
    private var sessionFileURL: URL?
    private var startedAtISO = ""

    private init() {}

    func start() {
        stateLock.lock()
        if listener != nil {
            stateLock.unlock()
            return
        }
        startedAtISO = ISO8601DateFormatter().string(from: Date())
        stateLock.unlock()

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let nwListener = try NWListener(using: params)

            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let assignedPort = nwListener.port?.rawValue {
                        self.stateLock.lock()
                        self.port = assignedPort
                        self.stateLock.unlock()
                        self.writeSessionFile(port: assignedPort)
                        NSLog("[PlayTools/AgentServer] Listening on 127.0.0.1:%u", assignedPort)
                    }
                case .failed(let error):
                    NSLog("[PlayTools/AgentServer] Listener failed: %@", error.localizedDescription)
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            stateLock.lock()
            self.listener = nwListener
            stateLock.unlock()

            nwListener.start(queue: listenerQueue)
        } catch {
            NSLog("[PlayTools/AgentServer] Failed to create NWListener: %@", error.localizedDescription)
        }
    }

    func stop() {
        stateLock.lock()
        let currentListener = listener
        listener = nil
        port = 0
        let url = sessionFileURL
        sessionFileURL = nil
        stateLock.unlock()

        currentListener?.cancel()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Session Registration

    private func writeSessionFile(port: UInt16) {
        AgentPaths.ensureDirectory(AgentPaths.sessionsDir)
        let pid = Int(ProcessInfo.processInfo.processIdentifier)
        let fileURL = AgentPaths.sessionsDir.appendingPathComponent("\(pid).json")

        let info = Bundle.main.infoDictionary
        let sandboxCtx = PlaySandboxContext.shared
        let bid = sandboxCtx.originalBundleId
        let appName = (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? (bid.isEmpty ? "PlayCoverApp" : bid)

        var payload: [String: Any] = [
            "pid": pid,
            "bundleId": bid,
            "runtimeBundleId": sandboxCtx.runtimeBundleId,
            "appName": appName,
            "port": Int(port),
            "startedAt": startedAtISO
        ]
        if sandboxCtx.isSandbox, let sandbox = sandboxCtx.sandboxName {
            payload["sandbox"] = sandbox
            if let sandboxRoot = sandboxCtx.sandboxRoot {
                payload["sandboxRoot"] = sandboxRoot
            }
            if let launchId = sandboxCtx.launchId {
                payload["launchId"] = launchId
            }
        }

        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: fileURL, options: .atomic)
            stateLock.lock()
            sessionFileURL = fileURL
            stateLock.unlock()
        }
    }

    // MARK: - HTTP/1.1 Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: listenerQueue)
        let timeoutWork = DispatchWorkItem { [weak connection] in
            connection?.cancel()
        }
        listenerQueue.asyncAfter(deadline: .now() + 10.0, execute: timeoutWork)
        receiveRequest(on: connection, buffer: Data(), timeoutWork: timeoutWork)
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data, timeoutWork: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeoutWork.cancel()
                connection.cancel()
                return
            }
            if let error {
                timeoutWork.cancel()
                NSLog("[PlayTools/AgentServer] Receive error: %@", error.localizedDescription)
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            switch self.tryParseHTTPRequest(from: accumulated) {
            case .ready(let parsed):
                timeoutWork.cancel()
                self.requestQueue.async {
                    let (statusCode, responseBody) = self.route(method: parsed.method,
                                                                path: parsed.path,
                                                                query: parsed.query,
                                                                body: parsed.body)
                    self.sendHTTPResponse(connection: connection, statusCode: statusCode, json: responseBody)
                }
                return

            case .invalidJSON:
                timeoutWork.cancel()
                self.sendHTTPResponse(
                    connection: connection,
                    statusCode: 400,
                    json: ["ok": false, "error": "invalid_json", "message": "Request body is not valid JSON."]
                )
                return

            case .incomplete:
                break
            }

            if isComplete || accumulated.count > 1_048_576 {
                timeoutWork.cancel()
                self.sendHTTPResponse(
                    connection: connection,
                    statusCode: 400,
                    json: ["ok": false, "error": "bad_request", "message": "Incomplete or oversized HTTP request."]
                )
                return
            }

            self.receiveRequest(on: connection, buffer: accumulated, timeoutWork: timeoutWork)
        }
    }

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let body: [String: Any]
    }

    private enum ParseResult {
        case incomplete
        case invalidJSON
        case ready(ParsedHTTPRequest)
    }

    private func tryParseHTTPRequest(from data: Data) -> ParseResult {
        guard let separatorRange = data.range(of: Data("\r\n\r\n".utf8)) else {
            return .incomplete
        }

        let headerData = data[..<separatorRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return .incomplete
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .incomplete }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return .incomplete }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var contentLength = 0
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 && kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                contentLength = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }

        let bodyStart = separatorRange.upperBound
        let availableBodyCount = data.count - bodyStart
        if availableBodyCount < contentLength {
            return .incomplete
        }

        var bodyDict: [String: Any] = [:]
        if contentLength > 0 {
            let bodySlice = data[bodyStart..<(bodyStart + contentLength)]
            let trimmed = String(data: bodySlice, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                guard let parsed = try? JSONSerialization.jsonObject(with: bodySlice) as? [String: Any] else {
                    return .invalidJSON
                }
                bodyDict = parsed
            }
        }

        var path = rawTarget
        var query: [String: String] = [:]
        if let components = URLComponents(string: "http://localhost" + rawTarget) {
            path = components.path
            for item in components.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
        }

        return .ready(ParsedHTTPRequest(method: method, path: path, query: query, body: bodyDict))
    }

    private func sendHTTPResponse(connection: NWConnection, statusCode: Int, json: [String: Any]) {
        let reason: String
        switch statusCode {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 412: reason = "Precondition Failed"
        case 504: reason = "Gateway Timeout"
        default: reason = "Internal Server Error"
        }

        let bodyData = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
            ?? Data("{\"ok\":false,\"error\":\"serialization_failed\"}".utf8)

        var header = "HTTP/1.1 \(statusCode) \(reason)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(bodyData.count)\r\n"
        header += "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        payload.append(bodyData)

        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Routes

    private func route(method: String,
                       path: String,
                       query: [String: String],
                       body: [String: Any]) -> (Int, [String: Any]) {
        switch (method, path) {
        case ("GET", "/v1/health"):
            return (200, buildHealthPayload())

        case ("GET", "/v1/window"):
            return (200, buildWindowPayload())

        case ("GET", "/v1/metrics/render"):
            let windowSec = Double(query["window"] ?? "") ?? 0.0
            return (200, MetalPerfHook.metricsSnapshot(withWindowSeconds: windowSec))

        case ("POST", "/v1/metrics/reset"):
            return (200, MetalPerfHook.resetMetrics())

        case ("GET", "/v1/gputrace/status"):
            return (200, MetalGPUTRaceCapture.statusDictionary())

        case ("POST", "/v1/gputrace/capture"):
            let frames = (body["frames"] as? Int) ?? Int(query["frames"] ?? "") ?? 1
            let timeoutSec = (body["timeout"] as? Double)
                ?? (body["timeout"] as? Int).map(Double.init)
                ?? Double(query["timeout"] ?? "")
                ?? 10.0
            let res = MetalGPUTRaceCapture.captureFrames(UInt(max(1, frames)), timeoutSeconds: timeoutSec)
            let ok = (res["ok"] as? Bool == true)
            let errCode = res["error"] as? String ?? ""
            let code: Int
            if ok {
                code = 200
            } else if errCode == "gputrace_already_active" {
                code = 409
            } else if errCode == "gputrace_not_enabled" {
                code = 412
            } else if errCode == "gputrace_timeout" {
                code = 504
            } else {
                code = 500
            }
            return (code, res)

        case ("POST", "/v1/screenshot"):
            let source = (body["source"] as? String) ?? query["source"] ?? "auto"
            let res = ScreenRecorder.shared.captureScreenshot(source: source)
            let code = (res["ok"] as? Bool == true) ? 200 : 500
            return (code, res)

        case ("POST", "/v1/record/start"):
            let fps = (body["fps"] as? Int) ?? Int(query["fps"] ?? "") ?? 30
            let maxDur = (body["maxDuration"] as? Double)
                ?? (body["maxDuration"] as? Int).map(Double.init)
                ?? Double(query["maxDuration"] ?? "")
                ?? 300.0
            let res = ScreenRecorder.shared.startRecording(fps: fps, maxDuration: maxDur)
            let ok = (res["ok"] as? Bool == true)
            let code = ok ? 200 : ((res["error"] as? String == "recording_already_active") ? 409 : 500)
            return (code, res)

        case ("GET", "/v1/record/status"):
            return (200, ScreenRecorder.shared.recordingStatus())

        case ("POST", "/v1/record/stop"):
            let res = ScreenRecorder.shared.stopRecording()
            let ok = (res["ok"] as? Bool == true)
            let code = ok ? 200 : ((res["error"] as? String == "no_active_recording") ? 409 : 500)
            return (code, res)

        default:
            return (404, [
                "ok": false,
                "error": "not_found",
                "message": "Unknown route \(method) \(path)"
            ])
        }
    }

    private func buildHealthPayload() -> [String: Any] {
        stateLock.lock()
        let activePort = Int(port)
        let started = startedAtISO
        stateLock.unlock()

        let info = Bundle.main.infoDictionary
        let sandboxCtx = PlaySandboxContext.shared
        let bid = sandboxCtx.originalBundleId
        let appName = (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? (bid.isEmpty ? "PlayCoverApp" : bid)

        let recStatus = ScreenRecorder.shared.recordingStatus()
        let metalStatus = MetalCaptureHook.statusDictionary()

        var payload: [String: Any] = [
            "ok": true,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "bundleId": bid,
            "runtimeBundleId": sandboxCtx.runtimeBundleId,
            "appName": appName,
            "port": activePort,
            "startedAt": started,
            "isRecording": recStatus["recording"] as? Bool ?? false,
            "metal": metalStatus
        ]
        if sandboxCtx.isSandbox, let sandbox = sandboxCtx.sandboxName {
            payload["sandbox"] = sandbox
            if let sandboxRoot = sandboxCtx.sandboxRoot {
                payload["sandboxRoot"] = sandboxRoot
            }
            if let launchId = sandboxCtx.launchId {
                payload["launchId"] = launchId
            }
        }
        return payload
    }

    private func buildWindowPayload() -> [String: Any] {
        let hostInfo = AKInterface.shared?.hostWindowInfo?() ?? [:]
        let sandboxCtx = PlaySandboxContext.shared
        let logicalSize: [String: Double] = [
            "width": Double(PlaySettings.shared.panelWidth),
            "height": Double(PlaySettings.shared.panelHeight),
            "scale": Double(PlaySettings.shared.panelScale)
        ]

        var payload: [String: Any] = [
            "ok": true,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "bundleId": sandboxCtx.originalBundleId,
            "runtimeBundleId": sandboxCtx.runtimeBundleId,
            "logicalSize": logicalSize,
            "metal": MetalCaptureHook.statusDictionary()
        ]
        if sandboxCtx.isSandbox, let sandbox = sandboxCtx.sandboxName {
            payload["sandbox"] = sandbox
        }
        for (k, v) in hostInfo {
            payload[k] = v
        }
        return payload
    }
}
