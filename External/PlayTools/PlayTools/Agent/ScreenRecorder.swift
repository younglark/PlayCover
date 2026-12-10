//
//  ScreenRecorder.swift
//  PlayTools
//

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import QuartzCore
import UIKit

enum AgentPaths {
    static var userHome: String {
        if let pw = getpwuid(getuid()), let home = pw.pointee.pw_dir {
            return String(cString: home)
        }
        return NSHomeDirectory()
    }

    static var agentRoot: URL {
        URL(fileURLWithPath: userHome, isDirectory: true)
            .appendingPathComponent("Library/Containers/io.playcover.PlayCover/Agent", isDirectory: true)
    }

    static var sessionsDir: URL {
        agentRoot.appendingPathComponent("sessions", isDirectory: true)
    }

    static var capturesDir: URL {
        let bid = Bundle.main.bundleIdentifier ?? "unknown"
        return agentRoot
            .appendingPathComponent("captures", isDirectory: true)
            .appendingPathComponent(bid, isDirectory: true)
    }

    static func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

final class ScreenRecorder: NSObject {
    static let shared = ScreenRecorder()

    private let recorderQueue = DispatchQueue(label: "io.playcover.agent.recorder", qos: .userInitiated)
    private let stateLock = NSLock()

    // Pending single-frame screenshot waiters
    private var screenshotWaiters: [(id: UUID, handler: (CVPixelBuffer, Int, Int) -> Void)] = []

    // Recording session state (protected by recorderQueue)
    private var isRecording = false
    private var recordingId = ""
    private var outputURL: URL?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var targetFPS: Int = 30
    private var maxDuration: Double = 300
    private var startedAtISO = ""
    private var startTimestamp: CFTimeInterval = 0
    private var lastPTS: CMTime = .invalid
    private var framesWritten: Int = 0
    private var droppedFrames: Int = 0
    private var videoWidth: Int = 0
    private var videoHeight: Int = 0
    private var sourceWidth: Int = 0
    private var sourceHeight: Int = 0
    private var activeSource: String = "metal"
    private var lastError: String?
    private var watchdogTimer: DispatchSourceTimer?
    private var displayLink: CADisplayLink?
    private var isOccluded = false
    private var occlusionSubscribed = false
    private var bgObserver: NSObjectProtocol?

    private override init() {
        super.init()
        installMetalCallback()
    }

    private func installMetalCallback() {
        MetalCaptureHook.setFrameCallback { [weak self] pixelBuffer, timestamp, width, height, _ in
            self?.handleMetalFrame(pixelBuffer: pixelBuffer,
                                   timestamp: timestamp,
                                   width: Int(width),
                                   height: Int(height))
        }
    }

    private func ensureLifecycleObservers() {
        stateLock.lock()
        let already = occlusionSubscribed
        occlusionSubscribed = true
        stateLock.unlock()
        if already { return }

        AKInterface.shared?.observeHostWindowOcclusion? { [weak self] occluded in
            guard let self else { return }
            self.recorderQueue.async {
                self.isOccluded = occluded
            }
        }

        bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.stopRecordingIfNeeded()
        }
    }

    // MARK: - Frame Delivery

    private func handleMetalFrame(pixelBuffer: CVPixelBuffer,
                                  timestamp: CFTimeInterval,
                                  width: Int,
                                  height: Int) {
        var waitersToNotify: [(id: UUID, handler: (CVPixelBuffer, Int, Int) -> Void)] = []
        stateLock.lock()
        if !screenshotWaiters.isEmpty {
            waitersToNotify = screenshotWaiters
            screenshotWaiters.removeAll()
        }
        stateLock.unlock()

        for waiter in waitersToNotify {
            waiter.handler(pixelBuffer, width, height)
        }

        let retained = Unmanaged.passRetained(pixelBuffer)
        recorderQueue.async { [weak self] in
            defer { retained.release() }
            guard let self, self.isRecording else { return }
            if let link = self.displayLink {
                self.displayLink = nil
                DispatchQueue.main.async {
                    link.invalidate()
                }
            }
            self.activeSource = "metal"
            self.appendPixelBuffer(retained.takeUnretainedValue(),
                                   timestamp: timestamp,
                                   width: width,
                                   height: height)
        }
    }

    // MARK: - Screenshot

    func captureScreenshot(source: String = "auto") -> [String: Any] {
        let normalizedSource = source.lowercased()
        guard ["auto", "metal", "uikit"].contains(normalizedSource) else {
            return [
                "ok": false,
                "error": "invalid_source",
                "message": "Unsupported source '\(source)'. Expected auto, metal, or uikit."
            ]
        }

        AgentPaths.ensureDirectory(AgentPaths.capturesDir)
        let filename = Self.makeTimestampName() + ".png"
        let outURL = AgentPaths.capturesDir.appendingPathComponent(filename)

        let alertUp = Self.isUIAlertPresented()
        let hasRecentMetal = MetalCaptureHook.hasRecentMetalFrame(0.5)

        if normalizedSource == "uikit" || (normalizedSource == "auto" && (alertUp || !hasRecentMetal)) {
            return captureViaUIKit(to: outURL, sourceLabel: "uikit")
        }

        let sem = DispatchSemaphore(value: 0)
        let waiterId = UUID()
        var capturedBuffer: CVPixelBuffer?
        var capturedWidth = 0
        var capturedHeight = 0

        stateLock.lock()
        screenshotWaiters.append((id: waiterId, handler: { pb, w, h in
            capturedBuffer = pb
            capturedWidth = w
            capturedHeight = h
            sem.signal()
        }))
        stateLock.unlock()

        MetalCaptureHook.requestSingleFrame()
        let waitResult = sem.wait(timeout: .now() + 0.9)
        if waitResult != .success {
            stateLock.lock()
            screenshotWaiters.removeAll { $0.id == waiterId }
            stateLock.unlock()
        }

        if waitResult == .success, let pb = capturedBuffer {
            let result = Self.writePixelBufferAsPNG(pb, to: outURL)
            if result.ok {
                var payload: [String: Any] = [
                    "ok": true,
                    "path": outURL.path,
                    "bytes": result.bytes,
                    "width": capturedWidth,
                    "height": capturedHeight,
                    "source": "metal",
                    "bundleId": Bundle.main.bundleIdentifier ?? "",
                    "pid": Int(ProcessInfo.processInfo.processIdentifier)
                ]
                if let luma = result.avgLuma {
                    payload["avgLuma"] = luma
                }
                return payload
            }
            if normalizedSource == "metal" {
                return [
                    "ok": false,
                    "error": "png_encode_failed",
                    "message": "Failed to encode Metal pixel buffer to PNG."
                ]
            }
        }

        if normalizedSource == "metal" {
            return [
                "ok": false,
                "error": "metal_frame_timeout",
                "message": "Timed out waiting for a Metal frame."
            ]
        }

        return captureViaUIKit(to: outURL, sourceLabel: "uikit_fallback")
    }

    private func captureViaUIKit(to outURL: URL, sourceLabel: String) -> [String: Any] {
        var resultDict: [String: Any] = [
            "ok": false,
            "error": "uikit_capture_failed",
            "message": "Failed to capture UIKit key window."
        ]

        let work = {
            guard let capture = ScreenCaptureProbe.captureBest(),
                  let data = capture.image.pngData() else {
                return
            }
            do {
                try data.write(to: outURL, options: .atomic)
                let pixelW = Int(capture.image.size.width * capture.image.scale)
                let pixelH = Int(capture.image.size.height * capture.image.scale)
                var payload: [String: Any] = [
                    "ok": true,
                    "path": outURL.path,
                    "bytes": data.count,
                    "width": pixelW,
                    "height": pixelH,
                    "source": sourceLabel,
                    "bundleId": Bundle.main.bundleIdentifier ?? "",
                    "pid": Int(ProcessInfo.processInfo.processIdentifier)
                ]
                if let luma = capture.meta["avgLuma"] as? Double {
                    payload["avgLuma"] = luma
                }
                resultDict = payload
            } catch {
                resultDict = [
                    "ok": false,
                    "error": "write_failed",
                    "message": error.localizedDescription
                ]
            }
        }

        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
        return resultDict
    }

    // MARK: - Video Recording

    func startRecording(fps requestedFPS: Int = 30, maxDuration requestedMax: Double = 300) -> [String: Any] {
        ensureLifecycleObservers()

        let clampedFPS = max(1, min(60, requestedFPS))
        let clampedMax = max(1.0, min(3600.0, requestedMax))
        var response: [String: Any] = [:]

        recorderQueue.sync {
            if isRecording {
                response = [
                    "ok": false,
                    "error": "recording_already_active",
                    "message": "A recording is already active.",
                    "recordingId": recordingId,
                    "path": outputURL?.path ?? ""
                ]
                return
            }

            AgentPaths.ensureDirectory(AgentPaths.capturesDir)
            let id = Self.makeTimestampName()
            let url = AgentPaths.capturesDir.appendingPathComponent("\(id).mp4")
            try? FileManager.default.removeItem(at: url)

            self.recordingId = id
            self.outputURL = url
            self.writer = nil
            self.videoInput = nil
            self.adaptor = nil
            self.targetFPS = clampedFPS
            self.maxDuration = clampedMax
            self.startedAtISO = ISO8601DateFormatter().string(from: Date())
            self.startTimestamp = 0
            self.lastPTS = .invalid
            self.framesWritten = 0
            self.droppedFrames = 0
            self.videoWidth = 0
            self.videoHeight = 0
            self.sourceWidth = 0
            self.sourceHeight = 0
            self.lastError = nil
            self.activeSource = MetalCaptureHook.hasRecentMetalFrame(0.5) ? "metal" : "uikit"
            self.isRecording = true

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + clampedMax)
            timer.setEventHandler { [weak self] in
                self?.stopRecordingIfNeeded()
            }
            timer.resume()
            self.watchdogTimer = timer

            MetalCaptureHook.setRecordingActive(true, targetFPS: Double(clampedFPS))

            if self.activeSource == "uikit" {
                let fallbackFPS = min(clampedFPS, 15)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let link = CADisplayLink(target: self, selector: #selector(self.handleUIKitDisplayLink(_:)))
                    if #available(iOS 15.0, *) {
                        let rate = Float(fallbackFPS)
                        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
                    } else {
                        link.preferredFramesPerSecond = fallbackFPS
                    }
                    link.add(to: .main, forMode: .common)
                    self.recorderQueue.async {
                        if self.isRecording && self.activeSource == "uikit" {
                            self.displayLink = link
                        } else {
                            DispatchQueue.main.async { link.invalidate() }
                        }
                    }
                }
            }

            response = [
                "ok": true,
                "recordingId": id,
                "path": url.path,
                "fps": clampedFPS,
                "maxDuration": clampedMax,
                "startedAt": self.startedAtISO,
                "source": self.activeSource,
                "bundleId": Bundle.main.bundleIdentifier ?? "",
                "pid": Int(ProcessInfo.processInfo.processIdentifier)
            ]
        }

        return response
    }

    func recordingStatus() -> [String: Any] {
        var response: [String: Any] = [:]
        recorderQueue.sync {
            let elapsed: Double
            if isRecording && startTimestamp > 0 {
                elapsed = max(0, CACurrentMediaTime() - startTimestamp)
            } else {
                elapsed = 0
            }
            response = [
                "ok": true,
                "recording": isRecording,
                "recordingId": recordingId,
                "path": outputURL?.path ?? "",
                "elapsed": (elapsed * 1000).rounded() / 1000,
                "frames": framesWritten,
                "droppedFrames": droppedFrames,
                "width": videoWidth,
                "height": videoHeight,
                "fps": targetFPS,
                "source": activeSource,
                "isOccluded": isOccluded,
                "bundleId": Bundle.main.bundleIdentifier ?? "",
                "pid": Int(ProcessInfo.processInfo.processIdentifier)
            ]
            if let err = lastError {
                response["lastError"] = err
            }
        }
        return response
    }

    func stopRecordingIfNeeded() {
        var shouldStop = false
        recorderQueue.sync {
            shouldStop = isRecording
        }
        if shouldStop {
            _ = stopRecording()
        }
    }

    func stopRecording() -> [String: Any] {
        var activeWriter: AVAssetWriter?
        var activeInput: AVAssetWriterInput?
        var outURL: URL?
        var id = ""
        var frames = 0
        var dropped = 0
        var w = 0
        var h = 0
        var fps = 30
        var src = "metal"
        var errMsg: String?
        var duration = 0.0

        recorderQueue.sync {
            guard isRecording else {
                errMsg = "no_active_recording"
                return
            }

            isRecording = false
            MetalCaptureHook.setRecordingActive(false, targetFPS: 0)
            watchdogTimer?.cancel()
            watchdogTimer = nil

            let link = displayLink
            displayLink = nil
            if let link {
                if Thread.isMainThread {
                    link.invalidate()
                } else {
                    DispatchQueue.main.async { link.invalidate() }
                }
            }

            activeWriter = writer
            activeInput = videoInput
            outURL = outputURL
            id = recordingId
            frames = framesWritten
            dropped = droppedFrames
            w = videoWidth
            h = videoHeight
            fps = targetFPS
            src = activeSource
            errMsg = lastError

            if startTimestamp > 0 {
                if lastPTS.isValid {
                    duration = CMTimeGetSeconds(lastPTS)
                } else {
                    duration = max(0, CACurrentMediaTime() - startTimestamp)
                }
            }

            writer = nil
            videoInput = nil
            adaptor = nil
        }

        if errMsg == "no_active_recording" {
            return [
                "ok": false,
                "error": "no_active_recording",
                "message": "No active recording session."
            ]
        }

        guard let activeWriter, let activeInput, let outURL else {
            return [
                "ok": false,
                "error": "no_frames_recorded",
                "message": errMsg ?? "Recording stopped before any frame was captured.",
                "recordingId": id,
                "frames": frames,
                "droppedFrames": dropped
            ]
        }

        if activeWriter.status == .writing {
            activeInput.markAsFinished()
            let sem = DispatchSemaphore(value: 0)
            activeWriter.finishWriting {
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10.0)
        }

        if activeWriter.status != .completed {
            let reason = activeWriter.error?.localizedDescription ?? errMsg ?? "AVAssetWriter failed to finalize."
            return [
                "ok": false,
                "error": "writer_finalize_failed",
                "message": reason,
                "recordingId": id,
                "path": outURL.path,
                "frames": frames,
                "droppedFrames": dropped
            ]
        }

        let bytes = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0
        guard bytes > 0 else {
            return [
                "ok": false,
                "error": "empty_recording",
                "message": "Finalized MP4 file is empty.",
                "recordingId": id,
                "path": outURL.path
            ]
        }

        return [
            "ok": true,
            "recordingId": id,
            "path": outURL.path,
            "bytes": bytes,
            "duration": (duration * 1000).rounded() / 1000,
            "frames": frames,
            "droppedFrames": dropped,
            "width": w,
            "height": h,
            "fps": fps,
            "hasAudio": false,
            "source": src,
            "bundleId": Bundle.main.bundleIdentifier ?? "",
            "pid": Int(ProcessInfo.processInfo.processIdentifier)
        ]
    }

    // MARK: - Writer Helpers (recorderQueue)

    @objc private func handleUIKitDisplayLink(_ link: CADisplayLink) {
        let ts = link.timestamp
        guard let capture = ScreenCaptureProbe.captureBest(),
              let cgImage = capture.image.cgImage else {
            return
        }
        let w = cgImage.width
        let h = cgImage.height
        guard let pb = Self.pixelBuffer(from: cgImage, width: w, height: h) else { return }
        let retained = Unmanaged.passRetained(pb)
        recorderQueue.async { [weak self] in
            defer { retained.release() }
            guard let self, self.isRecording, self.activeSource == "uikit" else { return }
            self.appendPixelBuffer(retained.takeUnretainedValue(), timestamp: ts, width: w, height: h)
        }
    }

    private func appendPixelBuffer(_ pixelBuffer: CVPixelBuffer,
                                   timestamp: CFTimeInterval,
                                   width: Int,
                                   height: Int) {
        if writer == nil {
            guard setupWriter(width: width, height: height, startTimestamp: timestamp) else {
                return
            }
        }

        if width != sourceWidth || height != sourceHeight {
            droppedFrames += 1
            lastError = "frame_dimension_mismatch"
            return
        }

        guard let writer, let videoInput, let adaptor else { return }

        if writer.status == .failed {
            lastError = writer.error?.localizedDescription ?? "AVAssetWriter entered failed state."
            return
        }

        guard videoInput.isReadyForMoreMediaData else {
            droppedFrames += 1
            return
        }

        let elapsed = max(0.0, timestamp - startTimestamp)
        var pts = CMTime(seconds: elapsed, preferredTimescale: 600)
        if lastPTS.isValid && pts <= lastPTS {
            pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 600))
        }

        if adaptor.append(pixelBuffer, withPresentationTime: pts) {
            lastPTS = pts
            framesWritten += 1
        } else {
            droppedFrames += 1
            if writer.status == .failed {
                lastError = writer.error?.localizedDescription ?? "Failed to append pixel buffer."
            }
        }
    }

    private func setupWriter(width: Int, height: Int, startTimestamp ts: CFTimeInterval) -> Bool {
        guard let outURL = outputURL else { return false }
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)

        do {
            let w = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
            let rawBitrate = Int(Double(evenW * evenH * targetFPS) * 0.14)
            let bitrate = max(2_000_000, min(20_000_000, rawBitrate))

            var videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: evenW,
                AVVideoHeightKey: evenH,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoAllowFrameReorderingKey: false
                ]
            ]
            if evenW != width || evenH != height {
                videoSettings[AVVideoScalingModeKey] = AVVideoScalingModeResizeAspectFill
            }

            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = true

            let sourceAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: sourceAttrs
            )

            guard w.canAdd(input) else {
                lastError = "AVAssetWriter cannot add video input."
                return false
            }
            w.add(input)

            guard w.startWriting() else {
                lastError = w.error?.localizedDescription ?? "AVAssetWriter failed to start writing."
                return false
            }
            w.startSession(atSourceTime: .zero)

            self.writer = w
            self.videoInput = input
            self.adaptor = adaptor
            self.videoWidth = evenW
            self.videoHeight = evenH
            self.sourceWidth = width
            self.sourceHeight = height
            self.startTimestamp = ts
            self.lastPTS = .invalid
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Utilities

    private static func makeTimestampName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: Date())
    }

    private static func isUIAlertPresented() -> Bool {
        let check = { () -> Bool in
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows where !window.isHidden {
                    var vc: UIViewController? = window.rootViewController
                    while let current = vc {
                        if current is UIAlertController {
                            return true
                        }
                        vc = current.presentedViewController
                    }
                }
            }
            return false
        }
        if Thread.isMainThread {
            return check()
        }
        return DispatchQueue.main.sync(execute: check)
    }

    private static func writePixelBufferAsPNG(_ pixelBuffer: CVPixelBuffer,
                                              to url: URL) -> (ok: Bool, bytes: Int, avgLuma: Double?) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return (false, 0, nil)
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else {
            return (false, 0, nil)
        }

        let avgLuma = sampleBGRALuma(base: base, width: width, height: height, bytesPerRow: bytesPerRow)

        let totalBytes = bytesPerRow * height
        guard let provider = CGDataProvider(dataInfo: nil,
                                            data: base,
                                            size: totalBytes,
                                            releaseData: { _, _, _ in }) else {
            return (false, 0, avgLuma)
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let cgImage = CGImage(width: width,
                                    height: height,
                                    bitsPerComponent: 8,
                                    bitsPerPixel: 32,
                                    bytesPerRow: bytesPerRow,
                                    space: colorSpace,
                                    bitmapInfo: bitmapInfo,
                                    provider: provider,
                                    decode: nil,
                                    shouldInterpolate: false,
                                    intent: .defaultIntent) else {
            return (false, 0, avgLuma)
        }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return (false, 0, avgLuma)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return (false, 0, avgLuma)
        }

        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return (bytes > 0, bytes, avgLuma)
    }

    private static func sampleBGRALuma(base: UnsafeRawPointer,
                                       width: Int,
                                       height: Int,
                                       bytesPerRow: Int) -> Double {
        let cols = min(width, 64)
        let rows = min(height, 64)
        guard cols > 0, rows > 0 else { return 0 }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        for row in 0..<rows {
            let y = (row * height) / rows
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            for col in 0..<cols {
                let x = (col * width) / cols
                let offset = x * 4
                let b = Double(rowPtr[offset])
                let g = Double(rowPtr[offset + 1])
                let r = Double(rowPtr[offset + 2])
                sum += (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
            }
        }
        return sum / Double(cols * rows)
    }

    private static func pixelBuffer(from cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault,
                                         width,
                                         height,
                                         kCVPixelFormatType_32BGRA,
                                         attrs as CFDictionary,
                                         &pb)
        guard status == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let ctx = CGContext(data: base,
                                  width: width,
                                  height: height,
                                  bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                  space: colorSpace,
                                  bitmapInfo: bitmapInfo.rawValue) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }
}
