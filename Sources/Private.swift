// Private.swift (CORE)
//
// Private SPI declarations (SkyLight / CoreGraphics Services / HIServices) and the low-level
// Accessibility and Spaces helpers used by Windows.swift. Everything here is nonisolated, holds
// no UI state and is safe to call from any thread.
//
// Private symbols are bound with @_silgen_name. They need no TCC permission except the AX ones,
// which are only meaningful once Accessibility is granted.

import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

// MARK: - Private SPI

/// Local stand-in for the Carbon ProcessSerialNumber (two UInt32, same layout as the C struct).
struct PSN {
    var highLongOfPSN: UInt32 = 0
    var lowLongOfPSN: UInt32 = 0
}

typealias CGSConnectionID = UInt32

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

/// `mask` is a C int bit set: 1 current, 2 other, 4 OS-managed (7 = all).
@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(_ cid: CGSConnectionID, _ mask: Int32, _ windows: CFArray) -> Unmanaged<CFArray>?

/// Copy function: the result is +1 retained, use takeRetainedValue().
@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> Unmanaged<CFArray>?

/// CGSSpaceID is size_t, i.e. 64 bit on arm64.
@_silgen_name("CGSGetActiveSpace")
func CGSGetActiveSpace(_ cid: CGSConnectionID) -> Int

/// Returns a CGError (Int32, 0 = success).
@_silgen_name("_SLPSSetFrontProcessWithOptions")
func _SLPSSetFrontProcessWithOptions(_ psn: UnsafeMutablePointer<PSN>, _ windowID: UInt32, _ mode: UInt32) -> Int32

/// `bytes` must point at a 0xf8 byte event record. Returns a CGError.
@_silgen_name("SLPSPostEventRecordTo")
func SLPSPostEventRecordTo(_ psn: UnsafeMutablePointer<PSN>, _ bytes: UnsafeMutablePointer<UInt8>) -> Int32

/// Bound under a distinct Swift name so it can never clash with the (deprecated) Carbon import.
/// Returns an OSStatus (0 = noErr).
@_silgen_name("GetProcessForPID")
func spiGetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<PSN>) -> Int32

let kCGSAllSpacesMask: Int32 = 7
let kCPSUserGenerated: UInt32 = 0x200

/// Lazily created, thread-safe global initialiser.
let cgsConnection: CGSConnectionID = CGSMainConnectionID()

// MARK: - AX timeouts

/// Per-call messaging timeouts (seconds). The system default is 6 s, which lets one hung app
/// freeze everything.
let axTimeoutScan: Float = 0.3
let axTimeoutAction: Float = 0.5

/// Creates an application element with the messaging timeout already applied.
func makeAXApp(pid: pid_t, timeout: Float = axTimeoutScan) -> AXUIElement {
    let el = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(el, timeout)
    return el
}

// MARK: - AX attribute helpers

func axCopyAttribute(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
    return v
}

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    axCopyAttribute(el, attr) as? String
}

func axTitle(_ w: AXUIElement) -> String? { axString(w, kAXTitleAttribute) }
func axSubrole(_ w: AXUIElement) -> String? { axString(w, kAXSubroleAttribute) }

func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
    axCopyAttribute(el, attr) as? Bool
}

/// Sets a boolean attribute. Returns true when the AX call succeeded.
@discardableResult
func axSetBool(_ el: AXUIElement, _ attr: String, _ value: Bool) -> Bool {
    let err: AXError
    if value {
        err = AXUIElementSetAttributeValue(el, attr as CFString, kCFBooleanTrue)
    } else {
        err = AXUIElementSetAttributeValue(el, attr as CFString, kCFBooleanFalse)
    }
    return err == .success
}

/// Element-valued attribute (checks the CF type id, never force-casts blindly).
func axElementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
    guard let v = axCopyAttribute(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(v, to: AXUIElement.self)
}

func axWindows(of app: AXUIElement) -> [AXUIElement]? {
    guard let v = axCopyAttribute(app, kAXWindowsAttribute) else { return nil }
    return v as? [AXUIElement]
}

func axChildren(_ el: AXUIElement) -> [AXUIElement]? {
    guard let v = axCopyAttribute(el, kAXChildrenAttribute) else { return nil }
    return v as? [AXUIElement]
}

func axSize(_ w: AXUIElement) -> CGSize? {
    guard let v = axCopyAttribute(w, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    let val = unsafeBitCast(v, to: AXValue.self)
    var s = CGSize.zero
    return AXValueGetValue(val, .cgSize, &s) ? s : nil
}

func axPosition(_ w: AXUIElement) -> CGPoint? {
    guard let v = axCopyAttribute(w, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    let val = unsafeBitCast(v, to: AXValue.self)
    var p = CGPoint.zero
    return AXValueGetValue(val, .cgPoint, &p) ? p : nil
}

/// Frame in global top-left coordinates (same space as CGWindowList bounds).
func axFrame(_ w: AXUIElement) -> CGRect? {
    guard let p = axPosition(w), let s = axSize(w) else { return nil }
    return CGRect(origin: p, size: s)
}

func axURL(_ el: AXUIElement, _ attr: String) -> URL? {
    guard let v = axCopyAttribute(el, attr) else { return nil }
    if CFGetTypeID(v) == CFURLGetTypeID() {
        let cf = unsafeBitCast(v, to: CFURL.self)
        return cf as URL
    }
    if let s = v as? String { return URL(string: s) }
    return nil
}

/// CGWindowID of an AX window through the private SPI (nil when the SPI fails).
func axWindowID(_ w: AXUIElement) -> CGWindowID? {
    var id = CGWindowID(0)
    return _AXUIElementGetWindow(w, &id) == .success && id > 0 ? id : nil
}

/// The window an app currently has focused (falls back to its main window).
func axFocusedWindowID(_ app: AXUIElement) -> CGWindowID? {
    if let w = axElementAttr(app, kAXFocusedWindowAttribute), let id = axWindowID(w) { return id }
    if let w = axElementAttr(app, kAXMainWindowAttribute), let id = axWindowID(w) { return id }
    return nil
}

// MARK: - Spaces

struct SpacesInfo {
    /// Space ids currently shown (one per display when displays have separate Spaces).
    var currentIDs: Set<Int> = []
    /// Mission Control style 1-based number per space id (counted display by display).
    var indexByID: [Int: Int] = [:]
}

/// Space ids a window belongs to. Empty means unknown or "not placed on any Space".
func spacesForWindow(_ wid: CGWindowID) -> [Int] {
    guard cgsConnection != 0 else { return [] }
    guard let res = CGSCopySpacesForWindows(cgsConnection, kCGSAllSpacesMask, [wid] as CFArray)?
        .takeRetainedValue() as? [Int] else { return [] }
    return res
}

private func spaceIDValue(_ d: [String: Any]) -> Int? {
    (d["id64"] as? Int) ?? (d["ManagedSpaceID"] as? Int)
}

func loadSpacesInfo() -> SpacesInfo {
    var info = SpacesInfo()
    guard cgsConnection != 0,
          let raw = CGSCopyManagedDisplaySpaces(cgsConnection)?.takeRetainedValue(),
          let displays = raw as? [[String: Any]] else { return info }
    var index = 1
    for d in displays {
        if let cur = d["Current Space"] as? [String: Any], let id = spaceIDValue(cur) {
            info.currentIDs.insert(id)
        }
        let spaces = (d["Spaces"] as? [[String: Any]]) ?? []
        for s in spaces {
            if let id = spaceIDValue(s), info.indexByID[id] == nil {
                info.indexByID[id] = index
                index += 1
            }
        }
    }
    if info.currentIDs.isEmpty {
        let active = CGSGetActiveSpace(cgsConnection)
        if active > 0 { info.currentIDs.insert(active) }
    }
    return info
}

// MARK: - Displays

typealias DisplayBounds = (id: CGDirectDisplayID, bounds: CGRect)

func cgActiveDisplays() -> [DisplayBounds] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map { (id: $0, bounds: CGDisplayBounds($0)) }
}

/// Display containing most of `frame` (global top-left coordinates). nil when there is no overlap.
func pickDisplay(for frame: CGRect, in displays: [DisplayBounds]) -> CGDirectDisplayID? {
    guard frame.width > 0, frame.height > 0 else { return nil }
    var best: CGDirectDisplayID?
    var bestArea: CGFloat = 0
    for d in displays {
        let inter = frame.intersection(d.bounds)
        if inter.isNull { continue }
        let area = inter.width * inter.height
        if area > bestArea { bestArea = area; best = d.id }
    }
    return best
}

// MARK: - Focus (SkyLight)

/// Sends the two "make key window" event records. `psn` must belong to the target process.
func slpsPostMakeKeyWindow(_ psn: inout PSN, windowID: CGWindowID) {
    var bytes = [UInt8](repeating: 0, count: 0xf8)
    bytes[0x04] = 0xf8
    bytes[0x3a] = 0x10
    for i in 0x20...0x2f { bytes[i] = 0xff }
    var wid = windowID
    withUnsafeBytes(of: &wid) { raw in
        for (i, b) in raw.enumerated() where i < 4 { bytes[0x3c + i] = b }
    }
    for marker in [UInt8(0x01), UInt8(0x02)] {
        bytes[0x08] = marker
        bytes.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                _ = SLPSPostEventRecordTo(&psn, base)
            }
        }
    }
}

/// Brings the target process to front and makes `windowID` its key window, across Spaces,
/// from an accessory app. Returns false when the SPI path is unavailable.
func slpsFocusWindow(pid: pid_t, windowID: CGWindowID) -> Bool {
    var psn = PSN()
    guard spiGetProcessForPID(pid, &psn) == 0 else { return false }
    guard _SLPSSetFrontProcessWithOptions(&psn, windowID, kCPSUserGenerated) == 0 else { return false }
    slpsPostMakeKeyWindow(&psn, windowID: windowID)
    return true
}
