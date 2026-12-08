import AppKit

enum Trigger: String, CaseIterable {
    case option
    case command

    var flag: CGEventFlags { self == .option ? .maskAlternate : .maskCommand }
    /// Modifiers that must NOT be held for the trigger to fire.
    var forbidden: CGEventFlags { self == .option ? [.maskCommand, .maskControl] : [.maskAlternate, .maskControl] }
    var label: String { self == .option ? "⌥ Tab  (Option, like Windows Alt+Tab)" : "⌘ Tab  (Command, replaces the system switcher)" }
}

enum Settings {
    private static let d = UserDefaults.standard

    static var trigger: Trigger {
        get { Trigger(rawValue: d.string(forKey: "trigger") ?? "") ?? .option }
        set { d.set(newValue.rawValue, forKey: "trigger") }
    }

    static var showPreviews: Bool {
        get { d.object(forKey: "showPreviews") as? Bool ?? true }
        set { d.set(newValue, forKey: "showPreviews") }
    }

    static var askedForScreenRecording: Bool {
        get { d.bool(forKey: "askedForScreenRecording") }
        set { d.set(newValue, forKey: "askedForScreenRecording") }
    }

    /// Delay before the panel appears, so a quick tap switches without flashing UI.
    static let showDelay: TimeInterval = 0.09
}
