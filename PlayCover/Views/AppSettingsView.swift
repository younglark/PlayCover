//
//  AppSettingsView.swift
//  PlayCover
//
//  Created by Isaac Marovitz on 14/08/2022.
//

import SwiftUI
import DataCache

enum BlockingTask {
    case none, playTools, introspection, iosFrameworks, applicationCategoryType
}

// swiftlint:disable file_length
struct AppSettingsView: View {
    @Environment(\.dismiss) var dismiss

    @ObservedObject var viewModel: AppSettingsVM

    @Binding var showKeymapSheet: Bool

    @State var resetSettingsCompletedAlert = false
    @State var closeView = false
    @State var appIcon: NSImage?
    @State var hasPlayTools: Bool?
    @State var hasAlias: Bool?

    @State private var currentTask = BlockingTask.none
    @State private var cache = DataCache.instance

    var body: some View {
        VStack {
            HStack {
                Group {
                    if let image = appIcon {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .frame(width: 60, height: 60)
                    }
                }
                .cornerRadius(10)
                .shadow(radius: 1)
                .frame(width: 33, height: 33)

                VStack {
                    HStack {
                        Text(String(
                            format:
                                NSLocalizedString("settings.title", comment: ""),
                            viewModel.app.name))
                            .font(.title2).bold()
                            .multilineTextAlignment(.leading)
                        Spacer()
                    }

                    let noPlayToolsWarning = Image(systemName: "exclamationmark.triangle")
                    let warning = NSLocalizedString("settings.noPlayTools", comment: "")

                    if !(hasPlayTools ?? true) {
                        HStack {
                            Text("\(noPlayToolsWarning) \(warning)")
                                .font(.caption)
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }
                    }
                }
            }
            .task(priority: .userInitiated) {
                appIcon = cache.readImage(forKey: viewModel.app.info.bundleIdentifier)
            }

            TabView {
                KeymappingView(settings: $viewModel.settings)
                    .tabItem {
                        Text("settings.tab.km")
                    }
                    .disabled(!(hasPlayTools ?? true))
                GraphicsView(settings: $viewModel.settings)
                    .tabItem {
                        Text("settings.tab.graphics")
                    }
                    .disabled(!(hasPlayTools ?? true))
                BypassesView(settings: $viewModel.settings,
                             hasPlayTools: $hasPlayTools,
                             task: $currentTask,
                             app: viewModel.app)
                    .tabItem {
                        Text("settings.tab.bypasses")
                    }
                    .disabled(!(hasPlayTools ?? true))
                MiscView(settings: $viewModel.settings,
                         closeView: $closeView,
                         hasPlayTools: $hasPlayTools,
                         hasAlias: $hasAlias,
                         task: $currentTask,
                         app: viewModel.app,
                         applicationCategoryType: viewModel.app.info.applicationCategoryType)
                    .tabItem {
                        Text("settings.tab.misc")
                    }
                InfoView(info: viewModel.app.info, hasPlayTools: (hasPlayTools ?? true))
                    .tabItem {
                        Text("settings.tab.info")
                    }
            }
            .frame(minWidth: 500, minHeight: 250)
            HStack {
                Spacer()
                Button("settings.resetSettings") {
                    resetSettingsCompletedAlert.toggle()
                    viewModel.app.settings.reset()
                    closeView.toggle()
                }
                Button("playapp.keymap") {
                    closeView.toggle()
                    showKeymapSheet.toggle()
                }
                Button("button.OK") {
                    closeView.toggle()
                }
                .tint(.accentColor)
                .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(currentTask != .none)
        .onChange(of: resetSettingsCompletedAlert) { _ in
            ToastVM.shared.showToast(
                toastType: .notice,
                toastDetails: NSLocalizedString("settings.resetSettingsCompleted", comment: ""))
        }
        .onChange(of: closeView) { _ in
            dismiss()
        }
        .task(priority: .background) {
            hasPlayTools = viewModel.app.hasPlayTools()
            hasAlias = viewModel.app.hasAlias()
        }
        .padding()
        .frame(height: 400)
    }
}

struct KeymappingView: View {
    @Binding var settings: AppSettings
    @AppStorage("settings.settings.keymapping") private var keymapping = false
    @AppStorage("settings.settings.noKMOnInput") private var noKMOnInput = false
    @AppStorage("settings.settings.enableScrollWheel") private var enableScrollWheel = false
    var body: some View {
        ScrollView {
            VStack {
                HStack {
                    Toggle("settings.toggle.km", isOn: $settings.settings.keymapping)
                        .help("settings.toggle.km.help")
                    Spacer()
                    Toggle("settings.toggle.autoKM", isOn: $settings.settings.noKMOnInput)
                        .help("settings.toggle.autoKM.help")
                }
                HStack {
                    Toggle("settings.toggle.enableScrollWheel", isOn: $settings.settings.enableScrollWheel)
                        .help("settings.toggle.enableScrollWheel.help")
                    Spacer()
                }
                HStack {
                    Toggle("settings.toggle.disableBuiltinMouse", isOn: $settings.settings.disableBuiltinMouse)
                        .help("settings.toggle.disableBuiltinMouse.help")
                    Spacer()
                }
                HStack {
                    Text(String(
                        format: NSLocalizedString("settings.slider.mouseSensitivity", comment: ""),
                        settings.settings.sensitivity))
                    Spacer()
                    Slider(value: $settings.settings.sensitivity, in: 0...100, label: { EmptyView() })
                        .frame(width: 250)
                        .disabled(!settings.settings.keymapping)
                }
                Spacer()
            }
            .padding()
        }
    }
}

struct GraphicsView: View {
    @Binding var settings: AppSettings

    var body: some View {
        ScrollView {
            VStack {
                HStack {
                    Text("settings.picker.iosDevice")
                    Spacer()
                    Picker("", selection: $settings.settings.iosDeviceModel) {
                        Text("iPad Pro (12.9-inch) (1st gen) | A9X | 4GB").tag("iPad6,7")
                        Text("iPad Pro (12.9-inch) (3rd gen) | A12X | 4GB").tag("iPad8,6")
                        Text("iPad Pro (12.9-inch) (5th gen) | M1 | 8GB").tag("iPad13,8")
                        Text("iPad Pro (12.9-inch) (6th gen) | M2 | 8GB").tag("iPad14,5")
                        Text("iPad Pro (13-inch) (7th gen) | M4 | 8GB").tag("iPad16,6")
                        Divider()
                        Text("iPhone 13 Pro Max | A15 | 6GB").tag("iPhone14,3")
                        Text("iPhone 14 Pro Max | A16 | 6GB").tag("iPhone15,3")
                        Text("iPhone 15 Pro Max | A17 Pro | 8GB").tag("iPhone16,2")
                        Text("iPhone 16 Pro Max | A18 Pro | 8GB").tag("iPhone17,2")
                    }
                    .frame(width: 250)
                }
                HStack {
                    let isLandscape = settings.info.prefersLandscapePanel(for: settings.settings.iosDeviceModel)
                    let panel = DevicePanel.lookup(settings.settings.iosDeviceModel, isLandscape: isLandscape)
                    Spacer()
                    Text(
                        "\(panel.width) × \(panel.height) pt · " +
                        "\(panel.width * panel.scale) × \(panel.height * panel.scale) px"
                    )
                        .foregroundColor(.secondary)
                }
                VStack(alignment: .leading) {
                    Toggle("settings.toggle.disableDisplaySleep", isOn: $settings.settings.disableTimeout)
                        .help("settings.toggle.disableDisplaySleep.help")
                    Spacer()
                    Toggle("settings.toggle.hideTitleBar", isOn: $settings.settings.hideTitleBar)
                    Spacer()
                    Toggle("settings.toggle.floatingWindow", isOn: $settings.settings.floatingWindow)
                    Spacer()
                }
                Spacer()
            }
            .padding()
        }
    }
}

struct BypassesView: View {
    @Binding var settings: AppSettings
    @Binding var hasPlayTools: Bool?
    @Binding var task: BlockingTask
    @AppStorage("settings.settings.playChain") private var playChain = false
    @AppStorage("settings.settings.playChainDebugging") private var playChainDebugging = false
    @AppStorage("settings.settings.bypass") private var bypass = false
    @State private var hasIntrospection: Bool
    @State private var hasIosFrameworks: Bool

    var app: PlayApp

    init(settings: Binding<AppSettings>,
         hasPlayTools: Binding<Bool?>,
         task: Binding<BlockingTask>,
         app: PlayApp) {
        self._settings = settings
        self._hasPlayTools = hasPlayTools
        self._task = task
        self.app = app

        let lsEnvironment = app.info.lsEnvironment["DYLD_LIBRARY_PATH"] ?? ""
        self.hasIntrospection = lsEnvironment.contains(PlayApp.introspection)
        self.hasIosFrameworks = lsEnvironment.contains(PlayApp.iosFrameworks)
    }

    var body: some View {
        ScrollView {
            VStack {
                HStack(alignment: .center) {
                    Toggle("settings.playChain.enable", isOn: $settings.settings.playChain)
                        .help("settings.playChain.help")
                        .disabled(!(hasPlayTools ?? true))
                    Spacer()
                    Toggle("settings.playChain.debugging", isOn: $settings.settings.playChainDebugging)
                        .disabled(!settings.settings.playChain)
                }
                Spacer()
                    .frame(height: 20)
                HStack {
                    Toggle("settings.toggle.jbBypass", isOn: $settings.settings.bypass)
                        .help("settings.toggle.jbBypass.help")
                    Spacer()
                }
                Spacer()
                HStack {
                    Toggle("settings.toggle.introspection", isOn: $hasIntrospection)
                        .help("settings.toggle.introspection.help")
                        .toggleStyle(.async($task, role: .introspection))
                    Spacer()
                }
                Spacer()
                HStack {
                    Toggle("settings.toggle.iosFrameworks", isOn: $hasIosFrameworks)
                        .help("settings.toggle.iosFrameworks.help")
                        .toggleStyle(.async($task, role: .iosFrameworks))
                    Spacer()
                }
                Spacer()
                HStack {
                    Toggle("settings.toggle.checkMicPermissionSync", isOn: $settings.settings.checkMicPermissionSync)
                        .help("settings.toggle.checkMicPermissionSync.help")
                    Spacer()
                }
                Spacer()
                HStack {
                    Toggle("settings.toggle.blockSleepSpamming", isOn: $settings.settings.blockSleepSpamming)
                        .help("settings.toggle.blockSleepSpamming.help")
                    Spacer()
                }
            }
            .padding()
        }
        .onChange(of: hasIntrospection) {_ in
            task = .introspection
            Task {
                _ = await app.changeDyldLibraryPath(set: hasIntrospection, path: PlayApp.introspection)
                task = .none
            }
        }
        .onChange(of: hasIosFrameworks) {_ in
            task = .iosFrameworks
            Task {
                _ = await app.changeDyldLibraryPath(set: hasIosFrameworks, path: PlayApp.iosFrameworks)
                task = .none
            }
        }
    }
}

struct MiscView: View {
    @Binding var settings: AppSettings
    @Binding var closeView: Bool
    @Binding var hasPlayTools: Bool?
    @Binding var hasAlias: Bool?
    @Binding var task: BlockingTask
    @AppStorage("settings.settings.discordActivity.enable") private var discordActivity = false
    @AppStorage("settings.settings.metalHUD") private var metalHUD = false
    @AppStorage("settings.openWithLLDB") private var openWithLLDB = false
    @AppStorage("settings.openLLDBWithTerminal") private var openLLDBWithTerminal = false
    @AppStorage("settings.customPluginsWarningShown") private var hasShownCustomPluginWarning = false
    @State var showPopover = false
    @State private var userDylibs: [URL] = []
    @State private var showCustomPluginWarning = false
    var app: PlayApp
    @State var applicationCategoryType: LSApplicationCategoryType
    var body: some View {
        ScrollView {
            VStack {
                HStack {
                    Text("settings.applicationCategoryType")
                    Spacer()
                    if task == .applicationCategoryType {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 16, height: 16)
                    }
                    Picker("", selection: $applicationCategoryType) {
                        ForEach(LSApplicationCategoryType.allCases, id: \.rawValue) { value in
                            Text(value.localizedName)
                                .tag(value)
                        }
                    }
                    .frame(width: 225)
                    .onChange(of: applicationCategoryType) { _ in
                        task = .applicationCategoryType
                        app.info.applicationCategoryType = applicationCategoryType
                        Task.detached {
                            do {
                                try await Shell.signApp(app.executable)

                                Task { @MainActor in
                                    task = .none
                                }
                            } catch {
                                Log.shared.error(error)
                            }
                        }
                    }
                }
                HStack {
                    Toggle("settings.toggle.discord", isOn: $settings.settings.discordActivity.enable)
                    Spacer()
                    Button("settings.button.discord") { showPopover = true }
                        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
                            VStack {
                                HStack {
                                    Text("settings.text.applicationID")
                                        .frame(width: 90)
                                    TextField("", text: $settings.settings.discordActivity.applicationID)
                                        .frame(minWidth: 200, maxWidth: 200)
                                }.padding([.horizontal, .top])
                                HStack {
                                    Text("settings.text.details")
                                        .frame(width: 90)
                                        .help("settings.text.details.help")
                                    TextField("", text: $settings.settings.discordActivity.details)
                                        .frame(minWidth: 200, maxWidth: 200)
                                }.padding(.horizontal)
                                HStack {
                                    Text("settings.text.state")
                                        .frame(width: 90)
                                        .help("settings.text.state.help")
                                    TextField("", text: $settings.settings.discordActivity.state)
                                        .frame(minWidth: 200, maxWidth: 200)
                                }.padding(.horizontal)
                                HStack {
                                    Text("settings.text.image")
                                        .help("settings.text.image.help")
                                        .frame(width: 90)
                                    TextField("", text: $settings.settings.discordActivity.image)
                                        .frame(minWidth: 200, maxWidth: 200)
                                }.padding(.horizontal)
                                HStack {
                                    Button("settings.button.clearActivity") {
                                        settings.settings.discordActivity = DiscordActivity()
                                        showPopover = false
                                    }
                                    Button("button.OK") { showPopover = false }
                                }.padding(.bottom)
                            }
                        }
                }.disabled(!(hasPlayTools ?? true))
                HStack {
                    HStack {
                        Toggle("settings.toggle.hud", isOn: $settings.settings.metalHUD)
                            .disabled(!isVenturaGreater())
                            .help(!isVenturaGreater() ? "settings.unavailable.hud" : "")
                        Spacer()
                        HStack {
                            Text("settings.text.debugger")
                            VStack(alignment: .leading) {
                                HStack {
                                    Toggle("", isOn: $settings.openWithLLDB)
                                        .labelsHidden()
                                    Text("settings.toggle.lldb")
                                }

                                HStack {
                                    Toggle("", isOn: $settings.openLLDBWithTerminal)
                                        .labelsHidden()
                                        .disabled(!settings.openWithLLDB)
                                    Text("settings.toggle.lldbWithTerminal")
                                }
                            }
                        }
                    }
                }
                HStack {
                    Toggle("settings.toggle.rootWorkDir", isOn: $settings.settings.rootWorkDir)
                        .disabled(!(hasPlayTools ?? true))
                        .help("settings.toggle.rootWorkDir.help")
                    Spacer()
                }
                HStack {
                    Toggle("settings.toggle.limitMotionUpdateFrequency",
                           isOn: $settings.settings.limitMotionUpdateFrequency)
                        .disabled(!(hasPlayTools ?? true))
                        .help("settings.toggle.limitMotionUpdateFrequency.help")
                    Spacer()
                }
                HStack {
                    Toggle("settings.toggle.ignoreUnityKeyboardInitializationError",
                           isOn: $settings.settings.ignoreUnityKeyboardInitializationError)
                        .disabled(!(hasPlayTools ?? true))
                        .help("settings.toggle.ignoreUnityKeyboardInitializationError.help")
                    Spacer()
                }
                CustomDylibView(app: app,
                                showCustomPluginWarning: $showCustomPluginWarning,
                                hasShownCustomPluginWarning: $hasShownCustomPluginWarning,
                                hasPlayTools: $hasPlayTools,
                                userDylibs: $userDylibs)
                HStack {
                    Spacer()
                    Button {
                        task = .playTools
                        Task(priority: .userInitiated) {
                            if hasPlayTools ?? true {
                                await PlayTools.removeFromApp(app.executable)
                            } else {
                                do {
                                    try await PlayTools.installInIPA(app.executable)
                                } catch {
                                    Log.shared.error(error)
                                }
                            }

                            Task { @MainActor in
                                AppsVM.shared.filteredApps = []
                                AppsVM.shared.fetchApps()
                            }

                            task = .none
                            closeView.toggle()
                        }
                    } label: {
                        Text((hasPlayTools ?? true) ? "settings.removePlayTools" : "alert.install.injectPlayTools")
                            .opacity(task == .playTools ? 0 : 1)
                            .overlay {
                                if task == .playTools {
                                    ProgressView().scaleEffect(0.5)
                                }
                            }
                    }
                    .buttonStyle(.borderedProminent).tint(Color.red)
                }
            }
            .padding()
        }
    }

    func isVenturaGreater() -> Bool {
        if #available(macOS 13.0, *) {
            return true
        } else {
            return false
        }
    }

}

struct CustomDylibView: View {
    var app: PlayApp
    @Binding var showCustomPluginWarning: Bool
    @Binding var hasShownCustomPluginWarning: Bool
    @Binding var hasPlayTools: Bool?
    @Binding var userDylibs: [URL]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("settings.customPlugins.title")
                    .font(.headline)
                Spacer()
                Button {
                    if hasShownCustomPluginWarning {
                        selectAndAddDylib()
                    } else {
                        showCustomPluginWarning = true
                    }
                } label: {
                    Label("settings.customPlugins.add", systemImage: "plus")
                }
            }
            if userDylibs.isEmpty {
                Text("settings.customPlugins.empty")
                    .foregroundColor(.secondary)
                    .font(.caption)
            } else {
                ForEach(userDylibs, id: \.self) { dylib in
                    HStack {
                        Text(dylib.lastPathComponent)
                        Spacer()
                        Button {
                            removeDylib(dylib)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .disabled(!(hasPlayTools ?? true))
        .onAppear {
            reloadUserDylibs()
        }
        .alert("settings.customPlugins.warningTitle", isPresented: $showCustomPluginWarning) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.customPlugins.warningConfirm", role: .destructive) {
                hasShownCustomPluginWarning = true
                selectAndAddDylib()
            }
        } message: {
            Text("settings.customPlugins.warningMessage")
        }
    }
    private func reloadUserDylibs() {
        userDylibs = PlayTools.userDylibs(bundleIdentifier: app.info.bundleIdentifier)
    }

    private func selectAndAddDylib() {
        NSOpenPanel.selectDylib { result in
            guard case .success(let url) = result else { return }
            Task(priority: .userInitiated) {
                do {
                    try PlayTools.addUserDylib(at: url,
                                               bundleIdentifier: app.info.bundleIdentifier,
                                               appExecutable: app.executable)
                } catch {
                    Log.shared.error(error)
                }
                Task { @MainActor in
                    reloadUserDylibs()
                }
            }
        }
    }

    private func removeDylib(_ url: URL) {
        Task(priority: .userInitiated) {
            do {
                try PlayTools.removeUserDylib(named: url.lastPathComponent,
                                              bundleIdentifier: app.info.bundleIdentifier,
                                              appExecutable: app.executable)
            } catch {
                Log.shared.error(error)
            }
            Task { @MainActor in
                reloadUserDylibs()
            }
        }
    }

}

struct InfoView: View {
    @State var info: AppInfo
    @State var hasPlayTools: Bool

    private var appPath: String {
        info.url.deletingLastPathComponent().path
    }

    var body: some View {
        List {
            HStack {
                Text("settings.info.displayName")
                Spacer()
                Text("\(info.displayName)")
            }
            HStack {
                Text("settings.info.bundleName")
                Spacer()
                Text("\(info.bundleName)")
            }
            HStack {
                Text("settings.info.bundleIdentifier")
                Spacer()
                Text("\(info.bundleIdentifier)")
            }
            HStack {
                Text("settings.info.bundleVersion")
                Spacer()
                Text("\(info.bundleVersion)")
            }
            HStack {
                Text("settings.applicationCategoryType") + Text(":")
                Spacer()
                Text("\(info.applicationCategoryType.rawValue)")
            }
            HStack {
                Text("settings.info.executableName")
                Spacer()
                Text("\(info.executableName)")
            }
            HStack {
                Text("settings.info.minimumOSVersion")
                Spacer()
                Text("\(info.minimumOSVersion)")
            }
            HStack {
                Text("settings.info.playTools")
                Spacer()
                Text(hasPlayTools ? "button.Yes" : "button.No")
            }
            HStack {
                Text("settings.info.appPath")
                Spacer()
                Text(appPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                Text("settings.info.url")
                Spacer()
                Text("\(info.url.relativePath)")
            }
            HStack {
                Text("settings.info.alias")
                Spacer()
                Text("\(PlayApp.aliasDirectory.appendingPathComponent(info.bundleIdentifier))")
            }
        }
        .listStyle(.bordered(alternatesRowBackgrounds: true))
        .textSelection(.enabled)
        .padding()
    }
}

struct AsyncToggleStyle: ToggleStyle {
    @Binding var task: BlockingTask

    var role: BlockingTask

    func makeBody(configuration: Configuration) -> some View {
        if task == role {
            return AnyView(
                HStack(spacing: 3) {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 16, height: 16)

                    configuration.label
                }
            )
        } else {
            return AnyView(
                Toggle(isOn: configuration.$isOn) { configuration.label }
            )
        }
    }
}

extension ToggleStyle where Self == AsyncToggleStyle {
    static func async(_ task: Binding<BlockingTask>, role: BlockingTask) -> AsyncToggleStyle {
        AsyncToggleStyle(task: task, role: role)
    }
}
