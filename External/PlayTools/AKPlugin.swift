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
    private var registeredHostWindow: UnsafeMutableRawPointer?
    private var registeredLogicalWidth: CGFloat = 0
    private var registeredLogicalHeight: CGFloat = 0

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

                if let registered = self.registeredHostWindow,
                   Unmanaged.passUnretained(win).toOpaque() == registered {
                    self.fit(win, logicalWidth: self.registeredLogicalWidth, logicalHeight: self.registeredLogicalHeight)
                }

                self.attachScreenshotAccessoryIfNeeded(to: win)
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
            if self.hideTitleBarSetting == false {
                return false
            }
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

        NSEvent.addLocalMonitorForEvents(matching: downType, handler: { event in
            self.trackMouse(event)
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
            if event.window != NSApplication.shared.windows.first! {
                return event
            }
            if consumed(event.buttonNumber, true) {
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: upType, handler: { event in
            self.trackMouse(event)
            // Always allow releases on the traffic-light buttons and screenshot button to pass through
            if isInTrafficLightArea(event) || isInScreenshotButton(event) {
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

    func applyWindowGeometry(hostWindow: UnsafeMutableRawPointer,
                             logicalWidth: CGFloat,
                             logicalHeight: CGFloat,
                             animate _: Bool) {
        registeredHostWindow = hostWindow
        registeredLogicalWidth = logicalWidth
        registeredLogicalHeight = logicalHeight
        let window = Unmanaged<NSWindow>.fromOpaque(hostWindow).takeUnretainedValue()
        fit(window, logicalWidth: logicalWidth, logicalHeight: logicalHeight)
    }

    /// Aspect-fit the device point size into the visible frame. Fullscreen and non-positive sizes are left alone.
    private func fit(_ window: NSWindow, logicalWidth: CGFloat, logicalHeight: CGFloat) {
        guard logicalWidth > 0, logicalHeight > 0 else { return }
        if window.styleMask.contains(.fullScreen) { return }
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }

        let fitted = fittedContent(logicalWidth: logicalWidth, logicalHeight: logicalHeight, visible: visible, window: window)
        window.contentAspectRatio = NSSize(width: logicalWidth, height: logicalHeight)
        let current = window.frame
        if abs(current.width - fitted.width) < 0.5,
           abs(current.height - fitted.height) < 0.5,
           abs(current.origin.x - fitted.origin.x) < 0.5,
           abs(current.origin.y - fitted.origin.y) < 0.5 {
            return
        }
        window.setFrame(fitted, display: true)
    }

    private func fittedContent(logicalWidth: CGFloat, logicalHeight: CGFloat, visible: NSRect, window: NSWindow) -> NSRect {
        let scale = min(visible.width / logicalWidth, visible.height / logicalHeight)
        var contentSize = NSSize(width: logicalWidth * scale, height: logicalHeight * scale)
        var content = NSRect(
            x: visible.midX - contentSize.width / 2,
            y: visible.midY - contentSize.height / 2,
            width: contentSize.width,
            height: contentSize.height
        )
        var frame = window.frameRect(forContentRect: content)
        if frame.width > visible.width || frame.height > visible.height {
            let shrink = min(visible.width / frame.width, visible.height / frame.height)
            contentSize = NSSize(width: contentSize.width * shrink, height: contentSize.height * shrink)
            content = NSRect(
                x: visible.midX - contentSize.width / 2,
                y: visible.midY - contentSize.height / 2,
                width: contentSize.width,
                height: contentSize.height
            )
            frame = window.frameRect(forContentRect: content)
        }
        return frame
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

    private func attachScreenshotAccessoryIfNeeded(to window: NSWindow) {
        guard self.hideTitleBarSetting == false else { return }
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
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        let settingsURL = URL(fileURLWithPath: "/Users/\(NSUserName())/Library/Containers/io.playcover.PlayCover")
            .appendingPathComponent("App Settings")
            .appendingPathComponent("\(bundleIdentifier).plist")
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
