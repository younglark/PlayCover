import Foundation
import UIKit

let settings = PlaySettings.shared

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
            print("[PlayTools] PlaySettings decode failed.\n%@")
        }
    }

    lazy var discordActivity = settingsData.discordActivity

    lazy var keymapping = settingsData.keymapping

    lazy var notch = settingsData.notch

    lazy var sensitivity = settingsData.sensitivity / 100

    @objc lazy var bypass = settingsData.bypass

    @objc lazy var windowSizeHeight = CGFloat(settingsData.windowHeight)

    @objc lazy var windowSizeWidth = CGFloat(settingsData.windowWidth)

    @objc lazy var inverseScreenValues = settingsData.inverseScreenValues

    @objc lazy var adaptiveDisplay = settingsData.resolution == 0 ? false : true

    @objc lazy var resizableWindow = settingsData.resolution == 6 ? true : false

    @objc lazy var deviceModel = settingsData.iosDeviceModel as NSString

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
            return "J320xAP"
        }
    }()

    @objc lazy var playChain = settingsData.playChain

    @objc lazy var playChainDebugging = settingsData.playChainDebugging

    @objc lazy var windowFixMethod = settingsData.windowFixMethod

    @objc lazy var customScaler = settingsData.customScaler

    @objc lazy var rootWorkDir = settingsData.rootWorkDir

    @objc lazy var noKMOnInput = settingsData.noKMOnInput

    @objc lazy var enableScrollWheel = settingsData.enableScrollWheel

    @objc lazy var hideTitleBar = settingsData.hideTitleBar

    @objc lazy var floatingWindow = settingsData.floatingWindow

    @objc lazy var displayRotation = settingsData.displayRotation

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
    var iosDeviceModel = "iPad13,8"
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
    // Absent on old plists. Not a compatibility switch. Guest does not swap axes.
    var customInverseAxesMigrated = false

    init() {}

    // Old keys stay required. A missing one fails the whole decode and PlaySettings falls back to defaults.
    // Only the new latch may be absent.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keymapping = try container.decode(Bool.self, forKey: .keymapping)
        sensitivity = try container.decode(Float.self, forKey: .sensitivity)
        disableTimeout = try container.decode(Bool.self, forKey: .disableTimeout)
        iosDeviceModel = try container.decode(String.self, forKey: .iosDeviceModel)
        windowWidth = try container.decode(Int.self, forKey: .windowWidth)
        windowHeight = try container.decode(Int.self, forKey: .windowHeight)
        customScaler = try container.decode(Double.self, forKey: .customScaler)
        resolution = try container.decode(Int.self, forKey: .resolution)
        aspectRatio = try container.decode(Int.self, forKey: .aspectRatio)
        displayRotation = try container.decode(Int.self, forKey: .displayRotation)
        notch = try container.decode(Bool.self, forKey: .notch)
        bypass = try container.decode(Bool.self, forKey: .bypass)
        discordActivity = try container.decode(DiscordActivity.self, forKey: .discordActivity)
        version = try container.decode(String.self, forKey: .version)
        playChain = try container.decode(Bool.self, forKey: .playChain)
        playChainDebugging = try container.decode(Bool.self, forKey: .playChainDebugging)
        inverseScreenValues = try container.decode(Bool.self, forKey: .inverseScreenValues)
        windowFixMethod = try container.decode(Int.self, forKey: .windowFixMethod)
        rootWorkDir = try container.decode(Bool.self, forKey: .rootWorkDir)
        noKMOnInput = try container.decode(Bool.self, forKey: .noKMOnInput)
        enableScrollWheel = try container.decode(Bool.self, forKey: .enableScrollWheel)
        hideTitleBar = try container.decode(Bool.self, forKey: .hideTitleBar)
        floatingWindow = try container.decode(Bool.self, forKey: .floatingWindow)
        checkMicPermissionSync = try container.decode(Bool.self, forKey: .checkMicPermissionSync)
        limitMotionUpdateFrequency = try container.decode(Bool.self, forKey: .limitMotionUpdateFrequency)
        disableBuiltinMouse = try container.decode(Bool.self, forKey: .disableBuiltinMouse)
        resizableAspectRatioType = try container.decode(Int.self, forKey: .resizableAspectRatioType)
        resizableAspectRatioWidth = try container.decode(Int.self, forKey: .resizableAspectRatioWidth)
        resizableAspectRatioHeight = try container.decode(Int.self, forKey: .resizableAspectRatioHeight)
        blockSleepSpamming = try container.decode(Bool.self, forKey: .blockSleepSpamming)
        ignoreUnityKeyboardInitializationError = try container.decode(
            Bool.self, forKey: .ignoreUnityKeyboardInitializationError)
        customInverseAxesMigrated = try container.decodeIfPresent(
            Bool.self, forKey: .customInverseAxesMigrated) ?? false
    }
}
