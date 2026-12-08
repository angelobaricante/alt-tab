import AppKit
import ApplicationServices

/// Private but long-stable APIs (also used by the open-source AltTab).
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func _AXUIElementCreateWithRemoteToken(_ token: CFData) -> Unmanaged<AXUIElement>?

final class WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    /// nil for windows on another desktop that macOS hasn't exposed to Accessibility yet.
    let ax: AXUIElement?
    let title: String
    let appName: String
    let icon: NSImage
    let isMinimized: Bool
    let isAppHidden: Bool
    let isOnScreen: Bool
    let size: CGSize

    init(id: CGWindowID, pid: pid_t, ax: AXUIElement?, title: String, appName: String, icon: NSImage,
         isMinimized: Bool, isAppHidden: Bool, isOnScreen: Bool, size: CGSize) {
        self.id = id; self.pid = pid; self.ax = ax; self.title = title; self.appName = appName; self.icon = icon
        self.isMinimized = isMinimized; self.isAppHidden = isAppHidden; self.isOnScreen = isOnScreen; self.size = size
    }

    var displayTitle: String { title.isEmpty ? appName : title }
    var aspect: CGFloat { size.height > 1 ? size.width / size.height : 1.6 }
}

// MARK: - AX helpers

extension AXUIElement {
    func raw(_ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, attr as CFString, &v) == .success ? v : nil
    }
    func string(_ attr: String) -> String? { raw(attr) as? String }
    func bool(_ attr: String) -> Bool? { (raw(attr) as? NSNumber)?.boolValue }
    func size() -> CGSize? {
        guard let v = raw(kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
    func element(_ attr: String) -> AXUIElement? {
        guard let v = raw(attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    var windowID: CGWindowID? {
        var wid: CGWindowID = 0
        return _AXUIElementGetWindow(self, &wid) == .success && wid != 0 ? wid : nil
    }
    @discardableResult func set(_ attr: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, attr as CFString, value) == .success
    }
    @discardableResult func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(self, action as CFString) == .success
    }
}

// MARK: - Registry of known window elements (survives Space changes)

/// macOS only returns windows on the *current* Space through `kAXWindowsAttribute`. We remember
/// every window element we've seen, and find the rest by brute force, so windows on other
/// desktops still show up.
private final class Registry {
    private let lock = NSLock()
    private var elements: [CGWindowID: (pid: pid_t, ax: AXUIElement)] = [:]
    private var probed = Set<CGWindowID>()   // brute-forced without finding a real window

    func set(_ id: CGWindowID, pid: pid_t, ax: AXUIElement) {
        lock.lock(); elements[id] = (pid, ax); lock.unlock()
    }
    func elements(for pid: pid_t) -> [(CGWindowID, AXUIElement)] {
        lock.lock(); defer { lock.unlock() }
        return elements.compactMap { $0.value.pid == pid ? ($0.key, $0.value.ax) : nil }
    }
    func remove(_ ids: [CGWindowID]) {
        guard !ids.isEmpty else { return }
        lock.lock(); ids.forEach { elements[$0] = nil }; lock.unlock()
    }
    func isKnownOrProbed(_ id: CGWindowID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return elements[id] != nil || probed.contains(id)
    }
    func markProbed(_ ids: Set<CGWindowID>) {
        lock.lock(); probed.formUnion(ids); lock.unlock()
    }
    func retainOnly(alive: Set<CGWindowID>) {
        lock.lock()
        elements = elements.filter { alive.contains($0.key) }
        probed.formIntersection(alive)
        lock.unlock()
    }
}

// MARK: - Enumeration

enum WindowManager {
    /// Apps ordered most-recently-activated first (main thread).
    static var appMRU: [pid_t] = []
    /// When each window last had focus (main thread). Drives cross-desktop ordering.
    private static var lastUsed: [CGWindowID: CFAbsoluteTime] = [:]

    private static let registry = Registry()
    private static let discoveryQueue = DispatchQueue(label: "alttab.discovery", qos: .utility)
    private static var discovering = false

    /// The window we just switched to. The window server's stacking order can lag behind a switch,
    /// so a fast second ⌥Tab would otherwise see the *old* window on top and pick the wrong one.
    private static var pendingFront: (id: CGWindowID, pid: pid_t, at: CFAbsoluteTime)?

    static func noteActivated(_ pid: pid_t) {
        appMRU.removeAll { $0 == pid }
        appMRU.insert(pid, at: 0)
        // Something else (a click, Dock, ⌘Tab) activated another app: our pending switch is stale.
        if let p = pendingFront, p.pid != pid { pendingFront = nil }
    }

    static func noteFocused(_ id: CGWindowID) { lastUsed[id] = CFAbsoluteTimeGetCurrent() }

    /// Records the focused window of an app (read off the main thread; it's an IPC call).
    static func noteFocusedWindow(of pid: pid_t) {
        discoveryQueue.async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            guard let win = app.element(kAXFocusedWindowAttribute), let id = win.windowID else { return }
            registry.set(id, pid: pid, ax: win)
            DispatchQueue.main.async { noteFocused(id) }
        }
    }

    private struct AppSnapshot { let pid: pid_t; let name: String; let icon: NSImage; let hidden: Bool }
    private struct CGWin { let pid: pid_t; let onScreen: Bool; let z: Int?; let candidate: Bool; let title: String; let size: CGSize }

    /// Switchable windows on every desktop, most recently used first.
    /// AX queries run in parallel with a short timeout so a hung app can't stall the switcher.
    static func currentWindows() -> [WindowInfo] {
        let own = ProcessInfo.processInfo.processIdentifier
        let apps: [AppSnapshot] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, app.processIdentifier != own, !app.isTerminated else { return nil }
            return AppSnapshot(pid: app.processIdentifier, name: app.localizedName ?? "App",
                               icon: app.icon ?? NSWorkspace.shared.icon(for: .application), hidden: app.isHidden)
        }
        let cg = cgWindows()

        var perApp = [[WindowInfo]](repeating: [], count: apps.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let list = windows(of: apps[i], cg: cg)
            lock.lock(); perApp[i] = list; lock.unlock()
        }
        registry.retainOnly(alive: Set(cg.keys))

        // Windows on other desktops with no AX element: list them from window-server data.
        // (They can still be focused by window ID; see SkyLight.focus.)
        var all = Array(perApp.joined())
        let seen = Set(all.map(\.id))
        let byPid = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, w) in cg where w.candidate && !w.title.isEmpty && !seen.contains(id) {
            guard let app = byPid[w.pid] else { continue }
            all.append(WindowInfo(id: id, pid: w.pid, ax: nil, title: w.title, appName: app.name, icon: app.icon,
                                  isMinimized: false, isAppHidden: app.hidden, isOnScreen: false, size: w.size))
        }

        var ordered = order(all, cg: cg)
        if let p = pendingFront {
            if let i = ordered.firstIndex(where: { $0.id == p.id }),
               i != 0, CFAbsoluteTimeGetCurrent() - p.at < 1.5 {
                ordered.insert(ordered.remove(at: i), at: 0)
            } else {
                pendingFront = nil   // stacking order caught up (or the window is gone)
            }
        }
        if let first = ordered.first { noteFocused(first.id) }

        discoverOtherSpaces(cg: cg, pids: Set(apps.map(\.pid)))
        return ordered
    }

    private static func windows(of app: AppSnapshot, cg: [CGWindowID: CGWin]) -> [WindowInfo] {
        let appEl = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)

        var out: [WindowInfo] = []
        var seen = Set<CGWindowID>()
        // 1. Windows on the current Space (+ minimized ones).
        for w in (appEl.raw(kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            guard let id = w.windowID, let info = makeInfo(w, id: id, app: app, cg: cg) else { continue }
            registry.set(id, pid: app.pid, ax: w)
            out.append(info); seen.insert(id)
        }
        // 2. Windows remembered from other Spaces that still exist.
        var dead: [CGWindowID] = []
        for (id, el) in registry.elements(for: app.pid) where !seen.contains(id) {
            guard let c = cg[id], let info = makeInfo(el, id: id, app: app, cg: cg) else { dead.append(id); continue }
            // Off-desktop windows with no title anywhere are hidden helper windows, not real ones.
            if info.title.isEmpty && c.title.isEmpty { continue }
            out.append(info)
        }
        registry.remove(dead)
        return out
    }

    private static func makeInfo(_ w: AXUIElement, id: CGWindowID, app: AppSnapshot, cg: [CGWindowID: CGWin]) -> WindowInfo? {
        AXUIElementSetMessagingTimeout(w, 0.15)
        let subrole = w.string(kAXSubroleAttribute)
        let size = w.size() ?? .zero
        let standard = subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole
        // Some apps (games, Electron edge cases) report odd subroles; accept them if they're real-sized.
        guard standard || (subrole == nil || subrole == "AXUnknown") && size.width > 200 && size.height > 120 else { return nil }
        guard size.width > 40, size.height > 40 else { return nil }
        return WindowInfo(id: id, pid: app.pid, ax: w, title: w.string(kAXTitleAttribute) ?? "",
                          appName: app.name, icon: app.icon,
                          isMinimized: w.bool(kAXMinimizedAttribute) ?? false, isAppHidden: app.hidden,
                          isOnScreen: cg[id]?.onScreen ?? false, size: size)
    }

    /// Every normal (layer 0) window on every Space, with z-order for the visible ones.
    private static func cgWindows() -> [CGWindowID: CGWin] {
        guard let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [:] }
        // The all-Spaces list isn't reliably front-to-back; stacking order comes from the on-screen list.
        var zOrder: [CGWindowID: Int] = [:]
        if let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var z = 0
            for w in visible where (w[kCGWindowLayer as String] as? Int) == 0 {
                if let id = w[kCGWindowNumber as String] as? CGWindowID { zOrder[id] = z; z += 1 }
            }
        }
        var map: [CGWindowID: CGWin] = [:]
        for w in info where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            let size = CGSize(width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let candidate = !onScreen && alpha > 0 && size.width > 100 && size.height > 100
            map[id] = CGWin(pid: pid, onScreen: onScreen, z: zOrder[id], candidate: candidate,
                            title: w[kCGWindowName as String] as? String ?? "", size: size)
        }
        return map
    }

    /// Visible windows keep their true stacking order; everything else (other desktops, minimized,
    /// hidden) is merged in by when it last had focus — like Windows' "all desktops" Alt+Tab.
    private static func order(_ list: [WindowInfo], cg: [CGWindowID: CGWin]) -> [WindowInfo] {
        let mruRank = Dictionary(appMRU.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let t = { (w: WindowInfo) in lastUsed[w.id] ?? 0 }

        let visible = list.filter { cg[$0.id]?.z != nil && !$0.isMinimized }
            .sorted { cg[$0.id]!.z! < cg[$1.id]!.z! }
        let rest = list.filter { cg[$0.id]?.z == nil || $0.isMinimized }.sorted { a, b in
            if t(a) != t(b) { return t(a) > t(b) }
            let ra = mruRank[a.pid] ?? Int.max, rb = mruRank[b.pid] ?? Int.max
            if ra != rb { return ra < rb }
            return a.id > b.id
        }

        // A visible window is at least as recent as anything stacked below it.
        var suffix = [CFAbsoluteTime](repeating: 0, count: visible.count)
        var m: CFAbsoluteTime = 0
        for i in stride(from: visible.count - 1, through: 0, by: -1) { m = max(m, t(visible[i])); suffix[i] = m }

        var out: [WindowInfo] = []
        out.reserveCapacity(list.count)
        var i = 0, j = 0
        if !visible.isEmpty { out.append(visible[0]); i = 1 }   // the focused window always leads
        while i < visible.count || j < rest.count {
            if j >= rest.count || (i < visible.count && suffix[i] >= t(rest[j])) {
                out.append(visible[i]); i += 1
            } else {
                out.append(rest[j]); j += 1
            }
        }
        return out
    }

    /// Off-screen windows we have no element for are probably on another desktop. Find their AX
    /// elements in the background by brute-forcing element tokens; results show from the next open.
    private static func discoverOtherSpaces(cg: [CGWindowID: CGWin], pids: Set<pid_t>) {
        guard !discovering else { return }
        var wanted: [pid_t: Set<CGWindowID>] = [:]
        for (id, w) in cg where w.candidate && pids.contains(w.pid) && !registry.isKnownOrProbed(id) {
            wanted[w.pid, default: []].insert(id)
        }
        guard !wanted.isEmpty else { return }
        discovering = true
        discoveryQueue.async {
            for (pid, ids) in wanted {
                let found = bruteForce(pid: pid, want: ids)
                for (id, el) in found { registry.set(id, pid: pid, ax: el) }
                registry.markProbed(ids.subtracting(found.keys))
            }
            DispatchQueue.main.async { discovering = false }
        }
    }

    private static func bruteForce(pid: pid_t, want: Set<CGWindowID>) -> [CGWindowID: AXUIElement] {
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f636f)) { Data($0) })
        var found: [CGWindowID: AXUIElement] = [:]
        let deadline = CFAbsoluteTimeGetCurrent() + 1.5
        for elementID: UInt64 in 0..<1000 {
            if CFAbsoluteTimeGetCurrent() > deadline { break }
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: elementID) { Data($0) })
            guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(el, 0.05)
            guard let sub = el.string(kAXSubroleAttribute),
                  sub == kAXStandardWindowSubrole || sub == kAXDialogSubrole,
                  let id = el.windowID, want.contains(id) else { continue }
            found[id] = el
            if found.count == want.count { break }
        }
        return found
    }

    // MARK: - Actions

    static func focus(_ w: WindowInfo) {
        guard let app = NSRunningApplication(processIdentifier: w.pid) else { return }
        if w.isMinimized { w.ax?.set(kAXMinimizedAttribute, kCFBooleanFalse) }
        if app.isHidden { app.unhide() }

        if SkyLight.focus(pid: w.pid, windowID: w.id) {
            // Brings exactly this window forward and switches to its desktop if needed.
            w.ax?.perform(kAXRaiseAction)
        } else {
            w.ax?.set(kAXMainAttribute, kCFBooleanTrue)
            w.ax?.perform(kAXRaiseAction)
            app.activate()
            AXUIElementCreateApplication(w.pid).set(kAXFrontmostAttribute, kCFBooleanTrue)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { w.ax?.perform(kAXRaiseAction) }
        }
        noteActivated(w.pid)
        noteFocused(w.id)
        pendingFront = (w.id, w.pid, CFAbsoluteTimeGetCurrent())
    }

    /// Returns false when the window can't be closed from here (no AX element yet).
    @discardableResult static func close(_ w: WindowInfo) -> Bool {
        w.ax?.element(kAXCloseButtonAttribute)?.perform(kAXPressAction) ?? false
    }
    static func minimize(_ w: WindowInfo) { w.ax?.set(kAXMinimizedAttribute, kCFBooleanTrue) }
    static func quitApp(_ w: WindowInfo) { NSRunningApplication(processIdentifier: w.pid)?.terminate() }
    static func hideApp(_ w: WindowInfo) { NSRunningApplication(processIdentifier: w.pid)?.hide() }
}

// MARK: - SkyLight (private window-server calls, loaded at runtime with a public-API fallback)

enum SkyLight {
    typealias SetFront = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    typealias PostEvent = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    typealias GetPSN = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let setFront: SetFront? = symbol(handle, "_SLPSSetFrontProcessWithOptions")
    private static let postEvent: PostEvent? = symbol(handle, "SLPSPostEventRecordTo")
    private static let getPSN: GetPSN? = symbol(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") // RTLD_DEFAULT

    private static func symbol<T>(_ h: UnsafeMutableRawPointer?, _ name: String) -> T? {
        guard let h, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    static var isAvailable: Bool { setFront != nil && postEvent != nil && getPSN != nil }

    static func focus(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let setFront, let postEvent, let getPSN else { return false }
        var psn = ProcessSerialNumber()
        guard getPSN(pid, &psn) == noErr else { return false }
        guard setFront(&psn, windowID, 0x200 /* userGenerated */) == .success else { return false }

        // Make it the key window (same event record the window server sends on click).
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        withUnsafeBytes(of: windowID) { for (k, b) in $0.enumerated() { bytes[0x3c + k] = b } }
        for k in 0x20..<0x30 { bytes[k] = 0xff }
        bytes[0x08] = 0x01
        _ = postEvent(&psn, &bytes)
        bytes[0x08] = 0x02
        _ = postEvent(&psn, &bytes)
        return true
    }
}
