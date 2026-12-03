// main.swift (APP)
//
// Entry point. The only file with top-level code.
//   --version        prints CFBundleShortVersionString (or "dev") and exits; no AppKit app, no AX.
//   --selftest       runs the pure-logic checks and exits with their result; no AppKit app, no AX.
//   --dump <path>    one synchronous window scan with the classification trace, written to <path>.
//   (default)        accessory NSApplication with AppDelegate.

import AppKit
import ApplicationServices
import CoreGraphics

enum EntryPoint {
    static func versionString() -> String {
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !v.isEmpty {
            return v
        }
        return "dev"
    }

    static func dump(to path: String) {
        MainActor.assumeIsolated {
            var lines: [String] = []
            lines.append("AXTrusted=\(AXIsProcessTrusted()) SC=\(CGPreflightScreenCaptureAccess())")
            WindowManager.debugLog = { lines.append($0) }
            let manager = WindowManager()
            let records = manager.enumerateWindows()
            WindowManager.debugLog = nil
            lines.append("--- FINAL CARDS (\(records.count)) ---")
            for (n, w) in records.enumerated() {
                var parts: [String] = []
                parts.append("[\(n)] wid=\(w.id)")
                parts.append("pid=\(w.pid)")
                parts.append("bundle=\(w.bundleID ?? "nil")")
                parts.append("min=\(w.isMinimized)")
                parts.append("hidden=\(w.isHidden)")
                parts.append("fullscreen=\(w.isFullscreen)")
                parts.append("windowless=\(w.isWindowless)")
                parts.append("curSpace=\(w.isOnCurrentSpace)")
                parts.append("space=\(w.spaceIndex.map { String($0) } ?? "nil")")
                parts.append("screen=\(w.screenID.map { String($0) } ?? "nil")")
                parts.append("aspect=\(String(format: "%.3f", Double(w.aspectRatio)))")
                parts.append("badge=\(w.dockBadge ?? "nil")")
                parts.append("ax=\(w.axElement != nil)")
                parts.append("app='\(w.appName)'")
                parts.append("title='\(w.title)'")
                lines.append(parts.joined(separator: " "))
            }
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    static func runApplication() {
        MainActor.assumeIsolated {
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            let delegate = AppDelegate()
            application.delegate = delegate        // NSApplication keeps only a weak reference
            withExtendedLifetime(delegate) {
                application.run()
            }
        }
    }

    static func launch() {
        let args = CommandLine.arguments
        if args.contains("--version") {
            print(versionString())
            exit(0)
        }
        if args.contains("--selftest") {
            exit(SelfTest.run())
        }
        if let i = args.firstIndex(of: "--dump") {
            let path = (i + 1 < args.count) ? args[i + 1] : "/tmp/alttab_dump.txt"
            dump(to: path)
            exit(0)
        }
        runApplication()
    }
}

EntryPoint.launch()
