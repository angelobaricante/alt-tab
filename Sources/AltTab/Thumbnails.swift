import AppKit
import ScreenCaptureKit

/// Captures window previews with ScreenCaptureKit and keeps a cache so the switcher can show the
/// last-known preview instantly. Captures run at low priority, a few at a time, so they never
/// compete with the panel for CPU.
final class Thumbnails {
    static let shared = Thumbnails()

    private var cache: [CGWindowID: CGImage] = [:]        // main thread only
    private var scWindows: [CGWindowID: SCWindow] = [:]   // main thread only; refreshed in background
    private static let maxConcurrent = 3

    var hasPermission: Bool { CGPreflightScreenCaptureAccess() }
    var enabled: Bool { Settings.showPreviews && hasPermission }

    func cached(_ id: CGWindowID) -> CGImage? { cache[id] }

    func prune(keeping ids: Set<CGWindowID>) {
        cache = cache.filter { ids.contains($0.key) }
    }

    /// Fresh previews for visible windows. Windows on other desktops can't be captured, so they keep
    /// the preview from the last time you were there. `onImage` runs on the main thread.
    func capture(ids: [CGWindowID], onImage: @escaping (CGWindowID, CGImage) -> Void) {
        guard enabled, !ids.isEmpty else { return }
        let known = ids.compactMap { scWindows[$0] }
        let missing = ids.filter { scWindows[$0] == nil }
        Task.detached(priority: .utility) {
            await Self.captureAll(known) { id, img in self.cache[id] = img; onImage(id, img) }
            // New windows: refresh the SCWindow list once, then capture the ones we couldn't.
            guard let map = await self.refreshWindowList(), !missing.isEmpty else { return }
            await Self.captureAll(missing.compactMap { map[$0] }) { id, img in self.cache[id] = img; onImage(id, img) }
        }
    }

    /// Refresh previews of everything visible (pid == nil) or of one app, in the background,
    /// so the cache is warm before the switcher opens.
    func refresh(pid: pid_t? = nil) {
        guard enabled else { return }
        let own = ProcessInfo.processInfo.processIdentifier
        Task.detached(priority: .background) {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
            let targets = content.windows.filter {
                guard let owner = $0.owningApplication?.processID, owner != own else { return false }
                return (pid == nil || owner == pid) && $0.windowLayer == 0 && $0.frame.width > 60 && $0.frame.height > 60
            }
            await Self.captureAll(targets) { id, img in self.cache[id] = img }
        }
    }

    private func refreshWindowList() async -> [CGWindowID: SCWindow]? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        var map: [CGWindowID: SCWindow] = [:]
        for w in content.windows where w.windowLayer == 0 { map[w.windowID] = w }
        await MainActor.run { self.scWindows = map }
        return map
    }

    private static func captureAll(_ windows: [SCWindow], store: @escaping (CGWindowID, CGImage) -> Void) async {
        guard !windows.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var queue = windows.makeIterator()
            func next() {
                guard let w = queue.next() else { return }
                group.addTask {
                    guard let img = await capture(w) else { return }
                    await MainActor.run { store(w.windowID, img) }
                }
            }
            for _ in 0..<maxConcurrent { next() }
            while await group.next() != nil { next() }
        }
    }

    private static func capture(_ w: SCWindow) async -> CGImage? {
        let frame = w.frame
        guard frame.width > 1, frame.height > 1 else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        // ~2x the largest tile: crisp on Retina, cheap to capture and composite.
        let pxW = min(frame.width * CGFloat(filter.pointPixelScale), 560)
        cfg.width = max(1, Int(pxW))
        cfg.height = max(1, Int(pxW * frame.height / frame.width))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.capturesAudio = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }
}
