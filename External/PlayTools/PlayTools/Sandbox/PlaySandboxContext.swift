//
//  PlaySandboxContext.swift
//  PlayTools
//

import Foundation

@objc public final class PlaySandboxContext: NSObject {
    @objc public static let shared = PlaySandboxContext()

    @objc public let isSandbox: Bool
    @objc public let sandboxName: String?
    @objc public let sandboxRoot: String?
    @objc public let originalBundleId: String
    @objc public let runtimeBundleId: String
    @objc public let launchId: String?
    @objc public let idfvString: String?
    @objc public let spoofBundleId: Bool
    @objc public let realUserHome: String

    private override init() {
        PlaySandboxBootstrap()
        self.isSandbox = PlaySandboxIsActive()
        self.sandboxName = PlaySandboxName()
        self.sandboxRoot = PlaySandboxRoot()
        self.originalBundleId = PlaySandboxOriginalBundleID()
        self.runtimeBundleId = PlaySandboxRuntimeBundleID()
        self.launchId = PlaySandboxLaunchID()
        self.idfvString = PlaySandboxIDFVString()
        self.spoofBundleId = PlaySandboxIsSpoofBundleIDEnabled()
        self.realUserHome = PlaySandboxRealUserHome()
        super.init()
    }

    public var playCoverContainerURL: URL {
        URL(fileURLWithPath: realUserHome, isDirectory: true)
            .appendingPathComponent("Library/Containers/io.playcover.PlayCover", isDirectory: true)
    }

    public var keychainDBURL: URL {
        if isSandbox, let sandboxRoot, !sandboxRoot.isEmpty {
            return URL(fileURLWithPath: sandboxRoot, isDirectory: true)
                .appendingPathComponent("PlayChain.db", isDirectory: false)
        }
        let bid = originalBundleId.isEmpty ? "Shared" : originalBundleId
        return playCoverContainerURL
            .appendingPathComponent("PlayChain", isDirectory: true)
            .appendingPathComponent("\(bid).db", isDirectory: false)
    }

    public var settingsURL: URL {
        let settingsDir = playCoverContainerURL.appendingPathComponent("App Settings", isDirectory: true)
        if isSandbox && !runtimeBundleId.isEmpty {
            let overrideURL = settingsDir.appendingPathComponent("\(runtimeBundleId).plist", isDirectory: false)
            if FileManager.default.fileExists(atPath: overrideURL.path) {
                return overrideURL
            }
        }
        return settingsDir.appendingPathComponent("\(originalBundleId).plist", isDirectory: false)
    }

    public var keymappingDirURL: URL {
        playCoverContainerURL
            .appendingPathComponent("Keymapping", isDirectory: true)
            .appendingPathComponent(originalBundleId, isDirectory: true)
    }

    public var capturesDirURL: URL {
        let bid = originalBundleId.isEmpty ? "unknown" : originalBundleId
        let base = playCoverContainerURL
            .appendingPathComponent("Agent", isDirectory: true)
            .appendingPathComponent("captures", isDirectory: true)
            .appendingPathComponent(bid, isDirectory: true)
        if isSandbox, let sandboxName, !sandboxName.isEmpty {
            return base.appendingPathComponent(sandboxName, isDirectory: true)
        }
        return base
    }
}
