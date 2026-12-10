//
//  ScreenController.swift
//  PlayTools
//
import Foundation
import UIKit

let screen = PlayScreen.shared

public class PlayScreen: NSObject {
    @objc public static let shared = PlayScreen()

    func initialize() {
        NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil,
            queue: .main) { notification in
            if let window = notification.object as? UIWindow,
               let windowScene = window.windowScene {
                windowScene.sizeRestrictions?.minimumSize = CGSize(width: 0, height: 0)
                windowScene.sizeRestrictions?.maximumSize = CGSize(width: .max, height: .max)
            }
            PlayScreen.shared.fitDevicePanel()
        }
    }

    /// Size the host window to the resolved device panel points.
    func fitDevicePanel() {
        let host = window ?? keyWindow
        guard let uiWindow = host, let nsWindow = uiWindow.nsWindow else { return }
        AKInterface.shared?.applyWindowGeometry?(
            hostWindow: Unmanaged.passUnretained(nsWindow).toOpaque(),
            logicalWidth: PlaySettings.shared.panelWidth,
            logicalHeight: PlaySettings.shared.panelHeight
        )
        if PlaySandboxContext.shared.isSandbox,
           !PlaySettings.shared.hideTitleBar,
           let sandboxName = PlaySandboxContext.shared.sandboxName,
           !sandboxName.isEmpty,
           let currentTitle = nsWindow.value(forKey: "title") as? String,
           !currentTitle.isEmpty {
            let suffix = " [\(sandboxName)]"
            if !currentTitle.hasSuffix(suffix) {
                nsWindow.setValue(currentTitle + suffix, forKey: "title")
            }
        }
    }

    var fullscreen: Bool {
        return AKInterface.shared!.isFullscreen
    }

    @objc public var screenRect: CGRect {
        return UIScreen.main.bounds
    }

    var width: CGFloat {
        screenRect.width
    }

    var height: CGFloat {
        screenRect.height
    }

    var max: CGFloat {
        Swift.max(width, height)
    }

    var percent: CGFloat {
        max / 100.0
    }

    var keyWindow: UIWindow? {
        return UIApplication
            .shared
            .connectedScenes
            .flatMap { ($0 as? UIWindowScene)?.windows ?? [] }
            .first { $0.isKeyWindow }
    }

    var windowScene: UIWindowScene? {
        window?.windowScene
    }

    var window: UIWindow? {
        return UIApplication.shared.connectedScenes
            .filter({$0.activationState == .foregroundActive})
            .compactMap({$0 as? UIWindowScene})
            .first?.windows
            .filter({$0.isKeyWindow}).first
    }

    var nsWindow: NSObject? {
        window?.nsWindow
    }

    func switchDock(_ visible: Bool) {
        AKInterface.shared!.setMenuBarVisible(visible)
    }
}

extension CGFloat {
    var relativeY: CGFloat {
        self / screen.height
    }

    var relativeX: CGFloat {
        self / screen.width
    }

    var relativeSize: CGFloat {
        self / screen.percent
    }

    var absoluteSize: CGFloat {
        self * screen.percent
    }

    var absoluteX: CGFloat {
        self * screen.width
    }

    var absoluteY: CGFloat {
        self * screen.height
    }
}

extension UIWindow {
    var nsWindow: NSObject? {
        guard let nsWindows = NSClassFromString("NSApplication")?
            .value(forKeyPath: "sharedApplication.windows") as? [AnyObject] else { return nil }
        for nsWindow in nsWindows {
            let uiWindows = nsWindow.value(forKeyPath: "uiWindows") as? [UIWindow] ?? []
            if uiWindows.contains(self) {
                return nsWindow as? NSObject
            }
        }
        return nil
    }
}
