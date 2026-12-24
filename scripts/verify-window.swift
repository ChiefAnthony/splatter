#!/usr/bin/env swift
import CoreGraphics
import AppKit
import Foundation

struct Options {
    var waitMs: Int = 2000
    var expectHidden: Bool = false
}

func usage() -> Never {
    FileHandle.standardError.write(Data("usage: verify-window.swift [--wait-ms <ms>] [--expect-hidden]\n".utf8))
    exit(2)
}

func parseOptions(_ args: [String]) -> Options {
    var opts = Options()
    var i = args.startIndex
    while i < args.endIndex {
        let arg = args[i]
        switch arg {
        case "--wait-ms":
            i = args.index(after: i)
            guard i < args.endIndex, let value = Int(args[i]), value >= 0 else { usage() }
            opts.waitMs = value
        case "--expect-hidden":
            opts.expectHidden = true
        default:
            usage()
        }
        i = args.index(after: i)
    }
    return opts
}

func isSplatterApp(_ app: NSRunningApplication) -> Bool {
    if app.bundleIdentifier == "org.blood-lang.splatter" { return true }
    if app.localizedName == "Splatter" { return true }
    if app.executableURL?.lastPathComponent.lowercased() == "splatter" { return true }
    return false
}

struct ScreenInfo {
    var frame: CGRect
    var visibleMidX: CGFloat
}

func quartzScreens() -> [ScreenInfo] {
    let screens = NSScreen.screens
    if !screens.isEmpty {
        let primaryH = screens[0].frame.height
        return screens.map { screen in
            let f = screen.frame
            // Quartz window bounds use a top-left origin on the primary display, AppKit a bottom-left origin.
            let frame = CGRect(x: f.origin.x, y: primaryH - f.maxY, width: f.width, height: f.height)
            return ScreenInfo(frame: frame, visibleMidX: screen.visibleFrame.midX)
        }
    }
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    var actual: UInt32 = 0
    guard CGGetActiveDisplayList(count, &ids, &actual) == .success else { return [] }
    return ids.prefix(Int(actual)).map { id in
        let bounds = CGDisplayBounds(id)
        return ScreenInfo(frame: bounds, visibleMidX: bounds.midX)
    }
}

func parseBounds(_ w: [String: Any]) -> CGRect? {
    if let dict = w[kCGWindowBounds as String] as? NSDictionary,
       let rect = CGRect(dictionaryRepresentation: dict) {
        return rect
    }
    if let d = w[kCGWindowBounds as String] as? [String: Any],
       let x = d["X"] as? NSNumber,
       let y = d["Y"] as? NSNumber,
       let width = d["Width"] as? NSNumber,
       let height = d["Height"] as? NSNumber {
        return CGRect(x: x.doubleValue, y: y.doubleValue, width: width.doubleValue, height: height.doubleValue)
    }
    return nil
}

func num(_ w: [String: Any], _ key: String) -> NSNumber? {
    return w[key] as? NSNumber
}

func describe(_ w: [String: Any]) -> String {
    let winId = num(w, kCGWindowNumber as String)?.intValue ?? 0
    let onscreen = num(w, kCGWindowIsOnscreen as String)?.boolValue ?? false
    let layer = num(w, kCGWindowLayer as String)?.intValue ?? 0
    let alpha = num(w, kCGWindowAlpha as String)?.doubleValue ?? 0.0
    let mem = num(w, kCGWindowMemoryUsage as String)?.int64Value ?? 0
    let boundsText: String
    let midXText: String
    if let b = parseBounds(w) {
        boundsText = "\(Int(b.origin.x)),\(Int(b.origin.y)),\(Int(b.width))x\(Int(b.height))"
        midXText = String(format: "%.1f", b.midX)
    } else {
        boundsText = "none"
        midXText = "none"
    }
    return "window_id=\(winId) onscreen=\(onscreen) layer=\(layer) alpha=\(alpha) mem=\(mem) bounds=\(boundsText) midX=\(midXText)"
}

struct Snapshot {
    var appsByPid: [pid_t: NSRunningApplication]
    var isActive: Bool
    var candidates: [[String: Any]]
}

func snapshot() -> Snapshot {
    var appsByPid: [pid_t: NSRunningApplication] = [:]
    var isActive = false
    for app in NSWorkspace.shared.runningApplications {
        if app.isTerminated { continue }
        if isSplatterApp(app) {
            appsByPid[app.processIdentifier] = app
            if app.isActive { isActive = true }
        }
    }
    let allWindows = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
    let candidates = allWindows.filter { w in
        if let ownerPid = num(w, kCGWindowOwnerPID as String)?.int32Value, appsByPid[pid_t(ownerPid)] != nil {
            return true
        }
        return (w[kCGWindowOwnerName as String] as? String) == "Splatter"
    }
    return Snapshot(appsByPid: appsByPid, isActive: isActive, candidates: candidates)
}

func evaluate(_ snap: Snapshot, expectHidden: Bool) -> (passed: Bool, line: String) {
    if expectHidden {
        let allAccessory = !snap.appsByPid.isEmpty && snap.appsByPid.values.allSatisfy { $0.activationPolicy == .accessory }
        let anyOnscreen = snap.candidates.contains { w in
            num(w, kCGWindowIsOnscreen as String)?.boolValue == true
        }
        if allAccessory && !anyOnscreen {
            let pid = snap.appsByPid.keys.min() ?? 0
            return (true, "PASS verify-window: pid=\(pid) policy=accessory window_id=none onscreen=false layer=0 alpha=0.0 mem=0 bounds=none center_dx=0.0 active=\(snap.isActive)")
        }
        return (false, "")
    }
    guard !snap.appsByPid.isEmpty else { return (false, "") }
    let screens = quartzScreens()
    for w in snap.candidates {
        guard num(w, kCGWindowIsOnscreen as String)?.boolValue == true else { continue }
        guard let bounds = parseBounds(w) else { continue }
        guard bounds.width == 680.0 && bounds.height == 440.0 else { continue }
        guard (num(w, kCGWindowAlpha as String)?.doubleValue ?? 0.0) > 0.9 else { continue }
        guard (num(w, kCGWindowLayer as String)?.intValue ?? 0) >= 100 else { continue }
        guard (num(w, kCGWindowMemoryUsage as String)?.int64Value ?? 0) >= 65536 else { continue }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard let matchingScreen = screens.first(where: { $0.frame.contains(center) }) else { continue }
        guard abs(bounds.midX - matchingScreen.visibleMidX) <= 8.0 else { continue }
        let ownerPid = pid_t(num(w, kCGWindowOwnerPID as String)?.int32Value ?? 0)
        if let owner = snap.appsByPid[ownerPid] {
            guard owner.activationPolicy == .accessory else { continue }
        } else {
            guard snap.appsByPid.values.allSatisfy({ $0.activationPolicy == .accessory }) else { continue }
        }
        let winId = num(w, kCGWindowNumber as String)?.intValue ?? 0
        let layer = num(w, kCGWindowLayer as String)?.intValue ?? 0
        let alpha = num(w, kCGWindowAlpha as String)?.doubleValue ?? 0.0
        let mem = num(w, kCGWindowMemoryUsage as String)?.int64Value ?? 0
        let centerDx = String(format: "%.1f", bounds.midX - matchingScreen.visibleMidX)
        let line = "PASS verify-window: pid=\(ownerPid) policy=accessory window_id=\(winId) onscreen=true layer=\(layer) alpha=\(alpha) mem=\(mem) bounds=\(Int(bounds.origin.x)),\(Int(bounds.origin.y)),\(Int(bounds.width))x\(Int(bounds.height)) center_dx=\(centerDx) active=\(snap.isActive)"
        return (true, line)
    }
    return (false, "")
}

let opts = parseOptions(Array(CommandLine.arguments.dropFirst()))
let start = Date()
var lastSnap = snapshot()
while true {
    lastSnap = snapshot()
    let result = evaluate(lastSnap, expectHidden: opts.expectHidden)
    if result.passed {
        print(result.line)
        exit(0)
    }
    let elapsedMs = Date().timeIntervalSince(start) * 1000.0
    if elapsedMs >= Double(opts.waitMs) { break }
    Thread.sleep(forTimeInterval: 0.05)
}

let pidInfo = lastSnap.appsByPid.keys.sorted().map { pid in
    "\(pid):policy=\(lastSnap.appsByPid[pid]?.activationPolicy.rawValue ?? -1)"
}.joined(separator: ",")
let screenMidX = quartzScreens().map { String(format: "%.1f", $0.visibleMidX) }.joined(separator: ",")
var diag = "FAIL verify-window: mode=\(opts.expectHidden ? "hidden" : "visible") matched_pids=[\(pidInfo)] screens_visible_midx=[\(screenMidX)] active=\(lastSnap.isActive) candidates=\(lastSnap.candidates.count)\n"
for w in lastSnap.candidates {
    diag += "  \(describe(w))\n"
}
FileHandle.standardError.write(Data(diag.utf8))
exit(1)
