//
//  MacPlugin.swift
//  AKInterface
//
//  Created by Isaac Marovitz on 13/09/2022.
//

import AppKit
import CoreGraphics
import Foundation

// Add a lightweight struct so we can decode only the flag we care about
private struct AKAppSettingsData: Codable {
    var hideTitleBar: Bool?
    var floatingWindow: Bool?
}

class AKPlugin: NSObject, Plugin {
    private var onScreenshotRequested: (() -> Void)?
    private weak var registeredHostWindow: NSWindow?
    private var registeredLogicalWidth: CGFloat = 0
    private var registeredLogicalHeight: CGFloat = 0
    private let fittedWindows = NSHashTable<NSWindow>.weakObjects()
    private var occlusionHandlers: [(Bool) -> Void] = []

    required override init() {
        super.init()
        if let window = NSApplication.shared.windows.first {
            window.styleMask.insert([.resizable])
            window.collectionBehavior = [.fullScreenPrimary, .managed, .participatesInCycle]
            window.isMovable = true
            window.isMovableByWindowBackground = true

            if self.hideTitleBarSetting == true {
                window.styleMask.insert([.fullSizeContentView])
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.toolbar = nil
                window.title = ""
            }

            if self.floatingWindowSetting == true {
                window.level = .floating
            }

            self.attachScreenshotAccessoryIfNeeded(to: window)

            NSWindow.allowsAutomaticWindowTabbing = true
        }

        // Apply the same appearance rules to any subsequent windows that may be created
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main) { notif in
                guard let win = notif.object as? NSWindow else { return }
                win.styleMask.insert([.resizable])

                if self.hideTitleBarSetting == true {
                    win.styleMask.insert([.fullSizeContentView])
                    win.titlebarAppearsTransparent = true
                    win.titleVisibility = .hidden
                    win.toolbar = nil
                    win.title = ""
                }

                if self.floatingWindowSetting == true {
                    win.level = .floating
                }

                if self.isHostAppWindow(win),
                   self.registeredLogicalWidth > 0,
                   self.registeredLogicalHeight > 0 {
                    if !self.fittedWindows.contains(win) {
                        self.fitInitialIfNeeded(win)
                    } else {
                        win.contentAspectRatio = NSSize(width: self.registeredLogicalWidth,
                                                        height: self.registeredLogicalHeight)
                    }
                }

                self.attachScreenshotAccessoryIfNeeded(to: win)
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main) { [weak self] notif in
                guard let self,
                      let win = notif.object as? NSWindow,
                      self.isHostAppWindow(win) else { return }
                let occluded = !win.occlusionState.contains(.visible)
                for handler in self.occlusionHandlers {
                    handler(occluded)
                }
        }
    }

    var screenCount: Int {
        NSScreen.screens.count
    }

    var mousePoint: CGPoint {
        NSApplication.shared.windows.first?.mouseLocationOutsideOfEventStream ?? CGPoint()
    }

    var windowFrame: CGRect {
        NSApplication.shared.windows.first?.frame ?? CGRect()
    }

    private weak var trackedMouseWindow: NSWindow?
    private var trackedMouseLocation = CGPoint.zero
    private var hasTrackedMouse = false

    private func trackMouse(_ event: NSEvent) {
        trackedMouseWindow = event.window
        trackedMouseLocation = event.locationInWindow
        hasTrackedMouse = true
    }

    private func pointerWindow() -> NSWindow? {
        if hasTrackedMouse, let window = trackedMouseWindow {
            return window
        }
        let app = NSApplication.shared
        return app.keyWindow ?? app.mainWindow ?? app.windows.first { $0.contentView != nil }
    }

    func contentPointer(_ point: UnsafeMutablePointer<CGPoint>, size: UnsafeMutablePointer<CGSize>) -> Bool {
        guard let window = pointerWindow(), let contentView = window.contentView else { return false }
        let bounds = contentView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return false }

        let location = hasTrackedMouse && trackedMouseWindow === window
            ? trackedMouseLocation
            : window.mouseLocationOutsideOfEventStream
        let local = contentView.convert(location, from: nil)
        let x = local.x - bounds.minX
        let y = contentView.isFlipped ? local.y - bounds.minY : bounds.maxY - local.y
        guard x >= 0, y >= 0, x <= bounds.width, y <= bounds.height else { return false }

        point.pointee = CGPoint(x: x, y: y)
        size.pointee = bounds.size
        return true
    }

    var isMainScreenEqualToFirst: Bool {
        return NSScreen.main == NSScreen.screens.first
    }

    var mainScreenFrame: CGRect {
        return NSScreen.main!.frame as CGRect
    }

    var isFullscreen: Bool {
        NSApplication.shared.windows.first!.styleMask.contains(.fullScreen)
    }

    var cmdPressed: Bool = false
    var cursorHideLevel = 0
    func hideCursor() {
        NSCursor.hide()
        cursorHideLevel += 1
        CGAssociateMouseAndMouseCursorPosition(0)
        warpCursor()
    }

    func hideCursorMove() {
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    func warpCursor() {
        guard let firstScreen = NSScreen.screens.first else {return}
        let frame = windowFrame
        // Convert from NS coordinates to CG coordinates
        CGWarpMouseCursorPosition(CGPoint(x: frame.midX, y: firstScreen.frame.height - frame.midY))
    }

    func unhideCursor() {
        NSCursor.unhide()
        cursorHideLevel -= 1
        if cursorHideLevel <= 0 {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    func terminateApplication() {
        NSApplication.shared.terminate(self)
    }

    private var modifierFlag: UInt = 0

    // swiftlint:disable:next function_body_length
    func setupKeyboard(keyboard: @escaping (UInt16, Bool, Bool, Bool) -> Bool,
                       swapMode: @escaping () -> Bool) {
        func checkCmd(modifier: NSEvent.ModifierFlags) -> Bool {
            if modifier.contains(.command) {
                self.cmdPressed = true
                return true
            } else if self.cmdPressed {
                self.cmdPressed = false
            }
            return false
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            if checkCmd(modifier: event.modifierFlags) {
                return event
            }
            let consumed = keyboard(event.keyCode, true, event.isARepeat,
                                    event.modifierFlags.contains(.control))
            if consumed {
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: .keyUp, handler: { event in
            if checkCmd(modifier: event.modifierFlags) {
                return event
            }
            let consumed = keyboard(event.keyCode, false, false,
                                    event.modifierFlags.contains(.control))
            if consumed {
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { event in
            if checkCmd(modifier: event.modifierFlags) {
                return event
            }
            let pressed = self.modifierFlag < event.modifierFlags.rawValue
            let changed = self.modifierFlag ^ event.modifierFlags.rawValue
            self.modifierFlag = event.modifierFlags.rawValue
            let changedFlags = NSEvent.ModifierFlags(rawValue: changed)
            if pressed && changedFlags.contains(.option) {
                if swapMode() {
                    return nil
                }
                return event
            }
            let consumed = keyboard(event.keyCode, pressed, false,
                                    event.modifierFlags.contains(.control))
            if consumed {
                return nil
            }
            return event
        })
    }

    func setupMouseMoved(_ mouseMoved: @escaping (CGFloat, CGFloat) -> Bool) {
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .otherMouseDragged, .rightMouseDragged]
        NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            self.trackMouse(event)
            let consumed = mouseMoved(event.deltaX, event.deltaY)
            if consumed {
                return nil
            }
            return event
        })
        // transpass mouse moved event when no button pressed, for traffic light button to light up
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { event in
            self.trackMouse(event)
            _ = mouseMoved(event.deltaX, event.deltaY)
            return event
        })
    }

    func setupMouseButton(left: Bool, right: Bool, _ consumed: @escaping (Int, Bool) -> Bool) {
        let downType: NSEvent.EventTypeMask = left ? .leftMouseDown : right ? .rightMouseDown : .otherMouseDown
        let upType: NSEvent.EventTypeMask = left ? .leftMouseUp : right ? .rightMouseUp : .otherMouseUp

        // Helper to detect whether the event is inside any of the window "traffic-light" buttons
        func isInTrafficLightArea(_ event: NSEvent) -> Bool {
            guard let win = event.window else { return false }
            let pointInWindow = event.locationInWindow
            let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton, .fullScreenButton]
            for type in buttonTypes {
                if let button = win.standardWindowButton(type) {
                    let localPoint = button.convert(pointInWindow, from: nil) // convert from window coords
                    if button.bounds.contains(localPoint) {
                        return true
                    }
                }
            }
            return false
        }

        func isInScreenshotButton(_ event: NSEvent) -> Bool {
            guard let win = event.window else { return false }
            let pointInWindow = event.locationInWindow
            for vc in win.titlebarAccessoryViewControllers {
                guard let screenshotVC = vc as? ScreenshotTitlebarAccessoryViewController else { continue }
                let localPoint = screenshotVC.button.convert(pointInWindow, from: nil)
                if screenshotVC.button.bounds.contains(localPoint) {
                    return true
                }
            }
            return false
        }

        var consumedButtons = Set<Int>()

        NSEvent.addLocalMonitorForEvents(matching: downType, handler: { event in
            self.trackMouse(event)
            consumedButtons.remove(event.buttonNumber)
            // Always allow clicks on the window traffic-light buttons and screenshot button to pass through
            if isInTrafficLightArea(event) || isInScreenshotButton(event) {
                return event
            }

            // Detect double-clicks on the title-bar area (respecting system preference)

            if left && event.clickCount == 2, self.hideTitleBarSetting, let win = event.window {
                let contentRect = win.contentLayoutRect
                // Title-bar area is the region above contentLayoutRect
                if event.locationInWindow.y > contentRect.maxY {
                    win.performZoom(nil)
                    return nil
                }
            }

            // For traffic light buttons when fullscreen
            if event.window != NSApplication.shared.windows.first {
                return event
            }
            if consumed(event.buttonNumber, true) {
                consumedButtons.insert(event.buttonNumber)
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: upType, handler: { event in
            self.trackMouse(event)
            let wasConsumed = consumedButtons.remove(event.buttonNumber) != nil
            guard wasConsumed else {
                return event
            }
            if consumed(event.buttonNumber, false) {
                return nil
            }
            return event
        })
    }

    func setupScrollWheel(_ onMoved: @escaping (CGFloat, CGFloat) -> Bool) {
        NSEvent.addLocalMonitorForEvents(matching: NSEvent.EventTypeMask.scrollWheel, handler: { event in
            self.trackMouse(event)
            var deltaX = event.scrollingDeltaX, deltaY = event.scrollingDeltaY
            if !event.hasPreciseScrollingDeltas {
                deltaX *= 16
                deltaY *= 16
            }
            let consumed = onMoved(deltaX, deltaY)
            if consumed {
                return nil
            }
            return event
        })
    }

    func urlForApplicationWithBundleIdentifier(_ value: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: value)
    }

    func setMenuBarVisible(_ visible: Bool) {
        NSMenu.setMenuBarVisible(visible)
    }

    private func isHostAppWindow(_ window: NSWindow) -> Bool {
        return !(window is NSPanel) && window.styleMask.contains(.titled) && window.canBecomeMain
    }

    func configureDevicePanel(logicalWidth: CGFloat, logicalHeight: CGFloat) {
        let work = {
            self.registeredLogicalWidth = logicalWidth
            self.registeredLogicalHeight = logicalHeight
            for win in NSApplication.shared.windows where self.isHostAppWindow(win) {
                if !self.fittedWindows.contains(win) {
                    self.fitInitialIfNeeded(win)
                }
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func applyWindowGeometry(hostWindow: UnsafeMutableRawPointer,
                             logicalWidth: CGFloat,
                             logicalHeight: CGFloat) {
        let window = Unmanaged<NSWindow>.fromOpaque(hostWindow).takeUnretainedValue()
        let work = {
            if window === self.registeredHostWindow,
               abs(self.registeredLogicalWidth - logicalWidth) < 0.5,
               abs(self.registeredLogicalHeight - logicalHeight) < 0.5,
               self.fittedWindows.contains(window) {
                if logicalWidth > 0, logicalHeight > 0 {
                    window.contentAspectRatio = NSSize(width: logicalWidth, height: logicalHeight)
                }
                return
            }
            self.registeredHostWindow = window
            self.registeredLogicalWidth = logicalWidth
            self.registeredLogicalHeight = logicalHeight
            self.fit(window, logicalWidth: logicalWidth, logicalHeight: logicalHeight)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func fitInitialIfNeeded(_ window: NSWindow) {
        let width = registeredLogicalWidth
        let height = registeredLogicalHeight
        guard width > 0, height > 0 else { return }
        let wasAlreadyFitted = fittedWindows.contains(window)
        registeredHostWindow = window
        fit(window, logicalWidth: width, logicalHeight: height)
        if !wasAlreadyFitted {
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, !window.styleMask.contains(.fullScreen) else { return }
                guard abs(self.registeredLogicalWidth - width) < 0.5,
                      abs(self.registeredLogicalHeight - height) < 0.5 else { return }
                guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
                let target = self.fittedFrame(logicalWidth: width,
                                              logicalHeight: height,
                                              visible: visible,
                                              window: window)
                let cur = window.frame
                if abs(cur.width - target.width) >= 0.5 ||
                   abs(cur.height - target.height) >= 0.5 ||
                   abs(cur.origin.x - target.origin.x) >= 0.5 ||
                   abs(cur.origin.y - target.origin.y) >= 0.5 {
                    self.fit(window, logicalWidth: width, logicalHeight: height)
                }
            }
        }
    }

    /// Aspect-fit the device point size into the visible frame once. Fullscreen and non-positive sizes are left alone.
    private func fit(_ window: NSWindow, logicalWidth: CGFloat, logicalHeight: CGFloat) {
        guard logicalWidth > 0, logicalHeight > 0 else { return }
        if window.styleMask.contains(.fullScreen) { return }
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }

        window.styleMask.insert([.resizable])
        window.minSize = NSSize(width: 100, height: 100)
        window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        window.contentMinSize = NSSize(width: 100, height: 100)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        let fitted = fittedFrame(logicalWidth: logicalWidth,
                                 logicalHeight: logicalHeight,
                                 visible: visible,
                                 window: window)
        window.contentAspectRatio = NSSize(width: logicalWidth, height: logicalHeight)
        fittedWindows.add(window)
        let current = window.frame
        if abs(current.width - fitted.width) < 0.5,
           abs(current.height - fitted.height) < 0.5,
           abs(current.origin.x - fitted.origin.x) < 0.5,
           abs(current.origin.y - fitted.origin.y) < 0.5 {
            return
        }
        window.setFrame(fitted, display: true)
        NSLog("[PlayTools/AKPlugin] fit window=%@ before=%@ target=%@ after=%@ min=%@ max=%@",
              NSStringFromClass(type(of: window)),
              NSStringFromRect(current),
              NSStringFromRect(fitted),
              NSStringFromRect(window.frame),
              NSStringFromSize(window.minSize),
              NSStringFromSize(window.maxSize))
    }

    private func fittedFrame(logicalWidth: CGFloat,
                             logicalHeight: CGFloat,
                             visible: NSRect,
                             window: NSWindow) -> NSRect {
        let chrome = window.frameRect(forContentRect: .zero)
        let chromeWidth = max(0, chrome.width)
        let chromeHeight = max(0, chrome.height)
        let availableWidth = max(1, visible.width - chromeWidth)
        let availableHeight = max(1, visible.height - chromeHeight)
        let scale = min(availableWidth / logicalWidth, availableHeight / logicalHeight)
        let contentSize = NSSize(width: logicalWidth * scale, height: logicalHeight * scale)
        let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
        let minX = visible.minX
        let maxX = max(visible.minX, visible.maxX - frameSize.width)
        let minY = visible.minY
        let maxY = max(visible.minY, visible.maxY - frameSize.height)
        let originX = min(max(visible.midX - frameSize.width / 2, minX), maxX)
        let originY = min(max(visible.midY - frameSize.height / 2, minY), maxY)
        return NSRect(x: originX, y: originY, width: frameSize.width, height: frameSize.height)
    }

    func copyImageDataToClipboard(_ pngData: Data) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setData(pngData, forType: .png)
    }

    func setupScreenshotButton(_ onCapture: @escaping () -> Void) {
        self.onScreenshotRequested = onCapture
        DispatchQueue.main.async {
            for win in NSApplication.shared.windows {
                self.attachScreenshotAccessoryIfNeeded(to: win)
            }
        }
    }

    func hostWindowInfo() -> [String: Any]? {
        let collect: () -> [String: Any]? = {
            let win = self.registeredHostWindow ?? NSApplication.shared.windows.first(where: self.isHostAppWindow)
            guard let win else { return nil }
            let frame = win.frame
            let contentBounds = win.contentView?.bounds ?? .zero
            return [
                "windowNumber": Int(win.windowNumber),
                "frame": [
                    "x": Double(frame.origin.x),
                    "y": Double(frame.origin.y),
                    "width": Double(frame.size.width),
                    "height": Double(frame.size.height)
                ],
                "contentSize": [
                    "width": Double(contentBounds.width),
                    "height": Double(contentBounds.height)
                ],
                "backingScaleFactor": Double(win.backingScaleFactor),
                "isFullScreen": win.styleMask.contains(.fullScreen),
                "isMiniaturized": win.isMiniaturized,
                "isOccluded": !win.occlusionState.contains(.visible),
                "isKey": win.isKeyWindow
            ]
        }
        if Thread.isMainThread {
            return collect()
        }
        return DispatchQueue.main.sync(execute: collect)
    }

    func observeHostWindowOcclusion(_ handler: @escaping (Bool) -> Void) {
        let register = {
            self.occlusionHandlers.append(handler)
            let win = self.registeredHostWindow ?? NSApplication.shared.windows.first(where: self.isHostAppWindow)
            if let win {
                handler(!win.occlusionState.contains(.visible))
            }
        }
        if Thread.isMainThread {
            register()
        } else {
            DispatchQueue.main.async(execute: register)
        }
    }

    private func attachScreenshotAccessoryIfNeeded(to window: NSWindow) {
        guard self.hideTitleBarSetting == false else { return }
        guard !(window is NSPanel) else { return }
        guard window.styleMask.contains(.titled) else { return }
        if window.titlebarAccessoryViewControllers.contains(where: { $0 is ScreenshotTitlebarAccessoryViewController }) {
            return
        }
        let accessory = ScreenshotTitlebarAccessoryViewController { [weak self] in
            self?.onScreenshotRequested?()
        }
        window.addTitlebarAccessoryViewController(accessory)
    }

    /// Convenience instance property that exposes the cached static preference.
    private var hideTitleBarSetting: Bool { Self.akAppSettingsData?.hideTitleBar ?? false }
    private var floatingWindowSetting: Bool { Self.akAppSettingsData?.floatingWindow ?? false }

    fileprivate static var akAppSettingsData: AKAppSettingsData? = {
        let info = Bundle.main.infoDictionary
        let runtimeId = (info?["CFBundleIdentifier"] as? String) ?? (Bundle.main.bundleIdentifier ?? "")
        let originalId = (info?["PlayCoverOriginalBundleID"] as? String) ?? runtimeId
        let settingsDir = URL(fileURLWithPath: "/Users/\(NSUserName())/Library/Containers/io.playcover.PlayCover")
            .appendingPathComponent("App Settings")
        let runtimeURL = settingsDir.appendingPathComponent("\(runtimeId).plist")
        let originalURL = settingsDir.appendingPathComponent("\(originalId).plist")
        let settingsURL = FileManager.default.fileExists(atPath: runtimeURL.path) ? runtimeURL : originalURL
        guard let data = try? Data(contentsOf: settingsURL),
              let decoded = try? PropertyListDecoder().decode(AKAppSettingsData.self, from: data) else {
            return nil
        }
        return decoded
    }()
}

private final class ScreenshotTitlebarAccessoryViewController: NSTitlebarAccessoryViewController {
    let button: NSButton
    private let onClick: () -> Void

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        let btn = NSButton()
        btn.bezelStyle = .texturedRounded
        btn.isBordered = false
        btn.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "Copy Screenshot")
        btn.imagePosition = .imageOnly
        btn.toolTip = "Copy Screenshot to Clipboard"
        btn.translatesAutoresizingMaskIntoConstraints = false
        self.button = btn
        super.init(nibName: nil, bundle: nil)
        self.layoutAttribute = .trailing
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 32, height: 28))
        button.target = self
        button.action = #selector(handleClick)
        container.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 24),
            button.heightAnchor.constraint(equalToConstant: 24)
        ])
        self.view = container
    }

    @objc private func handleClick() {
        onClick()
    }
}
