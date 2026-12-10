//
//  Plugin.swift
//  PlayTools
//
//  Created by Isaac Marovitz on 13/09/2022.
//

import CoreGraphics
import Foundation

@objc(Plugin)
public protocol Plugin: NSObjectProtocol {
    init()

    var screenCount: Int { get }
    var mousePoint: CGPoint { get }
    var windowFrame: CGRect { get }
    /// Pointer in the event window's content view, origin at the top-left, plus that view's size.
    /// False when the pointer is outside the content view.
    func contentPointer(_ point: UnsafeMutablePointer<CGPoint>, size: UnsafeMutablePointer<CGSize>) -> Bool
    var mainScreenFrame: CGRect { get }
    var isMainScreenEqualToFirst: Bool { get }
    var isFullscreen: Bool { get }
    var cmdPressed: Bool { get }

    func hideCursor()
    func hideCursorMove()
    func warpCursor()
    func unhideCursor()
    func terminateApplication()
    func setupKeyboard(keyboard: @escaping (UInt16, Bool, Bool, Bool) -> Bool,
                       swapMode: @escaping () -> Bool)
    func setupMouseMoved(_ mouseMoved: @escaping (CGFloat, CGFloat) -> Bool)
    func setupMouseButton(left: Bool, right: Bool, _ consumed: @escaping (Int, Bool) -> Bool)
    func setupScrollWheel(_ onMoved: @escaping (CGFloat, CGFloat) -> Bool)
    func urlForApplicationWithBundleIdentifier(_ value: String) -> URL?
    func setMenuBarVisible(_ value: Bool)
    @objc optional func copyImageDataToClipboard(_ pngData: Data) -> Bool
    @objc optional func setupScreenshotButton(_ onCapture: @escaping () -> Void)
    /// Register the device panel point size so the host window fits on launch and activation.
    @objc optional func configureDevicePanel(logicalWidth: CGFloat, logicalHeight: CGFloat)
    /// Fit the host window to the device panel. Points, not pixels.
    @objc optional func applyWindowGeometry(hostWindow: UnsafeMutableRawPointer,
                                           logicalWidth: CGFloat,
                                           logicalHeight: CGFloat)
    @objc optional func hostWindowInfo() -> [String: Any]?
    @objc optional func observeHostWindowOcclusion(_ handler: @escaping (Bool) -> Void)
}
