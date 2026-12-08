import AppKit

/// The switcher's state machine: begin on ⌥Tab, step while held, commit on release.
final class Switcher {
    private let panel = SwitcherPanel()
    private var windows: [WindowInfo] = []
    private var selected = 0
    private var showWork: DispatchWorkItem?
    private(set) var isActive = false
    private var isPrepared = false
    private var isShown = false

    init() {
        let v = panel.switcher
        v.onHover = { [weak self] i in self?.setSelection(i) }
        v.onClick = { [weak self] i in self?.setSelection(i); self?.commit() }
        v.onClose = { [weak self] i in self?.closeWindow(at: i) }
    }

    /// Pay one-time costs (AX connections, glass + text rendering) at launch, not on first ⌥Tab.
    func prewarm() {
        let ws = WindowManager.currentWindows()
        guard !ws.isEmpty else { return }
        panel.warmUp(windows: ws)
        Thumbnails.shared.refresh()
    }

    func begin(reverse: Bool) {
        windows = WindowManager.currentWindows()
        isActive = true
        isPrepared = false
        selected = windows.count > 1 ? (reverse ? windows.count - 1 : 1) : 0

        // Build the panel right after the key event is handled, during the show delay.
        DispatchQueue.main.async { [weak self] in self?.prepareIfNeeded() }

        Thumbnails.shared.prune(keeping: Set(windows.map(\.id)))
        Thumbnails.shared.capture(ids: windows.filter(\.isOnScreen).map(\.id)) { [weak self] id, img in
            guard let self, self.isPrepared else { return }
            self.panel.switcher.setThumbnail(img, for: id)
        }

        // Quick tap = instant switch with no UI; holding shows the panel.
        let work = DispatchWorkItem { [weak self] in self?.show() }
        showWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Settings.showDelay, execute: work)
    }

    private func prepareIfNeeded() {
        guard isActive, !isPrepared, !windows.isEmpty else { return }
        panel.prepare(windows: windows, selected: selected)
        isPrepared = true
    }

    private func show() {
        guard isActive, !isShown, !windows.isEmpty else { return }
        prepareIfNeeded()
        isShown = true
        panel.show()
    }

    func step(_ delta: Int) {
        guard !windows.isEmpty else { return }
        setSelection((selected + delta % windows.count + windows.count) % windows.count)
        if !isShown { showWork?.cancel(); show() }
    }

    func stepRow(_ delta: Int) {
        guard isShown else { return step(delta) }
        setSelection(panel.switcher.neighbor(of: selected, rowDelta: delta))
    }

    /// Jump to the next window of the same app (⌥` while switching).
    func stepSameApp() {
        guard windows.indices.contains(selected) else { return }
        let pid = windows[selected].pid
        for off in 1..<max(windows.count, 1) {
            let i = (selected + off) % windows.count
            if windows[i].pid == pid { return setSelection(i) }
        }
    }

    private func setSelection(_ i: Int) {
        guard windows.indices.contains(i) else { return }
        selected = i
        if isPrepared { panel.switcher.select(i) }
    }

    func commit() {
        guard isActive else { return }
        let target = windows.indices.contains(selected) ? windows[selected] : nil
        end()
        if let target { WindowManager.focus(target) }
    }

    func cancel() { end() }

    func panelContains(_ screenPoint: CGPoint) -> Bool { isShown && panel.frame.contains(screenPoint) }

    private func end() {
        showWork?.cancel()
        showWork = nil
        isActive = false
        if isPrepared { panel.dismiss() }
        isShown = false
        isPrepared = false
        windows = []
    }

    // MARK: - Window actions while switching

    func closeSelected() { closeWindow(at: selected) }

    private func closeWindow(at i: Int) {
        guard windows.indices.contains(i) else { return }
        guard WindowManager.close(windows[i]) else { NSSound.beep(); return }
        remove(at: i)
    }

    func minimizeSelected() {
        guard windows.indices.contains(selected) else { return }
        WindowManager.minimize(windows[selected])
        reloadSoon()
    }

    func hideSelectedApp() {
        guard windows.indices.contains(selected) else { return }
        WindowManager.hideApp(windows[selected])
        reloadSoon()
    }

    func quitSelectedApp() {
        guard windows.indices.contains(selected) else { return }
        let pid = windows[selected].pid
        WindowManager.quitApp(windows[selected])
        let keep = windows.enumerated().filter { $0.element.pid != pid }
        let newSel = keep.firstIndex { $0.offset >= selected } ?? max(0, keep.count - 1)
        rebuild(keep.map(\.element), selected: newSel)
    }

    private func remove(at i: Int) {
        var list = windows
        list.remove(at: i)
        rebuild(list, selected: min(selected, max(0, list.count - 1)))
    }

    private func reloadSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isActive else { return }
            let currentID = self.windows.indices.contains(self.selected) ? self.windows[self.selected].id : nil
            let fresh = WindowManager.currentWindows()
            self.rebuild(fresh, selected: fresh.firstIndex { $0.id == currentID } ?? 0)
        }
    }

    private func rebuild(_ list: [WindowInfo], selected sel: Int) {
        windows = list
        selected = sel
        if windows.isEmpty { cancel(); return }
        guard isPrepared else { return }
        panel.prepare(windows: windows, selected: selected)
    }
}
