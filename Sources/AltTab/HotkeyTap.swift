import AppKit
import Carbon.HIToolbox

/// Low-level keyboard tap: intercepts the trigger (⌥Tab by default) before any app sees it,
/// and drives the switcher while the modifier is held.
final class HotkeyTap {
    private let switcher: Switcher
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var swallowedKeyUps = Set<Int64>()

    init(switcher: Switcher) { self.switcher = switcher }

    var isRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HotkeyTap>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }

        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: mask,
                                        callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }

        let trigger = Settings.trigger
        let flags = event.flags
        let modifierHeld = flags.contains(trigger.flag)
        let key = event.getIntegerValueField(.keyboardEventKeycode)

        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // Clicking anywhere outside the switcher closes it and lets the click through, so the
            // window you clicked is the one that comes forward (like Windows).
            guard switcher.isActive, !switcher.panelContains(NSEvent.mouseLocation) else { return pass }
            switcher.cancel()
            event.flags = event.flags.subtracting(trigger.flag) // deliver a plain click, not ⌥-click
            return pass

        case .flagsChanged:
            if switcher.isActive && !modifierHeld { switcher.commit() }
            return pass

        case .keyUp:
            if swallowedKeyUps.remove(key) != nil { return nil }
            return pass

        case .keyDown:
            if !switcher.isActive {
                guard key == kVK_Tab, modifierHeld, flags.intersection(trigger.forbidden).isEmpty else { return pass }
                swallowedKeyUps.insert(key)
                switcher.begin(reverse: flags.contains(.maskShift))
                return nil
            }

            swallowedKeyUps.insert(key)
            let shift = flags.contains(.maskShift)
            switch Int(key) {
            case kVK_Tab:          switcher.step(shift ? -1 : 1)
            case kVK_RightArrow:   switcher.step(1)
            case kVK_LeftArrow:    switcher.step(-1)
            case kVK_DownArrow:    switcher.stepRow(1)
            case kVK_UpArrow:      switcher.stepRow(-1)
            case kVK_ANSI_Grave:   switcher.stepSameApp()
            case kVK_Escape:       switcher.cancel()
            case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space: switcher.commit()
            case kVK_ANSI_W:       switcher.closeSelected()
            case kVK_ANSI_Q:       switcher.quitSelectedApp()
            case kVK_ANSI_M:       switcher.minimizeSelected()
            case kVK_ANSI_H:       switcher.hideSelectedApp()
            default: break
            }
            return nil

        default:
            return pass
        }
    }
}
