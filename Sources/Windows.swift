// Windows.swift (CORE)
//
// Architecture summary
//  * WindowRecord      value model of one switcher entry (real window or windowless-app placeholder).
//  * WindowLogic       pure functions: filter/order, search, MRU, selection and sizing maths (SelfTest covers them).
//  * WindowManager     @MainActor ObservableObject. Published state is mutated on main only.
//      - enumerateWindows(): nonisolated 3-tier scan (CGWindowList / AX / CGS), run on one private serial queue.
//      - Event driven refresh: AXObserver sources live on a dedicated AX thread (AXWorker) with its own
//        CFRunLoop; NSWorkspace / screen notifications trigger debounced rescans; the app's single 15 s
//        timer calls safetyTick(), which returns early when a cheap CGWindowList fingerprint did not change.
//      - MRU list (mru) drives ordering. A session snapshot (sessionBase) is frozen for the lifetime of
//        the switcher: scans only remove vanished windows or update fields in place, never reorder.
//      - Thumbnails: ScreenCaptureKit, aspect-fit, last-known image kept in a 48 entry LRU.
//      - Actions (focus, close, minimize, fullscreen) run off-main on actionQueue with AX timeouts.
//  * SelfTest          headless checks of the pure logic (no AX / CG calls).

import Cocoa
import ApplicationServices
import ScreenCaptureKit
import Combine

// MARK: - Model

struct WindowRecord: Identifiable, Equatable, @unchecked Sendable {
    let id: CGWindowID            // windowless placeholders: 0x8000_0000 | UInt32(pid)
    let pid: pid_t
    let bundleID: String?
    var appName: String
    var title: String
    var thumbnail: NSImage?
    var appIcon: NSImage?
    var isMinimized: Bool
    var isHidden: Bool
    var isFullscreen: Bool
    var isWindowless: Bool
    var isOnCurrentSpace: Bool
    var spaceIndex: Int?
    var screenID: CGDirectDisplayID?
    var dockBadge: String?
    var aspectRatio: CGFloat      // width / height of the real window, 1.6 if unknown
    var axElement: AXUIElement?
    /// Space ids from CGS (extra, not part of the contract). Used to recompute isOnCurrentSpace cheaply.
    var spaceIDs: [Int]

    static let unknownAspect: CGFloat = 1.6

    init(id: CGWindowID, pid: pid_t, bundleID: String? = nil, appName: String, title: String,
         thumbnail: NSImage? = nil, appIcon: NSImage? = nil,
         isMinimized: Bool = false, isHidden: Bool = false, isFullscreen: Bool = false,
         isWindowless: Bool = false, isOnCurrentSpace: Bool = true,
         spaceIndex: Int? = nil, screenID: CGDirectDisplayID? = nil, dockBadge: String? = nil,
         aspectRatio: CGFloat = WindowRecord.unknownAspect, axElement: AXUIElement? = nil,
         spaceIDs: [Int] = []) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.thumbnail = thumbnail
        self.appIcon = appIcon
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.isFullscreen = isFullscreen
        self.isWindowless = isWindowless
        self.isOnCurrentSpace = isOnCurrentSpace
        self.spaceIndex = spaceIndex
        self.screenID = screenID
        self.dockBadge = dockBadge
        self.aspectRatio = aspectRatio
        self.axElement = axElement
        self.spaceIDs = spaceIDs
    }

    /// Synthetic id of the placeholder entry of an app without windows.
    static func windowlessID(for pid: pid_t) -> CGWindowID {
        0x8000_0000 | UInt32(truncatingIfNeeded: pid)
    }

    /// Compares id and every displayed field; images by identity.
    static func == (l: WindowRecord, r: WindowRecord) -> Bool {
        // Split into small steps so the type checker never sees one huge expression.
        if l.id != r.id || l.pid != r.pid || l.bundleID != r.bundleID { return false }
        if l.appName != r.appName || l.title != r.title { return false }
        if l.isMinimized != r.isMinimized || l.isHidden != r.isHidden { return false }
        if l.isFullscreen != r.isFullscreen || l.isWindowless != r.isWindowless { return false }
        if l.isOnCurrentSpace != r.isOnCurrentSpace || l.spaceIndex != r.spaceIndex { return false }
        if l.screenID != r.screenID || l.dockBadge != r.dockBadge { return false }
        if l.aspectRatio != r.aspectRatio { return false }
        if l.thumbnail !== r.thumbnail || l.appIcon !== r.appIcon { return false }
        return true
    }
}

enum TileAction { case close, minimize, fullscreen, quit }

// MARK: - Bounded LRU

/// Tiny LRU keyed by window id (<= a few hundred entries, so array bookkeeping is fine).
struct LRUCache<Value> {
    let capacity: Int
    private var storage: [CGWindowID: Value] = [:]
    private var order: [CGWindowID] = []    // oldest first

    init(capacity: Int) { self.capacity = max(1, capacity) }

    var count: Int { storage.count }

    func peek(_ key: CGWindowID) -> Value? { storage[key] }

    func contains(_ key: CGWindowID) -> Bool { storage[key] != nil }

    mutating func touch(_ key: CGWindowID) {
        guard storage[key] != nil else { return }
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
    }

    mutating func get(_ key: CGWindowID) -> Value? {
        guard let v = storage[key] else { return nil }
        touch(key)
        return v
    }

    mutating func set(_ key: CGWindowID, _ value: Value) {
        storage[key] = value
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
        while order.count > capacity {
            let old = order.removeFirst()
            storage[old] = nil
        }
    }

    mutating func remove(_ key: CGWindowID) {
        storage[key] = nil
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
    }
}

// MARK: - Pure logic

enum WindowLogic {
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// All space separated terms must be found in "title app name" (case and diacritic insensitive).
    static func matches(title: String, appName: String, query: String) -> Bool {
        let terms = fold(query).split(whereSeparator: { $0.isWhitespace }).map { String($0) }
        if terms.isEmpty { return true }
        let hay = fold(title + " " + appName)
        for t in terms where !hay.contains(t) { return false }
        return true
    }

    static func searchMatches(_ r: WindowRecord, query: String) -> Bool {
        matches(title: r.title, appName: r.appName, query: query)
    }

    /// -1 = drop, 0 = keep in place, 1 = keep at the end.
    private static func disposition(_ mode: ShowMode, applies: Bool) -> Int {
        guard applies else { return 0 }
        switch mode {
        case .show:      return 0
        case .hide:      return -1
        case .showAtEnd: return 1
        }
    }

    static func filterAndOrder(_ all: [WindowRecord], mru: [CGWindowID], config: ShortcutConfig,
                               activePID: pid_t?, switcherScreenID: CGDirectDisplayID?,
                               query: String) -> [WindowRecord] {
        var rank: [CGWindowID: Int] = [:]
        rank.reserveCapacity(mru.count)
        for (i, id) in mru.enumerated() where rank[id] == nil { rank[id] = i }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var kept: [(rec: WindowRecord, atEnd: Bool, order: Int)] = []
        kept.reserveCapacity(all.count)

        for (i, r) in all.enumerated() {
            if config.apps == .active, let a = activePID, r.pid != a { continue }
            if config.spaces == .current, !r.isOnCurrentSpace { continue }
            if config.screens == .switcherScreen, let want = switcherScreenID,
               let have = r.screenID, want != have { continue }

            var atEnd = false
            if r.isWindowless {
                // .show behaves like .showAtEnd: placeholders always sort last.
                if config.windowless == .hide { continue }
                atEnd = true
            } else {
                let d1 = disposition(config.minimized, applies: r.isMinimized)
                let d2 = disposition(config.hidden, applies: r.isHidden)
                let d3 = disposition(config.fullscreen, applies: r.isFullscreen)
                if d1 < 0 || d2 < 0 || d3 < 0 { continue }
                atEnd = d1 > 0 || d2 > 0 || d3 > 0
            }
            if !q.isEmpty, !searchMatches(r, query: q) { continue }
            kept.append((rec: r, atEnd: atEnd, order: i))
        }

        kept.sort { a, b in
            if a.atEnd != b.atEnd { return !a.atEnd }
            let ra = rank[a.rec.id] ?? Int.max
            let rb = rank[b.rec.id] ?? Int.max
            if ra != rb { return ra < rb }
            return a.order < b.order
        }
        return kept.map { $0.rec }
    }

    enum Tier3Skip: Equatable { case axAuthoritative, notRegularApp }

    /// Tier 3 (CG-only off-screen windows) junk decision. Non-regular apps never own user windows;
    /// when AX is trusted and returned windows for the app, AX is authoritative and an extra
    /// CG-only window is not a user window. AX untrusted, failed or empty: Tier 3 stays as is.
    static func tier3SkipReason(axTrusted: Bool, axReturnedWindows: Bool, isRegularApp: Bool) -> Tier3Skip? {
        if !isRegularApp { return .notRegularApp }
        if axTrusted && axReturnedWindows { return .axAuthoritative }
        return nil
    }

    /// Moves `id` to the front of the MRU list (bounded).
    static func mruPromoted(_ mru: [CGWindowID], id: CGWindowID, limit: Int = 400) -> [CGWindowID] {
        var out: [CGWindowID] = [id]
        out.reserveCapacity(min(mru.count + 1, limit))
        for x in mru where x != id { out.append(x) }
        if out.count > limit { out.removeLast(out.count - limit) }
        return out
    }

    /// 1 when the first entry is the window that currently has focus, else 0.
    static func defaultSelectionIndex(list: [WindowRecord], mru: [CGWindowID], activePID: pid_t?) -> Int {
        guard list.count > 1, let first = list.first else { return 0 }
        guard !first.isWindowless, !first.isMinimized, !first.isHidden, first.isOnCurrentSpace,
              let a = activePID, first.pid == a, mru.first == first.id else { return 0 }
        return 1
    }

    /// Wrapping index arithmetic (any integer offset).
    static func wrapped(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index % count) + count) % count
    }

    /// Grid navigation by rows with clamping: a move that would leave the grid goes to the last
    /// entry when a partially filled row exists below, otherwise it stays.
    static func moveRows(current: Int, count: Int, rows: Int, columns: Int) -> Int {
        guard count > 0 else { return 0 }
        let cols = max(1, columns)
        let cur = min(max(current, 0), count - 1)
        let target = cur + rows * cols
        if target >= 0 && target < count { return target }
        if target < 0 { return cur }
        let lastRow = (count - 1) / cols
        return (cur / cols) < lastRow ? count - 1 : cur
    }

    /// Aspect-fit pixel size inside `box` (points) at `scale`.
    static func fitSize(aspect: CGFloat, box: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        let a: CGFloat = (aspect.isFinite && aspect > 0.05) ? min(aspect, 20) : WindowRecord.unknownAspect
        let bw = max(box.width, 1)
        let bh = max(box.height, 1)
        var w = bw
        var h = bw / a
        if h > bh { h = bh; w = bh * a }
        let s = max(scale, 1)
        return (max(Int((w * s).rounded()), 16), max(Int((h * s).rounded()), 16))
    }
}

// MARK: - AX event plumbing (AX thread -> main)

struct AXEvent: Sendable {
    enum Kind: Sendable {
        case windowCreated, elementDestroyed, focusedWindowChanged, mainWindowChanged
        case miniaturized, deminiaturized, titleChanged, appHidden, appShown, unknown
    }
    let kind: Kind
    let pid: pid_t
    let windowID: CGWindowID?
    let title: String?
}

/// Coalesces bursts of title-changed events per window id (250 ms, latest event wins) before
/// they hop to main.
final class TitleEventCoalescer: @unchecked Sendable {
    static let shared = TitleEventCoalescer()
    private let lock = NSLock()
    private var pending: [CGWindowID: AXEvent] = [:]

    func submit(_ ev: AXEvent, deliver: @escaping @Sendable (AXEvent) -> Void) {
        guard let wid = ev.windowID else { deliver(ev); return }
        lock.lock()
        let alreadyScheduled = pending[wid] != nil
        pending[wid] = ev
        lock.unlock()
        if alreadyScheduled { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [self] in
            lock.lock()
            let latest = pending.removeValue(forKey: wid)
            lock.unlock()
            if let latest { deliver(latest) }
        }
    }
}

final class AXEventSink: @unchecked Sendable {
    static let shared = AXEventSink()
    private let lock = NSLock()
    private var handler: (@Sendable (AXEvent) -> Void)?

    func setHandler(_ h: (@Sendable (AXEvent) -> Void)?) {
        lock.lock(); handler = h; lock.unlock()
    }

    func deliver(_ e: AXEvent) {
        lock.lock(); let h = handler; lock.unlock()
        h?(e)
    }
}

/// Runs on the AX thread. Resolves what it can there (window id, title) and forwards to the sink.
private func axObserverCallback(_ observer: AXObserver, _ element: AXUIElement,
                                _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return }
    let name = notification as String
    var kind: AXEvent.Kind = .unknown
    var wantsWindowID = false
    var wantsTitle = false
    switch name {
    case kAXWindowCreatedNotification:
        kind = .windowCreated
        // Title, destroyed and (de)miniaturized notifications are delivered on the WINDOW element,
        // so a new window must be registered for them here.
        AXUIElementSetMessagingTimeout(element, axTimeoutScan)
        for n in AXWorker.windowNotifications {
            _ = AXObserverAddNotification(observer, element, n, nil)
        }
    case kAXUIElementDestroyedNotification:
        kind = .elementDestroyed
    case kAXFocusedWindowChangedNotification:
        kind = .focusedWindowChanged; wantsWindowID = true
    case kAXMainWindowChangedNotification:
        kind = .mainWindowChanged; wantsWindowID = true
    case kAXWindowMiniaturizedNotification:
        kind = .miniaturized
    case kAXWindowDeminiaturizedNotification:
        kind = .deminiaturized
    case kAXTitleChangedNotification:
        kind = .titleChanged; wantsWindowID = true; wantsTitle = true
    case kAXApplicationHiddenNotification:
        kind = .appHidden
    case kAXApplicationShownNotification:
        kind = .appShown
    default:
        break
    }
    var wid: CGWindowID?
    var title: String?
    if wantsWindowID {
        AXUIElementSetMessagingTimeout(element, axTimeoutScan)
        wid = axWindowID(element)
    }
    if wantsTitle { title = axString(element, kAXTitleAttribute) }
    AXEventSink.shared.deliver(AXEvent(kind: kind, pid: pid, windowID: wid, title: title))
}

/// Dedicated long-lived thread with its own CFRunLoop hosting every AXObserver source, so
/// registration and notification delivery never touch the main thread.
final class AXWorker: @unchecked Sendable {
    static let shared = AXWorker()

    static let appNotifications: [CFString] = [
        kAXWindowCreatedNotification as CFString,
        kAXUIElementDestroyedNotification as CFString,
        kAXFocusedWindowChangedNotification as CFString,
        kAXMainWindowChangedNotification as CFString,
        kAXWindowMiniaturizedNotification as CFString,
        kAXWindowDeminiaturizedNotification as CFString,
        kAXTitleChangedNotification as CFString,
        kAXApplicationHiddenNotification as CFString,
        kAXApplicationShownNotification as CFString,
    ]

    /// Registered on every window element (these are delivered on the window, not the app).
    static let windowNotifications: [CFString] = [
        kAXTitleChangedNotification as CFString,
        kAXUIElementDestroyedNotification as CFString,
        kAXWindowMiniaturizedNotification as CFString,
        kAXWindowDeminiaturizedNotification as CFString,
    ]

    private var runLoop: CFRunLoop?
    // Touched only on the AX thread.
    private var observers: [pid_t: AXObserver] = [:]
    private var attempts: [pid_t: Int] = [:]
    private let ready = DispatchSemaphore(value: 0)

    private init() {
        let t = Thread { [self] in self.threadMain() }
        t.name = "AltTabClone.AX"
        t.qualityOfService = .userInitiated
        t.start()
        ready.wait()
    }

    private func threadMain() {
        runLoop = CFRunLoopGetCurrent()
        // A far-future repeating timer keeps the run loop alive while no observer source exists.
        let keepAlive = Timer(timeInterval: 1.0e9, repeats: true) { _ in }
        RunLoop.current.add(keepAlive, forMode: .default)
        ready.signal()
        while true {
            _ = CFRunLoopRunInMode(.defaultMode, 3600, false)
        }
    }

    /// Schedules a block on the AX thread's run loop.
    func runOnThread(_ block: @escaping @Sendable () -> Void) {
        guard let rl = runLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    func register(pids: [pid_t]) {
        guard !pids.isEmpty else { return }
        runOnThread { [self] in
            for pid in pids { self.registerOnThread(pid) }
        }
    }

    func unregister(pid: pid_t) {
        runOnThread { [self] in
            attempts[pid] = nil
            if let o = observers.removeValue(forKey: pid) {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(o), .defaultMode)
            }
        }
    }

    /// Lets apps that failed earlier (still launching, AX not ready) be retried.
    func resetAttempts() {
        runOnThread { [self] in attempts.removeAll() }
    }

    /// Per-app variant (an app that just activated is certainly up, so give it fresh attempts).
    func resetAttempts(pid: pid_t) {
        runOnThread { [self] in attempts[pid] = nil }
    }

    private func registerOnThread(_ pid: pid_t) {
        if observers[pid] != nil { return }
        if (attempts[pid] ?? 0) >= 4 { return }
        attempts[pid, default: 0] += 1

        var created: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &created) == .success, let observer = created else { return }
        let app = makeAXApp(pid: pid, timeout: axTimeoutScan)
        var okCount = 0
        var transient = 0
        for name in AXWorker.appNotifications {
            let r = AXObserverAddNotification(observer, app, name, nil)
            if r == .success || r == .notificationAlreadyRegistered {
                okCount += 1
            } else if r == .cannotComplete {
                transient += 1
            }
        }
        // App not ready yet: drop the observer and retry on a later tick.
        if okCount == 0 && transient > 0 { return }

        // Title / destroyed / (de)miniaturized are delivered per window, so register the existing ones too.
        if let wins = axWindows(of: app) {
            for w in wins {
                AXUIElementSetMessagingTimeout(w, axTimeoutScan)
                for n in AXWorker.windowNotifications {
                    _ = AXObserverAddNotification(observer, w, n, nil)
                }
            }
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        observers[pid] = observer
    }
}

// MARK: - Scan bookkeeping shared across threads

enum ScanState {
    /// Fingerprint of the CGWindowList at the end of the last full scan.
    static let lastFingerprint = LockedValue<Int?>(nil)
}

private struct CGWinMeta {
    let id: CGWindowID
    let title: String    // kCGWindowName (empty without Screen Recording)
    let frame: CGRect    // kCGWindowBounds in global top-left coordinates
}

private struct CaptureJob: @unchecked Sendable {
    let wid: CGWindowID
    let filter: SCContentFilter
    let cfg: SCStreamConfiguration
    let pointSize: NSSize
    let aspect: CGFloat
}

private struct CaptureResult: @unchecked Sendable {
    let wid: CGWindowID
    let image: NSImage
    let aspect: CGFloat
}

// MARK: - Window manager

@MainActor
final class WindowManager: ObservableObject {
    // Published state (main only)
    @Published private(set) var visible: [WindowRecord] = []
    @Published private(set) var selectedIndex: Int = 0
    @Published private(set) var isSearching: Bool = false
    @Published private(set) var searchQuery: String = ""
    private(set) var isPresenting: Bool = false

    /// Tile clicked: the APP layer closes the switcher and activates.
    var onActivateRequest: (() -> Void)?

    /// Thumbnail capture box (points) and scale; the UI sets these from the size setting.
    var thumbnailBox: CGSize = CGSize(width: 300, height: 188)
    var thumbnailScale: CGFloat = 2

    /// Screen id of the active (most recently focused) window, for ShowOnScreen.active.
    static var activeWindowScreenHint: CGDirectDisplayID?

    // Diagnostics: marker file or Settings.debugLogging writes a classification trace.
    nonisolated static let debugMarker = "/tmp/alttabclone-debug.on"
    nonisolated static let debugLogPath = "/tmp/alttabclone-debug.log"
    /// When non-nil (--dump), enumerateWindows appends a line per classification decision.
    nonisolated(unsafe) static var debugLog: ((String) -> Void)? = nil

    // Model
    private var cache: [WindowRecord] = []          // latest full scan (unfiltered)
    private var sessionBase: [WindowRecord] = []    // frozen, ordered list of the open session
    private var sessionMiss: [CGWindowID: Int] = [:]
    private var mru: [CGWindowID] = []
    private var mruSeeded = false
    private var lastForeignActivePID: pid_t?

    // Caches
    private var thumbs = LRUCache<NSImage>(capacity: 48)
    private var iconCache: [pid_t: NSImage] = [:]
    private var dockBadgeByKey: [String: String] = [:]
    private var appKeyCache: [pid_t: [String]] = [:]
    private var cachedContent: SCShareableContent?
    private var contentStale = true
    private var captureTask: Task<Void, Never>?
    private var sessionScale: CGFloat = 2

    // Lifecycle
    private var started = false
    private var tokens: [NSObjectProtocol] = []
    private var lastSafetyTick = Date.distantPast
    private var screenAsleep = false
    private var screenLocked = false
    private var rescanItem: DispatchWorkItem?
    private var rescanPendingSince: Date?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    // Queues. scanQueue is serial so scans can never overlap or apply out of order.
    private let scanQueue = DispatchQueue(label: "com.alttabclone.windowscan", qos: .userInitiated)
    private let actionQueue = DispatchQueue(label: "com.alttabclone.actions", qos: .userInteractive)
    private let focusQueue = DispatchQueue(label: "com.alttabclone.focusquery", qos: .userInteractive)
    private let badgeQueue = DispatchQueue(label: "com.alttabclone.dockbadges", qos: .utility)

    // MARK: Start

    /// Observers, MRU seed, first scan. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        AXEventSink.shared.setHandler { [weak self] ev in
            if ev.kind == .titleChanged, ev.windowID != nil {
                TitleEventCoalescer.shared.submit(ev) { latest in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.handleAXEvent(latest) }
                    }
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handleAXEvent(ev) }
                }
            }
        }
        installWorkspaceObservers()
        registerObservers()
        refreshNow()
    }

    /// Call after Accessibility was granted (or revoked and granted again).
    func permissionsChanged() {
        contentStale = true
        AXWorker.shared.resetAttempts()
        registerObservers()
        refreshNow()
    }

    private func registerObservers() {
        guard AXIsProcessTrusted() else { return }
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy != .prohibited && $0.processIdentifier != ownPID && !$0.isTerminated }
            .map { $0.processIdentifier }
        AXWorker.shared.register(pids: pids)
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        tokens.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                     object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.handleAppActivated(note) }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                     object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.handleAppLaunched(note) }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                     object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.handleAppTerminated(note) }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didHideApplicationNotification,
                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRescan() }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification,
                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRescan() }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSpaceChanged() }
        })
        tokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRescan() }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenAsleep = true }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenAsleep = false
                self?.scheduleRescan()
            }
        })
        let dnc = DistributedNotificationCenter.default()
        tokens.append(dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                      object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenLocked = true }
        })
        tokens.append(dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                      object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenLocked = false
                self?.scheduleRescan()
            }
        })
    }

    // MARK: Workspace / AX event handlers

    private func handleAppActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        if pid == ownPID { return }
        lastForeignActivePID = pid
        if AXIsProcessTrusted() {
            // A slow-starting app that exhausted its attempts gets observers now that it is up.
            AXWorker.shared.resetAttempts(pid: pid)
            AXWorker.shared.register(pids: [pid])
        }
        queryFocusedWindow(pid: pid)
    }

    private func handleAppLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.activationPolicy != .prohibited, app.processIdentifier != ownPID else { return }
        if AXIsProcessTrusted() { AXWorker.shared.register(pids: [app.processIdentifier]) }
        scheduleRescan()
    }

    private func handleAppTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        AXWorker.shared.unregister(pid: pid)
        iconCache[pid] = nil              // pid reuse must never show the old icon
        appKeyCache[pid] = nil
        if lastForeignActivePID == pid { lastForeignActivePID = nil }
        let dead = Set(cache.filter { $0.pid == pid }.map { $0.id })
        if !dead.isEmpty { mru.removeAll { dead.contains($0) } }
        removeRecords { $0.pid == pid }
        scheduleRescan()
    }

    private func handleSpaceChanged() {
        contentStale = true
        // Cheap flag refresh first so a quick Option+Tab right after the switch is already right.
        scanQueue.async { [weak self] in
            let info = loadSpacesInfo()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyCurrentSpaces(info) }
            }
        }
        scheduleRescan()
    }

    private func applyCurrentSpaces(_ info: SpacesInfo) {
        guard !info.currentIDs.isEmpty else { return }
        mutateAll(where: { !$0.spaceIDs.isEmpty }) { r in
            r.isOnCurrentSpace = !Set(r.spaceIDs).isDisjoint(with: info.currentIDs)
        }
    }

    private func handleAXEvent(_ ev: AXEvent) {
        switch ev.kind {
        case .windowCreated, .elementDestroyed, .miniaturized, .deminiaturized:
            contentStale = true
            scheduleRescan()
        case .focusedWindowChanged, .mainWindowChanged:
            // Only the frontmost app's focus changes affect recency.
            if let wid = ev.windowID,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == ev.pid {
                promote(wid)
                if !cache.contains(where: { $0.id == wid }) { scheduleRescan() }
            }
        case .titleChanged:
            if let wid = ev.windowID, let t = ev.title, !t.isEmpty {
                mutateAll(where: { $0.id == wid && $0.title != t }) { $0.title = t }
            }
        case .appHidden, .appShown:
            let hidden = (ev.kind == .appHidden)
            mutateAll(where: { $0.pid == ev.pid && $0.isHidden != hidden }) { $0.isHidden = hidden }
            scheduleRescan()
        case .unknown:
            break
        }
    }

    private func queryFocusedWindow(pid: pid_t) {
        let trusted = AXIsProcessTrusted()
        focusQueue.async { [weak self] in
            var wid: CGWindowID?
            if trusted {
                let app = makeAXApp(pid: pid, timeout: axTimeoutScan)
                wid = axFocusedWindowID(app)
            }
            let resolved = wid
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.focusResolved(pid: pid, wid: resolved) }
            }
        }
    }

    private func focusResolved(pid: pid_t, wid: CGWindowID?) {
        if let wid {
            promote(wid)
            return
        }
        // No AX answer: best guess is the app's front-most visible window from the last scan.
        if let r = cache.first(where: { $0.pid == pid && !$0.isWindowless && !$0.isMinimized && $0.isOnCurrentSpace }) {
            promote(r.id)
        } else {
            let sid = WindowRecord.windowlessID(for: pid)
            if cache.contains(where: { $0.id == sid }) { promote(sid) }
        }
    }

    private func promote(_ id: CGWindowID) {
        mru = WindowLogic.mruPromoted(mru, id: id)
        mruSeeded = true
        updateScreenHint()
    }

    private func updateScreenHint() {
        if let id = mru.first, let r = cache.first(where: { $0.id == id }), let s = r.screenID {
            WindowManager.activeWindowScreenHint = s
        }
    }

    // MARK: Refresh

    func refreshNow() {
        rescanItem?.cancel()
        rescanItem = nil
        rescanPendingSince = nil
        scanQueue.async { [weak self] in
            guard let self else { return }
            let records = self.enumerateWindows()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.applyScan(records) }
            }
        }
    }

    /// Debounced (120 ms) rescan. Bursts coalesce, but a pending one is never postponed beyond 1 s.
    func scheduleRescan() {
        if let since = rescanPendingSince, Date().timeIntervalSince(since) > 1.0, rescanItem != nil { return }
        rescanItem?.cancel()
        if rescanPendingSince == nil { rescanPendingSince = Date() }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let records = self.enumerateWindows()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.applyScan(records) }
            }
        }
        rescanItem = work
        scanQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// Safety net for missed notifications. Called by the app's single 15 s timer (calls closer
    /// than 10 s apart are ignored). The cheap fingerprint check runs FIRST off-main and returns
    /// early when nothing changed; only a changed window list re-registers observers and rescans.
    func safetyTick() {
        guard started, !screenAsleep, !screenLocked, !isPresenting else { return }
        let now = Date()
        if now.timeIntervalSince(lastSafetyTick) < 10 { return }
        lastSafetyTick = now
        scanQueue.async { [weak self] in
            guard let self else { return }
            if let fp = WindowManager.windowListFingerprint(), fp == ScanState.lastFingerprint.current { return }
            let records = self.enumerateWindows()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.registerObservers()
                    self.applyScan(records)
                }
            }
        }
    }

    /// Session start: when the CGWindowList differs from the one behind the cache, rescan now
    /// (off-main). The session itself has already opened from the cache.
    private func rescanIfWindowListChanged() {
        scanQueue.async { [weak self] in
            guard let self else { return }
            guard let fp = WindowManager.windowListFingerprint(), fp != ScanState.lastFingerprint.current else { return }
            let records = self.enumerateWindows()
            let live = WindowManager.liveWindowIDs()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.applyScan(records, liveIDs: live) }
            }
        }
    }

    nonisolated static func liveWindowIDs() -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
                as? [[CFString: Any]] else { return [] }
        var out = Set<CGWindowID>()
        for d in list {
            if let wid = d[kCGWindowNumber] as? CGWindowID { out.insert(wid) }
        }
        return out
    }

    nonisolated static func windowListFingerprint() -> Int? {
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
                as? [[CFString: Any]] else { return nil }
        return fingerprint(of: list)
    }

    nonisolated static func fingerprint(of list: [[CFString: Any]]) -> Int {
        var h = Hasher()
        for d in list {
            guard let wid = d[kCGWindowNumber] as? CGWindowID,
                  let layer = d[kCGWindowLayer] as? Int, layer == 0 else { continue }
            h.combine(wid)
            h.combine((d[kCGWindowOwnerPID] as? pid_t) ?? 0)
            h.combine((d[kCGWindowIsOnscreen] as? Bool) ?? false)
        }
        return h.finalize()
    }

    private func signature(_ r: WindowRecord) -> Int {
        var h = Hasher()
        h.combine(r.isMinimized); h.combine(r.isHidden); h.combine(r.isFullscreen)
        h.combine(r.isOnCurrentSpace); h.combine(r.isWindowless)
        return h.finalize()
    }

    /// Merges a finished scan into published state. `liveIDs` is non-nil only for a rescan that was
    /// triggered by a fingerprint mismatch at session start (see mergeIntoSession).
    private func applyScan(_ records: [WindowRecord], liveIDs: Set<CGWindowID>? = nil) {
        rescanPendingSince = nil
        var oldSig: [CGWindowID: Int] = [:]
        oldSig.reserveCapacity(cache.count)
        for r in cache { oldSig[r.id] = signature(r) }

        var merged = records
        for i in merged.indices {
            merged[i].thumbnail = merged[i].isWindowless ? nil : thumbs.peek(merged[i].id)
            merged[i].appIcon = icon(forPID: merged[i].pid)
            merged[i].dockBadge = badge(forPID: merged[i].pid)
        }

        var changed = oldSig.count != merged.count
        if !changed {
            for r in merged where oldSig[r.id] != signature(r) { changed = true; break }
        }
        if changed { contentStale = true }

        cache = merged
        if !mruSeeded {
            mru = merged.filter { !$0.isWindowless }.map { $0.id }   // CGWindowList z-order seed
            mruSeeded = true
        } else if mru.count > 400 {
            let alive = Set(merged.map { $0.id })
            mru = mru.filter { alive.contains($0) }
        }
        updateScreenHint()

        if isPresenting { mergeIntoSession(merged, liveIDs: liveIDs) }
    }

    /// During a session: update fields in place and drop vanished windows (only after two
    /// consecutive misses, so one flaky AX pass cannot remove a tile). Exception: for a rescan
    /// triggered by a fingerprint mismatch at session start (`liveIDs` non-nil), a window that is
    /// missing from the scan AND absent from the current CGWindowList goes after ONE miss.
    /// Never reorders, never adds, never changes which window is selected.
    private func mergeIntoSession(_ fresh: [WindowRecord], liveIDs: Set<CGWindowID>? = nil) {
        var byID: [CGWindowID: WindowRecord] = [:]
        byID.reserveCapacity(fresh.count)
        for r in fresh where byID[r.id] == nil { byID[r.id] = r }
        let selID = currentSelectedID()

        var next: [WindowRecord] = []
        next.reserveCapacity(sessionBase.count)
        for rec in sessionBase {
            if let f = byID[rec.id] {
                sessionMiss[rec.id] = nil
                var r = rec
                r.title = f.title
                r.isMinimized = f.isMinimized
                r.isHidden = f.isHidden
                r.isFullscreen = f.isFullscreen
                r.isOnCurrentSpace = f.isOnCurrentSpace
                r.spaceIndex = f.spaceIndex
                r.spaceIDs = f.spaceIDs
                r.screenID = f.screenID
                r.dockBadge = f.dockBadge
                r.aspectRatio = f.aspectRatio
                if f.axElement != nil { r.axElement = f.axElement }
                next.append(r)
            } else {
                let n = (sessionMiss[rec.id] ?? 0) + 1
                sessionMiss[rec.id] = n
                var goneFromCG = false
                if let live = liveIDs, !rec.isWindowless, !live.contains(rec.id) { goneFromCG = true }
                if n < 2 && !goneFromCG { next.append(rec) }
            }
        }
        sessionBase = next
        rebuildVisible(keepSelectedID: selID)
    }

    // MARK: Session

    private func effectiveActivePID() -> pid_t? {
        if let f = NSWorkspace.shared.frontmostApplication?.processIdentifier, f != ownPID { return f }
        return lastForeignActivePID
    }

    private func currentSelectedID() -> CGWindowID? {
        visible.indices.contains(selectedIndex) ? visible[selectedIndex].id : nil
    }

    /// Builds `visible` from the cache and picks the default selection. Thumbnails and dock badges
    /// wait for `hudDidShow()`; a changed CGWindowList kicks an off-main rescan.
    func beginSession(shortcutIndex: Int, screen: NSScreen?) {
        let cfgs = Settings.shared.shortcuts
        guard !cfgs.isEmpty else { return }
        let cfg = cfgs[min(max(shortcutIndex, 0), cfgs.count - 1)]
        let activePID = effectiveActivePID()
        let screenID = screen?.displayID ?? WindowManager.activeWindowScreenHint

        var base = WindowLogic.filterAndOrder(cache, mru: mru, config: cfg, activePID: activePID,
                                              switcherScreenID: screenID, query: "")
        for i in base.indices where base[i].thumbnail == nil && !base[i].isWindowless {
            base[i].thumbnail = thumbs.peek(base[i].id)
        }
        for r in base { thumbs.touch(r.id) }

        isPresenting = true
        sessionMiss = [:]
        sessionBase = base
        if isSearching { isSearching = false }
        if !searchQuery.isEmpty { searchQuery = "" }
        visible = base
        selectedIndex = WindowLogic.defaultSelectionIndex(list: base, mru: mru, activePID: activePID)
        sessionScale = screen?.backingScaleFactor ?? thumbnailScale

        rescanIfWindowListChanged()
    }

    /// Called by the APP layer right after the HUD is actually shown. A quick tap that never shows
    /// the HUD therefore does no capture and no Dock AX walk.
    func hudDidShow() {
        guard isPresenting else { return }
        if Settings.shared.style == .thumbnails { startThumbnailCapture() }
        refreshDockBadges()
    }

    /// After the fade-out: release the stale list (thumbnails). No-op if a new session has begun.
    func clearVisibleAfterHide() {
        guard !isPresenting else { return }
        if !visible.isEmpty { visible = [] }
        if selectedIndex != 0 { selectedIndex = 0 }
    }

    /// Ends the session, clears search and rescans. `visible` is left as is so a fade-out animation
    /// does not flash an empty panel; the next beginSession replaces it.
    func endSession() {
        isPresenting = false
        if isSearching { isSearching = false }
        if !searchQuery.isEmpty { searchQuery = "" }
        sessionBase = []
        sessionMiss = [:]
        cancelCapture()
        refreshNow()
    }

    /// Wrapping move (Tab / Shift+Tab).
    func move(by delta: Int) {
        guard !visible.isEmpty else { return }
        setSelected(WindowLogic.wrapped(selectedIndex + delta, count: visible.count))
    }

    /// Clamping move for left/right arrows (extra, not part of the contract).
    func moveClamped(by delta: Int) {
        guard !visible.isEmpty else { return }
        setSelected(min(max(selectedIndex + delta, 0), visible.count - 1))
    }

    /// Up / down arrows in the grid; clamps at the edges.
    func moveRows(by rows: Int, columns: Int) {
        guard !visible.isEmpty else { return }
        setSelected(WindowLogic.moveRows(current: selectedIndex, count: visible.count, rows: rows, columns: columns))
    }

    func select(index: Int) {
        guard visible.indices.contains(index) else { return }
        setSelected(index)
    }

    private func setSelected(_ i: Int) {
        if i != selectedIndex { selectedIndex = i }
    }

    // MARK: Search

    func beginSearch() {
        guard isPresenting else { return }
        let id = currentSelectedID()
        isSearching = true
        searchQuery = ""
        rebuildVisible(keepSelectedID: id)
    }

    func endSearch() {
        let id = currentSelectedID()
        isSearching = false
        searchQuery = ""
        rebuildVisible(keepSelectedID: id)
    }

    func searchAppend(_ s: String) {
        guard isSearching else { return }
        let cleaned = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }))
        guard !cleaned.isEmpty else { return }
        searchQuery += cleaned
        rebuildVisible(keepSelectedID: nil, resetToFirst: true)
    }

    func searchBackspace() {
        guard isSearching, !searchQuery.isEmpty else { return }
        searchQuery.removeLast()
        rebuildVisible(keepSelectedID: nil, resetToFirst: true)
    }

    private func rebuildVisible(keepSelectedID id: CGWindowID?, resetToFirst: Bool = false) {
        let q = isSearching ? searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let list = q.isEmpty ? sessionBase : sessionBase.filter { WindowLogic.searchMatches($0, query: q) }
        if list != visible { visible = list }
        if resetToFirst {
            setSelected(0)
        } else if let id, let i = visible.firstIndex(where: { $0.id == id }) {
            setSelected(i)
        } else {
            setSelected(min(selectedIndex, max(0, visible.count - 1)))
        }
    }

    // MARK: In-place record mutation

    /// Applies `body` to matching records in the cache, the session list and the visible list.
    private func mutateAll(where match: (WindowRecord) -> Bool, _ body: (inout WindowRecord) -> Void) {
        for i in cache.indices where match(cache[i]) { body(&cache[i]) }
        for i in sessionBase.indices where match(sessionBase[i]) { body(&sessionBase[i]) }
        guard isPresenting else { return }      // no publishing while no session is open
        var v = visible
        var dirty = false
        for i in v.indices where match(v[i]) {
            let before = v[i]
            body(&v[i])
            if v[i] != before { dirty = true }
        }
        if dirty { visible = v }
    }

    private func updateRecord(id: CGWindowID, _ body: (inout WindowRecord) -> Void) {
        mutateAll(where: { $0.id == id }, body)
    }

    /// Removes matching records everywhere (our own actions, app termination).
    private func removeRecords(where pred: (WindowRecord) -> Bool) {
        let selID = currentSelectedID()
        cache.removeAll(where: pred)
        sessionBase.removeAll(where: pred)
        if isPresenting { rebuildVisible(keepSelectedID: selID) }
    }

    // MARK: Icons and badges

    private func icon(forPID pid: pid_t) -> NSImage? {
        if let c = iconCache[pid] { return c }
        guard let app = NSRunningApplication(processIdentifier: pid), let ico = app.icon else { return nil }
        iconCache[pid] = ico
        return ico
    }

    private func appKeys(forPID pid: pid_t) -> [String] {
        if let k = appKeyCache[pid] { return k }
        var keys: [String] = []
        if let app = NSRunningApplication(processIdentifier: pid) {
            if let p = app.bundleURL?.standardizedFileURL.path { keys.append("path:" + p) }
            if let n = app.localizedName { keys.append("name:" + n.lowercased()) }
        }
        appKeyCache[pid] = keys
        return keys
    }

    private func badge(forPID pid: pid_t) -> String? {
        guard !dockBadgeByKey.isEmpty else { return nil }
        for k in appKeys(forPID: pid) {
            if let b = dockBadgeByKey[k] { return b }
        }
        return nil
    }

    /// Reads the Dock's AX tree on a background queue; never on the hot path.
    private func refreshDockBadges() {
        guard Settings.shared.showDockBadges, AXIsProcessTrusted() else {
            if !dockBadgeByKey.isEmpty { applyDockBadges([:]) }
            return
        }
        badgeQueue.async { [weak self] in
            let map = WindowManager.readDockBadges()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyDockBadges(map) }
            }
        }
    }

    nonisolated static func readDockBadges() -> [String: String] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return [:] }
        let app = makeAXApp(pid: dock.processIdentifier, timeout: axTimeoutScan)
        guard let top = axChildren(app) else { return [:] }
        var out: [String: String] = [:]
        for list in top {
            AXUIElementSetMessagingTimeout(list, axTimeoutScan)
            guard axString(list, kAXRoleAttribute) == kAXListRole else { continue }
            for item in axChildren(list) ?? [] {
                AXUIElementSetMessagingTimeout(item, axTimeoutScan)
                guard let label = axString(item, "AXStatusLabel"), !label.isEmpty else { continue }
                if let url = axURL(item, "AXURL") { out["path:" + url.standardizedFileURL.path] = label }
                if let t = axString(item, kAXTitleAttribute), !t.isEmpty { out["name:" + t.lowercased()] = label }
            }
        }
        return out
    }

    private func applyDockBadges(_ map: [String: String]) {
        guard map != dockBadgeByKey else { return }
        dockBadgeByKey = map
        mutateAll(where: { _ in true }) { r in r.dockBadge = nil }
        guard !map.isEmpty else { return }
        for pid in Set(cache.map { $0.pid }) {
            if let b = badge(forPID: pid) {
                mutateAll(where: { $0.pid == pid }) { $0.dockBadge = b }
            }
        }
    }

    // MARK: Thumbnails

    func cancelCapture() {
        captureTask?.cancel()
        captureTask = nil
    }

    /// Refreshes thumbnails of capturable (on-screen) windows, selected one first. Windows that
    /// are minimized or on another Space keep their last-known image from the LRU.
    func startThumbnailCapture() {
        captureTask?.cancel()
        var ids: [CGWindowID] = []
        if let sel = currentSelectedID(), let r = visible.first(where: { $0.id == sel }), !r.isWindowless {
            ids.append(sel)
        }
        for r in visible where !r.isWindowless && !ids.contains(r.id) { ids.append(r.id) }
        guard !ids.isEmpty else { return }
        let box = thumbnailBox
        let scale = max(sessionScale, 1)
        let aspects = Dictionary(visible.map { ($0.id, $0.aspectRatio) }, uniquingKeysWith: { a, _ in a })
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.captureThumbnails(ids: ids, aspects: aspects, box: box, scale: scale)
        }
    }

    private func captureThumbnails(ids: [CGWindowID], aspects: [CGWindowID: CGFloat],
                                   box: CGSize, scale: CGFloat) async {
        // Preflight never prompts; without Screen Recording SCK would only fail.
        guard CGPreflightScreenCaptureAccess() else { return }
        if cachedContent == nil || contentStale {
            if let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                cachedContent = c
                contentStale = false
            }
        }
        guard let content = cachedContent, !Task.isCancelled else { return }
        var byID: [CGWindowID: SCWindow] = [:]
        for w in content.windows where byID[w.windowID] == nil { byID[w.windowID] = w }

        var jobs: [CaptureJob] = []
        for id in ids {
            guard let sc = byID[id], sc.isOnScreen else { continue }
            let f = sc.frame
            let aspect: CGFloat = (f.width > 1 && f.height > 1) ? f.width / f.height : (aspects[id] ?? WindowRecord.unknownAspect)
            let px = WindowLogic.fitSize(aspect: aspect, box: box, scale: scale)
            let cfg = SCStreamConfiguration()
            cfg.width = px.width
            cfg.height = px.height
            cfg.showsCursor = false
            cfg.captureResolution = .nominal
            cfg.ignoreShadowsSingleWindow = true
            jobs.append(CaptureJob(
                wid: id, filter: SCContentFilter(desktopIndependentWindow: sc), cfg: cfg,
                pointSize: NSSize(width: CGFloat(px.width) / scale, height: CGFloat(px.height) / scale),
                aspect: aspect))
        }
        guard !jobs.isEmpty else { return }

        await withTaskGroup(of: CaptureResult?.self) { group in
            var iterator = jobs.makeIterator()
            var running = 0
            while running < 6, let job = iterator.next() {
                group.addTask { await WindowManager.captureOne(job) }
                running += 1
            }
            for await res in group {
                if Task.isCancelled { group.cancelAll(); break }
                if let res { self.storeThumbnail(res) }
                if let job = iterator.next() {
                    group.addTask { await WindowManager.captureOne(job) }
                }
            }
        }
    }

    private nonisolated static func captureOne(_ job: CaptureJob) async -> CaptureResult? {
        guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: job.filter,
                                                                   configuration: job.cfg) else { return nil }
        return CaptureResult(wid: job.wid, image: NSImage(cgImage: cg, size: job.pointSize), aspect: job.aspect)
    }

    private func storeThumbnail(_ res: CaptureResult) {
        thumbs.set(res.wid, res.image)
        let img = res.image
        let aspect = res.aspect
        updateRecord(id: res.wid) { r in
            r.thumbnail = img
            if aspect.isFinite, aspect > 0.05, abs(r.aspectRatio - aspect) > 0.01 { r.aspectRatio = aspect }
        }
    }

    // MARK: Actions

    /// Activates the selected record (the APP layer closes the HUD around this call).
    func activateSelected() {
        guard visible.indices.contains(selectedIndex) else { return }
        activate(visible[selectedIndex])
    }

    /// Quick tap without UI: activates the entry `steps` positions after the current window.
    func quickSwitch(shortcutIndex: Int, steps: Int) {
        let cfgs = Settings.shared.shortcuts
        guard !cfgs.isEmpty else { return }
        let cfg = cfgs[min(max(shortcutIndex, 0), cfgs.count - 1)]
        let activePID = effectiveActivePID()
        let list = WindowLogic.filterAndOrder(cache, mru: mru, config: cfg, activePID: activePID,
                                              switcherScreenID: switcherScreen()?.displayID ?? WindowManager.activeWindowScreenHint,
                                              query: "")
        guard !list.isEmpty else { return }
        // Default selection is 1 when the current window leads the list, which means the current
        // position is index 0; otherwise there is no current entry and the position is -1.
        let base = WindowLogic.defaultSelectionIndex(list: list, mru: mru, activePID: activePID)
        let target = WindowLogic.wrapped(base - 1 + steps, count: list.count)
        activate(list[target])
        scheduleRescan()
    }

    private func activate(_ rec: WindowRecord) {
        promote(rec.id)
        if let app = NSRunningApplication(processIdentifier: rec.pid), app.isHidden { app.unhide() }
        updateRecordFlagsAfterActivation(rec)
        if rec.isWindowless {
            // No window to raise: reopen the app (like a Dock click) so it creates one.
            if let url = NSRunningApplication(processIdentifier: rec.pid)?.bundleURL {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
            } else {
                WindowManager.forceActivate(pid: rec.pid)
            }
            return
        }
        let r = rec
        let queue = actionQueue
        queue.async {
            let ok = WindowManager.performFocus(r)
            if r.isMinimized {
                // The first raise can land before the de-minimise animation ends: repeat once.
                queue.asyncAfter(deadline: .now() + 0.3) {
                    WindowManager.raiseWindow(r)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !ok {
                        WindowManager.forceActivate(pid: r.pid)
                    } else {
                        // SLPS focus can leave a non-active app behind: verify shortly after.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            MainActor.assumeIsolated {
                                if NSWorkspace.shared.frontmostApplication?.processIdentifier != r.pid {
                                    WindowManager.forceActivate(pid: r.pid)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Plain app activation. yieldActivation (macOS 14+, our deployment target) lets an accessory
    /// app hand its activation to the target so the request is honoured.
    private static func forceActivate(pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    private func updateRecordFlagsAfterActivation(_ rec: WindowRecord) {
        mutateAll(where: { $0.pid == rec.pid && $0.isHidden }) { $0.isHidden = false }
        if !rec.isWindowless && rec.isMinimized {
            updateRecord(id: rec.id) { $0.isMinimized = false }
        }
    }

    /// Off-main focus sequence. Returns false when the caller should fall back to
    /// NSRunningApplication.activate (windowless entry or SPI path unavailable).
    nonisolated static func performFocus(_ rec: WindowRecord) -> Bool {
        if rec.isWindowless { return false }
        let viaSLPS = slpsFocusWindow(pid: rec.pid, windowID: rec.id)
        raiseWindow(rec)
        return viaSLPS
    }

    /// Raises the record's window (re-resolving a stale AX reference) and marks the app frontmost.
    nonisolated static func raiseWindow(_ rec: WindowRecord) {
        var raised = false
        if let w = rec.axElement { raised = raiseAX(w) }
        if !raised, let w = resolveAXWindow(pid: rec.pid, id: rec.id, title: rec.title) { _ = raiseAX(w) }
        axSetBool(makeAXApp(pid: rec.pid, timeout: axTimeoutAction), kAXFrontmostAttribute, true)
    }

    /// Returns false when the element is dead (stale reference).
    nonisolated private static func raiseAX(_ w: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(w, axTimeoutAction)
        axSetBool(w, kAXMinimizedAttribute, false)
        let err: AXError = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        axSetBool(w, kAXMainAttribute, true)
        return err != .invalidUIElement && err != .cannotComplete
    }

    /// id match, then title match, then the only window of the app. With `destructive` (close,
    /// minimize, fullscreen) only the exact id match counts, unless the SPI fails for EVERY window
    /// of the app, in which case the title / single-window fallbacks are the only option left.
    nonisolated static func resolveAXWindow(pid: pid_t, id: CGWindowID, title: String,
                                            destructive: Bool = false) -> AXUIElement? {
        let app = makeAXApp(pid: pid, timeout: axTimeoutAction)
        guard let wins = axWindows(of: app) else { return nil }
        var spiWorked = false
        for w in wins {
            AXUIElementSetMessagingTimeout(w, axTimeoutAction)
            if let wid = axWindowID(w) {
                spiWorked = true
                if wid == id { return w }
            }
        }
        if destructive && spiWorked { return nil }
        return wins.first { !title.isEmpty && axTitle($0) == title }
            ?? (wins.count == 1 ? wins.first : nil)
    }

    func closeSelected() { if let r = selectedRecord() { perform(.close, on: r) } }
    func toggleMinimizeSelected() { if let r = selectedRecord() { perform(.minimize, on: r) } }
    func toggleFullscreenSelected() { if let r = selectedRecord() { perform(.fullscreen, on: r) } }
    func quitSelected() { if let r = selectedRecord() { perform(.quit, on: r) } }
    func toggleHideSelected() { if let r = selectedRecord() { toggleHide(r) } }

    /// For hover buttons: acts on the tile with this id without changing the selection.
    func act(_ action: TileAction, on id: CGWindowID) {
        guard let r = visible.first(where: { $0.id == id }) ?? cache.first(where: { $0.id == id }) else { return }
        perform(action, on: r)
    }

    private func selectedRecord() -> WindowRecord? {
        visible.indices.contains(selectedIndex) ? visible[selectedIndex] : nil
    }

    private func perform(_ action: TileAction, on rec: WindowRecord) {
        switch action {
        case .close:      closeWindow(rec)
        case .minimize:   toggleMinimize(rec)
        case .fullscreen: toggleFullscreen(rec)
        case .quit:       quitApp(rec)
        }
    }

    private func closeWindow(_ rec: WindowRecord) {
        guard !rec.isWindowless else { return }
        let id = rec.id
        mru.removeAll { $0 == id }
        thumbs.remove(id)
        removeRecords { $0.id == id }
        let r = rec
        actionQueue.async {
            guard let w = r.axElement ?? WindowManager.resolveAXWindow(pid: r.pid, id: r.id, title: r.title, destructive: true) else { return }
            AXUIElementSetMessagingTimeout(w, axTimeoutAction)
            if let btn = axElementAttr(w, kAXCloseButtonAttribute) {
                AXUIElementPerformAction(btn, kAXPressAction as CFString)
            }
        }
    }

    private func toggleMinimize(_ rec: WindowRecord) {
        guard !rec.isWindowless else { return }
        let target = !rec.isMinimized
        updateRecord(id: rec.id) { $0.isMinimized = target }
        let r = rec
        actionQueue.async {
            guard let w = r.axElement ?? WindowManager.resolveAXWindow(pid: r.pid, id: r.id, title: r.title, destructive: true) else { return }
            AXUIElementSetMessagingTimeout(w, axTimeoutAction)
            axSetBool(w, kAXMinimizedAttribute, target)
        }
    }

    private func toggleFullscreen(_ rec: WindowRecord) {
        guard !rec.isWindowless else { return }
        let target = !rec.isFullscreen
        updateRecord(id: rec.id) { $0.isFullscreen = target }
        let r = rec
        actionQueue.async {
            guard let w = r.axElement ?? WindowManager.resolveAXWindow(pid: r.pid, id: r.id, title: r.title, destructive: true) else { return }
            AXUIElementSetMessagingTimeout(w, axTimeoutAction)
            axSetBool(w, "AXFullScreen", target)
        }
    }

    private func toggleHide(_ rec: WindowRecord) {
        guard let app = NSRunningApplication(processIdentifier: rec.pid) else { return }
        let nowHidden: Bool
        if app.isHidden || rec.isHidden {
            app.unhide()
            nowHidden = false
        } else {
            app.hide()
            nowHidden = true
        }
        mutateAll(where: { $0.pid == rec.pid }) { $0.isHidden = nowHidden }
    }

    private func quitApp(_ rec: WindowRecord) {
        guard let app = NSRunningApplication(processIdentifier: rec.pid) else { return }
        app.terminate()
        let pid = rec.pid
        let dead = Set(cache.filter { $0.pid == pid }.map { $0.id })
        mru.removeAll { dead.contains($0) }
        removeRecords { $0.pid == pid }
        // An app that refuses to quit (unsaved document) reappears after the next scan.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            MainActor.assumeIsolated { [weak self] in self?.scheduleRescan() }
        }
    }

    // MARK: Pure filter forwarding (contract)

    nonisolated static func filterAndOrder(_ all: [WindowRecord], mru: [CGWindowID],
                                           config: ShortcutConfig, activePID: pid_t?,
                                           switcherScreenID: CGDirectDisplayID?,
                                           query: String) -> [WindowRecord] {
        WindowLogic.filterAndOrder(all, mru: mru, config: config, activePID: activePID,
                                   switcherScreenID: switcherScreenID, query: query)
    }

    // MARK: Enumeration (3 tiers)
    //
    //  1. CGWindowList on-screen: fast, z-ordered, layer 0. Parallels/VMware guest-app PIDs get
    //     one card per on-screen window.
    //  2. AX for minimized / hidden / other-Space windows. resolveWindowID tries the private SPI,
    //     then title match, then position match (Outlook message windows).
    //  3. CGWindowList off-screen fallback that needs no permission (Space tag or title required).
    // Extended with: bundle id, hidden / fullscreen flags, Space index, current-Space flag,
    // display id, aspect ratio, and placeholders for regular apps without windows.

    nonisolated private func dbg(_ s: @autoclosure () -> String) {
        if let log = WindowManager.debugLog { log(s()) }
    }

    nonisolated func enumerateWindows() -> [WindowRecord] {
        let marker = FileManager.default.fileExists(atPath: WindowManager.debugMarker)
        let traceToFile = (marker || Settings.debugLoggingEnabled()) && WindowManager.debugLog == nil
        var buf: [String] = []
        var result: [WindowRecord] = []
        if traceToFile {
            WindowManager.debugLog = { buf.append($0) }
            buf.append("=== \(Date()) AXTrusted=\(AXIsProcessTrusted()) ScreenRec=\(CGPreflightScreenCaptureAccess()) ===")
        }
        let t0 = Date()
        // defer so the trace flushes on every return path.
        defer {
            if traceToFile {
                WindowManager.debugLog = nil
                buf.append(String(format: "elapsed=%.3fs -> %d cards", Date().timeIntervalSince(t0), result.count))
                buf.append("-- FINAL CARDS --")
                for (i, w) in result.enumerated() {
                    let sp = w.spaceIndex.map { String($0) } ?? "?"
                    buf.append("[\(i)] wid=\(w.id) pid=\(w.pid) min=\(w.isMinimized) hid=\(w.isHidden) fs=\(w.isFullscreen) wl=\(w.isWindowless) cur=\(w.isOnCurrentSpace) space=\(sp) app='\(w.appName)' title='\(w.title)'")
                }
                let text = buf.joined(separator: "\n") + "\n\n"
                if let data = text.data(using: .utf8) {
                    if let fh = FileHandle(forWritingAtPath: WindowManager.debugLogPath) {
                        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
                    } else {
                        try? data.write(to: URL(fileURLWithPath: WindowManager.debugLogPath))
                    }
                }
            }
        }

        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
                as? [[CFString: Any]] else { return result }
        ScanState.lastFingerprint.withLock { $0 = WindowManager.fingerprint(of: list) }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let hiddenIDs = Settings.hiddenBundleIDsSnapshot()
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy != .prohibited && $0.processIdentifier != myPID
                && !hiddenIDs.contains($0.bundleIdentifier?.lowercased() ?? "")
        }
        let regularPIDs = Set(apps.map { $0.processIdentifier })

        // Parallels/VMware coherence-mode guest apps: each is a separate process.
        let guestAppPIDs = Set(apps.compactMap { app -> pid_t? in
            guard let b = app.bundleIdentifier?.lowercased(),
                  (b.hasPrefix("com.parallels.winapp") || b.hasPrefix("com.vmware.proxyapp")),
                  !(app.localizedName ?? "").localizedCaseInsensitiveContains("helper")
            else { return nil }
            return app.processIdentifier
        })

        var appsByPID: [pid_t: NSRunningApplication] = [:]
        for a in apps { appsByPID[a.processIdentifier] = a }

        var cgMeta: [pid_t: [CGWinMeta]] = [:]
        var metaByWid: [CGWindowID: (pid: pid_t, frame: CGRect, title: String, owner: String)] = [:]
        var frames: [CGWindowID: CGRect] = [:]

        // Tier 1: on-screen CGWindowList
        var onScreen: [WindowRecord] = []
        var onScreenIndex: [CGWindowID: Int] = [:]
        var offscreenIDs = Set<CGWindowID>()
        var seen = Set<CGWindowID>()

        for d in list {
            guard
                let wid = d[kCGWindowNumber] as? CGWindowID,
                let pid = d[kCGWindowOwnerPID] as? pid_t,
                let layer = d[kCGWindowLayer] as? Int, layer == 0,
                regularPIDs.contains(pid)
            else { continue }

            let cgTitle = d[kCGWindowName] as? String ?? ""
            let bd = d[kCGWindowBounds] as? [String: CGFloat] ?? [:]
            let cgFrame = CGRect(x: bd["X"] ?? 0, y: bd["Y"] ?? 0,
                                 width: bd["Width"] ?? 0, height: bd["Height"] ?? 0)
            cgMeta[pid, default: []].append(CGWinMeta(id: wid, title: cgTitle, frame: cgFrame))

            let owner = d[kCGWindowOwnerName] as? String ?? ""
            let onscr = (d[kCGWindowIsOnscreen] as? Bool) ?? false
            metaByWid[wid] = (pid, cgFrame, cgTitle, owner)
            dbg("RAW wid=\(wid) pid=\(pid) on=\(onscr ? "Y" : "N") \(Int(cgFrame.width))x\(Int(cgFrame.height)) spaces=\(spacesForWindow(wid)) [\(owner)] '\(cgTitle.prefix(24))'")

            let app = appsByPID[pid]
            let bundle = app?.bundleIdentifier
            let appHidden = app?.isHidden ?? false

            if guestAppPIDs.contains(pid) {
                // Guest apps: every on-screen window gets its own card.
                if onscr, cgFrame.width >= 40, cgFrame.height >= 40, !seen.contains(wid) {
                    seen.insert(wid)
                    let appName = app?.localizedName ?? (d[kCGWindowOwnerName] as? String ?? "")
                    frames[wid] = cgFrame
                    onScreen.append(WindowRecord(
                        id: wid, pid: pid, bundleID: bundle, appName: appName,
                        title: cgTitle.isEmpty ? appName : cgTitle, isHidden: appHidden))
                    dbg("T1 GUEST card wid=\(wid) \(Int(cgFrame.width))x\(Int(cgFrame.height)) [\(owner)]")
                }
            } else {
                if onscr {
                    guard cgFrame.width >= 40, cgFrame.height >= 40 else {
                        dbg("T1 skip-small wid=\(wid) \(Int(cgFrame.width))x\(Int(cgFrame.height)) [\(owner)]")
                        continue
                    }
                    seen.insert(wid)
                    frames[wid] = cgFrame
                    onScreenIndex[wid] = onScreen.count
                    onScreen.append(WindowRecord(
                        id: wid, pid: pid, bundleID: bundle,
                        appName: d[kCGWindowOwnerName] as? String ?? "",
                        title: cgTitle, isHidden: appHidden))
                    dbg("T1 card wid=\(wid) \(Int(cgFrame.width))x\(Int(cgFrame.height)) [\(owner)] '\(cgTitle.prefix(30))'")
                } else {
                    offscreenIDs.insert(wid)
                }
            }
        }

        // Tier 2: AX scan of every app (minimized / hidden / other-Space), guarded by AX trust.
        // Also enriches Tier 1 cards with their AX element, fullscreen flag and AX title.
        var axCards: [WindowRecord] = []
        var axFailedPIDs = Set<pid_t>()
        var axWindowPIDs = Set<pid_t>()      // AX query succeeded and returned at least one window
        let axTrusted = AXIsProcessTrusted()
        dbg("-- Tier 2 (AXTrusted=\(axTrusted)) --")

        if axTrusted {
            for app in apps {
                let pid = app.processIdentifier
                let appName = app.localizedName ?? ""
                let isGuest = guestAppPIDs.contains(pid)
                let bundle = app.bundleIdentifier
                let appHidden = app.isHidden

                let axApp = makeAXApp(pid: pid, timeout: axTimeoutScan)
                let tApp = Date()
                guard let wins = axWindows(of: axApp) else {
                    axFailedPIDs.insert(pid)
                    dbg("T2 [\(appName)] no AX windows (\(String(format: "%.0fms", Date().timeIntervalSince(tApp) * 1000)))")
                    continue
                }
                if !wins.isEmpty { axWindowPIDs.insert(pid) }
                dbg("T2 [\(appName)] AX windows=\(wins.count) (\(String(format: "%.0fms", Date().timeIntervalSince(tApp) * 1000)))")

                for w in wins {
                    AXUIElementSetMessagingTimeout(w, axTimeoutScan)
                    guard let wid = WindowManager.resolveWindowID(w, pid: pid, cgMeta: cgMeta, seen: seen) else {
                        dbg("T2   unresolved AX window [\(appName)] '\((axTitle(w) ?? "").prefix(24))'")
                        continue
                    }
                    if seen.contains(wid) {
                        // Already shown on-screen: keep the AX element for fast activation.
                        if !isGuest, let i = onScreenIndex[wid] {
                            onScreen[i].axElement = w
                            if let fs = axBool(w, "AXFullScreen") { onScreen[i].isFullscreen = fs }
                            if onScreen[i].title.isEmpty, let t = axTitle(w), !t.isEmpty { onScreen[i].title = t }
                        }
                        continue
                    }

                    let isMin = axBool(w, kAXMinimizedAttribute) ?? false
                    let axSz = axSize(w)
                    // Size floor drops tooltips and pickers, but not minimized windows whose AX size
                    // can read tiny (Outlook collapsed to a 183x34 nub).
                    if !isMin, let sz = axSz, sz.width < 40 || sz.height < 40 {
                        dbg("T2 skip-small wid=\(wid) [\(appName)] \(Int(sz.width))x\(Int(sz.height))")
                        continue
                    }

                    // Frame used for display id / aspect: for minimized windows prefer the CG frame.
                    var frame: CGRect?
                    if isMin {
                        if let f = metaByWid[wid]?.frame, f.width >= 40, f.height >= 40 { frame = f }
                    } else {
                        frame = axFrame(w) ?? metaByWid[wid]?.frame
                    }
                    if let frame { frames[wid] = frame }
                    let fs = axBool(w, "AXFullScreen") ?? false

                    if isGuest {
                        seen.insert(wid)
                        let title = axTitle(w) ?? ""
                        axCards.append(WindowRecord(
                            id: wid, pid: pid, bundleID: bundle, appName: appName,
                            title: title.isEmpty ? appName : title,
                            isMinimized: isMin, isHidden: appHidden, isFullscreen: fs, axElement: w))
                        dbg("T2 GUEST card wid=\(wid) [\(appName)] min=\(isMin) '\(title.prefix(30))'")
                    } else {
                        // Any standard window, or any minimized window. An unseen standard window
                        // is minimized, hidden or on another Space: exactly what we want.
                        let standard = axSubrole(w) == (kAXStandardWindowSubrole as String)
                        guard isMin || standard else {
                            dbg("T2 skip wid=\(wid) [\(appName)] min=\(isMin) standard=false subrole=\(axSubrole(w) ?? "?")")
                            continue
                        }
                        seen.insert(wid)
                        let title = axTitle(w) ?? ""
                        axCards.append(WindowRecord(
                            id: wid, pid: pid, bundleID: bundle, appName: appName, title: title,
                            isMinimized: isMin, isHidden: appHidden, isFullscreen: fs, axElement: w))
                        dbg("T2 card wid=\(wid) [\(appName)] min=\(isMin) '\(title.prefix(30))'")
                    }
                }
            }
        }

        // Tier 3: permission-free CGWindowList fallback for windows nothing else surfaced.
        // A substantial off-screen window is real when it still belongs to a Space OR carries a
        // title (helper / chrome windows have neither). Identical titled windows are collapsed.
        var cgsCards: [WindowRecord] = []
        var t3Collapse = Set<String>()
        for wid in offscreenIDs where !seen.contains(wid) {
            guard let m = metaByWid[wid], !guestAppPIDs.contains(m.pid) else { continue }
            guard m.frame.width >= 200, m.frame.height >= 120 else { continue }

            // AX is authoritative for apps whose AX query returned windows; accessory / agent
            // apps never own user windows (verified against real dumps: duplicate Finder window,
            // Safari strip, com.apple.InCallService).
            let t3App = appsByPID[m.pid]
            if let reason = WindowLogic.tier3SkipReason(
                axTrusted: axTrusted, axReturnedWindows: axWindowPIDs.contains(m.pid),
                isRegularApp: (t3App?.activationPolicy ?? .regular) == .regular) {
                switch reason {
                case .axAuthoritative:
                    dbg("T3 skip-ax-authoritative wid=\(wid) [\(m.owner)] \(Int(m.frame.width))x\(Int(m.frame.height))")
                case .notRegularApp:
                    dbg("T3 skip-not-regular wid=\(wid) [\(m.owner)] \(Int(m.frame.width))x\(Int(m.frame.height))")
                }
                continue
            }

            let hasSpace = !spacesForWindow(wid).isEmpty
            let title = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard hasSpace || !title.isEmpty else {
                dbg("T3 skip-junk wid=\(wid) [\(m.owner)] \(Int(m.frame.width))x\(Int(m.frame.height)) (no space, no title)")
                continue
            }
            if !title.isEmpty {
                let key = "\(m.pid):\(title.lowercased()):\(Int(m.frame.width / 50)):\(Int(m.frame.height / 50))"
                if t3Collapse.contains(key) {
                    dbg("T3 collapse-dup wid=\(wid) [\(m.owner)] '\(title.prefix(24))'")
                    continue
                }
                t3Collapse.insert(key)
            }
            seen.insert(wid)
            let app = appsByPID[m.pid]
            let appName = app?.localizedName ?? m.owner
            // Minimized state is NOT inferred here: Space membership does not correlate with it,
            // so an unknown stays "not minimized" rather than a wrong badge.
            frames[wid] = m.frame
            cgsCards.append(WindowRecord(
                id: wid, pid: m.pid, bundleID: app?.bundleIdentifier, appName: appName,
                title: m.title, isHidden: app?.isHidden ?? false))
            dbg("T3 card wid=\(wid) [\(appName)] \(Int(m.frame.width))x\(Int(m.frame.height)) space=\(hasSpace) '\(title.prefix(30))'")
        }

        // Final pass: window-id uniqueness only. Never collapse by (app, title): two real windows
        // can share a title and hiding a real window is worse than a rare extra card.
        let combined = onScreen + axCards + cgsCards
        var recs: [WindowRecord] = []
        var idsKept = Set<CGWindowID>()
        for rec in combined where !idsKept.contains(rec.id) {
            idsKept.insert(rec.id)
            recs.append(rec)
        }

        // Placeholders: regular apps with no windows at all (skip guests and apps whose AX query failed).
        let pidsWithWindows = Set(recs.map { $0.pid })
        for app in apps where app.activationPolicy == .regular && app.isFinishedLaunching && !app.isTerminated {
            let pid = app.processIdentifier
            if pidsWithWindows.contains(pid) || guestAppPIDs.contains(pid) || axFailedPIDs.contains(pid) { continue }
            recs.append(WindowRecord(
                id: WindowRecord.windowlessID(for: pid), pid: pid, bundleID: app.bundleIdentifier,
                appName: app.localizedName ?? "", title: "", isHidden: app.isHidden, isWindowless: true))
            dbg("WL placeholder pid=\(pid) [\(app.localizedName ?? "")]")
        }

        // Space / display / aspect enrichment.
        let spaces = loadSpacesInfo()
        let displays = cgActiveDisplays()
        let onScreenIDs = Set(onScreen.map { $0.id })
        for i in recs.indices where !recs[i].isWindowless {
            let wid = recs[i].id
            let ids = spacesForWindow(wid)
            recs[i].spaceIDs = ids
            recs[i].spaceIndex = ids.compactMap { spaces.indexByID[$0] }.min()
            if onScreenIDs.contains(wid) || ids.isEmpty || spaces.currentIDs.isEmpty {
                recs[i].isOnCurrentSpace = true
            } else {
                recs[i].isOnCurrentSpace = !Set(ids).isDisjoint(with: spaces.currentIDs)
            }
            if let f = frames[wid] {
                recs[i].screenID = pickDisplay(for: f, in: displays)
                if f.width >= 1, f.height >= 1 { recs[i].aspectRatio = f.width / f.height }
            }
        }

        result = recs
        return result
    }

    /// Maps an AX window to its CGWindowID: SPI first, then title match against kCGWindowName
    /// (needs Screen Recording), then position + size match with 5 px tolerance.
    nonisolated fileprivate static func resolveWindowID(_ w: AXUIElement, pid: pid_t,
                                                        cgMeta: [pid_t: [CGWinMeta]],
                                                        seen: Set<CGWindowID>) -> CGWindowID? {
        if let spid = axWindowID(w) { return spid }

        guard let entries = cgMeta[pid], !entries.isEmpty else { return nil }
        let available = entries.filter { !seen.contains($0.id) && $0.frame.width >= 40 && $0.frame.height >= 40 }
        guard !available.isEmpty else { return nil }

        let axT = (axTitle(w) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !axT.isEmpty, let m = available.first(where: { !$0.title.isEmpty && $0.title == axT }) {
            return m.id
        }

        if let sz = axSize(w), let pos = axPosition(w) {
            let eps: CGFloat = 5
            if let m = available.first(where: {
                abs($0.frame.minX - pos.x) < eps && abs($0.frame.minY - pos.y) < eps &&
                abs($0.frame.width - sz.width) < eps && abs($0.frame.height - sz.height) < eps
            }) { return m.id }
        }
        return nil
    }
}

// MARK: - Screens

extension NSScreen {
    /// CGDirectDisplayID of this screen.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Screen on which the switcher appears, per Settings.showOn.
@MainActor
func switcherScreen() -> NSScreen? {
    func mouseScreen() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }
    switch Settings.shared.showOn {
    case .mouse:
        return mouseScreen()
    case .active:
        if let id = WindowManager.activeWindowScreenHint,
           let s = NSScreen.screens.first(where: { $0.displayID == id }) { return s }
        return mouseScreen()
    case .main:
        return NSScreen.screens.first ?? NSScreen.main
    }
}

// MARK: - Self test (pure logic only)

enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print((ok ? "PASS " : "FAIL ") + name)
            if !ok { failures += 1 }
        }
        func rec(_ id: CGWindowID, pid: pid_t = 10, title: String = "", app: String = "App",
                 min: Bool = false, hid: Bool = false, fs: Bool = false, wl: Bool = false,
                 cur: Bool = true, screen: CGDirectDisplayID? = nil) -> WindowRecord {
            WindowRecord(id: id, pid: pid, appName: app, title: title, isMinimized: min, isHidden: hid,
                         isFullscreen: fs, isWindowless: wl, isOnCurrentSpace: cur, screenID: screen)
        }
        func ids(_ l: [WindowRecord]) -> [CGWindowID] { l.map { $0.id } }
        func order(_ all: [WindowRecord], mru: [CGWindowID] = [], cfg: ShortcutConfig = .defaultShortcut1,
                 active: pid_t? = nil, screen: CGDirectDisplayID? = nil, q: String = "") -> [CGWindowID] {
            ids(WindowManager.filterAndOrder(all, mru: mru, config: cfg, activePID: active,
                                             switcherScreenID: screen, query: q))
        }

        let a = rec(1, pid: 10), b = rec(2, pid: 10), c = rec(3, pid: 20)

        // MRU ordering
        check("mru order", order([a, b, c], mru: [3, 1, 2]) == [3, 1, 2])
        check("no mru keeps input order", order([a, b, c]) == [1, 2, 3])
        check("unknown after known", order([a, b, c], mru: [2]) == [2, 1, 3])

        // Filters
        var cfg = ShortcutConfig.defaultShortcut1
        cfg.apps = .active
        check("apps active", order([a, b, c], cfg: cfg, active: 10) == [1, 2])
        check("apps active without active pid keeps all", order([a, b, c], cfg: cfg, active: nil) == [1, 2, 3])

        cfg = .defaultShortcut1
        cfg.spaces = .current
        check("spaces current", order([a, rec(2, cur: false), c], cfg: cfg) == [1, 3])

        cfg = .defaultShortcut1
        cfg.screens = .switcherScreen
        let s1 = rec(1, screen: 1), s2 = rec(2, screen: 2), s3 = rec(3)
        check("screens switcher", order([s1, s2, s3], cfg: cfg, screen: 1) == [1, 3])
        check("screens all", order([s1, s2, s3], screen: 1) == [1, 2, 3])

        // Minimized / hidden / fullscreen
        let mn = rec(1, min: true), hd = rec(1, hid: true), fl = rec(1, fs: true)
        for (name, flagged) in [("minimized", mn), ("hidden", hd), ("fullscreen", fl)] {
            var cc = ShortcutConfig.defaultShortcut1
            switch name {
            case "minimized": cc.minimized = .hide
            case "hidden": cc.hidden = .hide
            default: cc.fullscreen = .hide
            }
            check("\(name) hide", order([flagged, b, c], mru: [1, 2, 3], cfg: cc) == [2, 3])
            switch name {
            case "minimized": cc.minimized = .showAtEnd
            case "hidden": cc.hidden = .showAtEnd
            default: cc.fullscreen = .showAtEnd
            }
            check("\(name) showAtEnd", order([flagged, b, c], mru: [1, 2, 3], cfg: cc) == [2, 3, 1])
            check("\(name) show", order([flagged, b, c], mru: [1, 2, 3]) == [1, 2, 3])
        }

        // Windowless placeholders
        let wid5 = WindowRecord.windowlessID(for: 5)
        let wl = rec(wid5, pid: 5, wl: true)
        cfg = .defaultShortcut1
        cfg.windowless = .hide
        check("windowless hidden when set to hide", order([wl, b], mru: [wid5, 2], cfg: cfg) == [2])
        check("windowless at end by default", order([wl, b], mru: [wid5, 2]) == [2, wid5])
        cfg.windowless = .showAtEnd
        check("windowless showAtEnd", order([wl, b], mru: [wid5, 2], cfg: cfg) == [2, wid5])
        cfg.minimized = .showAtEnd
        check("showAtEnd partition keeps mru among tail",
              order([wl, mn, b], mru: [wid5, 1, 2], cfg: cfg) == [2, wid5, 1])

        // Search
        let mail = rec(7, title: "Inbox - Caf\u{00E9}", app: "Mail")
        check("search diacritics", WindowLogic.searchMatches(mail, query: "cafe"))
        check("search case", WindowLogic.searchMatches(mail, query: "MAIL"))
        check("search multi term", WindowLogic.searchMatches(mail, query: "inbox mail"))
        check("search miss", !WindowLogic.searchMatches(mail, query: "inbox zzz"))
        check("search empty", WindowLogic.searchMatches(mail, query: "   "))
        check("search in filter", order([mail, b], q: "caf") == [7])

        // MRU maths
        check("mru promote", WindowLogic.mruPromoted([1, 2, 3], id: 3) == [3, 1, 2])
        check("mru promote new", WindowLogic.mruPromoted([1, 2], id: 9) == [9, 1, 2])
        check("mru limit", WindowLogic.mruPromoted([1, 2, 3], id: 9, limit: 2) == [9, 1])

        // Default selection
        let l2 = [rec(1, pid: 10), rec(2, pid: 20)]
        check("default index 1 when current first", WindowLogic.defaultSelectionIndex(list: l2, mru: [1], activePID: 10) == 1)
        check("default index 0 other app", WindowLogic.defaultSelectionIndex(list: l2, mru: [1], activePID: 20) == 0)
        check("default index 0 when mru head differs", WindowLogic.defaultSelectionIndex(list: l2, mru: [2], activePID: 10) == 0)
        check("default index 0 minimized", WindowLogic.defaultSelectionIndex(list: [rec(1, pid: 10, min: true), rec(2, pid: 20)], mru: [1], activePID: 10) == 0)
        check("default index 0 other space", WindowLogic.defaultSelectionIndex(list: [rec(1, pid: 10, cur: false), rec(2, pid: 20)], mru: [1], activePID: 10) == 0)
        check("default index single", WindowLogic.defaultSelectionIndex(list: [rec(1)], mru: [1], activePID: 10) == 0)

        // Navigation maths
        check("wrap forward", WindowLogic.wrapped(5, count: 5) == 0)
        check("wrap backward", WindowLogic.wrapped(-1, count: 5) == 4)
        check("rows down", WindowLogic.moveRows(current: 5, count: 10, rows: 1, columns: 4) == 9)
        check("rows down partial row goes to last", WindowLogic.moveRows(current: 7, count: 10, rows: 1, columns: 4) == 9)
        check("rows down at last row stays", WindowLogic.moveRows(current: 9, count: 10, rows: 1, columns: 4) == 9)
        check("rows up first row stays", WindowLogic.moveRows(current: 2, count: 10, rows: -1, columns: 4) == 2)
        check("rows up", WindowLogic.moveRows(current: 6, count: 10, rows: -1, columns: 4) == 2)
        check("rows single column", WindowLogic.moveRows(current: 3, count: 6, rows: 1, columns: 1) == 4)
        check("rows empty", WindowLogic.moveRows(current: 0, count: 0, rows: 1, columns: 3) == 0)

        // Sizing
        let wide = WindowLogic.fitSize(aspect: 2.0, box: CGSize(width: 300, height: 188), scale: 2)
        check("fit wide", wide.width == 600 && wide.height == 300)
        let square = WindowLogic.fitSize(aspect: 1.0, box: CGSize(width: 300, height: 188), scale: 2)
        check("fit square", square.width == 376 && square.height == 376)
        let bad = WindowLogic.fitSize(aspect: 0, box: CGSize(width: 300, height: 188), scale: 1)
        check("fit invalid aspect", bad.width == 300 && bad.height == 188)

        // LRU
        var lru = LRUCache<Int>(capacity: 2)
        lru.set(1, 10); lru.set(2, 20); lru.set(3, 30)
        check("lru evicts oldest", lru.peek(1) == nil && lru.peek(2) == 20 && lru.peek(3) == 30)
        _ = lru.get(2)
        lru.set(4, 40)
        check("lru get bumps recency", lru.peek(3) == nil && lru.peek(2) == 20 && lru.peek(4) == 40)

        // Displays
        let displays: [DisplayBounds] = [
            (id: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100)),
            (id: 2, bounds: CGRect(x: 100, y: 0, width: 100, height: 100))
        ]
        check("display most overlap", pickDisplay(for: CGRect(x: 90, y: 0, width: 40, height: 50), in: displays) == 2)
        check("display none", pickDisplay(for: CGRect(x: 500, y: 500, width: 10, height: 10), in: displays) == nil)

        // Misc
        let sid = WindowRecord.windowlessID(for: 1234)
        check("windowless id", sid & 0x8000_0000 != 0 && (sid & 0x7FFF_FFFF) == 1234)
        check("key label", keyCodeLabel(48) == "Tab" && keyCodeLabel(50) == "`" && keyCodeLabel(200) == "Key 200")
        check("shortcuts normalized", Settings.normalized([]).count == 2
              && Settings.normalized([.defaultShortcut1, .defaultShortcut2, .defaultShortcut1]).count == 2)
        check("record equality ignores ax element", rec(1) == rec(1) && rec(1) != rec(2))

        // Shortcut trigger collision normalisation
        var dup2 = ShortcutConfig.defaultShortcut2
        dup2.triggerKeyCode = 48
        let fixed = Settings.normalized([.defaultShortcut1, dup2])
        check("collision resets shortcut 2 to default", fixed[1].triggerKeyCode == 50 && fixed[1].enabled)
        var d1b = ShortcutConfig.defaultShortcut1
        d1b.triggerKeyCode = 50
        let fixed2 = Settings.normalized([d1b, .defaultShortcut2])
        check("collision with default disables shortcut 2", fixed2[1].triggerKeyCode == 50 && !fixed2[1].enabled)
        var off2 = dup2
        off2.enabled = false
        check("disabled shortcut 2 is not a collision", Settings.normalized([.defaultShortcut1, off2])[1].triggerKeyCode == 48)

        // Tier 3 junk decision
        check("t3 ax authoritative", WindowLogic.tier3SkipReason(axTrusted: true, axReturnedWindows: true, isRegularApp: true) == .axAuthoritative)
        check("t3 ax untrusted keeps", WindowLogic.tier3SkipReason(axTrusted: false, axReturnedWindows: true, isRegularApp: true) == nil)
        check("t3 ax empty keeps", WindowLogic.tier3SkipReason(axTrusted: true, axReturnedWindows: false, isRegularApp: true) == nil)
        check("t3 accessory skipped", WindowLogic.tier3SkipReason(axTrusted: false, axReturnedWindows: false, isRegularApp: false) == .notRegularApp)

        return failures == 0 ? 0 : 1
    }
}
