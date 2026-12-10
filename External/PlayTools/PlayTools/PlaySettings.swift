import Foundation
import UIKit

let settings = PlaySettings.shared

/// Portrait point size and native scale for a spoofed device, plus orientation-resolved
/// panel geometry from the app's Info.plist.
struct PlayDevicePanel {
    struct ResolvedPanel {
        let portraitWidth: CGFloat
        let portraitHeight: CGFloat
        let width: CGFloat
        let height: CGFloat
        let scale: CGFloat
        let deviceOrientation: Int
    }

    let width: CGFloat
    let height: CGFloat
    let scale: CGFloat

    static func lookup(_ model: String) -> PlayDevicePanel {
        switch model {
        case "iPhone17,2":
            return PlayDevicePanel(width: 440, height: 956, scale: 3)
        case "iPhone16,2", "iPhone15,3":
            return PlayDevicePanel(width: 430, height: 932, scale: 3)
        case "iPhone14,3":
            return PlayDevicePanel(width: 428, height: 926, scale: 3)
        case "iPad16,6":
            return PlayDevicePanel(width: 1032, height: 1376, scale: 2)
        case "iPad14,5", "iPad13,8", "iPad8,6", "iPad6,7":
            return PlayDevicePanel(width: 1024, height: 1366, scale: 2)
        default:
            return PlayDevicePanel(width: 440, height: 956, scale: 3)
        }
    }

    static func preferredOrientation(infoDictionary: [String: Any]?,
                                     deviceModel: String) -> (isLandscape: Bool, deviceOrientation: Int) {
        let orientations = supportedOrientations(infoDictionary: infoDictionary, deviceModel: deviceModel)
        let set = Set(orientations)
        let hasPortrait = set.contains("UIInterfaceOrientationPortrait")
            || set.contains("UIInterfaceOrientationPortraitUpsideDown")
        let hasLandscape = set.contains("UIInterfaceOrientationLandscapeLeft")
            || set.contains("UIInterfaceOrientationLandscapeRight")

        let isLandscape: Bool
        if hasLandscape && !hasPortrait {
            isLandscape = true
        } else if hasPortrait && !hasLandscape {
            isLandscape = false
        } else {
            let initial = infoDictionary?["UIInterfaceOrientation"] as? String
            isLandscape = initial == "UIInterfaceOrientationLandscapeLeft"
                || initial == "UIInterfaceOrientationLandscapeRight"
        }

        let deviceOrientation: Int
        if !isLandscape {
            // UIDeviceOrientationPortrait
            deviceOrientation = 1
        } else if set.contains("UIInterfaceOrientationLandscapeLeft")
                    && !set.contains("UIInterfaceOrientationLandscapeRight") {
            // UIDeviceOrientationLandscapeRight corresponds to UIInterfaceOrientationLandscapeLeft
            deviceOrientation = 4
        } else {
            // UIDeviceOrientationLandscapeLeft corresponds to UIInterfaceOrientationLandscapeRight
            deviceOrientation = 3
        }
        return (isLandscape, deviceOrientation)
    }

    static func resolved(model: String, infoDictionary: [String: Any]?) -> ResolvedPanel {
        let base = lookup(model)
        let orientation = preferredOrientation(infoDictionary: infoDictionary, deviceModel: model)
        let width = orientation.isLandscape ? base.height : base.width
        let height = orientation.isLandscape ? base.width : base.height
        return ResolvedPanel(
            portraitWidth: base.width,
            portraitHeight: base.height,
            width: width,
            height: height,
            scale: base.scale,
            deviceOrientation: orientation.deviceOrientation
        )
    }

    private static func supportedOrientations(infoDictionary: [String: Any]?, deviceModel: String) -> [String] {
        guard let info = infoDictionary else { return [] }
        let keys: [String] = deviceModel.hasPrefix("iPad")
            ? ["UISupportedInterfaceOrientations~ipad", "UISupportedInterfaceOrientations"]
            : ["UISupportedInterfaceOrientations~iphone",
               "UISupportedInterfaceOrientations",
               "UISupportedInterfaceOrientations~ipad"]

        for key in keys {
            if let list = info[key] as? [String], !list.isEmpty {
                return list
            }
        }
        return sceneSupportedOrientations(from: info)
    }

    private static func sceneSupportedOrientations(from info: [String: Any]) -> [String] {
        guard let manifest = info["UIApplicationSceneManifest"] as? [String: Any],
              let configs = manifest["UISceneConfigurations"] as? [String: Any] else {
            return []
        }
        for value in configs.values {
            guard let sessions = value as? [[String: Any]] else { continue }
            for session in sessions {
                if let list = session["UISceneSupportedInterfaceOrientations"] as? [String], !list.isEmpty {
                    return list
                }
                if let single = session["UISceneSupportedInterfaceOrientations"] as? String, !single.isEmpty {
                    return [single]
                }
            }
        }
        return []
    }
}

@objc public final class PlaySettings: NSObject {
    @objc public static let shared = PlaySettings()

    let bundleIdentifier = Bundle.main.infoDictionary?["CFBundleIdentifier"] as? String ?? ""
    let settingsUrl: URL
    var settingsData: AppSettingsData

    override init() {
        settingsUrl = URL(fileURLWithPath: "/Users/\(NSUserName())/Library/Containers/io.playcover.PlayCover")
            .appendingPathComponent("App Settings")
            .appendingPathComponent("\(bundleIdentifier).plist")
        do {
            let data = try Data(contentsOf: settingsUrl)
            settingsData = try PropertyListDecoder().decode(AppSettingsData.self, from: data)
        } catch {
            settingsData = AppSettingsData()
            print("[PlayTools] PlaySettings decode failed: \(error)")
        }
    }

    lazy var discordActivity = settingsData.discordActivity

    lazy var keymapping = settingsData.keymapping

    lazy var notch = settingsData.notch

    lazy var sensitivity = settingsData.sensitivity / 100

    @objc lazy var bypass = settingsData.bypass

    @objc lazy var deviceModel = settingsData.iosDeviceModel as NSString

    private lazy var resolvedPanel = PlayDevicePanel.resolved(
        model: settingsData.iosDeviceModel,
        infoDictionary: Bundle.main.infoDictionary
    )

    @objc lazy var panelPortraitWidth: CGFloat = resolvedPanel.portraitWidth
    @objc lazy var panelPortraitHeight: CGFloat = resolvedPanel.portraitHeight
    @objc lazy var panelWidth: CGFloat = resolvedPanel.width
    @objc lazy var panelHeight: CGFloat = resolvedPanel.height
    @objc lazy var panelScale: CGFloat = resolvedPanel.scale
    @objc lazy var panelDeviceOrientation: Int = resolvedPanel.deviceOrientation

    @objc lazy var oemID: NSString = {
        switch settingsData.iosDeviceModel {
        case "iPad6,7":
            return "J98aAP"
        case "iPad8,6":
            return "J320xAP"
        case "iPad13,8":
            return "J522AP"
        case "iPad14,5":
            return "A2436"
        case "iPad16,6":
            return "A2925"
        case "iPhone14,3":
            return "A2645"
        case "iPhone15,3":
            return "A2896"
        case "iPhone16,2":
            return "A2849"
        case "iPhone17,2":
            return "A3084"
        default:
            return "A3084"
        }
    }()

    @objc lazy var playChain = settingsData.playChain

    @objc lazy var playChainDebugging = settingsData.playChainDebugging

    @objc lazy var rootWorkDir = settingsData.rootWorkDir

    @objc lazy var noKMOnInput = settingsData.noKMOnInput

    @objc lazy var enableScrollWheel = settingsData.enableScrollWheel

    @objc lazy var hideTitleBar = settingsData.hideTitleBar

    @objc lazy var floatingWindow = settingsData.floatingWindow

    @objc lazy var checkMicPermissionSync = settingsData.checkMicPermissionSync

    @objc lazy var limitMotionUpdateFrequency = settingsData.limitMotionUpdateFrequency

    @objc lazy var disableBuiltinMouse = settingsData.disableBuiltinMouse

    @objc lazy var blockSleepSpamming = settingsData.blockSleepSpamming

    @objc lazy var ignoreUnityKeyboardInitializationError = settingsData.ignoreUnityKeyboardInitializationError
}

struct AppSettingsData: Codable {
    var keymapping = true
    var sensitivity: Float = 50

    var disableTimeout = false
    var iosDeviceModel = "iPhone17,2"
    var windowWidth = 1920
    var windowHeight = 1080
    var customScaler = 2.0
    var resolution = 2
    var aspectRatio = 1
    var displayRotation = 0
    var notch = false
    var bypass = false
    var discordActivity = DiscordActivity()
    var version = "2.0.0"
    var playChain = false
    var playChainDebugging = false
    var inverseScreenValues = false
    var windowFixMethod = 0
    var rootWorkDir = true
    var noKMOnInput = false
    var enableScrollWheel = true
    var hideTitleBar = false
    var floatingWindow = false
    var checkMicPermissionSync = false
    var limitMotionUpdateFrequency = false
    var disableBuiltinMouse = false
    var resizableAspectRatioType = 0
    var resizableAspectRatioWidth = 0
    var resizableAspectRatioHeight = 0
    var blockSleepSpamming = false
    var ignoreUnityKeyboardInitializationError = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keymapping = try container.decodeIfPresent(Bool.self, forKey: .keymapping) ?? true
        sensitivity = try container.decodeIfPresent(Float.self, forKey: .sensitivity) ?? 50
        disableTimeout = try container.decodeIfPresent(Bool.self, forKey: .disableTimeout) ?? false
        iosDeviceModel = try container.decodeIfPresent(String.self, forKey: .iosDeviceModel) ?? "iPhone17,2"
        windowWidth = try container.decodeIfPresent(Int.self, forKey: .windowWidth) ?? 1920
        windowHeight = try container.decodeIfPresent(Int.self, forKey: .windowHeight) ?? 1080
        customScaler = try container.decodeIfPresent(Double.self, forKey: .customScaler) ?? 2.0
        resolution = try container.decodeIfPresent(Int.self, forKey: .resolution) ?? 2
        aspectRatio = try container.decodeIfPresent(Int.self, forKey: .aspectRatio) ?? 1
        displayRotation = try container.decodeIfPresent(Int.self, forKey: .displayRotation) ?? 0
        notch = try container.decodeIfPresent(Bool.self, forKey: .notch) ?? false
        bypass = try container.decodeIfPresent(Bool.self, forKey: .bypass) ?? false
        discordActivity = try container.decodeIfPresent(DiscordActivity.self,
                                                        forKey: .discordActivity) ?? DiscordActivity()
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? "2.0.0"
        playChain = try container.decodeIfPresent(Bool.self, forKey: .playChain) ?? false
        playChainDebugging = try container.decodeIfPresent(Bool.self, forKey: .playChainDebugging) ?? false
        inverseScreenValues = try container.decodeIfPresent(Bool.self, forKey: .inverseScreenValues) ?? false
        windowFixMethod = try container.decodeIfPresent(Int.self, forKey: .windowFixMethod) ?? 0
        rootWorkDir = try container.decodeIfPresent(Bool.self, forKey: .rootWorkDir) ?? true
        noKMOnInput = try container.decodeIfPresent(Bool.self, forKey: .noKMOnInput) ?? false
        enableScrollWheel = try container.decodeIfPresent(Bool.self, forKey: .enableScrollWheel) ?? true
        hideTitleBar = try container.decodeIfPresent(Bool.self, forKey: .hideTitleBar) ?? false
        floatingWindow = try container.decodeIfPresent(Bool.self, forKey: .floatingWindow) ?? false
        checkMicPermissionSync = try container.decodeIfPresent(Bool.self, forKey: .checkMicPermissionSync) ?? false
        limitMotionUpdateFrequency = try container.decodeIfPresent(Bool.self,
                                                                   forKey: .limitMotionUpdateFrequency) ?? false
        disableBuiltinMouse = try container.decodeIfPresent(Bool.self, forKey: .disableBuiltinMouse) ?? false
        resizableAspectRatioType = try container.decodeIfPresent(Int.self, forKey: .resizableAspectRatioType) ?? 0
        resizableAspectRatioWidth = try container.decodeIfPresent(Int.self, forKey: .resizableAspectRatioWidth) ?? 0
        resizableAspectRatioHeight = try container.decodeIfPresent(Int.self, forKey: .resizableAspectRatioHeight) ?? 0
        blockSleepSpamming = try container.decodeIfPresent(Bool.self, forKey: .blockSleepSpamming) ?? false
        ignoreUnityKeyboardInitializationError = try container.decodeIfPresent(
            Bool.self, forKey: .ignoreUnityKeyboardInitializationError) ?? false
    }
}
