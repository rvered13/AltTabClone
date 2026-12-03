// Switcher.swift (UI)
//
// Switcher panel: grid metrics, SwiftUI tiles for the three styles, and the PeekHUD panel.
//
//  * GridMetrics / TileMetrics  size and style dependent layout maths (pure, no view state).
//  * PeekView                   observes WindowManager + Settings, lays out search strip, empty state
//                               and the scrolling grid. Tiles are Equatable so a selection change
//                               re-renders two tiles, not all of them.
//  * Tiles                      ThumbnailTile, IconTile, TitleRow (one per AppearanceStyle).
//  * PeekHUD                    non-activating NSPanel that never becomes key (all keys come from the
//                               event tap). One NSHostingView is reused across sessions.
//
// Tile views only receive plain values (TileModel) and a TileCallbacks object, never the model objects,
// so their Equatable comparison is cheap and they cannot trigger extra redraws.

import AppKit
import SwiftUI
import Combine

// MARK: - Metrics

/// Layout numbers for one (style, size) pair. All values are in points.
struct TileMetrics: Equatable {
    var tileWidth: CGFloat        // grid cell width, or list row width in Titles style
    var tileHeight: CGFloat       // grid cell height, or list row height in Titles style
    var mediaHeight: CGFloat      // thumbnail / icon area above the label (0 in Titles style)
    var labelHeight: CGFloat
    var iconSize: CGFloat         // overlay icon (thumbnails), big icon (icons), row icon (titles)
    var gap: CGFloat
    var padX: CGFloat
    var padY: CGFloat
    var cornerRadius: CGFloat
    var titleFont: CGFloat
    var subtitleFont: CGFloat
    var maxWidthFraction: CGFloat
    var maxHeightFraction: CGFloat
    /// Box (points) the manager captures thumbnails into. Tiny for styles that show no thumbnails.
    var captureBox: CGSize
}

enum GridMetrics {
    /// Height reserved above the grid while the search strip is visible.
    static let searchStripHeight: CGFloat = 46

    static func metrics(style: AppearanceStyle, size: AppearanceSize) -> TileMetrics {
        let k: CGFloat      // geometry scale
        let f: CGFloat      // font scale
        switch size {
        case .small:  k = 0.78; f = 0.92
        case .medium: k = 1.0;  f = 1.0
        case .large:  k = 1.28; f = 1.12
        }
        switch style {
        case .thumbnails:
            let w: CGFloat = (300 * k).rounded()
            let thumbH: CGFloat = (188 * k).rounded()
            let labelH: CGFloat = (52 * k).rounded()
            let icon: CGFloat = (32 * k).rounded()
            return TileMetrics(
                tileWidth: w, tileHeight: thumbH + labelH, mediaHeight: thumbH, labelHeight: labelH,
                iconSize: icon, gap: 14, padX: 16, padY: 16, cornerRadius: 10,
                titleFont: 12.5 * f, subtitleFont: 10.5 * f,
                maxWidthFraction: 0.92, maxHeightFraction: 0.85,
                captureBox: CGSize(width: w, height: thumbH))
        case .appIcons:
            let w: CGFloat = (150 * k).rounded()
            let mediaH: CGFloat = (124 * k).rounded()
            let labelH: CGFloat = (48 * k).rounded()
            let icon: CGFloat = (96 * k).rounded()
            return TileMetrics(
                tileWidth: w, tileHeight: mediaH + labelH, mediaHeight: mediaH, labelHeight: labelH,
                iconSize: icon, gap: 14, padX: 16, padY: 16, cornerRadius: 12,
                titleFont: 12.5 * f, subtitleFont: 10.5 * f,
                maxWidthFraction: 0.92, maxHeightFraction: 0.85,
                captureBox: CGSize(width: 48, height: 48))
        case .titles:
            let w: CGFloat = (520 * k).rounded()
            let rowH: CGFloat = (44 * k).rounded()
            let icon: CGFloat = (30 * k).rounded()
            return TileMetrics(
                tileWidth: w, tileHeight: rowH, mediaHeight: 0, labelHeight: rowH,
                iconSize: icon, gap: 4, padX: 12, padY: 12, cornerRadius: 8,
                titleFont: 13 * f, subtitleFont: 12 * f,
                maxWidthFraction: 0.92, maxHeightFraction: 0.85,
                captureBox: CGSize(width: 48, height: 48))
        }
    }

    /// Number of grid columns that fit the screen, never more than the entry count. Titles style is a list.
    static func columns(count: Int, screen: NSScreen?, metrics: TileMetrics, style: AppearanceStyle) -> Int {
        if style == .titles { return 1 }
        guard count > 0 else { return 1 }
        let screenWidth: CGFloat = screen?.frame.width ?? 1440
        let maxWidth: CGFloat = screenWidth * metrics.maxWidthFraction
        let usable: CGFloat = maxWidth - 2 * metrics.padX + metrics.gap
        let cell: CGFloat = metrics.tileWidth + metrics.gap
        let fit: Int = Int(usable / cell)
        let atLeastOne: Int = max(fit, 1)
        return max(1, min(atLeastOne, count))
    }

    /// Panel size for `count` entries without the search strip (the HUD adds that).
    static func panelSize(count: Int, screen: NSScreen?, metrics: TileMetrics,
                          style: AppearanceStyle, columns: Int) -> NSSize {
        let n: Int = max(count, 1)
        let cols: Int = (style == .titles) ? 1 : max(columns, 1)

        // Separately typed steps: one long mixed expression can time out the type checker.
        let rowsForCount: Int = Int(ceil(Double(n) / Double(cols)))
        let screenHeight: CGFloat = screen?.frame.height ?? 900
        let usableHeight: CGFloat = screenHeight * metrics.maxHeightFraction - 2 * metrics.padY + metrics.gap
        let rowHeight: CGFloat = metrics.tileHeight + metrics.gap
        let rowsThatFit: Int = max(1, Int(usableHeight / rowHeight))
        let rows: Int = min(rowsForCount, rowsThatFit)

        let colsF: CGFloat = CGFloat(cols)
        let rowsF: CGFloat = CGFloat(rows)
        let cellW: CGFloat = metrics.tileWidth + metrics.gap
        let w: CGFloat = colsF * cellW - metrics.gap + 2 * metrics.padX
        let h: CGFloat = rowsF * rowHeight - metrics.gap + 2 * metrics.padY
        return NSSize(width: w, height: h)
    }
}

// MARK: - Tile data

/// Settings that influence what a tile draws. Part of the Equatable comparison.
struct TileFlags: Equatable {
    var showTitles: Bool
    var showApps: Bool
    var showStatus: Bool
    var showDock: Bool
    var hoverButtons: Bool
}

/// Everything a tile needs, as plain values. Equality of this struct decides whether a tile redraws.
struct TileModel: Equatable {
    let record: WindowRecord
    let index: Int
    let isSelected: Bool
    let metrics: TileMetrics
    let flags: TileFlags

    var dockBadgeText: String? {
        guard flags.showDock, let b = record.dockBadge, !b.isEmpty else { return nil }
        return b
    }

    var statusVisible: Bool {
        guard flags.showStatus else { return false }
        let r = record
        if r.isMinimized || r.isHidden || r.isFullscreen { return true }
        return !r.isOnCurrentSpace && r.spaceIndex != nil
    }

    var buttonsVisible: Bool { isSelected && flags.hoverButtons }

    var dimmed: Bool { record.isMinimized || record.isHidden }

    /// Two line label for the grid tiles: primary (window title or app name) and optional secondary.
    func labelLines() -> (primary: String, secondary: String?) {
        let t: String = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a: String = record.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        if record.isWindowless {
            return (a.isEmpty ? "App" : a, "No windows")
        }
        let titleUseful: Bool = flags.showTitles && !t.isEmpty && t != a
        if titleUseful {
            let sub: String? = (flags.showApps && !a.isEmpty) ? a : nil
            return (t, sub)
        }
        if flags.showApps && !a.isEmpty { return (a, nil) }
        if flags.showTitles { return (t.isEmpty ? a : t, nil) }
        return ("", nil)
    }

    /// Texts of a list row: app name first, window title second.
    func rowTexts() -> (lead: String, trail: String) {
        let t: String = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a: String = record.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        if record.isWindowless { return (a, "No windows") }
        var lead: String = flags.showApps ? a : ""
        let trail: String = (flags.showTitles && t != a) ? t : ""
        if lead.isEmpty && trail.isEmpty { lead = a.isEmpty ? t : a }
        return (lead, trail)
    }
}

/// Callbacks handed to every tile. Plain class so tiles stay free of actor isolation questions;
/// the closures are created by PeekHUD on the main actor.
final class TileCallbacks {
    let onHover: (Int) -> Void
    let onClick: (Int) -> Void
    let onAction: (TileAction, CGWindowID) -> Void

    init(onHover: @escaping (Int) -> Void,
         onClick: @escaping (Int) -> Void,
         onAction: @escaping (TileAction, CGWindowID) -> Void) {
        self.onHover = onHover
        self.onClick = onClick
        self.onAction = onAction
    }
}

// MARK: - HUD layout state

/// State shared between PeekHUD (AppKit side) and PeekView (SwiftUI side).
@MainActor
final class HUDLayout: ObservableObject {
    @Published var columns: Int = 1
    /// Incremented to ask the grid to scroll the selected tile into view.
    @Published var scrollTick: Int = 0

    private var showMouse: NSPoint = .zero
    private var lastMoveStamp: TimeInterval = 0
    private var sawMonitoredMove = false

    /// Called when the HUD is shown: remembers where the mouse was.
    func beginSession() {
        showMouse = NSEvent.mouseLocation
        lastMoveStamp = 0
        sawMonitoredMove = false
    }

    /// Called from mouse-moved monitors while shown.
    func noteMouseMoved() {
        let p = NSEvent.mouseLocation
        if distanceSquared(p, showMouse) < 4 { return }
        sawMonitoredMove = true
        lastMoveStamp = ProcessInfo.processInfo.systemUptime
    }

    /// True when a hover event comes from a real mouse movement, not from a stationary cursor
    /// that ended up under a tile (HUD just opened, or the grid scrolled under the cursor).
    func hoverAllowed() -> Bool {
        let now: TimeInterval = ProcessInfo.processInfo.systemUptime
        if sawMonitoredMove { return (now - lastMoveStamp) < 0.3 }
        // Monitors delivered nothing: fall back to "the cursor left its position at show time".
        return distanceSquared(NSEvent.mouseLocation, showMouse) >= 16
    }

    private func distanceSquared(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
        let dx: CGFloat = a.x - b.x
        let dy: CGFloat = a.y - b.y
        return dx * dx + dy * dy
    }
}

// MARK: - Small views

struct SwitcherBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct DockBadgeView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.white)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(Color.red))
    }
}

/// App icon with the optional red dock badge at its top trailing corner.
struct IconWithBadge: View {
    let icon: NSImage?
    let size: CGFloat
    let badge: String?
    let dim: Bool

    var body: some View {
        iconImage
            .frame(width: size, height: size)
            .opacity(dim ? 0.6 : 1.0)
            .overlay(alignment: .topTrailing) {
                if let b = badge {
                    DockBadgeView(text: b).offset(x: size * 0.2, y: -size * 0.2)
                }
            }
    }

    @ViewBuilder
    private var iconImage: some View {
        if let i = icon {
            Image(nsImage: i).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "app.dashed").resizable().aspectRatio(contentMode: .fit).foregroundStyle(.secondary)
        }
    }
}

/// Minimized / hidden / fullscreen / space number chips.
struct StatusBadges: View {
    let record: WindowRecord

    var body: some View {
        HStack(spacing: 3) {
            if record.isMinimized { chip(symbol: "minus", help: "Minimized") }
            if record.isHidden { chip(symbol: "eye.slash", help: "App hidden") }
            if record.isFullscreen { chip(symbol: "arrow.up.left.and.arrow.down.right", help: "Full screen") }
            if !record.isOnCurrentSpace, let n = record.spaceIndex { spaceChip(n) }
        }
    }

    private func chip(symbol: String, help: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .help(help)
    }

    private func spaceChip(_ n: Int) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "rectangle.on.rectangle")
            Text("\(n)")
        }
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(.primary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .help("Space \(n)")
    }
}

struct MiniButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let tint: Color = hovered ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.12)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 18, height: 18)
                .background {
                    ZStack {
                        Circle().fill(.regularMaterial)
                        Circle().fill(tint)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { inside in hovered = inside }
    }
}

/// Close / minimize / fullscreen / quit. Windowless placeholders only get quit.
struct HoverButtons: View {
    let record: WindowRecord
    let callbacks: TileCallbacks

    var body: some View {
        let id: CGWindowID = record.id
        HStack(spacing: 4) {
            if !record.isWindowless {
                MiniButton(symbol: "xmark", help: "Close window") { callbacks.onAction(.close, id) }
                MiniButton(symbol: "minus", help: record.isMinimized ? "Restore window" : "Minimize window") {
                    callbacks.onAction(.minimize, id)
                }
                MiniButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Toggle full screen") {
                    callbacks.onAction(.fullscreen, id)
                }
            }
            MiniButton(symbol: "power", help: "Quit app") { callbacks.onAction(.quit, id) }
        }
    }
}

struct TileLabel: View {
    let primary: String
    let secondary: String?
    let titleFont: CGFloat
    let subtitleFont: CGFloat
    let width: CGFloat
    let height: CGFloat
    let centered: Bool

    var body: some View {
        let h: HorizontalAlignment = centered ? HorizontalAlignment.center : HorizontalAlignment.leading
        let a: Alignment = centered ? Alignment.center : Alignment.leading
        VStack(alignment: h, spacing: 2) {
            if !primary.isEmpty {
                Text(primary)
                    .font(.system(size: titleFont, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let s = secondary {
                Text(s)
                    .font(.system(size: subtitleFont))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: width, height: height, alignment: a)
    }
}

struct SelectionBorder: View {
    let selected: Bool
    let radius: CGFloat

    var body: some View {
        let color: Color = selected ? Color.accentColor : Color.primary.opacity(0.12)
        let width: CGFloat = selected ? 3 : 1
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(color, lineWidth: width)
    }
}

struct SearchStrip: View {
    let query: String
    let matches: Int

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            if query.isEmpty {
                Text("Type to filter windows").foregroundStyle(.secondary)
            } else {
                Text(query).foregroundStyle(.primary).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 8)
            Text(matchText).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .font(.system(size: 14))
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08)))
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private var matchText: String {
        if matches == 0 { return "No matches" }
        if matches == 1 { return "1 match" }
        return "\(matches) matches"
    }
}

struct SwitcherEmptyState: View {
    let text: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "macwindow").font(.system(size: 28, weight: .light))
            Text(text).font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Tiles

/// Thumbnails style: aspect-fit window image, app icon at the corner, two line label.
struct ThumbnailTile: View, Equatable {
    let model: TileModel
    let callbacks: TileCallbacks

    static func == (lhs: ThumbnailTile, rhs: ThumbnailTile) -> Bool { lhs.model == rhs.model }

    var body: some View {
        let m: TileMetrics = model.metrics
        let lines = model.labelLines()
        let bg: Color = model.isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06)
        let shape = RoundedRectangle(cornerRadius: m.cornerRadius, style: .continuous)
        VStack(spacing: 0) {
            mediaArea
            TileLabel(primary: lines.primary, secondary: lines.secondary,
                      titleFont: m.titleFont, subtitleFont: m.subtitleFont,
                      width: m.tileWidth, height: m.labelHeight, centered: false)
        }
        .frame(width: m.tileWidth, height: m.tileHeight)
        .background(bg)
        .clipShape(shape)
        .overlay(SelectionBorder(selected: model.isSelected, radius: m.cornerRadius))
        .contentShape(shape)
        .onHover { inside in if inside { callbacks.onHover(model.index) } }
        .onTapGesture { callbacks.onClick(model.index) }
        .overlay(alignment: .topLeading) {
            if model.buttonsVisible {
                HoverButtons(record: model.record, callbacks: callbacks).padding(6)
            }
        }
    }

    private var mediaArea: some View {
        let m: TileMetrics = model.metrics
        let r: WindowRecord = model.record
        return ZStack {
            Color.primary.opacity(0.07)
            mediaContent
        }
        .frame(width: m.tileWidth, height: m.mediaHeight)
        .clipped()
        .overlay(alignment: .bottomLeading) {
            if !r.isWindowless {
                IconWithBadge(icon: r.appIcon, size: m.iconSize, badge: model.dockBadgeText, dim: false)
                    .shadow(color: Color.black.opacity(0.35), radius: 2, x: 0, y: 1)
                    .padding(7)
            }
        }
        .overlay(alignment: .topTrailing) {
            if model.statusVisible { StatusBadges(record: r).padding(6) }
        }
    }

    @ViewBuilder
    private var mediaContent: some View {
        let m: TileMetrics = model.metrics
        let r: WindowRecord = model.record
        if r.isWindowless {
            IconWithBadge(icon: r.appIcon, size: m.iconSize * 2, badge: model.dockBadgeText, dim: r.isHidden)
        } else if let t = r.thumbnail {
            Image(nsImage: t)
                .resizable()
                .interpolation(.medium)
                .aspectRatio(contentMode: .fit)
                .frame(width: m.tileWidth, height: m.mediaHeight)
                .opacity(model.dimmed ? 0.6 : 1.0)
        } else if let icon = r.appIcon {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: m.iconSize * 2, height: m.iconSize * 2)
                .opacity(0.45)
        } else {
            Image(systemName: "macwindow")
                .font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(.tertiary)
        }
    }
}

/// App Icons style: large icon tile with the label below.
struct IconTile: View, Equatable {
    let model: TileModel
    let callbacks: TileCallbacks

    static func == (lhs: IconTile, rhs: IconTile) -> Bool { lhs.model == rhs.model }

    var body: some View {
        let m: TileMetrics = model.metrics
        let r: WindowRecord = model.record
        let lines = model.labelLines()
        let bg: Color = model.isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05)
        let shape = RoundedRectangle(cornerRadius: m.cornerRadius, style: .continuous)
        VStack(spacing: 0) {
            ZStack {
                IconWithBadge(icon: r.appIcon, size: m.iconSize, badge: model.dockBadgeText, dim: model.dimmed)
            }
            .frame(width: m.tileWidth, height: m.mediaHeight)
            .overlay(alignment: .topTrailing) {
                if model.statusVisible { StatusBadges(record: r).padding(6) }
            }
            TileLabel(primary: lines.primary, secondary: lines.secondary,
                      titleFont: m.titleFont, subtitleFont: m.subtitleFont,
                      width: m.tileWidth, height: m.labelHeight, centered: true)
        }
        .frame(width: m.tileWidth, height: m.tileHeight)
        .background(bg)
        .clipShape(shape)
        .overlay(SelectionBorder(selected: model.isSelected, radius: m.cornerRadius))
        .contentShape(shape)
        .onHover { inside in if inside { callbacks.onHover(model.index) } }
        .onTapGesture { callbacks.onClick(model.index) }
        .overlay(alignment: .topLeading) {
            if model.buttonsVisible {
                HoverButtons(record: r, callbacks: callbacks).padding(6)
            }
        }
    }
}

/// Titles style: one list row with icon, app name and window title.
struct TitleRow: View, Equatable {
    let model: TileModel
    let callbacks: TileCallbacks

    static func == (lhs: TitleRow, rhs: TitleRow) -> Bool { lhs.model == rhs.model }

    var body: some View {
        let m: TileMetrics = model.metrics
        let r: WindowRecord = model.record
        let texts = model.rowTexts()
        let bg: Color = model.isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05)
        let shape = RoundedRectangle(cornerRadius: m.cornerRadius, style: .continuous)
        HStack(spacing: 10) {
            IconWithBadge(icon: r.appIcon, size: m.iconSize, badge: model.dockBadgeText, dim: model.dimmed)
            if !texts.lead.isEmpty {
                Text(texts.lead)
                    .font(.system(size: m.titleFont, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            if !texts.trail.isEmpty {
                Text(texts.trail)
                    .font(.system(size: m.subtitleFont))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if model.statusVisible { StatusBadges(record: r) }
            if model.buttonsVisible { HoverButtons(record: r, callbacks: callbacks) }
        }
        .padding(.horizontal, 12)
        .frame(width: m.tileWidth, height: m.tileHeight)
        .background(bg)
        .clipShape(shape)
        .overlay(SelectionBorder(selected: model.isSelected, radius: m.cornerRadius))
        .contentShape(shape)
        .onHover { inside in if inside { callbacks.onHover(model.index) } }
        .onTapGesture { callbacks.onClick(model.index) }
    }
}

// MARK: - PeekView

@MainActor
struct PeekView: View {
    @ObservedObject var manager: WindowManager
    @ObservedObject var settings: Settings
    @ObservedObject var layout: HUDLayout
    let callbacks: TileCallbacks

    init(manager: WindowManager, settings: Settings, layout: HUDLayout, callbacks: TileCallbacks) {
        self.manager = manager
        self.settings = settings
        self.layout = layout
        self.callbacks = callbacks
    }

    var body: some View {
        let style: AppearanceStyle = settings.style
        let metrics: TileMetrics = GridMetrics.metrics(style: style, size: settings.size)
        let flags = TileFlags(showTitles: settings.showWindowTitles,
                              showApps: settings.showAppNames,
                              showStatus: settings.showStatusBadges,
                              showDock: settings.showDockBadges,
                              hoverButtons: settings.hoverButtons)
        let records: [WindowRecord] = manager.visible
        let selected: Int = manager.selectedIndex
        let searching: Bool = manager.isSearching
        let query: String = manager.searchQuery
        let columns: Int = layout.columns

        ZStack {
            SwitcherBlurView()
            VStack(spacing: 0) {
                if searching {
                    SearchStrip(query: query, matches: records.count)
                }
                if records.isEmpty {
                    SwitcherEmptyState(text: searching ? "No matches" : "No windows")
                } else {
                    gridContent(records: records, selected: selected, style: style,
                                metrics: metrics, flags: flags, columns: columns)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func gridContent(records: [WindowRecord], selected: Int, style: AppearanceStyle,
                             metrics: TileMetrics, flags: TileFlags, columns: Int) -> some View {
        let count: Int = (style == .titles) ? 1 : max(columns, 1)
        let item = GridItem(.fixed(metrics.tileWidth), spacing: metrics.gap)
        let items: [GridItem] = Array(repeating: item, count: count)
        let indexed: [(offset: Int, element: WindowRecord)] = Array(records.enumerated())
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: items, alignment: .center, spacing: metrics.gap) {
                    ForEach(indexed, id: \.element.id) { pair in
                        tileView(record: pair.element, index: pair.offset, selected: selected,
                                 style: style, metrics: metrics, flags: flags)
                    }
                }
                .padding(.horizontal, metrics.padX)
                .padding(.vertical, metrics.padY)
            }
            .onChange(of: selected) { _, newValue in
                scroll(proxy, records: records, index: newValue)
            }
            .onChange(of: layout.scrollTick) { _, _ in
                scroll(proxy, records: records, index: selected)
            }
            .onChange(of: records.count) { _, _ in
                scroll(proxy, records: records, index: selected)
            }
        }
    }

    @ViewBuilder
    private func tileView(record: WindowRecord, index: Int, selected: Int, style: AppearanceStyle,
                          metrics: TileMetrics, flags: TileFlags) -> some View {
        let model = TileModel(record: record, index: index, isSelected: index == selected,
                              metrics: metrics, flags: flags)
        switch style {
        case .thumbnails:
            ThumbnailTile(model: model, callbacks: callbacks).equatable().id(record.id)
        case .appIcons:
            IconTile(model: model, callbacks: callbacks).equatable().id(record.id)
        case .titles:
            TitleRow(model: model, callbacks: callbacks).equatable().id(record.id)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, records: [WindowRecord], index: Int) {
        guard records.indices.contains(index) else { return }
        let id: CGWindowID = records[index].id
        withAnimation(.easeInOut(duration: 0.12)) {
            proxy.scrollTo(id, anchor: .center)
        }
    }
}

/// Hosting view that accepts the first click even though the panel is never key.
final class SwitcherHostingView: NSHostingView<PeekView> {
    /// Feeds HUDLayout's "mouse really moved" timestamp that gates SwiftUI onHover.
    var onMouseMoved: (() -> Void)?
    private var moveTrackingArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// AppKit fallback for a non-key panel of a non-active app, where the local / global monitors
    /// and SwiftUI's own tracking can stay silent. .activeAlways delivers mouseMoved regardless of
    /// key / active state. (Hit-testing the tile under the cursor is deliberately NOT done: the
    /// grid is a scrolling LazyVGrid, so tile geometry is not known on the AppKit side.)
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = moveTrackingArea { removeTrackingArea(t) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        moveTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?()
        super.mouseMoved(with: event)
    }
}

// MARK: - PeekHUD

@MainActor
final class PeekHUD: NSPanel {
    private let manager: WindowManager
    private let layout: HUDLayout
    private let callbacks: TileCallbacks
    private var host: SwitcherHostingView

    private var hiding = false
    private var hideToken = 0
    private var currentScreen: NSScreen?
    private var cancellables = Set<AnyCancellable>()
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?

    /// Defect 14: one hosting view is reused across sessions. If a reused host ever fails to redraw
    /// on the second session, flip this to true to rebuild the host on every show (correctness first).
    private static let rebuildHostOnShow = false

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The panel is shown and not in the middle of fading out.
    var isShown: Bool { isVisible && !hiding }

    /// Current grid columns (1 for Titles style).
    var columns: Int { layout.columns }

    init(manager: WindowManager) {
        let layout = HUDLayout()
        let callbacks = PeekHUD.makeCallbacks(manager: manager, layout: layout)
        let root = PeekView(manager: manager, settings: Settings.shared, layout: layout, callbacks: callbacks)
        let hostView = SwitcherHostingView(rootView: root)
        hostView.sizingOptions = []
        hostView.onMouseMoved = { [weak layout] in layout?.noteMouseMoved() }

        self.manager = manager
        self.layout = layout
        self.callbacks = callbacks
        self.host = hostView

        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered, defer: false)

        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        alphaValue = 0
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]
        hostView.wantsLayer = true
        contentView = hostView

        applyTheme()
        PeekHUD.configureThumbnailBox(for: manager)
        installSubscriptions()
    }

    // MARK: Public API

    /// Sets the capture box and scale on the manager from the current style and size settings.
    /// The app calls this BEFORE `manager.beginSession`.
    static func configureThumbnailBox(for manager: WindowManager) {
        let s = Settings.shared
        let metrics = GridMetrics.metrics(style: s.style, size: s.size)
        manager.thumbnailBox = metrics.captureBox
        let screen: NSScreen? = switcherScreen() ?? NSScreen.main
        manager.thumbnailScale = screen?.backingScaleFactor ?? 2
    }

    func show(on screen: NSScreen?) {
        hiding = false
        hideToken &+= 1
        currentScreen = screen ?? switcherScreen() ?? NSScreen.main
        applyTheme()
        if PeekHUD.rebuildHostOnShow { rebuildHost() }
        layout.beginSession()
        applyLayout()

        let fade: Bool = Settings.shared.fadeAnimations
        if !isVisible { alphaValue = fade ? 0 : 1 }
        orderFrontRegardless()
        if fade {
            fadeAlpha(to: 1, duration: 0.14, completion: nil)
        } else {
            fadeAlpha(to: 1, duration: 0, completion: nil)
        }
        installMouseMonitors()
        scrollToSelection()
        // Second nudge after SwiftUI had a chance to lay out the grid in the now visible window.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.scrollToSelection() }
        }
    }

    /// Safe to call repeatedly. A later `show` cancels a fade-out in progress.
    func hide() {
        removeMouseMonitors()
        guard isVisible else { hiding = false; manager.clearVisibleAfterHide(); return }
        if !Settings.shared.fadeAnimations {
            hiding = false
            hideToken &+= 1
            finishHide()
            return
        }
        if hiding { return }
        hiding = true
        hideToken &+= 1
        let token: Int = hideToken
        fadeAlpha(to: 0, duration: 0.10) { [weak self] in
            guard let self, self.hiding, self.hideToken == token else { return }
            self.finishHide()
        }
    }

    /// Recomputes columns and panel size. Called when the entry count, search state or settings change.
    func relayout() {
        guard isVisible else { return }
        applyLayout()
    }

    /// Asks the grid to scroll the selected tile into view.
    func scrollToSelection() {
        layout.scrollTick &+= 1
    }

    // MARK: Layout

    private func applyLayout() {
        let s = Settings.shared
        let style: AppearanceStyle = s.style
        let metrics: TileMetrics = GridMetrics.metrics(style: style, size: s.size)
        let count: Int = manager.visible.count
        let cols: Int = GridMetrics.columns(count: count, screen: currentScreen, metrics: metrics, style: style)
        if layout.columns != cols { layout.columns = cols }
        let size: NSSize = targetSize(count: count, columns: cols, metrics: metrics, style: style)
        place(size)
        PeekHUD.configureThumbnailBox(for: manager)
    }

    private func targetSize(count: Int, columns: Int, metrics: TileMetrics, style: AppearanceStyle) -> NSSize {
        var size: NSSize
        if count == 0 {
            size = NSSize(width: 280, height: 130)
        } else {
            size = GridMetrics.panelSize(count: count, screen: currentScreen, metrics: metrics,
                                         style: style, columns: columns)
        }
        if manager.isSearching {
            size.width = max(size.width, 380)
            size.height += GridMetrics.searchStripHeight
        }
        let visibleFrame: NSRect = currentScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        size.height = min(size.height, visibleFrame.height - 40)
        size.width = min(size.width, visibleFrame.width - 20)
        return size
    }

    private func place(_ size: NSSize) {
        let vf: NSRect = currentScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x: CGFloat = (vf.midX - size.width / 2).rounded()
        let y: CGFloat = (vf.midY - size.height / 2).rounded()
        let target = NSRect(x: x, y: y, width: size.width, height: size.height)
        if frame != target {
            setFrame(target, display: isVisible)
            invalidateShadow()
        }
    }

    // MARK: Theme

    private func applyTheme() {
        switch Settings.shared.theme {
        case .system: appearance = nil
        case .light:  appearance = NSAppearance(named: .aqua)
        case .dark:   appearance = NSAppearance(named: .darkAqua)
        }
    }

    // MARK: Fading

    private func fadeAlpha(to value: CGFloat, duration: TimeInterval, completion: (() -> Void)?) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: value > 0.5 ? .easeOut : .easeIn)
            self.animator().alphaValue = value
        }, completionHandler: completion)
    }

    private func finishHide() {
        orderOut(nil)
        alphaValue = 1
        hiding = false
        manager.clearVisibleAfterHide()      // release the stale list (no-op if a new session began)
    }

    // MARK: Host

    private func rebuildHost() {
        let root = PeekView(manager: manager, settings: Settings.shared, layout: layout, callbacks: callbacks)
        let h = SwitcherHostingView(rootView: root)
        h.sizingOptions = []
        let lay: HUDLayout = layout
        h.onMouseMoved = { [weak lay] in lay?.noteMouseMoved() }
        h.wantsLayer = true
        host = h
        contentView = h
    }

    // MARK: Mouse monitors (hover gating)

    private func installMouseMonitors() {
        removeMouseMonitors()
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated { self?.layout.noteMouseMoved() }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout.noteMouseMoved() }
        }
    }

    private func removeMouseMonitors() {
        if let m = localMouseMonitor { NSEvent.removeMonitor(m) }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m) }
        localMouseMonitor = nil
        globalMouseMonitor = nil
    }

    // MARK: Subscriptions

    private func installSubscriptions() {
        manager.$visible
            .map { $0.count }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.relayout() }
            }
            .store(in: &cancellables)

        manager.$isSearching
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.relayout() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .settingsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.settingsDidChange() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.relayout() }
            }
            .store(in: &cancellables)
    }

    private func settingsDidChange() {
        applyTheme()
        PeekHUD.configureThumbnailBox(for: manager)
        relayout()
    }

    // MARK: Callbacks

    private static func makeCallbacks(manager: WindowManager, layout: HUDLayout) -> TileCallbacks {
        return TileCallbacks(
            onHover: { [weak manager, weak layout] index in
                guard let manager = manager, let layout = layout else { return }
                guard Settings.shared.hoverSelects, layout.hoverAllowed() else { return }
                if manager.selectedIndex != index { manager.select(index: index) }
            },
            onClick: { [weak manager] index in
                guard let manager = manager else { return }
                manager.select(index: index)
                manager.onActivateRequest?()
            },
            onAction: { [weak manager] action, id in
                guard let manager = manager else { return }
                manager.act(action, on: id)
            })
    }
}
