// SettingsUI.swift (UI)
//
// Settings window: a standard titled NSWindow hosting a SwiftUI TabView (General, Controls,
// Appearance, Exceptions, About). The window is created lazily; its SwiftUI content is torn down
// when the window closes so no timers or tasks run while Settings is not open. The app runs with the
// .regular activation policy only while the window is open.

import AppKit
import SwiftUI
import Combine
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Window controller

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?

    var isOpen: Bool { window?.isVisible ?? false }

    func show() {
        let win: NSWindow
        if let existing = window {
            win = existing
        } else {
            win = makeWindow()
            window = win
        }
        if !(win.contentView is NSHostingView<SettingsRootView>) {
            win.contentView = NSHostingView(rootView: SettingsRootView(settings: Settings.shared))
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Drop the SwiftUI tree once the window is gone (stops the About tab status polling).
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self = self, let w = self.window, !w.isVisible else { return }
                w.contentView = nil
            }
        }
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        w.title = "AltTabClone Settings"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        return w
    }
}

// MARK: - Shared helpers

/// Enums that can be shown in a Picker.
protocol SettingsOption: Hashable, CaseIterable {
    var label: String { get }
}

extension HoldModifier: SettingsOption {}
extension AppsFilter: SettingsOption {}
extension SpacesFilter: SettingsOption {}
extension ScreensFilter: SettingsOption {}
extension ShowMode: SettingsOption {}
extension AppearanceStyle: SettingsOption {}
extension AppearanceSize: SettingsOption {}
extension ThemeMode: SettingsOption {}
extension ShowOnScreen: SettingsOption {}

@MainActor
struct OptionPicker<E: SettingsOption>: View {
    let title: String
    @Binding var selection: E
    var options: [E] = Array(E.allCases)

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { option in
                Text(option.label).tag(option)
            }
        }
    }
}

/// Binding into `Settings.shared.shortcuts[index]`. Every access is index-checked; a missing entry
/// reads the default shortcut and ignores writes.
@MainActor
func shortcutBinding<T: Sendable>(_ settings: Settings, _ index: Int,
                                  _ keyPath: WritableKeyPath<ShortcutConfig, T>) -> Binding<T> {
    let defaults: [ShortcutConfig] = [ShortcutConfig.defaultShortcut1, ShortcutConfig.defaultShortcut2]
    let safeIndex: Int = min(max(index, 0), 1)
    return Binding<T>(
        get: {
            MainActor.assumeIsolated { () -> T in
                let list: [ShortcutConfig] = settings.shortcuts
                if list.indices.contains(safeIndex) { return list[safeIndex][keyPath: keyPath] }
                return defaults[safeIndex][keyPath: keyPath]
            }
        },
        set: { newValue in
            MainActor.assumeIsolated {
                var list: [ShortcutConfig] = settings.shortcuts
                guard list.indices.contains(safeIndex) else { return }
                list[safeIndex][keyPath: keyPath] = newValue
                settings.shortcuts = list
            }
        })
}

/// "Apps without windows" only offers Hide / Show at the end; a stored `.show` behaves like `.showAtEnd`.
@MainActor
func windowlessBinding(_ settings: Settings, _ index: Int) -> Binding<ShowMode> {
    let base: Binding<ShowMode> = shortcutBinding(settings, index, \.windowless)
    return Binding<ShowMode>(
        get: {
            let v: ShowMode = base.wrappedValue
            return v == .show ? ShowMode.showAtEnd : v
        },
        set: { newValue in
            base.wrappedValue = newValue
        })
}

/// Removes its NSEvent monitor when it goes away (safe from any thread).
final class SettingsMonitorBox {
    var token: Any?
    deinit {
        if let t = token { NSEvent.removeMonitor(t) }
    }
}

/// Captures the next key press through a local monitor. Esc cancels without changing anything.
@MainActor
final class KeyRecorder: ObservableObject {
    @Published var isRecording = false
    private let box = SettingsMonitorBox()

    func start(onKey: @escaping (Int) -> Void) {
        stop()
        isRecording = true
        box.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = Int(event.keyCode)
            MainActor.assumeIsolated { self?.finish(code: code, onKey: onKey) }
            return nil
        }
    }

    func stop() {
        if let t = box.token { NSEvent.removeMonitor(t) }
        box.token = nil
        if isRecording { isRecording = false }
    }

    private func finish(code: Int, onKey: (Int) -> Void) {
        stop()
        if code != 53 { onKey(code) }
    }
}

// MARK: - Root

@MainActor
struct SettingsRootView: View {
    @ObservedObject var settings: Settings

    var body: some View {
        TabView {
            SettingsGeneralTab(settings: settings)
                .tabItem { Label("General", systemImage: "gearshape") }
            SettingsControlsTab(settings: settings)
                .tabItem { Label("Controls", systemImage: "keyboard") }
            SettingsAppearanceTab(settings: settings)
                .tabItem { Label("Appearance", systemImage: "paintbrush") }
            SettingsExceptionsTab(settings: settings)
                .tabItem { Label("Exceptions", systemImage: "nosign") }
            SettingsAboutTab(settings: settings)
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 640, height: 560)
    }
}

// MARK: - General

@MainActor
struct SettingsGeneralTab: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            Section("Mouse") {
                Toggle("Hovering a window selects it", isOn: $settings.hoverSelects)
                Toggle("Show close, minimize, full screen and quit buttons on the selected window",
                       isOn: $settings.hoverButtons)
            }
            Section("Animation") {
                Toggle("Fade the switcher in and out", isOn: $settings.fadeAnimations)
            }
            Section("Menu bar") {
                Toggle("Show the menu bar icon", isOn: $settings.showMenuBarIcon)
                Text("With the icon hidden, launch AltTabClone again to open these settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Controls

private struct CheatRow: Identifiable {
    let id: String
    let keys: String
    let text: String
}

@MainActor
struct SettingsControlsTab: View {
    @ObservedObject var settings: Settings

    private static let cheatSheet: [CheatRow] = [
        CheatRow(id: "trigger", keys: "Trigger, Shift+Trigger", text: "Next / previous window"),
        CheatRow(id: "arrows", keys: "Arrow keys", text: "Move in the grid (up / down move one row)"),
        CheatRow(id: "esc", keys: "Esc", text: "Cancel (leaves search first)"),
        CheatRow(id: "go", keys: "Space, Return", text: "Switch to the selected window now"),
        CheatRow(id: "w", keys: "W", text: "Close the window"),
        CheatRow(id: "m", keys: "M", text: "Minimize or restore the window"),
        CheatRow(id: "h", keys: "H", text: "Hide or unhide the app"),
        CheatRow(id: "q", keys: "Q", text: "Quit the app"),
        CheatRow(id: "f", keys: "F", text: "Toggle full screen"),
        CheatRow(id: "s", keys: "S, /", text: "Search (type to filter by title and app name)")
    ]

    var body: some View {
        let list: [ShortcutConfig] = settings.shortcuts
        let clash: Bool = list.count == 2 && list[0].enabled && list[1].enabled
            && list[0].triggerKeyCode == list[1].triggerKeyCode
        Form {
            Section("Hold key") {
                OptionPicker(title: "Hold while pressing a trigger key", selection: $settings.holdModifier)
                Text("Release the hold key to switch to the selected window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(0..<2, id: \.self) { i in
                ShortcutSettingsSection(settings: settings, index: i)
            }
            if clash {
                Section {
                    Text("Both shortcuts use the same trigger key. Only the first one will work.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Section("Timing") {
                LabeledContent("Appearance delay") {
                    HStack {
                        Slider(value: delayBinding, in: 0...500, step: 10)
                            .frame(width: 220)
                        Text("\(settings.appearanceDelayMs) ms")
                            .monospacedDigit()
                            .frame(width: 60, alignment: .trailing)
                    }
                }
                Text("If you release the hold key before the switcher appears, AltTabClone switches without showing it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("While the switcher is open") {
                ForEach(Self.cheatSheet) { row in
                    LabeledContent(row.keys, value: row.text)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var delayBinding: Binding<Double> {
        let s: Settings = settings
        return Binding<Double>(
            get: { MainActor.assumeIsolated { () -> Double in Double(s.appearanceDelayMs) } },
            set: { newValue in
                MainActor.assumeIsolated { s.appearanceDelayMs = Int(newValue.rounded()) }
            })
    }
}

@MainActor
struct ShortcutSettingsSection: View {
    @ObservedObject var settings: Settings
    let index: Int
    @StateObject private var recorder = KeyRecorder()

    var body: some View {
        let enabledBinding: Binding<Bool> = shortcutBinding(settings, index, \.enabled)
        let appsBinding: Binding<AppsFilter> = shortcutBinding(settings, index, \.apps)
        let spacesBinding: Binding<SpacesFilter> = shortcutBinding(settings, index, \.spaces)
        let screensBinding: Binding<ScreensFilter> = shortcutBinding(settings, index, \.screens)
        let minimizedBinding: Binding<ShowMode> = shortcutBinding(settings, index, \.minimized)
        let hiddenBinding: Binding<ShowMode> = shortcutBinding(settings, index, \.hidden)
        let fullscreenBinding: Binding<ShowMode> = shortcutBinding(settings, index, \.fullscreen)
        let windowlessChoice: Binding<ShowMode> = windowlessBinding(settings, index)
        let isEnabled: Bool = enabledBinding.wrappedValue

        Section("Shortcut \(index + 1)") {
            Toggle("Enabled", isOn: enabledBinding)
            Group {
                LabeledContent("Trigger key") {
                    HStack(spacing: 10) {
                        Text(recorder.isRecording ? "Press a key (Esc cancels)" : keyCodeLabel(currentTriggerCode))
                            .foregroundStyle(recorder.isRecording ? Color.orange : Color.primary)
                        Button(recorder.isRecording ? "Cancel" : "Record") { toggleRecording() }
                    }
                }
                OptionPicker(title: "Show windows of", selection: appsBinding)
                OptionPicker(title: "Spaces", selection: spacesBinding)
                OptionPicker(title: "Screens", selection: screensBinding)
                OptionPicker(title: "Minimized windows", selection: minimizedBinding)
                OptionPicker(title: "Windows of hidden apps", selection: hiddenBinding)
                OptionPicker(title: "Full screen windows", selection: fullscreenBinding)
                OptionPicker(title: "Apps with no open window", selection: windowlessChoice,
                             options: [ShowMode.hide, ShowMode.showAtEnd])
            }
            .disabled(!isEnabled)
        }
        .onDisappear { recorder.stop() }
    }

    private var currentTriggerCode: Int {
        let list: [ShortcutConfig] = settings.shortcuts
        if list.indices.contains(index) { return list[index].triggerKeyCode }
        return index == 0 ? 48 : 50
    }

    private func toggleRecording() {
        if recorder.isRecording {
            recorder.stop()
        } else {
            recorder.start { code in setTrigger(code) }
        }
    }

    /// Keys that are navigation / action keys inside the open switcher (Esc, Return, keypad Enter,
    /// Space, Delete, arrows, W, M, H, Q, F, S, `/`) can never be a trigger.
    private static let reservedTriggerCodes: Set<Int> = [53, 36, 76, 49, 51, 123, 124, 125, 126,
                                                         13, 46, 4, 12, 3, 1, 44]

    private func setTrigger(_ code: Int) {
        var list: [ShortcutConfig] = settings.shortcuts
        guard list.indices.contains(index) else { return }
        let other: Int = (index == 0) ? 1 : 0
        let clashes: Bool = list.indices.contains(other) && list[other].enabled
            && list[other].triggerKeyCode == code
        if ShortcutSettingsSection.reservedTriggerCodes.contains(code) || clashes {
            NSSound.beep()
            return
        }
        list[index].triggerKeyCode = code
        settings.shortcuts = list
    }
}

// MARK: - Appearance

@MainActor
struct SettingsAppearanceTab: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            Section("Look") {
                OptionPicker(title: "Style", selection: $settings.style)
                OptionPicker(title: "Size", selection: $settings.size)
                OptionPicker(title: "Theme", selection: $settings.theme)
                OptionPicker(title: "Show on", selection: $settings.showOn)
            }
            Section("Tile content") {
                Toggle("Show window titles", isOn: $settings.showWindowTitles)
                Toggle("Show app names", isOn: $settings.showAppNames)
                Toggle("Show status badges (minimized, hidden, full screen, Space number)",
                       isOn: $settings.showStatusBadges)
                Toggle("Show Dock badges (unread counts)", isOn: $settings.showDockBadges)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Exceptions

struct ResolvedApp {
    let name: String
    let icon: NSImage?
    let resolved: Bool
}

@MainActor
enum AppInfoResolver {
    private static var cache: [String: ResolvedApp] = [:]

    static func resolve(_ bundleID: String) -> ResolvedApp {
        if let hit = cache[bundleID] { return hit }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return ResolvedApp(name: bundleID, icon: nil, resolved: false)
        }
        var name: String = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        let icon: NSImage = NSWorkspace.shared.icon(forFile: url.path)
        let result = ResolvedApp(name: name, icon: icon, resolved: true)
        cache[bundleID] = result
        return result
    }
}

struct RunningAppChoice: Identifiable {
    let id: String      // lowercased bundle id
    let name: String
}

@MainActor
struct SettingsExceptionsTab: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            BundleListSection(
                title: "Hide from the switcher",
                caption: "Windows of these apps never appear in the switcher.",
                ids: $settings.hiddenBundleIDs)
            BundleListSection(
                title: "Ignore shortcuts in these apps",
                caption: "While one of these apps is in front, the shortcuts pass through to the app untouched.",
                ids: $settings.ignoredBundleIDs)
        }
        .formStyle(.grouped)
    }
}

@MainActor
struct BundleListSection: View {
    let title: String
    let caption: String
    @Binding var ids: Set<String>
    @State private var running: [RunningAppChoice] = []

    var body: some View {
        let sortedIDs: [String] = ids.sorted()
        let available: [RunningAppChoice] = running.filter { !ids.contains($0.id) }
        Section {
            if sortedIDs.isEmpty {
                Text("No apps in this list.").foregroundStyle(.secondary)
            }
            ForEach(sortedIDs, id: \.self) { bundleID in
                BundleRow(bundleID: bundleID) { ids.remove(bundleID) }
            }
            HStack {
                Menu("Add running app") {
                    if available.isEmpty {
                        Text("No other running apps")
                    }
                    ForEach(available) { choice in
                        Button(choice.name) { ids.insert(choice.id) }
                    }
                }
                .fixedSize()
                Button("Choose app...") { chooseApp() }
                Spacer()
            }
            .onAppear { refreshRunning() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
                refreshRunning()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
                refreshRunning()
            }
        } header: {
            Text(title)
        } footer: {
            Text(caption)
        }
    }

    private func refreshRunning() {
        var seen = Set<String>()
        var out: [RunningAppChoice] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bid = app.bundleIdentifier?.lowercased(), !bid.isEmpty else { continue }
            if seen.contains(bid) { continue }
            seen.insert(bid)
            let name: String = app.localizedName ?? bid
            out.append(RunningAppChoice(id: bid, name: name))
        }
        out.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        running = out
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let bid = Bundle(url: url)?.bundleIdentifier, !bid.isEmpty {
            ids.insert(bid.lowercased())
        } else {
            NSSound.beep()
        }
    }
}

@MainActor
struct BundleRow: View {
    let bundleID: String
    let onRemove: () -> Void

    var body: some View {
        let info: ResolvedApp = AppInfoResolver.resolve(bundleID)
        HStack(spacing: 10) {
            if let icon = info.icon {
                Image(nsImage: icon).resizable().frame(width: 24, height: 24)
            } else {
                Image(systemName: "app.dashed").frame(width: 24, height: 24).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(info.name)
                if info.resolved {
                    Text(bundleID).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Not installed").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(action: onRemove) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove from the list")
        }
    }
}

// MARK: - About

private enum SettingsRequest {
    static let accessibility = Notification.Name("AltTabCloneRequestAccessibility")
    static let screenRecording = Notification.Name("AltTabCloneRequestScreenRecording")
}

struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let onGrant: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(Color.green)
            } else {
                Label("Not granted", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
                Button("Grant...") { onGrant() }
            }
        }
    }
}

@MainActor
struct SettingsAboutTab: View {
    @ObservedObject var settings: Settings
    @State private var axGranted: Bool = AXIsProcessTrusted()
    @State private var screenGranted: Bool = CGPreflightScreenCaptureAccess()
    @State private var loginEnabled: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var loginNote: String? = nil
    @State private var confirmReset = false

    private var versionText: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return v ?? "unknown"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: versionText)
            }
            Section("Permissions") {
                PermissionRow(
                    title: "Accessibility",
                    detail: "Lists, focuses and closes windows, and catches the shortcut keys.",
                    granted: axGranted,
                    onGrant: { NotificationCenter.default.post(name: SettingsRequest.accessibility, object: nil) })
                PermissionRow(
                    title: "Screen Recording",
                    detail: "Captures the window thumbnails. Without it tiles show app icons only.",
                    granted: screenGranted,
                    onGrant: { NotificationCenter.default.post(name: SettingsRequest.screenRecording, object: nil) })
            }
            Section("Startup and diagnostics") {
                Toggle("Open at Login", isOn: $loginEnabled)
                if let note = loginNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Debug logging", isOn: $settings.debugLogging)
                Text("Writes a trace of the window classification to /tmp/alttabclone-debug.log.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Maintenance") {
                HStack {
                    Button("Reset all settings...") { confirmReset = true }
                    Button("Uninstall...") { showUninstallSteps() }
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: loginEnabled) { _, newValue in applyLogin(newValue) }
        .task {
            while !Task.isCancelled {
                await MainActor.run { refreshStatus() }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        .confirmationDialog("Reset all settings?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { settings.resetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Shortcuts, appearance and both app lists go back to their defaults.")
        }
    }

    private func refreshStatus() {
        let ax: Bool = AXIsProcessTrusted()
        let screen: Bool = CGPreflightScreenCaptureAccess()
        if axGranted != ax { axGranted = ax }
        if screenGranted != screen { screenGranted = screen }
        let status: SMAppService.Status = SMAppService.mainApp.status
        let actual: Bool = (status == .enabled)
        if loginEnabled != actual && loginNote == nil { loginEnabled = actual }
        if status == .requiresApproval {
            loginNote = "Approve AltTabClone in System Settings > General > Login Items."
        }
    }

    private func applyLogin(_ want: Bool) {
        let service = SMAppService.mainApp
        let isOn: Bool = (service.status == .enabled)
        guard want != isOn else { return }
        do {
            if want {
                try service.register()
            } else {
                try service.unregister()
            }
            loginNote = nil
        } catch {
            loginNote = "Could not change Open at Login: \(error.localizedDescription)"
        }
        let after: SMAppService.Status = service.status
        if after == .requiresApproval {
            loginNote = "Approve AltTabClone in System Settings > General > Login Items."
        }
        let actual: Bool = (after == .enabled)
        if loginEnabled != actual { loginEnabled = actual }
    }

    private func showUninstallSteps() {
        let bundleID: String = Bundle.main.bundleIdentifier ?? "com.example.alttabclone"
        let steps: String = """
        1. Turn off Open at Login in this tab, then quit AltTabClone from its menu bar icon.
        2. Delete AltTabClone.app (for example from /Applications).
        3. Optional: remove the saved settings with this command in Terminal:
           defaults delete \(bundleID)
        4. Optional: remove AltTabClone from System Settings > Privacy & Security, under Accessibility and Screen Recording.
        """
        let alert = NSAlert()
        alert.messageText = "Uninstall AltTabClone"
        alert.informativeText = steps
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Reveal App in Finder")
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
    }
}
