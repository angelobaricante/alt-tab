import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let switcher = Switcher()
    private lazy var hotkey = HotkeyTap(switcher: switcher)
    private var statusItem: NSStatusItem!
    private var permissionTimer: Timer?
    private var lastFrontPid: pid_t?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpStatusItem()
        Updater.shared.start()
        trackActivations()
        startWhenTrusted()
    }

    // MARK: - Permissions

    private var axTrusted: Bool { AXIsProcessTrusted() }

    private func startWhenTrusted() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(opts) {
            onTrusted()
            return
        }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self, self.axTrusted else { return }
            t.invalidate()
            // A key tap created in the same process right after the grant gets keystrokes late
            // or not at all, so start fresh: relaunch once permission arrives.
            self.relaunch()
        }
    }

    private func relaunch() {
        let path = Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open '\(path)'"]
        do {
            try task.run()
            NSApp.terminate(nil)
        } catch {
            onTrusted()   // couldn't relaunch; best effort in this process
        }
    }

    private func onTrusted() {
        if !hotkey.start() {
            // The tap can briefly fail right after permission is granted; retry.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.onTrusted() }
            return
        }
        switcher.prewarm()
        if Settings.showPreviews && !Thumbnails.shared.hasPermission && !Settings.askedForScreenRecording {
            Settings.askedForScreenRecording = true
            CGRequestScreenCaptureAccess()
        }
    }

    // MARK: - App tracking (MRU order + warm preview cache)

    private func trackActivations() {
        if let front = NSWorkspace.shared.frontmostApplication { lastFrontPid = front.processIdentifier }
        for app in NSWorkspace.shared.runningApplications.reversed() where app.activationPolicy == .regular {
            WindowManager.noteActivated(app.processIdentifier)
        }
        if let pid = lastFrontPid { WindowManager.noteActivated(pid) }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            if let prev = self.lastFrontPid, prev != pid { Thumbnails.shared.refresh(pid: prev) }
            self.lastFrontPid = pid
            WindowManager.noteActivated(pid)
            WindowManager.noteFocusedWindow(of: pid)
        }

        // Entering a desktop: remember its windows and capture their previews while they're visible,
        // so they appear (with a preview) in the switcher from any other desktop.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard let self, !self.switcher.isActive, self.hotkey.isRunning else { return }
                _ = WindowManager.currentWindows()
                if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    WindowManager.noteFocusedWindow(of: pid)
                }
                Thumbnails.shared.refresh()
            }
        }
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "AltTab")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "Shortcut", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for t in Trigger.allCases {
            let item = NSMenuItem(title: t.label, action: #selector(setTrigger(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = t.rawValue
            item.state = Settings.trigger == t ? .on : .off
            item.indentationLevel = 1
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let previews = NSMenuItem(title: "Show Window Previews", action: #selector(togglePreviews), keyEquivalent: "")
        previews.target = self
        previews.state = Settings.showPreviews ? .on : .off
        menu.addItem(previews)

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(permissionItem("Accessibility", granted: axTrusted && hotkey.isRunning,
                                    pane: "Privacy_Accessibility"))
        menu.addItem(permissionItem("Screen Recording (previews)", granted: Thumbnails.shared.hasPermission,
                                    pane: "Privacy_ScreenCapture"))

        menu.addItem(.separator())
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(Updater.checkForUpdates), keyEquivalent: "")
        updates.target = Updater.shared
        updates.isEnabled = Updater.shared.canCheck
        menu.addItem(updates)
        let autoUpdate = NSMenuItem(title: "Install Updates Automatically", action: #selector(toggleAutoUpdate), keyEquivalent: "")
        autoUpdate.target = self
        autoUpdate.state = Updater.shared.installsAutomatically ? .on : .off
        menu.addItem(autoUpdate)
        let version = NSMenuItem(title: "Version \(Updater.shared.version)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)

        menu.addItem(.separator())
        let help = NSMenuItem(title: "While switching: Tab/←→↑↓ move · ` same app · W close · M minimize · H hide · Q quit · Esc cancel", action: nil, keyEquivalent: "")
        help.isEnabled = false
        menu.addItem(help)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit AltTab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func permissionItem(_ name: String, granted: Bool, pane: String) -> NSMenuItem {
        let item = NSMenuItem(title: granted ? "\(name): Granted" : "\(name): Not Granted — Open Settings…",
                              action: granted ? nil : #selector(openPrivacy(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = pane
        item.image = NSImage(systemSymbolName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                             accessibilityDescription: nil)
        return item
    }

    @objc private func setTrigger(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let t = Trigger(rawValue: raw) { Settings.trigger = t }
    }

    @objc private func toggleAutoUpdate() {
        let on = !Updater.shared.installsAutomatically
        Updater.shared.installsAutomatically = on
        if on { Updater.shared.checksAutomatically = true }
    }

    @objc private func togglePreviews() {
        Settings.showPreviews.toggle()
        if Settings.showPreviews && !Thumbnails.shared.hasPermission { CGRequestScreenCaptureAccess() }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    @objc private func openPrivacy(_ sender: NSMenuItem) {
        guard let pane = sender.representedObject as? String,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        if pane == "Privacy_ScreenCapture" { CGRequestScreenCaptureAccess() }
        NSWorkspace.shared.open(url)
    }
}
