import AppKit
import QuartzCore

private enum Metrics {
    static let margin: CGFloat = 18
    static let gap: CGFloat = 10
    static let pad: CGFloat = 8
    static let header: CGFloat = 24
    static let maxThumbHeight: CGFloat = 150
    static let minThumbHeight: CGFloat = 56
    static let corner: CGFloat = 22
}

// MARK: - Panel

final class SwitcherPanel: NSPanel {
    let switcher = SwitcherView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true

        let root: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = Metrics.corner
            glass.contentView = switcher
            root = glass
        } else {
            let fx = NSVisualEffectView()
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = Metrics.corner
            fx.layer?.cornerCurve = .continuous
            fx.layer?.masksToBounds = true
            switcher.autoresizingMask = [.width, .height]
            fx.addSubview(switcher)
            root = fx
        }
        contentView = root
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Lays the panel out without showing it, so it can be built during the show delay.
    func prepare(windows: [WindowInfo], selected: Int) {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        let size = switcher.build(windows: windows, selected: selected,
                                  maxSize: CGSize(width: vf.width * 0.92, height: vf.height * 0.86))
        let origin = CGPoint(x: (vf.midX - size.width / 2).rounded(), y: (vf.midY - size.height / 2).rounded())
        setFrame(NSRect(origin: origin, size: size), display: false)
        switcher.frame = NSRect(origin: .zero, size: size)
        switcher.mouseOrigin = NSEvent.mouseLocation
    }

    /// No entrance animation: this opens from a keyboard shortcut used many times a day.
    func show() {
        alphaValue = 1
        orderFrontRegardless()
    }

    func dismiss() {
        orderOut(nil)
        switcher.recycle()
    }

    /// Render once off-screen at launch so the first real open doesn't pay for glass/text setup.
    func warmUp(windows: [WindowInfo]) {
        prepare(windows: windows, selected: 0)
        alphaValue = 0
        orderFrontRegardless()
        displayIfNeeded()
        CATransaction.flush()
        orderOut(nil)
        alphaValue = 1
        switcher.recycle()
    }
}

// MARK: - Content view

final class SwitcherView: NSView {
    var onHover: ((Int) -> Void)?
    var onClick: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var mouseOrigin: CGPoint = .zero

    private(set) var tiles: [TileView] = []
    private var pool: [TileView] = []
    private let highlight = HighlightView()
    private var hovered: Int?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(highlight)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    /// Hide tiles but keep them for reuse — creating views is the expensive part of opening.
    func recycle() {
        tiles.forEach { $0.isHidden = true }
        tiles = []
        hovered = nil
    }

    /// Lays out tiles in centered, wrapping rows (Windows 11 style) and returns the panel size.
    func build(windows: [WindowInfo], selected: Int, maxSize: CGSize) -> CGSize {
        hovered = nil
        let (frames, thumbH, size) = Self.layout(aspects: windows.map(\.aspect), maxSize: maxSize)
        while pool.count < windows.count {
            let t = TileView(frame: .zero)
            addSubview(t)
            pool.append(t)
        }
        for (i, t) in pool.enumerated() {
            if i < windows.count {
                t.configure(window: windows[i], frame: frames[i], thumbHeight: thumbH)
                t.isHidden = false
            } else {
                t.isHidden = true
            }
        }
        tiles = Array(pool.prefix(windows.count))
        highlight.isHidden = !tiles.indices.contains(selected)
        if !highlight.isHidden { highlight.frame = frames[selected] }
        return size
    }

    /// Instant: selection follows keystrokes, so any slide would lag behind the key.
    func select(_ index: Int) {
        guard tiles.indices.contains(index) else { return }
        highlight.frame = tiles[index].frame
        highlight.isHidden = false
    }

    func setThumbnail(_ img: CGImage, for id: CGWindowID) {
        tiles.first { $0.info?.id == id }?.setThumbnail(img, animated: true)
    }

    /// Index of the tile in the row above/below that is horizontally closest.
    func neighbor(of index: Int, rowDelta: Int) -> Int {
        guard tiles.indices.contains(index) else { return index }
        let rows = Array(Set(tiles.map { $0.frame.minY })).sorted()
        let f = tiles[index].frame
        guard let r = rows.firstIndex(of: f.minY) else { return index }
        let target = (r + rowDelta + rows.count) % rows.count
        let candidates = tiles.indices.filter { tiles[$0].frame.minY == rows[target] }
        return candidates.min { abs(tiles[$0].frame.midX - f.midX) < abs(tiles[$1].frame.midX - f.midX) } ?? index
    }

    // MARK: Mouse

    private func tileIndex(at event: NSEvent) -> Int? {
        let p = convert(event.locationInWindow, from: nil)
        return tiles.firstIndex { $0.frame.contains(p) }
    }

    override func mouseMoved(with event: NSEvent) {
        // Ignore the synthetic "move" when the panel appears under a stationary cursor.
        let m = NSEvent.mouseLocation
        guard hypot(m.x - mouseOrigin.x, m.y - mouseOrigin.y) > 2 else { return }
        mouseOrigin = CGPoint(x: -10_000, y: -10_000)
        let idx = tileIndex(at: event)
        if idx != hovered {
            if let h = hovered, tiles.indices.contains(h) { tiles[h].setHovered(false) }
            hovered = idx
            if let i = idx {
                tiles[i].setHovered(true)
                onHover?(i)
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let h = hovered, tiles.indices.contains(h) { tiles[h].setHovered(false) }
        hovered = nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let i = tileIndex(at: event) else { return }
        let p = tiles[i].convert(event.locationInWindow, from: nil)
        if tiles[i].closeHitRect.contains(p) {
            onClose?(i)
        } else {
            onClick?(i)
        }
    }

    // MARK: Layout

    private static func layout(aspects: [CGFloat], maxSize: CGSize) -> (frames: [CGRect], thumbH: CGFloat, size: CGSize) {
        let m = Metrics.self
        var h = m.maxThumbHeight
        while true {
            let widths = aspects.map { max(h * 0.75, min(h * $0, h * 1.85)).rounded() + 2 * m.pad }
            let tileH = (m.pad + m.header + h + m.pad).rounded()
            let avail = maxSize.width - 2 * m.margin

            var rows: [[Int]] = [[]]
            var rowW: CGFloat = 0
            for (i, w) in widths.enumerated() {
                if rows[rows.count - 1].isEmpty {
                    rows[rows.count - 1].append(i); rowW = w
                } else if rowW + m.gap + w <= avail {
                    rows[rows.count - 1].append(i); rowW += m.gap + w
                } else {
                    rows.append([i]); rowW = w
                }
            }

            let n = CGFloat(rows.count)
            let totalH = n * tileH + (n - 1) * m.gap + 2 * m.margin
            if totalH <= maxSize.height || h <= m.minThumbHeight {
                let rowWidths = rows.map { r in r.reduce(0) { $0 + widths[$1] } + CGFloat(max(0, r.count - 1)) * m.gap }
                let contentW = max(rowWidths.max() ?? 0, 160)
                var frames = [CGRect](repeating: .zero, count: aspects.count)
                for (ri, r) in rows.enumerated() {
                    var x = m.margin + ((contentW - rowWidths[ri]) / 2).rounded()
                    let y = m.margin + CGFloat(ri) * (tileH + m.gap)
                    for i in r {
                        frames[i] = CGRect(x: x, y: y, width: widths[i], height: tileH)
                        x += widths[i] + m.gap
                    }
                }
                return (frames, h, CGSize(width: contentW + 2 * m.margin, height: totalH))
            }
            h = (h * 0.88).rounded()
        }
    }
}

// MARK: - Highlight

private final class HighlightView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 2
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.08)).cgColor
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor
    }
}

// MARK: - Tile

final class TileView: NSView {
    private(set) var info: WindowInfo?
    private let thumb = ThumbView()
    private let placeholderIcon = NSImageView()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let closeButton = NSImageView()

    override var isFlipped: Bool { true }
    var closeHitRect: CGRect { closeButton.frame.insetBy(dx: -4, dy: -4) }

    private static let closeImage = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close window")?
        .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
    private static let fadeCurve = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.imageScaling = .scaleProportionallyUpOrDown
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.cell?.truncatesLastVisibleLine = true
        closeButton.image = Self.closeImage
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.isHidden = true
        placeholderIcon.imageScaling = .scaleProportionallyUpOrDown
        [icon, title, closeButton, thumb, placeholderIcon].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(window: WindowInfo, frame: CGRect, thumbHeight h: CGFloat) {
        info = window
        self.frame = frame
        let pad = Metrics.pad
        let thumbArea = CGRect(x: pad, y: pad + Metrics.header, width: frame.width - 2 * pad, height: h)

        icon.image = window.icon
        icon.frame = CGRect(x: pad, y: pad + 1, width: 18, height: 18)
        title.stringValue = window.displayTitle
        title.frame = CGRect(x: pad + 24, y: pad + 2, width: frame.width - 2 * pad - 24 - 20, height: 16)
        closeButton.frame = CGRect(x: frame.width - pad - 16, y: pad + 1, width: 16, height: 16)
        closeButton.isHidden = true

        // Fit the preview to the window's real aspect ratio so rounded corners hug the image.
        let a = window.aspect
        var fit = thumbArea
        if thumbArea.width / thumbArea.height > a {
            fit.size.width = (thumbArea.height * a).rounded()
            fit.origin.x += ((thumbArea.width - fit.width) / 2).rounded()
        } else {
            fit.size.height = (thumbArea.width / a).rounded()
            fit.origin.y += ((thumbArea.height - fit.height) / 2).rounded()
        }
        thumb.frame = fit

        let s = min(64, h * 0.55)
        placeholderIcon.image = window.icon
        placeholderIcon.frame = CGRect(x: thumbArea.midX - s / 2, y: thumbArea.midY - s / 2, width: s, height: s)

        alphaValue = window.isMinimized || window.isAppHidden ? 0.72 : 1
        setAccessibilityLabel("\(window.appName): \(window.displayTitle)")
        setThumbnail(Thumbnails.shared.cached(window.id), animated: false)
    }

    /// Fades only when an app icon is replaced by the first real preview; refreshing an existing
    /// preview swaps instantly (the images are near-identical, a fade would just read as flicker).
    func setThumbnail(_ img: CGImage?, animated: Bool) {
        guard let img else {
            thumb.image = nil
            thumb.isHidden = true
            placeholderIcon.isHidden = false
            return
        }
        let firstPreview = thumb.isHidden
        if animated && firstPreview {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.15
            t.timingFunction = Self.fadeCurve
            layer?.add(t, forKey: "preview")
        }
        thumb.image = img
        thumb.isHidden = false
        placeholderIcon.isHidden = true
    }

    func setHovered(_ on: Bool) { closeButton.isHidden = !on }
}

private final class ThumbView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.magnificationFilter = .trilinear
        layer?.minificationFilter = .trilinear
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.contents = image }
}
