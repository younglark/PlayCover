//
//  PlayDisplayProbe.swift
//  PlayTools
//
//  Read-only [PlayDisplay] samples. Does not change hook results, rotation, or plists.
//

import Foundation
import QuartzCore
import UIKit

@objc(PlayDisplayProbe)
public final class PlayDisplayProbe: NSObject {
    // A game layer/view tree can be deep. Stop rather than scan without a bound.
    // Raise these only if a real tree is cut off before any CAMetalLayer or Unity view.
    private static let maxWalkDepth = 16
    private static let maxWalkNodes = 200

    private static let lock = NSLock()
    private static let suppressKey = "PlayDisplayProbe.suppressHookLog"
    private static var lastLogAt: [String: CFAbsoluteTime] = [:]
    private static var didScheduleNotRequested = false
    private static var didLogFBSAbsent = false

    /// Snapshot reads go through the same hooks. Don't let that read consume sample A.
    private static var suppressHookLogOnThisThread: Bool {
        get { Thread.current.threadDictionary[suppressKey] as? Bool ?? false }
        set { Thread.current.threadDictionary[suppressKey] = newValue }
    }

    /// Called from `PTSwizzleLoader +load` after the existing matrix decides which IMPs to install.
    /// `loggedSizeHook` is true only when that matrix installed a logged size hook.
    @objc(noteHookMatrixWithLoggedSizeHook:)
    public static func noteHookMatrix(loggedSizeHook: Bool) {
        let settings = PlaySettings.shared
        let skipsFBSFrameBoundsSize = settings.settingsData.resolution == 0 && settings.inverseScreenValues
        if skipsFBSFrameBoundsSize {
            var shouldLog = false
            lock.lock()
            if !didLogFBSAbsent {
                didLogFBSAbsent = true
                shouldLog = true
            }
            lock.unlock()
            if shouldLog {
                // Those selectors are not installed. Do not wait for them.
                NSLog("%@", "[PlayDisplay] fbsHooks=absent" as NSString)
            }
        }
        // No logged size hook will run, so this is sample A for rotation=not-requested.
        if !loggedSizeHook {
            scheduleNotRequestedAfterSampleA()
        }
    }

    @objc public static func noteRectHook(_ name: String,
                                          receiver: String,
                                          incoming: CGRect,
                                          returned: CGRect) {
        note(selector: name,
             receiver: receiver,
             incoming: rectString(incoming),
             returned: rectString(returned))
    }

    @objc public static func noteSizeHook(_ name: String,
                                          receiver: String,
                                          incoming: CGSize,
                                          returned: CGSize) {
        note(selector: name,
             receiver: receiver,
             incoming: sizeString(incoming),
             returned: sizeString(returned))
    }

    static func noteRotationScheduled() {
        logSnapshot(marker: "rotation=scheduled")
    }

    static func noteRotationExpired() {
        NSLog("%@", "[PlayDisplay] rotation=expired-alert attempts=0" as NSString)
        logSnapshot(marker: "rotation=pre-rotation")
    }

    static func noteRotationDismissed() {
        logSnapshot(marker: "rotation=dismissed")
    }

    private static func note(selector: String, receiver: String, incoming: String, returned: String) {
        if suppressHookLogOnThisThread {
            return
        }
        let decision = shouldLog(selector: selector)
        if decision.log {
            let line = "[PlayDisplay] hook=\(selector) class=\(receiver) incoming=\(incoming) returned=\(returned)"
            NSLog("%@", line as NSString)
        }
        if decision.first {
            scheduleNotRequestedAfterSampleA()
        }
    }

    private static func shouldLog(selector: String) -> (log: Bool, first: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        let previous = lastLogAt[selector]
        let first = previous == nil
        let log = first || now - (previous ?? now) >= 1
        if log {
            lastLogAt[selector] = now
        }
        return (log, first)
    }

    /// Next main-queue turn after the first sample A. Not a timer.
    /// `displayRotation == 0` never enters `scheduleDisplayRotation`.
    private static func scheduleNotRequestedAfterSampleA() {
        guard PlaySettings.shared.displayRotation == 0 else { return }
        lock.lock()
        let already = didScheduleNotRequested
        if !already {
            didScheduleNotRequested = true
        }
        lock.unlock()
        guard !already else { return }
        DispatchQueue.main.async {
            logSnapshot(marker: "rotation=not-requested")
        }
    }

    private static func logSnapshot(marker: String) {
        let settings = PlaySettings.shared
        suppressHookLogOnThisThread = true
        defer { suppressHookLogOnThisThread = false }
        let screen = UIScreen.main
        var parts = [
            "[PlayDisplay] snapshot",
            marker,
            "resolution=\(settings.settingsData.resolution)",
            "displayRotation=\(settings.displayRotation)",
            "inverseScreenValues=\(settings.inverseScreenValues)",
            "windowFixMethod=\(settings.windowFixMethod)",
            "windowWidth=\(settings.windowSizeWidth)",
            "windowHeight=\(settings.windowSizeHeight)",
            "customScaler=\(settings.customScaler)",
            sceneGeometry(),
            "screenBounds=\(screenBoundsText(screen))",
            "nativeBounds=\(rectString(screen.nativeBounds))",
            "scale=\(screen.scale)",
            "nativeScale=\(screen.nativeScale)",
            "unity=\(unityText())",
            "drawableSize=\(drawableSizes())"
        ]
        if let host = hostFields() {
            parts.append(host)
        }
        NSLog("%@", parts.joined(separator: " ") as NSString)
    }

    /// Plugin surface only. AKInterface is optional and is not loaded during +load.
    private static func hostFields() -> String? {
        guard let plugin = AKInterface.shared else { return nil }
        let frame = plugin.windowFrame
        // `isFullscreen` force-unwraps `windows.first`. A zero frame is that empty case.
        let fullscreen = frame == .zero ? "unavailable" : (plugin.isFullscreen ? "true" : "false")
        let frameText = frame == .zero ? "unavailable" : rectString(frame)
        return "hostFrame=\(frameText) fullscreen=\(fullscreen) content=unavailable"
    }

    private static func sceneGeometry() -> String {
        guard let settings = sceneSettings() else {
            return "sceneFrame=unavailable sceneBounds=unavailable displayModeSize=unavailable"
        }
        let frame = rectText(settings, key: "frame") ?? "unavailable"
        let bounds = rectText(settings, key: "bounds") ?? "unavailable"
        return "sceneFrame=\(frame) sceneBounds=\(bounds) displayModeSize=\(displayModeSize(from: settings))"
    }

    private static func sceneSettings() -> NSObject? {
        let sceneKeys = ["_scene", "scene", "_fbsScene", "_FBSScene"]
        for scene in windowScenes() {
            for key in sceneKeys {
                guard let raw = object(scene, key: key) else { continue }
                if let settings = object(raw, key: "settings"), isSceneSettings(settings) {
                    return settings
                }
                if isSceneSettings(raw) {
                    return raw
                }
            }
        }
        return nil
    }

    private static func displayModeSize(from settings: NSObject) -> String {
        let directKeys = ["displayMode", "displayConfiguration"]
        for key in directKeys {
            guard let child = object(settings, key: key) else { continue }
            if isDisplayMode(child) {
                return sizeText(child, key: "size") ?? "unavailable"
            }
            let modeKeys = ["currentMode", "preferredMode", "displayMode", "mode"]
            for modeKey in modeKeys {
                guard let mode = object(child, key: modeKey), isDisplayMode(mode) else { continue }
                return sizeText(mode, key: "size") ?? "unavailable"
            }
        }
        return "unavailable"
    }

    private static func unityText() -> String {
        var hits: [String] = []
        var seen = 0
        var truncated = false
        func walk(_ view: UIView, depth: Int) {
            if seen >= maxWalkNodes {
                truncated = true
                return
            }
            seen += 1
            let name = NSStringFromClass(type(of: view))
            if name.range(of: "Unity", options: .caseInsensitive) != nil {
                hits.append("\(name) bounds=\(rectString(view.bounds))")
            }
            if depth >= maxWalkDepth {
                if !view.subviews.isEmpty {
                    truncated = true
                }
                return
            }
            for subview in view.subviews {
                walk(subview, depth: depth + 1)
            }
        }
        for window in windows() {
            walk(window, depth: 0)
        }
        if hits.isEmpty {
            // Presence only. Do not allocate a Unity object or call into it.
            let known = ["UnityView", "UnityAppController", "UnityDefaultViewController", "UnityFramework"]
            let loaded = known.compactMap { name in NSClassFromString(name) == nil ? nil : name }
            if loaded.isEmpty {
                return truncated ? "unavailable truncated=1" : "unavailable"
            }
            let classes = "unavailable classes=\(loaded.joined(separator: ","))"
            return truncated ? "\(classes) truncated=1" : classes
        }
        let body = hits.prefix(4).joined(separator: ";")
        return truncated ? "\(body) truncated=1" : body
    }

    private static func drawableSizes() -> String {
        var sizes: [String] = []
        var seen = 0
        var truncated = false
        func walk(_ layer: CALayer, depth: Int) {
            if seen >= maxWalkNodes {
                truncated = true
                return
            }
            seen += 1
            if let metal = layer as? CAMetalLayer {
                sizes.append(sizeString(metal.drawableSize))
            }
            if depth >= maxWalkDepth {
                if layer.sublayers?.isEmpty == false {
                    truncated = true
                }
                return
            }
            for sublayer in layer.sublayers ?? [] {
                walk(sublayer, depth: depth + 1)
            }
        }
        for window in windows() {
            walk(window.layer, depth: 0)
        }
        if sizes.isEmpty {
            return truncated ? "unavailable truncated=1" : "unavailable"
        }
        let body = sizes.prefix(8).joined(separator: ";")
        return truncated ? "\(body) truncated=1" : body
    }

    private static func windowScenes() -> [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }

    private static func windows() -> [UIWindow] {
        windowScenes().flatMap { $0.windows }
    }

    /// `hook_boundsResizable` caches `keyWindow` on its first call. After that swizzle,
    /// `hook_boundsResizable` on UIScreen is the original bounds IMP. Call that, not `bounds`.
    private static func screenBoundsText(_ screen: UIScreen) -> String {
        let swapped = NSSelectorFromString("hook_boundsResizable")
        var current: AnyClass? = object_getClass(screen)
        while let cls = current, NSStringFromClass(cls) != "NSObject" {
            if definesSelector(cls, swapped) {
                return rectText(screen, key: "hook_boundsResizable") ?? "unavailable"
            }
            current = class_getSuperclass(cls)
        }
        return rectString(screen.bounds)
    }

    private static func definesSelector(_ cls: AnyClass, _ selector: Selector) -> Bool {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return false }
        defer { free(methods) }
        for index in 0..<Int(count) where method_getName(methods[index]) == selector {
            return true
        }
        return false
    }

    private static func isSceneSettings(_ object: NSObject) -> Bool {
        inheritsClass(object, named: "FBSSceneSettings")
    }

    private static func isDisplayMode(_ object: NSObject) -> Bool {
        inheritsClass(object, named: "FBSDisplayMode")
    }

    /// Leaf names such as UIMutableApplicationSceneSettings do not contain the base name.
    private static func inheritsClass(_ object: NSObject, named name: String) -> Bool {
        var current: AnyClass? = object_getClass(object)
        while let cls = current {
            if NSStringFromClass(cls) == name {
                return true
            }
            current = class_getSuperclass(cls)
        }
        return false
    }

    private static func rectString(_ rect: CGRect) -> String {
        NSCoder.string(for: rect)
    }

    private static func sizeString(_ size: CGSize) -> String {
        NSCoder.string(for: size)
    }

    private static func rectText(_ object: NSObject, key: String) -> String? {
        guard let value = invoke(object, key: key) as? NSValue else { return nil }
        let type = String(cString: value.objCType)
        guard type.contains("CGRect") else { return nil }
        return rectString(value.cgRectValue)
    }

    private static func sizeText(_ object: NSObject, key: String) -> String? {
        guard let value = invoke(object, key: key) as? NSValue else { return nil }
        let type = String(cString: value.objCType)
        // A CGRect encoding contains the substring CGSize. Only accept a real CGSize.
        guard type.contains("CGSize"), !type.contains("CGRect") else { return nil }
        return sizeString(value.cgSizeValue)
    }

    private static func object(_ object: NSObject, key: String) -> NSObject? {
        invoke(object, key: key) as? NSObject
    }

    private static func invoke(_ object: NSObject, key: String) -> AnyObject? {
        var ok: Int32 = 0
        let pointer = key.withCString { playDisplayInvokeGetter(object, $0, &ok) }
        guard ok != 0, let pointer else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    }
}

@_silgen_name("PlayDisplayInvokeGetter")
private func playDisplayInvokeGetter(
    _ object: AnyObject,
    _ key: UnsafePointer<CChar>,
    _ ok: UnsafeMutablePointer<Int32>
) -> UnsafeRawPointer?
