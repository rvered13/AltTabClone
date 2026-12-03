// App.swift (APP)
//
// AppDelegate, status item, permissions and the global hotkey state machine.
//
// Architecture in short:
//  * The CGEventTap lives on its own thread with its own run loop. Its C callback is a free function
//    that only touches lock-protected state (hotkeyState, hotkeyTapHandle) and Settings.hotkeySnapshot().
//    It never calls AppKit, AX, NSWorkspace or Settings.shared.
//  * The session state machine (idle | armed) is owned by that callback. Transitions happen
//    synchronously inside the callback; the main thread only receives ordered async messages
//    (sessionBegan / step / key / sessionEnded) and drives WindowManager and PeekHUD.
//  * Main keeps a small mirror of the session (HUD requested, accumulated steps) to implement the
//    quick tap: a release before the HUD appeared switches directly without ever showing the UI.
//  * Tap lifecycle: creation failure means "not trusted" (warning icon + 2 s permission timer that
//    stops itself once the tap is live). A 15 s health timer checks the tap and Accessibility trust.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Combine
import ServiceManagement

// MARK: - Messages from the tap thread to main

enum HotkeyKey: Sendable {
    case left, right, up, down
    case close, minimize, hide, quit, fullscreen
    case beginSearch, endSearch, backspace
    case text(String)
}

enum HotkeyMessage: Sendable {
    case sessionBegan(Int)
    case step(Int)
    case key(HotkeyKey)
    case sessionEnded(activate: Bool)
}

/// Entry points set once on main; read from the tap thread only to hop back to main.
enum HotkeyBridge {
    nonisolated(unsafe) static var handler: (@MainActor (HotkeyMessage) -> Void)?
    nonisolated(unsafe) static var tapStatus: (@MainActor (Int, Bool) -> Void)?
}

// MARK: - Tap-thread shared state (all behind locks)

struct HotkeyTapState {
    var armed = false
    var shortcutIndex = 0
    var searching = false
    /// Lowercased bundle id of the frontmost app, kept up to date by main.
    var frontBundleID = ""
    /// CFAbsoluteTimeGetCurrent() of the last session end (0 = never); used to swallow the tail of
    /// an auto-repeating trigger key right after a session closed.
    var lastSessionEnd: CFAbsoluteTime = 0
}

struct HotkeyTapHandle {
    var port: CFMachPort?
    var runLoop: CFRunLoop?
    var generation = 0
}

private let hotkeyState = LockedValue(HotkeyTapState())
private let hotkeyTapHandle = LockedValue(HotkeyTapHandle())

// Virtual keycodes
private let kcTab = 48
private let kcEsc = 53
private let kcReturn = 36
private let kcSpace = 49
private let kcDelete = 51
private let kcLeft = 123
private let kcRight = 124
private let kcDown = 125
private let kcUp = 126
private let kcW = 13
private let kcM = 46
private let kcH = 4
private let kcQ = 12
private let kcF = 3
private let kcS = 1
private let kcSlash = 44

/// US-layout fallback for search text while Option is the hold modifier (Option+letter produces
/// symbols such as "a-ring"). Only used when the event string is a non-ASCII, non-Hebrew symbol.
private let usKeyTable: [Int: String] = [
    0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
    11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
    18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 25: "9", 26: "7", 28: "8", 29: "0",
    31: "o", 32: "u", 34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m",
    27: "-", 43: ",", 47: "."
]

/// Copy of the current keyboard layout's 'uchr' data, refreshed on main, read by the tap thread.
private let keyLayoutData = LockedValue<Data?>(nil)

/// Main thread only (TIS is not thread safe). Caches kTISPropertyUnicodeKeyLayoutData.
@MainActor
private func refreshKeyboardLayoutCache() {
    var data: Data? = nil
    if let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
       let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) {
        let cf = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        data = cf as Data
    }
    keyLayoutData.withLock { $0 = data }
}

/// Translates a key press with the current layout, honouring only Shift and Caps Lock (so Option
/// as hold modifier does not turn letters into symbols, and non-Latin layouts type correctly).
/// nil when no layout data is cached or the result is empty / control / private-use.
private func layoutTranslatedText(keyCode: Int, flags: CGEventFlags) -> String? {
    guard let data = keyLayoutData.current, keyCode >= 0, keyCode < 0x7F else { return nil }
    var carbonMods: UInt32 = 0
    if flags.contains(.maskShift) { carbonMods |= 0x200 }        // shiftKey
    if flags.contains(.maskAlphaShift) { carbonMods |= 0x400 }   // alphaLock
    let modifierState: UInt32 = (carbonMods >> 8) & 0xFF
    var deadKeyState: UInt32 = 0
    var length = 0
    var chars = [UniChar](repeating: 0, count: 8)
    let keyboardType = UInt32(LMGetKbdType())
    let noDeadKeys: OptionBits = 1                               // kUCKeyTranslateNoDeadKeysMask
    let status: OSStatus = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
        guard let base = raw.baseAddress else { return -1 }
        let layoutPtr = base.assumingMemoryBound(to: UCKeyboardLayout.self)
        return UCKeyTranslate(layoutPtr, UInt16(keyCode), 0 /* kUCKeyActionDown */, modifierState,
                              keyboardType, noDeadKeys, &deadKeyState, 8, &length, &chars)
    }
    guard status == noErr, length > 0, length <= 8 else { return nil }
    let text = String(decoding: chars.prefix(length), as: UTF16.self)
    for u in text.unicodeScalars {
        let v = u.value
        if v < 0x20 || (0x7F...0x9F).contains(v) { return nil }          // control
        if (0xE000...0xF8FF).contains(v) { return nil }                  // private use
    }
    return text.isEmpty ? nil : text
}

// MARK: - Tap callback helpers (tap thread)

private func postHotkey(_ message: HotkeyMessage) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            if let h = HotkeyBridge.handler { h(message) }
        }
    }
}

/// True when a command-type modifier other than the hold modifier is down (Shift is allowed).
private func hasOtherCommandModifiers(_ flags: CGEventFlags, hold: CGEventFlags) -> Bool {
    let candidates: [CGEventFlags] = [.maskCommand, .maskAlternate, .maskControl]
    for f in candidates where f != hold {
        if flags.contains(f) { return true }
    }
    return false
}

/// Armed -> idle in one locked step; posts sessionEnded only if it was armed.
private func hotkeyEndSession(activate: Bool) {
    let wasArmed = hotkeyState.withLock { s -> Bool in
        let a = s.armed
        s.armed = false
        s.searching = false
        if a { s.lastSessionEnd = CFAbsoluteTimeGetCurrent() }
        return a
    }
    if wasArmed { postHotkey(.sessionEnded(activate: activate)) }
}

private func hotkeyReenableTap() {
    if let port = hotkeyTapHandle.current.port {
        CGEvent.tapEnable(tap: port, enable: true)
    }
}

/// Text typed while searching: layout translation first, the event string as fallback.
private func hotkeySearchText(_ event: CGEvent, keyCode: Int, flags: CGEventFlags, hold: CGEventFlags) -> String? {
    if hasOtherCommandModifiers(flags, hold: hold) { return nil }
    if let t = layoutTranslatedText(keyCode: keyCode, flags: flags) { return t }
    var buffer = [UniChar](repeating: 0, count: 8)
    var length = 0
    event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &buffer)
    var text = String(decoding: Array(buffer.prefix(min(max(length, 0), 8))), as: UTF16.self)

    if hold == .maskAlternate, let first = text.unicodeScalars.first, first.value > 127,
       !(0x0590...0x05FF).contains(first.value), let fallback = usKeyTable[keyCode] {
        text = fallback
    }
    var clean = String.UnicodeScalarView()
    for u in text.unicodeScalars {
        let v = u.value
        if v < 0x20 || v == 0x7F { continue }
        if (0xF700...0xF8FF).contains(v) { continue }
        clean.append(u)
    }
    let result = String(clean)
    return result.isEmpty ? nil : result
}

/// Returns true when the key must be swallowed.
private func hotkeyKeyDown(_ event: CGEvent) -> Bool {
    let kc = Int(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags
    let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let snap = Settings.hotkeySnapshot()
    let st = hotkeyState.current

    // ---- idle: only a trigger with the hold modifier starts a session
    if !st.armed {
        guard flags.contains(snap.holdFlag),
              !hasOtherCommandModifiers(flags, hold: snap.holdFlag) else { return false }
        var index = -1
        for (i, t) in snap.triggers.enumerated() {
            if let code = t, code == kc { index = i; break }
        }
        guard index >= 0 else { return false }
        if snap.ignoredBundleIDs.contains(st.frontBundleID) { return false }
        if isRepeat {
            // Swallow the tail of an auto-repeating trigger only right after a session ended;
            // otherwise it is a normal held key and passes through.
            return (CFAbsoluteTimeGetCurrent() - st.lastSessionEnd) < 0.5
        }
        let started = hotkeyState.withLock { s -> Bool in
            if s.armed { return false }
            s.armed = true
            s.shortcutIndex = index
            s.searching = false
            return true
        }
        guard started else { return true }
        postHotkey(.sessionBegan(index))
        postHotkey(.step(flags.contains(.maskShift) ? -1 : 1))
        return true
    }

    // ---- armed
    // A key arriving without the hold modifier means the release was missed: end the session
    // and let the key through.
    if !flags.contains(snap.holdFlag) {
        hotkeyEndSession(activate: false)
        return false
    }

    let index = st.shortcutIndex
    var ownTrigger: Int? = nil
    if index >= 0 && index < snap.triggers.count { ownTrigger = snap.triggers[index] }
    if let trigger = ownTrigger, trigger == kc {
        postHotkey(.step(flags.contains(.maskShift) ? -1 : 1))
        return true
    }

    let isArrow = (kc == kcLeft || kc == kcRight || kc == kcDown || kc == kcUp)
    if isRepeat && !isArrow { return true }

    // The other shortcut's trigger is swallowed and ignored while a session is open.
    for t in snap.triggers {
        if let code = t, code == kc { return true }
    }

    switch kc {
    case kcEsc:
        if st.searching {
            hotkeyState.withLock { $0.searching = false }
            postHotkey(.key(.endSearch))
        } else {
            hotkeyEndSession(activate: false)
        }
        return true
    case kcReturn:
        hotkeyEndSession(activate: true)
        return true
    case kcSpace:
        if st.searching {
            postHotkey(.key(.text(" ")))
        } else {
            hotkeyEndSession(activate: true)
        }
        return true
    case kcLeft:
        postHotkey(.key(.left)); return true
    case kcRight:
        postHotkey(.key(.right)); return true
    case kcUp:
        postHotkey(.key(.up)); return true
    case kcDown:
        postHotkey(.key(.down)); return true
    case kcDelete:
        if st.searching { postHotkey(.key(.backspace)) }
        return true
    default:
        break
    }

    if st.searching {
        if let text = hotkeySearchText(event, keyCode: kc, flags: flags, hold: snap.holdFlag) {
            postHotkey(.key(.text(text)))
        }
        return true
    }

    switch kc {
    case kcW: postHotkey(.key(.close))
    case kcM: postHotkey(.key(.minimize))
    case kcH: postHotkey(.key(.hide))
    case kcQ: postHotkey(.key(.quit))
    case kcF: postHotkey(.key(.fullscreen))
    case kcS, kcSlash:
        hotkeyState.withLock { $0.searching = true }
        postHotkey(.key(.beginSearch))
    default:
        break
    }
    return true
}

/// The CGEventTap callback. Runs on the dedicated tap thread. No AppKit, AX or NSWorkspace here.
private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType,
                               event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    let passThrough = Unmanaged.passUnretained(event)
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        // Re-enable in place; a disabled tap may have missed the modifier release, so cancel.
        hotkeyReenableTap()
        hotkeyEndSession(activate: false)
        return passThrough
    case .flagsChanged:
        if hotkeyState.current.armed {
            let hold = Settings.hotkeySnapshot().holdFlag
            if !event.flags.contains(hold) { hotkeyEndSession(activate: true) }
        }
        return passThrough
    case .keyDown:
        return hotkeyKeyDown(event) ? nil : passThrough
    default:
        return passThrough
    }
}

/// Body of the tap thread. Creates the tap, parks in its run loop, returns after CFRunLoopStop.
private func runHotkeyTapThread(generation: Int) {
    func report(_ ok: Bool) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let h = HotkeyBridge.tapStatus { h(generation, ok) }
            }
        }
    }
    let mask: CGEventMask =
        (1 << CGEventType.keyDown.rawValue) |
        (1 << CGEventType.keyUp.rawValue) |
        (1 << CGEventType.flagsChanged.rawValue)
    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap,
        options: .defaultTap, eventsOfInterest: mask,
        callback: hotkeyTapCallback, userInfo: nil) else {
        report(false)
        return
    }
    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
        CFMachPortInvalidate(tap)
        report(false)
        return
    }
    let runLoop = CFRunLoopGetCurrent()
    // Main may have stopped this generation while the tap was being created.
    let stillWanted = hotkeyTapHandle.withLock { h -> Bool in
        guard h.generation == generation else { return false }
        h.port = tap
        h.runLoop = runLoop
        return true
    }
    guard stillWanted else {
        CFMachPortInvalidate(tap)
        return
    }
    CFRunLoopAddSource(runLoop, source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    report(true)
    CFRunLoopRun()
    CFRunLoopRemoveSource(runLoop, source, .commonModes)
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let manager = WindowManager()
    var hud: PeekHUD?
    var statusItem: NSStatusItem?

    // Session mirror on main
    private var sessionActive = false
    private var sessionIndex = 0
    private var sessionScreen: NSScreen?
    private var hudShown = false
    private var netSteps = 0          // sum of step deltas received
    private var stepCount = 0         // number of step messages received
    private var appliedNet = 1        // net steps reflected in the selection (default selection == 1 step)
    private var showWorkItem: DispatchWorkItem?

    // Tap lifecycle
    private var tapThread: Thread?
    private var tapGeneration = 0
    private var tapLive = false
    private var lastAXTrusted = false
    private var didPromptAccessibility = false
    private var permissionTimer: Timer?
    private var healthTimer: Timer?

    private var tokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var visibleCancellable: AnyCancellable?

    private static let showSettingsName = Notification.Name("com.example.alttabclone.showSettings")
    private static let requestAXName = Notification.Name("AltTabCloneRequestAccessibility")
    private static let requestSRName = Notification.Name("AltTabCloneRequestScreenRecording")

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        if deferToRunningInstance() { exit(0) }

        ProcessInfo.processInfo.disableAutomaticTermination("AltTabClone window switcher")
        registerLoginItemOnce()

        HotkeyBridge.handler = { [weak self] message in
            guard let self else { return }
            self.handle(message)
        }
        HotkeyBridge.tapStatus = { [weak self] generation, ok in
            guard let self else { return }
            self.tapStatusChanged(generation: generation, ok: ok)
        }

        lastAXTrusted = AXIsProcessTrusted()
        installObservers()
        if Settings.shared.showMenuBarIcon { createStatusItem() }
        _ = CGPreflightScreenCaptureAccess()      // soft check, no prompt

        manager.onActivateRequest = { [weak self] in
            guard let self else { return }
            self.mouseActivation()
        }
        manager.start()
        hud = PeekHUD(manager: manager)

        // Selection list changed size during a session (window closed, search typed): re-layout.
        visibleCancellable = manager.$visible
            .map { $0.count }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.visibleCountChanged()
                }
            }

        startTap()
        startHealthTimer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopTap()
        permissionTimer?.invalidate()
        healthTimer?.invalidate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.shared.show()
        return false
    }

    // MARK: Single instance and login item

    /// If another instance of this bundle runs, ask it to show Settings and report true.
    private func deferToRunningInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        guard !others.isEmpty else { return false }
        DistributedNotificationCenter.default().postNotificationName(
            AppDelegate.showSettingsName, object: nil, userInfo: nil, deliverImmediately: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))   // let the notification leave
        return true
    }

    @objc private func showSettingsRequested(_ note: Notification) {
        SettingsWindowController.shared.show()
    }

    /// Defect 5: register only once, so a user who turned "Open at Login" off keeps it off.
    private func registerLoginItemOnce() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "didInitLoginItem") else { return }
        d.set(true, forKey: "didInitLoginItem")
        try? SMAppService.mainApp.register()
    }

    // MARK: Observers

    private func installObservers() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showSettingsRequested(_:)),
            name: AppDelegate.showSettingsName, object: nil,
            suspensionBehavior: .deliverImmediately)

        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(forName: .settingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settingsChanged()
            }
        })
        tokens.append(nc.addObserver(forName: AppDelegate.requestAXName, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.requestAccessibility()
            }
        })
        tokens.append(nc.addObserver(forName: AppDelegate.requestSRName, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.requestScreenRecording()
            }
        })

        // Frontmost bundle id for the tap thread (it must never ask NSWorkspace itself).
        let ws = NSWorkspace.shared.notificationCenter
        let initial = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() ?? ""
        hotkeyState.withLock { $0.frontBundleID = initial }
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                              object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let id = app?.bundleIdentifier?.lowercased() ?? ""
                hotkeyState.withLock { $0.frontBundleID = id }
            }
        })
        // Session lock, user switch and sleep: a modifier release can be lost, so force idle and
        // end any session without activating anything.
        let lockToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forceIdle() }
        }
        workspaceTokens.append(lockToken)
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forceIdle() }
        })
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.willSleepNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forceIdle() }
        })

        // Keyboard layout cache for search text (TIS must be called on main).
        refreshKeyboardLayoutCache()
        tokens.append(nc.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                                     object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { refreshKeyboardLayoutCache() }
        })
        // Value of kTISNotifySelectedKeyboardInputSourceChanged.
        let tisToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"),
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { refreshKeyboardLayoutCache() }
        }
        workspaceTokens.append(tisToken)

        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.didWakeNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.healthTick()
            }
        })
    }

    /// Tap state forced to idle and any open session ended without activating (lock, sleep, fast user switch).
    private func forceIdle() {
        hotkeyState.withLock { s in
            s.armed = false
            s.searching = false
            s.lastSessionEnd = CFAbsoluteTimeGetCurrent()
        }
        if sessionActive { sessionEnded(activate: false) }
    }

    private func settingsChanged() {
        let want = Settings.shared.showMenuBarIcon
        if want && statusItem == nil {
            createStatusItem()
        } else if !want, let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        } else {
            statusItem?.button?.toolTip = tooltipText()
        }
        // The tap reads Settings.hotkeySnapshot() on every event, so nothing to refresh there.
    }

    // MARK: Permissions

    private func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)   // registers the app in the list
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func requestScreenRecording() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibility() { requestAccessibility() }
    @objc private func enableScreenRecording() { requestScreenRecording() }

    /// Calls manager.permissionsChanged() on a not-trusted -> trusted transition.
    private func refreshTrustTransition(_ trusted: Bool) {
        if trusted && !lastAXTrusted { manager.permissionsChanged() }
        lastAXTrusted = trusted
    }

    // MARK: Tap lifecycle

    private func startTap() {
        guard tapThread == nil else { return }
        tapGeneration += 1
        let generation = tapGeneration
        hotkeyTapHandle.withLock { $0 = HotkeyTapHandle(port: nil, runLoop: nil, generation: generation) }
        let thread = Thread {
            runHotkeyTapThread(generation: generation)
        }
        thread.name = "AltTabClone.EventTap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
    }

    private func tapStatusChanged(generation: Int, ok: Bool) {
        guard generation == tapGeneration else { return }
        if ok {
            tapLive = true
            stopPermissionTimer()
            refreshTrustTransition(AXIsProcessTrusted())
            updateStatusIcon()
        } else {
            tapLive = false
            tapThread = nil
            if !AXIsProcessTrusted(), !didPromptAccessibility {
                didPromptAccessibility = true
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                AXIsProcessTrustedWithOptions(options)
            }
            updateStatusIcon()
            startPermissionTimer()
        }
    }

    /// Disables and invalidates the tap, stops its run loop and resets the state machine.
    private func stopTap() {
        tapGeneration += 1                      // late reports from the old thread are ignored
        let handle = hotkeyTapHandle.withLock { h -> HotkeyTapHandle in
            let old = h
            h = HotkeyTapHandle()
            return old
        }
        if let port = handle.port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl = handle.runLoop { CFRunLoopStop(rl) }
        hotkeyState.withLock { s in
            s.armed = false
            s.searching = false
        }
        tapThread = nil
        tapLive = false
        if sessionActive { sessionEnded(activate: false) }
    }

    private func startPermissionTimer() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.permissionTick()
            }
        }
    }

    private func stopPermissionTimer() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func permissionTick() {
        if tapLive { stopPermissionTimer(); return }
        let trusted = AXIsProcessTrusted()
        refreshTrustTransition(trusted)
        if trusted && tapThread == nil { startTap() }
        updateStatusIcon()
    }

    private func startHealthTimer() {
        guard healthTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.healthTick()
            }
        }
        timer.tolerance = 3.0
        healthTimer = timer
    }

    /// Piggy-backed health check: tap still enabled? Accessibility still granted?
    private func healthTick() {
        manager.safetyTick()          // the app's single periodic timer drives the window safety net
        let trusted = AXIsProcessTrusted()
        if !trusted {
            lastAXTrusted = false
            if tapThread != nil || tapLive { stopTap() }
            updateStatusIcon()
            startPermissionTimer()
            return
        }
        refreshTrustTransition(trusted)
        guard tapLive else {
            if tapThread == nil { startPermissionTimer() }
            return
        }
        guard let port = hotkeyTapHandle.current.port else {
            stopTap()
            updateStatusIcon()
            startPermissionTimer()
            return
        }
        if !CGEvent.tapIsEnabled(tap: port) {
            CGEvent.tapEnable(tap: port, enable: true)
            if !CGEvent.tapIsEnabled(tap: port) {
                stopTap()
                updateStatusIcon()
                startPermissionTimer()
            }
        }
    }

    // MARK: Session handling on main

    private func handle(_ message: HotkeyMessage) {
        switch message {
        case .sessionBegan(let index): sessionBegan(index)
        case .step(let delta): step(delta)
        case .key(let key): handleKey(key)
        case .sessionEnded(let activate): sessionEnded(activate: activate)
        }
    }

    private func sessionBegan(_ index: Int) {
        if sessionActive { sessionEnded(activate: false) }   // defensive: never leave a stale session
        PeekHUD.configureThumbnailBox(for: manager)
        let screen = switcherScreen()
        manager.beginSession(shortcutIndex: index, screen: screen)
        sessionActive = true
        sessionIndex = index
        sessionScreen = screen
        hudShown = false
        netSteps = 0
        stepCount = 0
        appliedNet = 1
        showWorkItem?.cancel()
        showWorkItem = nil

        let delay = Settings.hotkeySnapshot().appearanceDelay
        if delay <= 0 {
            showHUDNow()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.showHUDNow()
            }
        }
        showWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func showHUDNow() {
        guard sessionActive, !hudShown else { return }
        showWorkItem?.cancel()
        showWorkItem = nil
        if hud == nil { hud = PeekHUD(manager: manager) }
        syncSteps()
        hud?.show(on: sessionScreen)
        hudShown = true
        hud?.scrollToSelection()
        manager.hudDidShow()          // thumbnails + dock badges only once the HUD is really up
    }

    /// Applies the steps accumulated so far. The default selection already stands for one step.
    private func syncSteps() {
        guard stepCount > 0 else { return }
        let diff = netSteps - appliedNet
        guard diff != 0 else { return }
        manager.move(by: diff)
        appliedNet = netSteps
    }

    private func step(_ delta: Int) {
        guard sessionActive else { return }
        netSteps += delta
        stepCount += 1
        if hudShown {
            syncSteps()
            hud?.scrollToSelection()
        }
    }

    /// Any interactive key implies the user wants to see the UI.
    private func ensureShown() {
        if !hudShown { showHUDNow() }
    }

    private func handleKey(_ key: HotkeyKey) {
        guard sessionActive else { return }
        switch key {
        case .close, .minimize, .hide, .quit, .fullscreen:
            guard hudShown else { return }          // never act on a list the user has not seen
            switch key {
            case .close: manager.closeSelected()
            case .minimize: manager.toggleMinimizeSelected()
            case .hide: manager.toggleHideSelected()
            case .quit: manager.quitSelected()
            default: manager.toggleFullscreenSelected()
            }
            hud?.relayout()
            hud?.scrollToSelection()
        case .left:
            ensureShown()
            manager.moveClamped(by: -1)
            hud?.scrollToSelection()
        case .right:
            ensureShown()
            manager.moveClamped(by: 1)
            hud?.scrollToSelection()
        case .up:
            ensureShown()
            manager.moveRows(by: -1, columns: max(hud?.columns ?? 1, 1))
            hud?.scrollToSelection()
        case .down:
            ensureShown()
            manager.moveRows(by: 1, columns: max(hud?.columns ?? 1, 1))
            hud?.scrollToSelection()
        case .beginSearch:
            ensureShown()
            manager.beginSearch()
            hud?.relayout()
            hud?.scrollToSelection()
        case .endSearch:
            ensureShown()
            manager.endSearch()
            hud?.relayout()
            hud?.scrollToSelection()
        case .backspace:
            ensureShown()
            manager.searchBackspace()
            hud?.scrollToSelection()
        case .text(let s):
            ensureShown()
            manager.searchAppend(s)
            hud?.scrollToSelection()
        }
    }

    private func sessionEnded(activate: Bool) {
        guard sessionActive else { return }
        sessionActive = false
        showWorkItem?.cancel()
        showWorkItem = nil
        let wasShown = hudShown
        if wasShown {
            if activate { manager.activateSelected() }
        } else if activate && netSteps != 0 {
            manager.quickSwitch(shortcutIndex: sessionIndex, steps: netSteps)
        }
        hudShown = false
        sessionScreen = nil
        manager.endSession()
        // endSession first, so the stale list is released as soon as the (possibly fading) HUD is gone.
        if wasShown { hud?.hide() } else { manager.clearVisibleAfterHide() }
    }

    /// Tile clicked: the tap may still be armed (modifier held), so reset it before ending.
    private func mouseActivation() {
        guard sessionActive else { return }
        hotkeyState.withLock { s in
            s.armed = false
            s.searching = false
            s.lastSessionEnd = CFAbsoluteTimeGetCurrent()
        }
        sessionEnded(activate: true)
    }

    private func visibleCountChanged() {
        guard sessionActive, hudShown else { return }
        hud?.relayout()
        hud?.scrollToSelection()
    }

    // MARK: Status item and menu

    private func createStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.toolTip = tooltipText()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let needsAttention = !(tapLive && AXIsProcessTrusted())
        let symbol = needsAttention ? "exclamationmark.triangle.fill" : "rectangle.on.rectangle"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "AltTabClone") {
            image.isTemplate = !needsAttention
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = needsAttention ? "!" : "AT"
        }
    }

    private func holdModifierName(_ m: HoldModifier) -> String {
        switch m {
        case .option: return "Option"
        case .control: return "Control"
        case .command: return "Command"
        }
    }

    /// e.g. "Option+Tab  |  Option+`"
    private func shortcutSummary() -> String {
        let s = Settings.shared
        let mod = holdModifierName(s.holdModifier)
        var parts: [String] = []
        for cfg in s.shortcuts where cfg.enabled {
            parts.append("\(mod)+\(keyCodeLabel(cfg.triggerKeyCode))")
        }
        return parts.isEmpty ? "No shortcut enabled" : parts.joined(separator: "  |  ")
    }

    private func tooltipText() -> String {
        "AltTabClone: \(shortcutSummary())"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: shortcutSummary(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let axOK = AXIsProcessTrusted()
        let srOK = CGPreflightScreenCaptureAccess()
        if !axOK {
            let it = NSMenuItem(title: "\u{26A0}\u{FE0F}  Enable Accessibility (required for the shortcuts)",
                                action: #selector(openAccessibility), keyEquivalent: "")
            it.target = self
            menu.addItem(it)
        }
        if !srOK {
            let it = NSMenuItem(title: "\u{25CB}  Enable Screen Recording (for live previews)",
                                action: #selector(enableScreenRecording), keyEquivalent: "")
            it.target = self
            menu.addItem(it)
        }
        if axOK && srOK {
            let ok = NSMenuItem(title: "\u{2713}  Permissions granted", action: nil, keyEquivalent: "")
            ok.isEnabled = false
            menu.addItem(ok)
        }
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit AltTabClone",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func toggleLogin(_ item: NSMenuItem) {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            item.state = .off
        } else {
            try? SMAppService.mainApp.register()
            item.state = .on
        }
    }
}
