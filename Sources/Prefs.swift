// Prefs.swift (CORE)
//
// Settings model, enums, ShortcutConfig and the lock-protected snapshots that background
// threads (event tap, window scans) read without touching the main actor.
// Every @Published property persists to UserDefaults.standard in didSet, refreshes the
// snapshots and posts Notification.Name.settingsChanged.

import Foundation
import AppKit
import Combine
import CoreGraphics

extension Notification.Name {
    static let settingsChanged = Notification.Name("com.example.alttabclone.settingsChanged")
}

// MARK: - Enums

enum HoldModifier: String, CaseIterable, Codable {
    case option, control, command

    var cgFlag: CGEventFlags {
        switch self {
        case .option:  return .maskAlternate
        case .control: return .maskControl
        case .command: return .maskCommand
        }
    }

    var label: String {
        switch self {
        case .option:  return "Option (\u{2325})"
        case .control: return "Control (\u{2303})"
        case .command: return "Command (\u{2318})"
        }
    }
}

enum AppsFilter: String, CaseIterable, Codable {
    case all, active
    var label: String { self == .all ? "All apps" : "Active app only" }
}

enum SpacesFilter: String, CaseIterable, Codable {
    case all, current
    var label: String { self == .all ? "All Spaces" : "Current Space only" }
}

enum ScreensFilter: String, CaseIterable, Codable {
    case all, switcherScreen
    var label: String { self == .all ? "All screens" : "Screen showing the switcher" }
}

enum ShowMode: String, CaseIterable, Codable {
    case show, hide, showAtEnd
    var label: String {
        switch self {
        case .show:      return "Show"
        case .hide:      return "Hide"
        case .showAtEnd: return "Show at the end"
        }
    }
}

enum AppearanceStyle: String, CaseIterable, Codable {
    case thumbnails, appIcons, titles
    var label: String {
        switch self {
        case .thumbnails: return "Thumbnails"
        case .appIcons:   return "App Icons"
        case .titles:     return "Titles"
        }
    }
}

enum AppearanceSize: String, CaseIterable, Codable {
    case small, medium, large
    var label: String {
        switch self {
        case .small:  return "Small"
        case .medium: return "Medium"
        case .large:  return "Large"
        }
    }
}

enum ThemeMode: String, CaseIterable, Codable {
    case system, light, dark
    var label: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }
}

enum ShowOnScreen: String, CaseIterable, Codable {
    case mouse, active, main
    var label: String {
        switch self {
        case .mouse:  return "Screen with the mouse"
        case .active: return "Screen of the active window"
        case .main:   return "Main screen"
        }
    }
}

// MARK: - ShortcutConfig

struct ShortcutConfig: Codable, Equatable {
    var enabled: Bool
    var triggerKeyCode: Int
    var apps: AppsFilter
    var spaces: SpacesFilter
    var screens: ScreensFilter
    var minimized: ShowMode
    var hidden: ShowMode
    var fullscreen: ShowMode
    /// Apps with no open window. `.show` is treated like `.showAtEnd` (placeholders always sort last).
    var windowless: ShowMode

    /// Option + Tab, all apps.
    static let defaultShortcut1 = ShortcutConfig(
        enabled: true, triggerKeyCode: 48, apps: .all, spaces: .all, screens: .all,
        minimized: .show, hidden: .show, fullscreen: .show, windowless: .showAtEnd)

    /// Option + ` (keycode 50), windows of the active app only.
    static let defaultShortcut2 = ShortcutConfig(
        enabled: true, triggerKeyCode: 50, apps: .active, spaces: .all, screens: .all,
        minimized: .show, hidden: .show, fullscreen: .show, windowless: .hide)
}

// MARK: - HotkeySnapshot

/// Immutable copy read by the event-tap thread. Stored behind a lock.
struct HotkeySnapshot: Sendable {
    var holdFlag: CGEventFlags
    var triggers: [Int?]                 // index 0, 1; nil = disabled
    var appearanceDelay: TimeInterval
    var ignoredBundleIDs: Set<String>    // lowercased
}

// MARK: - Locking helper

/// Minimal lock-protected box usable from any thread.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) { value = initial }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct SettingsSnapshotState {
    var hotkey: HotkeySnapshot
    var hidden: Set<String>
    var debug: Bool
}

/// Lives outside the @MainActor Settings class so background threads can reach it directly.
enum SettingsSnapshotStore {
    static let box = LockedValue(SettingsSnapshotState(
        hotkey: HotkeySnapshot(holdFlag: .maskAlternate, triggers: [48, 50],
                               appearanceDelay: 0.1, ignoredBundleIDs: []),
        hidden: [], debug: false))
}

// MARK: - Key labels

/// Display label for a virtual keycode (common keys), "Key <n>" otherwise.
func keyCodeLabel(_ code: Int) -> String {
    let table: [Int: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        36: "Return", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
        44: "/", 45: "N", 46: "M", 47: ".", 48: "Tab", 49: "Space", 50: "`", 51: "Delete",
        53: "Esc", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
        103: "F11", 105: "F13", 107: "F14", 109: "F10", 111: "F12", 113: "F15",
        118: "F4", 120: "F2", 122: "F1", 123: "Left", 124: "Right", 125: "Down", 126: "Up"
    ]
    return table[code] ?? "Key \(code)"
}

// MARK: - Settings

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()

    @Published var holdModifier: HoldModifier = .option { didSet { changed() } }
    @Published var shortcuts: [ShortcutConfig] = [.defaultShortcut1, .defaultShortcut2] {
        didSet {
            // Self-correction inside didSet does not re-enter didSet, so persist exactly once, after it.
            if shortcuts.count != 2 { shortcuts = Settings.normalized(shortcuts) }
            changed()
        }
    }
    @Published var appearanceDelayMs: Int = 100 {
        didSet {
            let c = min(max(appearanceDelayMs, 0), 500)
            if c != appearanceDelayMs { appearanceDelayMs = c }
            changed()
        }
    }
    @Published var style: AppearanceStyle = .thumbnails { didSet { changed() } }
    @Published var size: AppearanceSize = .medium { didSet { changed() } }
    @Published var theme: ThemeMode = .system { didSet { changed() } }
    @Published var showOn: ShowOnScreen = .mouse { didSet { changed() } }
    @Published var showWindowTitles: Bool = true { didSet { changed() } }
    @Published var showAppNames: Bool = true { didSet { changed() } }
    @Published var showStatusBadges: Bool = true { didSet { changed() } }
    @Published var showDockBadges: Bool = true { didSet { changed() } }
    @Published var fadeAnimations: Bool = true { didSet { changed() } }
    @Published var hoverSelects: Bool = true { didSet { changed() } }
    @Published var hoverButtons: Bool = true { didSet { changed() } }
    @Published var showMenuBarIcon: Bool = true { didSet { changed() } }
    @Published var hiddenBundleIDs: Set<String> = [] {
        didSet {
            let l = Set(hiddenBundleIDs.map { $0.lowercased() })
            if l != hiddenBundleIDs { hiddenBundleIDs = l }
            changed()
        }
    }
    @Published var ignoredBundleIDs: Set<String> = [] {
        didSet {
            let l = Set(ignoredBundleIDs.map { $0.lowercased() })
            if l != ignoredBundleIDs { ignoredBundleIDs = l }
            changed()
        }
    }
    @Published var debugLogging: Bool = false { didSet { changed() } }

    private var isLoading = false

    private enum Key {
        static let holdModifier = "holdModifier"
        static let shortcuts = "shortcuts"
        static let delay = "appearanceDelayMs"
        static let style = "style"
        static let size = "size"
        static let theme = "theme"
        static let showOn = "showOn"
        static let showWindowTitles = "showWindowTitles"
        static let showAppNames = "showAppNames"
        static let showStatusBadges = "showStatusBadges"
        static let showDockBadges = "showDockBadges"
        static let fadeAnimations = "fadeAnimations"
        static let hoverSelects = "hoverSelects"
        static let hoverButtons = "hoverButtons"
        static let showMenuBarIcon = "showMenuBarIcon"
        static let hidden = "hiddenBundleIDs"
        static let ignored = "ignoredBundleIDs"
        static let debug = "debugLogging"
        static let legacyBlacklist = "blacklistedBundleIDs"
    }

    private init() {
        isLoading = true
        load()
        isLoading = false
        refreshSnapshots()
    }

    // MARK: Snapshots (any thread)

    nonisolated static func hotkeySnapshot() -> HotkeySnapshot {
        SettingsSnapshotStore.box.current.hotkey
    }

    nonisolated static func hiddenBundleIDsSnapshot() -> Set<String> {
        SettingsSnapshotStore.box.current.hidden
    }

    nonisolated static func debugLoggingEnabled() -> Bool {
        SettingsSnapshotStore.box.current.debug
    }

    /// Always exactly two shortcuts; missing ones fall back to the defaults. When both enabled
    /// shortcuts share a trigger, shortcut 2 is reset to its default trigger (or disabled when the
    /// default collides as well).
    nonisolated static func normalized(_ v: [ShortcutConfig]) -> [ShortcutConfig] {
        var out = Array(v.prefix(2))
        if out.count < 1 { out.append(ShortcutConfig.defaultShortcut1) }
        if out.count < 2 { out.append(ShortcutConfig.defaultShortcut2) }
        if out[0].enabled && out[1].enabled && out[0].triggerKeyCode == out[1].triggerKeyCode {
            out[1].triggerKeyCode = ShortcutConfig.defaultShortcut2.triggerKeyCode
            if out[1].triggerKeyCode == out[0].triggerKeyCode { out[1].enabled = false }
        }
        return out
    }

    // MARK: Convenience

    /// Adds or removes a bundle id from the "hide from switcher" list. Returns true when now hidden.
    @discardableResult
    func toggleHidden(_ bundleID: String) -> Bool {
        let b = bundleID.lowercased()
        guard !b.isEmpty else { return false }
        if hiddenBundleIDs.contains(b) { hiddenBundleIDs.remove(b); return false }
        hiddenBundleIDs.insert(b)
        return true
    }

    @discardableResult
    func toggleIgnored(_ bundleID: String) -> Bool {
        let b = bundleID.lowercased()
        guard !b.isEmpty else { return false }
        if ignoredBundleIDs.contains(b) { ignoredBundleIDs.remove(b); return false }
        ignoredBundleIDs.insert(b)
        return true
    }

    func resetAll() {
        isLoading = true
        holdModifier = .option
        shortcuts = [.defaultShortcut1, .defaultShortcut2]
        appearanceDelayMs = 100
        style = .thumbnails
        size = .medium
        theme = .system
        showOn = .mouse
        showWindowTitles = true
        showAppNames = true
        showStatusBadges = true
        showDockBadges = true
        fadeAnimations = true
        hoverSelects = true
        hoverButtons = true
        showMenuBarIcon = true
        hiddenBundleIDs = []
        ignoredBundleIDs = []
        debugLogging = false
        isLoading = false
        changed()
    }

    // MARK: Persistence

    private func changed() {
        guard !isLoading else { return }
        save()
        refreshSnapshots()
        NotificationCenter.default.post(name: .settingsChanged, object: nil)
    }

    private func refreshSnapshots() {
        let triggers: [Int?] = (0..<2).map { (i: Int) -> Int? in
            guard i < shortcuts.count, shortcuts[i].enabled else { return nil }
            return shortcuts[i].triggerKeyCode
        }
        let snap = HotkeySnapshot(
            holdFlag: holdModifier.cgFlag,
            triggers: triggers,
            appearanceDelay: Double(appearanceDelayMs) / 1000.0,
            ignoredBundleIDs: ignoredBundleIDs)
        let hidden = hiddenBundleIDs
        let dbg = debugLogging
        SettingsSnapshotStore.box.withLock { state in
            state.hotkey = snap
            state.hidden = hidden
            state.debug = dbg
        }
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(holdModifier.rawValue, forKey: Key.holdModifier)
        if let data = try? JSONEncoder().encode(shortcuts) { d.set(data, forKey: Key.shortcuts) }
        d.set(appearanceDelayMs, forKey: Key.delay)
        d.set(style.rawValue, forKey: Key.style)
        d.set(size.rawValue, forKey: Key.size)
        d.set(theme.rawValue, forKey: Key.theme)
        d.set(showOn.rawValue, forKey: Key.showOn)
        d.set(showWindowTitles, forKey: Key.showWindowTitles)
        d.set(showAppNames, forKey: Key.showAppNames)
        d.set(showStatusBadges, forKey: Key.showStatusBadges)
        d.set(showDockBadges, forKey: Key.showDockBadges)
        d.set(fadeAnimations, forKey: Key.fadeAnimations)
        d.set(hoverSelects, forKey: Key.hoverSelects)
        d.set(hoverButtons, forKey: Key.hoverButtons)
        d.set(showMenuBarIcon, forKey: Key.showMenuBarIcon)
        d.set(Array(hiddenBundleIDs).sorted(), forKey: Key.hidden)
        d.set(Array(ignoredBundleIDs).sorted(), forKey: Key.ignored)
        d.set(debugLogging, forKey: Key.debug)
    }

    private func load() {
        let d = UserDefaults.standard

        func flag(_ key: String, _ fallback: Bool) -> Bool {
            d.object(forKey: key) == nil ? fallback : d.bool(forKey: key)
        }

        if let s = d.string(forKey: Key.holdModifier), let v = HoldModifier(rawValue: s) { holdModifier = v }
        if let data = d.data(forKey: Key.shortcuts),
           let v = try? JSONDecoder().decode([ShortcutConfig].self, from: data) {
            shortcuts = Settings.normalized(v)
        }
        if d.object(forKey: Key.delay) != nil {
            appearanceDelayMs = min(max(d.integer(forKey: Key.delay), 0), 500)
        }
        if let s = d.string(forKey: Key.style), let v = AppearanceStyle(rawValue: s) { style = v }
        if let s = d.string(forKey: Key.size), let v = AppearanceSize(rawValue: s) { size = v }
        if let s = d.string(forKey: Key.theme), let v = ThemeMode(rawValue: s) { theme = v }
        if let s = d.string(forKey: Key.showOn), let v = ShowOnScreen(rawValue: s) { showOn = v }
        showWindowTitles = flag(Key.showWindowTitles, true)
        showAppNames = flag(Key.showAppNames, true)
        showStatusBadges = flag(Key.showStatusBadges, true)
        showDockBadges = flag(Key.showDockBadges, true)
        fadeAnimations = flag(Key.fadeAnimations, true)
        hoverSelects = flag(Key.hoverSelects, true)
        hoverButtons = flag(Key.hoverButtons, true)
        showMenuBarIcon = flag(Key.showMenuBarIcon, true)
        debugLogging = flag(Key.debug, false)

        // One-time migration of the v8 blacklist into "hide from switcher".
        if let arr = d.stringArray(forKey: Key.hidden) {
            hiddenBundleIDs = Set(arr.map { $0.lowercased() })
        } else if let old = d.stringArray(forKey: Key.legacyBlacklist) {
            let migrated = Set(old.map { $0.lowercased() })
            hiddenBundleIDs = migrated
            d.set(Array(migrated).sorted(), forKey: Key.hidden)
        }
        if d.object(forKey: Key.legacyBlacklist) != nil { d.removeObject(forKey: Key.legacyBlacklist) }

        if let arr = d.stringArray(forKey: Key.ignored) {
            ignoredBundleIDs = Set(arr.map { $0.lowercased() })
        }
    }
}
