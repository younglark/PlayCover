//
//  PlayDisplayState.swift
//  PlayTools
//
//  Runtime source for Custom resolution (resolution == 5).
//  Hooks read this object on every call. Do not copy the values into C statics at +load.
//

import Foundation
import UIKit

@objc(PlayDisplayState)
public final class PlayDisplayState: NSObject {
    @objc public static let shared = PlayDisplayState()

    /// Interface-orientation raw value. Display rotation 0 stays 0 until the menu sets one.
    /// UIInterfaceOrientation.landscapeLeft is already 4 (UIDeviceOrientation.landscapeRight). Do not swap 3 and 4.
    private var interfaceOrientationRaw: Int64 = 0

    private override init() {
        super.init()
        let rotation = Int(PlaySettings.shared.displayRotation)
        interfaceOrientationRaw = Int64(Self.interfaceOrientation(forDisplayRotation: rotation).rawValue)
    }

    @objc public var ownsVirtualPanel: Bool {
        PlaySettings.shared.settingsData.resolution == 5
    }

    /// Stored windowWidth × windowHeight in points. Does not read inverseScreenValues.
    @objc public var logicalWidth: CGFloat {
        CGFloat(PlaySettings.shared.settingsData.windowWidth)
    }

    @objc public var logicalHeight: CGFloat {
        CGFloat(PlaySettings.shared.settingsData.windowHeight)
    }

    @objc public var forcesVirtualOrientation: Bool {
        ownsVirtualPanel && (1...4).contains(PlaySettings.shared.displayRotation)
    }

    /// Same type as `- (long long) hook_orientation`. Not forced: 0.
    @objc public func deviceOrientationRaw() -> Int64 {
        guard ownsVirtualPanel else { return 0 }
        return interfaceOrientationRaw
    }

    /// PR3 gates. Size hooks must not read these until a measurement note says to.
    @objc public var nativeBoundsIsPixels: Bool { false }
    @objc public var nativeBoundsUsesInterfaceAxes: Bool { false }
    @objc public var displayModeSizeIsPixels: Bool { false }
    @objc public var hooksUIScreenBounds: Bool { false }

    /// Menu indexes only. Out of 0...3 is ignored: no modulo, no view controller.
    @objc public func applyMenuIndex(_ menuIndex: Int) {
        guard ownsVirtualPanel,
              let orientation = Self.interfaceOrientation(forMenuIndex: menuIndex) else { return }
        interfaceOrientationRaw = Int64(orientation.rawValue)
        PlayScreen.shared.applyVirtualPanelGeometry(animate: false)
    }

    /// displayRotation: 1 portrait, 2 landscape right, 3 upside-down portrait, 4 flip fix (landscape left).
    private static func interfaceOrientation(forDisplayRotation rotation: Int) -> UIInterfaceOrientation {
        switch rotation {
        case 1: return .portrait
        case 2: return .landscapeRight
        case 3: return .portraitUpsideDown
        case 4: return .landscapeLeft
        default: return .unknown
        }
    }

    /// Menu index 0...3 is not displayRotation. 0 is landscape left.
    private static func interfaceOrientation(forMenuIndex index: Int) -> UIInterfaceOrientation? {
        switch index {
        case 0: return .landscapeLeft
        case 1: return .portrait
        case 2: return .landscapeRight
        case 3: return .portraitUpsideDown
        default: return nil
        }
    }
}
