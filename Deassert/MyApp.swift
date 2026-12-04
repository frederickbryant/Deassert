import Cocoa
import IOKit.pwr_mgt
import ServiceManagement
import UniformTypeIdentifiers

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var lastSleepRequest = Date.distantPast
    private var cachedSystemLimit: Int?
    private var lastSystemLimitCheck = Date.distantPast

    private let toggleItem = NSMenuItem(title: "Turn Off Deassert", action: #selector(toggleEnabled), keyEquivalent: "")
    // Only shown when the list is empty. When there are rows it's hidden and the rows go right below it.
    private let emptyNote = NSMenuItem(title: "Nothing is keeping the display on", action: nil, keyEquivalent: "")
    private var holderRows: [NSMenuItem] = []   // rows below emptyNote, rebuilt each time the menu opens
    private var entries: [HolderEntry] = []      // what the list shows, in the order of the rows
    private var rowViews: [HolderRowView] = []   // the views in holderRows, in the same order
    private let settingsItem = NSMenuItem(title: "Preferences", action: #selector(showSettings), keyEquivalent: "")

    // Always starts on when the app opens; deliberately not saved between launches.
    private var enabled = true {
        didSet { updateIcon() }
    }

    // macOS's own power daemon. Its display hold is a "proxy to delay display off", part of how macOS
    // itself times the display, so there's nothing for anyone to override and it's left out of the
    // list. It's only hidden: like any other hold, Deassert still waits for it. Names are lowercase.
    private let hiddenFromList: Set<String> = ["powerd"]

    // Holds the user has chosen to override: when one of them asks to keep the display on,
    // Deassert sleeps the display anyway. Stored by the name of the process that holds it.
    // Starts empty; click a row in the menu to add one (or click it again to remove it).
    private var overriddenProcesses: [String] {
        get { defaults.stringArray(forKey: "overriddenProcesses") ?? [] }
        set { defaults.set(newValue, forKey: "overriddenProcesses") }
    }

    // "Deassert everything by default" (Settings). When on, every hold is overridden unless it is on the
    // allowed list below, so the list works the other way around: clicking a row in the menu, or
    // adding an app in Settings, makes that app keep the display on again. Off by default.
    private var overrideAll: Bool {
        get { defaults.bool(forKey: "overrideAllByDefault") }
        set { defaults.set(newValue, forKey: "overrideAllByDefault") }
    }

    // The allowed list: names of apps (or processes) that may keep the display on while
    // "deassert everything" is on. Kept separately from overriddenProcesses, so switching the
    // setting off and on again doesn't lose either list.
    private var respectedProcesses: [String] {
        get { defaults.stringArray(forKey: "respectedProcesses") ?? [] }
        set { defaults.set(newValue, forKey: "respectedProcesses") }
    }

    // Made the first time Settings is opened, and kept so its list can follow clicks in the menu.
    private var settingsWindow: SettingsWindow?
    private var settings: SettingsWindow {
        if let existing = settingsWindow { return existing }
        let created = SettingsWindow(
            getOverrideAll: { [unowned self] in self.overrideAll },
            setOverrideAll: { [unowned self] in self.overrideAll = $0 },
            getAllowed: { [unowned self] in self.respectedProcesses },
            setAllowed: { [unowned self] in self.respectedProcesses = $0 })
        settingsWindow = created
        return created
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        // Square item that matches the menu bar's thickness.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.imageScaling = .scaleProportionallyDown
        updateIcon()

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false   // we decide which items are greyed out

        toggleItem.target = self
        menu.addItem(toggleItem)

        // Whatever is keeping the display on is inserted right below emptyNote each time the menu opens.
        menu.addItem(.separator())
        emptyNote.isEnabled = false
        emptyNote.isHidden = true
        menu.addItem(emptyNote)

        menu.addItem(.separator())
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        statusItem.menu = menu

        timer = Timer.scheduledTimer(timeInterval: 15, target: self, selector: #selector(tick),
                                     userInfo: nil, repeats: true)
        timer?.tolerance = 3
    }

    // MARK: - Core logic

    /// Seconds since the last keyboard, mouse, or trackpad input.
    private func idleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                eventType: CGEventType(rawValue: ~0)!)
    }

    /// The Mac's own "turn display off" timer in minutes, read from `pmset -g` and cached for
    /// 5 minutes. Returns nil if it's set to "never".
    private func systemLimitMinutes() -> Int? {
        // Cache hit, including a cached "never" (nil), so pmset isn't re-run on every check.
        // lastSystemLimitCheck starts at .distantPast, so the first call always reads it.
        if Date().timeIntervalSince(lastSystemLimitCheck) < 300 { return cachedSystemLimit }
        let out = run("/usr/bin/pmset", ["-g"])
        var minutes = 0
        if let re = try? NSRegularExpression(pattern: "^\\s*displaysleep\\s+(\\d+)", options: .anchorsMatchLines),
           let m = re.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)),
           let r = Range(m.range(at: 1), in: out) {
            minutes = Int(out[r]) ?? 0
        }
        let result = minutes > 0 ? minutes : nil
        cachedSystemLimit = result
        lastSystemLimitCheck = Date()
        return result
    }

    private struct Assertion {
        let owner: String    // process name, e.g. "Google Chrome"
        let kind: String     // e.g. PreventUserIdleDisplaySleep
        let reason: String   // the reason it gave for holding it
        let app: String?     // the app it runs inside, e.g. "Google Chrome" for one of Chrome's helpers
        var blocksDisplay: Bool { kind.contains("DisplaySleep") }
    }

    /// Whether Deassert sleeps the display anyway for this hold. Normally that's only for the ones you
    /// clicked. With "deassert everything" on, it's all of them except the ones on the allowed list.
    private func isOverridden(_ owner: String, app: String? = nil) -> Bool {
        if overrideAll {
            // macOS's own power daemon is always waited for (see hiddenFromList).
            if hiddenFromList.contains(owner.lowercased()) { return false }
            return !respectedProcesses.contains { name in
                name.caseInsensitiveCompare(owner) == .orderedSame
                    || (app.map { name.caseInsensitiveCompare($0) == .orderedSame } ?? false)
            }
        }
        return overriddenProcesses.contains { $0.caseInsensitiveCompare(owner) == .orderedSame }
    }

    /// The name of the app a process belongs to, from where its program lives: a helper deep inside
    /// "Google Chrome.app" counts as "Google Chrome". Nil for programs that aren't inside an app.
    private func appName(forPid pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        for part in path.split(separator: "/") where part.hasSuffix(".app") {
            return String(part.dropLast(4))   // the first one is the outermost app
        }
        return nil
    }

    /// Active power management assertions retrieved directly via IOKit (zero subprocess overhead).
    private func currentAssertions() -> [Assertion] {
        var assertionsByPid: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertionsByPid) == kIOReturnSuccess,
              let dict = assertionsByPid?.takeRetainedValue() as? [pid_t: [[String: Any]]] else {
            return []
        }
        var found: [Assertion] = []
        for (pid, list) in dict {
            // Only needed in "deassert everything" mode, where the allowed list can name whole apps.
            let app = overrideAll ? appName(forPid: pid) : nil
            for a in list {
                let owner = a["Process Name"] as? String ?? "Unknown"
                let kind = a["AssertType"] as? String ?? ""
                let reason = (a["HumanReadableReason"] as? String) ?? (a["AssertName"] as? String) ?? ""
                found.append(Assertion(owner: owner, kind: kind, reason: reason, app: app))
            }
        }
        return found
    }

    /// Names of the processes currently asking macOS to keep the display on (what browsers and
    /// video players do while a video plays), minus the ones the user has chosen to override.
    private func displaySleepHolders(_ assertions: [Assertion]) -> [String] {
        var names: [String] = []
        for a in assertions where a.blocksDisplay && !isOverridden(a.owner, app: a.app) {
            if !names.contains(a.owner) { names.append(a.owner) }
        }
        return names
    }

    @objc private func tick() {
        guard enabled else { return }
        let idle = idleSeconds()
        guard idle >= 60 else { return }    // skip further checks during normal interactive use
        // Cheapest check first: nothing to do if the display is already off.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return }
        // Respect the Mac's own settings: if its display timer is "Never", do nothing.
        guard let limit = systemLimitMinutes(),
              idle >= Double(limit * 60),
              Date().timeIntervalSince(lastSleepRequest) > 120 else { return }
        // If something we haven't overridden is keeping the display on, wait and re-check.
        if !displaySleepHolders(currentAssertions()).isEmpty { return }
        lastSleepRequest = Date()
        _ = run("/usr/bin/pmset", ["displaysleepnow"])
    }

    @discardableResult
    private func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Menu bar icon

    /// Loads a symbol from the asset catalog, drawn with hierarchical rendering in plain black.
    /// Hierarchical rendering makes the secondary layer (the see-through screen fill) lighter
    /// than the outline. If the symbol is missing, a built-in one is used instead so the menu
    /// bar item can never end up invisible.
    private func loadArtwork(named name: String, fallback: String, weight: NSFont.Weight = .medium,
                             pointSize: CGFloat = 14, color: NSColor = .black) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: color))
        let candidates = [NSImage(named: name),
                          NSImage(systemSymbolName: fallback, accessibilityDescription: nil)]
        let symbol = candidates.compactMap { $0?.withSymbolConfiguration(config) ?? $0 }.first
        symbol?.isTemplate = false   // keep the hierarchical shading we asked for
        return symbol
    }

    /// Wraps artwork in a menu bar template image. macOS only uses a template's alpha, then
    /// tints it for light/dark menu bars, so the lighter fill stays see-through in both.
    private func makeMenuBarIcon(from art: NSImage?, description: String) -> NSImage? {
        guard let art else { return nil }
        let image = NSImage(size: art.size, flipped: false) { rect in
            art.draw(in: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    // "deassert.on" and "deassert.off" are the names of the symbols in the asset catalog.
    private lazy var menuBarIconOn: NSImage? = makeMenuBarIcon(
        from: loadArtwork(named: "deassert.on", fallback: "moon.zzz.fill"), description: "Deassert")
    private lazy var menuBarIconOff: NSImage? = makeMenuBarIcon(
        from: loadArtwork(named: "deassert.off", fallback: "moon.zzz"), description: "Deassert off")

    /// Small icons in the left margin of each list row: "deassert.overridden" for something that is
    /// overridden and "deassert.notoverridden" for something that isn't. Until those exist in the asset
    /// catalog, both use the regular menu bar icon, so only the color tells them apart.
    private func rowIcon(_ name: String, color: NSColor, weight: NSFont.Weight) -> RowIcon? {
        guard let art = loadArtwork(named: NSImage(named: name) != nil ? name : "deassert.on",
                                    fallback: "moon.zzz.fill", weight: weight,
                                    pointSize: rowIconPointSize, color: color) else { return nil }
        return RowIcon(art)
    }
    /// How big the row icons are. The drawing ends up a bit under this many points wide (about 0.75
    /// of it), and the room for it is about 18 points: the text starts 30 points in, the icon
    /// starts 8 points in, and it needs a gap before the text. So 24 is about the biggest that fits;
    /// anything wider is shrunk to fit. The line thickness grows with the size, so a bigger icon
    /// may want lighter weights below.
    private let rowIconPointSize: CGFloat = 24
    /// Lighter than the menu bar icon (.medium), because the row icons are drawn much larger and
    /// the line thickness grows with the size. Steps from here: .ultraLight, .thin, .light, .regular,
    /// .medium, .semibold, .bold. Both icons use the same weight; they're separate settings so each
    /// can be tuned on its own.
    private let rowIconWeightOverridden: NSFont.Weight = .light
    private let rowIconWeightNotOverridden: NSFont.Weight = .light
    private lazy var rowIconOverridden: RowIcon? = rowIcon("deassert.overridden", color: .systemGreen, weight: rowIconWeightOverridden)
    private lazy var rowIconNotOverridden: RowIcon? = rowIcon("deassert.notoverridden", color: .systemRed, weight: rowIconWeightNotOverridden)
    private lazy var rowIconHeight: CGFloat =
        max(rowIconOverridden?.visible.height ?? 0, rowIconNotOverridden?.visible.height ?? 0)

    private func updateIcon() {
        let icon = enabled ? menuBarIconOn : menuBarIconOff
        statusItem?.button?.image = icon
        // Safety net: never leave the menu bar item invisible (and impossible to quit).
        statusItem?.button?.title = icon == nil ? "D" : ""
        toggleItem.title = enabled ? "Turn Off Deassert" : "Turn On Deassert"
    }

    // MARK: - Menu

    /// One line of the list: a process that is keeping the display on right now.
    private struct HolderEntry {
        let name: String
        let reason: String       // why it is holding the display on
        var app: String? = nil   // the app it belongs to, when that is known
    }

    /// Fills in the list each time the menu opens, with only what is keeping the display on right now.
    /// Two groups, in this order:
    ///   1. Deassert waits for it   (red icon)
    ///   2. overridden              (green icon)
    /// Clicking a row toggles the override and the menu stays open. The row's icon and text update
    /// right away, but the order only changes the next time the menu opens.
    private func rebuildHoldersSection(in menu: NSMenu, _ all: [Assertion]) {
        for row in holderRows { menu.removeItem(row) }
        holderRows.removeAll()
        rowViews.removeAll()

        // One entry per process (keyed by lowercase name), with each reason it gave.
        var names: [String: String] = [:]
        var apps: [String: String] = [:]
        var reasons: [String: [String]] = [:]
        for a in all where a.blocksDisplay && !hiddenFromList.contains(a.owner.lowercased()) {
            let key = a.owner.lowercased()
            names[key] = names[key] ?? a.owner
            if let app = a.app { apps[key] = apps[key] ?? app }
            let why = a.reason.isEmpty ? a.kind : a.reason
            if !(reasons[key] ?? []).contains(why) { reasons[key, default: []].append(why) }
        }
        let list = names.map { key, name in
            HolderEntry(name: name, reason: reasons[key, default: []].joined(separator: "\n"), app: apps[key])
        }
        entries = sortedEntries(list)

        // Each row shows the entry at its position. Nothing is added or removed while the menu is open.
        var index = menu.index(of: emptyNote) + 1
        for slot in entries.indices {
            // A plain menu item always closes the menu when clicked, so each row is a custom view.
            let view = HolderRowView(widestTitle: entries[slot].name)
            view.iconBoxHeight = rowIconHeight
            view.content = { [unowned self] in self.rowContent(slot: slot) }
            view.onClick = { [unowned self] in self.clickRow(slot: slot) }
            view.reload()

            let row = NSMenuItem()
            row.view = view
            menu.insertItem(row, at: index)
            holderRows.append(row)
            rowViews.append(view)
            index += 1
        }
        emptyNote.isHidden = !entries.isEmpty
    }

    /// Sorts into the two groups, then by name within each group.
    private func sortedEntries(_ list: [HolderEntry]) -> [HolderEntry] {
        func group(_ e: HolderEntry) -> Int { isOverridden(e.name, app: e.app) ? 1 : 0 }
        return list.sorted {
            let a = group($0), b = group($1)
            return a != b ? a < b : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// What a row shows right now. Called again after every click.
    private func rowContent(slot: Int) -> HolderRowView.Content {
        let entry = entries[slot]
        let overridden = isOverridden(entry.name, app: entry.app)
        let hint: String
        if overridden {
            hint = overrideAll ? "The display sleeps anyway. Click to allow it to keep the display on."
                               : "Overridden: the display sleeps anyway. Click to stop overriding."
        } else {
            hint = overrideAll ? "Allowed to keep the display on. Click to sleep the display anyway."
                               : "Keeping the display on. Click to sleep the display anyway."
        }
        return (title: entry.name, reason: entry.reason, hint: hint, overridden: overridden,
                dimmed: false, icon: overridden ? rowIconOverridden : rowIconNotOverridden)
    }

    private func clickRow(slot: Int) {
        toggleOverride(entries[slot])
        // New icon and text; the row stays where it is until the menu reopens. All rows are refreshed,
        // because allowing an app also changes any other row that belongs to the same app.
        for view in rowViews { view.reload() }
        settingsWindow?.refresh()   // if Settings is open, its list changes right away too
    }

    func menuWillOpen(_ menu: NSMenu) {
        lastSystemLimitCheck = .distantPast   // so the next check uses your current sleep settings

        rebuildHoldersSection(in: menu, currentAssertions())
    }

    func menuDidClose(_ menu: NSMenu) { MenuTooltip.shared.hide() }

    @objc private func toggleEnabled() { enabled.toggle() }

    @objc private func showSettings() {
        activateApp()
        settings.show()
    }

    /// Menu bar apps aren't the active app, so bring this one forward or the window opens behind others.
    private func activateApp() {
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Clicking a row adds it to (or removes it from) the overrides, or with "deassert everything" on,
    /// to (or from) the allowed list. The allowed list is by app, so allowing one of Chrome's helpers allows Chrome.
    private func toggleOverride(_ entry: HolderEntry) {
        let owner = entry.name
        if overrideAll {
            var allowed = respectedProcesses
            let before = allowed.count
            allowed.removeAll { name in
                name.caseInsensitiveCompare(owner) == .orderedSame
                    || (entry.app.map { name.caseInsensitiveCompare($0) == .orderedSame } ?? false)
            }
            if allowed.count == before { allowed.append(entry.app ?? owner) }
            respectedProcesses = allowed
            return
        }
        var list = overriddenProcesses
        if let i = list.firstIndex(where: { $0.caseInsensitiveCompare(owner) == .orderedSame }) {
            list.remove(at: i)
        } else {
            list.append(owner)
        }
        overriddenProcesses = list
    }

}

/// One row in the list. It's a custom view because a plain menu item closes the menu as soon
/// as it's clicked, while a view can handle the click itself.
final class HolderRowView: NSView {
    private static let font = NSFont.menuFont(ofSize: 0)
    private static let rowHeight: CGFloat = 22
    private static let textInset: CGFloat = 30   // where the text starts; nudge to line up with the items above
    private static let dimmedAlpha: CGFloat = 0.38   // how visible a greyed-out row is (lower = fainter)
    private static let iconLeft: CGFloat = 8         // where the icon's drawing starts
    private static let iconMaxWidth: CGFloat = 18    // the widest the icon's drawing can be
    private static let traceDuration: TimeInterval = 0.5   // how long the icon takes to draw in, in seconds

    typealias Content = (title: String, reason: String, hint: String,
                         overridden: Bool, dimmed: Bool, icon: RowIcon?)

    /// Returns the row's current state: the name shown, why it is holding the display on, what
    /// clicking will do, whether it's overridden (green icon, otherwise red), whether to dim it
    /// (it isn't holding the display on right now) and the icon. Called again after every click.
    var content: () -> Content = { ("", "", "", false, false, nil) }
    var onClick: (() -> Void)?

    /// The height of the tallest icon's drawing. Icons are lined up by their top edge inside a box this tall,
    /// so a short one (the flat line) sits level with the top of a tall one (the wave) instead of
    /// being centered next to it. The box itself is centered on the middle of the text.
    var iconBoxHeight: CGFloat = 0

    private var title = "" { didSet { needsDisplay = true } }
    private var reason = ""
    private var hint = ""
    private var overridden = false { didSet { needsDisplay = true } }
    private var icon: RowIcon?

    // The animation when the icon changes: a front sweeps across the icon, from left to right when the item
    // becomes overridden and from right to left when it stops being. See draw(_:).
    private var hasLoaded = false
    private var previousIcon: RowIcon?
    private var traceStart: Date?
    private var traceLeftToRight = true
    private var traceTimer: Timer?

    private var dimmed = false { didSet { needsDisplay = true } }
    private var hovered = false

    /// `widestTitle` is the name this row starts out with. Every name starts in some row, so the
    /// menu is wide enough for the longest one and doesn't change size when the rows regroup.
    init(widestTitle: String) {
        let textWidth = (widestTitle as NSString).size(withAttributes: [.font: Self.font]).width
        super.init(frame: NSRect(x: 0, y: 0,
                                 width: ceil(textWidth) + Self.textInset + 16,
                                 height: Self.rowHeight))
        autoresizingMask = [.width]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func reload() {
        let c = content()
        // The icon is animated when the item becomes overridden (green) or stops being overridden
        // (red), but not the first time the row is filled in.
        let changed = hasLoaded && c.overridden != overridden
        let old = icon
        hasLoaded = true
        title = c.title
        reason = c.reason
        hint = c.hint
        overridden = c.overridden
        dimmed = c.dimmed
        icon = c.icon
        needsDisplay = true
        if changed, let old, let new = c.icon {
            startIconChange(from: old, to: new, leftToRight: c.overridden)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let lit = onClick != nil && hovered
        if lit {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        let color: NSColor = lit ? .selectedMenuItemTextColor
            : (dimmed ? NSColor.labelColor.withAlphaComponent(Self.dimmedAlpha) : .labelColor)
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let text = title as NSString
        let height = text.size(withAttributes: attributes).height
        let textY = (bounds.height - height) / 2
        text.draw(in: NSRect(x: Self.textInset, y: textY,
                             width: bounds.width - Self.textInset - 12, height: height),
                  withAttributes: attributes)

        // The icon is already green or red, and keeps its color when the row is highlighted. It's
        // centered on the middle of the text: halfway between the middle of the capital letters and
        // the middle of the lowercase ones, measured up from the baseline.
        if let icon {
            let centerY = iconCenterY
            if let progress = traceProgress, let old = previousIcon {
                // A front sweeps across: from left to right when the item becomes overridden, from
                // right to left when it stops being. Behind the front is the green line, drawn along
                // its own path up to the front. Ahead of it is the red line, which is erased as the
                // front passes (or drawn back in, from its right end, as the front returns).
                let wave = traceLeftToRight ? icon : old
                let line = traceLeftToRight ? old : icon
                let drawn = traceLeftToRight ? progress : 1 - progress   // how much of the green line shows
                let front = frontX(of: wave, fraction: drawn, centerY: centerY)
                let lineXs = viewCenterline(of: line, in: iconRect(for: line, centerY: centerY)).map(\.x)
                if let first = lineXs.first, let last = lineXs.last, last > first {
                    let ahead = min(1, max(0, (last - front) / (last - first)))   // the part of the red line right of the front
                    drawIcon(line, centerY: centerY, trace: (ahead, false))
                }
                drawIcon(wave, centerY: centerY, trace: (drawn, true))
            } else {
                drawIcon(icon, centerY: centerY)
            }
        }
    }

    /// Draws the icon in the left margin (fainter when the row is dimmed). With `trace`, only the
    /// part of the line up to that fraction (0 to 1) of its length is shown, counting from the left
    /// end or from the right end. It's placed by the part of the image that has something drawn in it, not by
    /// the whole image, which has empty space around the drawing: the drawing starts at iconLeft,
    /// and its top edge is at the top of the icon box. It's shrunk only if it's wider than the
    /// room for it.
    private func drawIcon(_ icon: RowIcon, centerY: CGFloat,
                          trace: (progress: CGFloat, leftToRight: Bool)? = nil) {
        let rect = iconRect(for: icon, centerY: centerY)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if let trace {
            // Only what lies under a thick stroke along the first part of the line is shown.
            guard let reveal = tracePath(for: icon, in: rect, progress: trace.progress, leftToRight: trace.leftToRight),
                  let context = NSGraphicsContext.current?.cgContext else { return }
            context.addPath(reveal.path)
            context.setLineWidth(reveal.width)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.replacePathWithStrokedPath()
            context.clip()
        }
        icon.image.draw(in: rect, from: .zero, operation: .sourceOver,
                        fraction: dimmed ? Self.dimmedAlpha : 1)
    }

    /// The icon's line from its left end to its right end, in the row's coordinates, when the
    /// icon's image is drawn in `rect`.
    private func viewCenterline(of icon: RowIcon, in rect: NSRect) -> [CGPoint] {
        let scale = rect.width / icon.image.size.width
        return icon.centerline.map { CGPoint(x: rect.minX + $0.x * scale, y: rect.minY + $0.y * scale) }
    }

    /// Where, left to right, the first `fraction` (0 to 1) of the icon's line ends.
    private func frontX(of icon: RowIcon, fraction: CGFloat, centerY: CGFloat) -> CGFloat {
        let points = viewCenterline(of: icon, in: iconRect(for: icon, centerY: centerY))
        guard points.count > 1 else { return points.first?.x ?? 0 }
        let lengths = (1..<points.count).map { hypot(points[$0].x - points[$0 - 1].x, points[$0].y - points[$0 - 1].y) }
        var remaining = lengths.reduce(0, +) * min(1, max(0, fraction))
        for i in 1..<points.count {
            if remaining <= lengths[i - 1] {
                let f = lengths[i - 1] > 0 ? remaining / lengths[i - 1] : 0
                return points[i - 1].x + (points[i].x - points[i - 1].x) * f
            }
            remaining -= lengths[i - 1]
        }
        return points[points.count - 1].x
    }

    /// The first `progress` (0 to 1) of the icon's line, as a path in the row's coordinates, and how
    /// wide a stroke along it has to be to cover the whole icon. Nil when nothing shows yet.
    private func tracePath(for icon: RowIcon, in rect: NSRect, progress: CGFloat,
                           leftToRight: Bool) -> (path: CGPath, width: CGFloat)? {
        let scale = rect.width / icon.image.size.width
        var points = viewCenterline(of: icon, in: rect)
        if !leftToRight { points.reverse() }
        guard points.count > 1 else { return nil }
        let lengths = (1..<points.count).map { hypot(points[$0].x - points[$0 - 1].x, points[$0].y - points[$0 - 1].y) }
        var remaining = lengths.reduce(0, +) * min(1, progress)
        guard remaining > 0 else { return nil }
        let path = CGMutablePath()
        path.move(to: points[0])
        for i in 1..<points.count {
            if remaining >= lengths[i - 1] {
                path.addLine(to: points[i])
                remaining -= lengths[i - 1]
            } else {
                let f = remaining / lengths[i - 1]
                path.addLine(to: CGPoint(x: points[i - 1].x + (points[i].x - points[i - 1].x) * f,
                                         y: points[i - 1].y + (points[i].y - points[i - 1].y) * f))
                break
            }
        }
        return (path, icon.traceHalfWidth * 2 * scale)
    }

    /// Where the middle of the text is, measured up from the bottom of the row: halfway between the
    /// middle of the capital letters and the middle of the lowercase ones.
    private var iconCenterY: CGFloat {
        let height = (title as NSString).size(withAttributes: [.font: Self.font]).height
        let baseline = (bounds.height - height) / 2 - Self.font.descender
        return baseline + (Self.font.capHeight + Self.font.xHeight) / 4
    }

    /// The rectangle the icon's whole image is drawn in, so that its drawing starts at iconLeft and
    /// its top edge is at the top of the icon box.
    private func iconRect(for icon: RowIcon, centerY: CGFloat) -> NSRect {
        let drawn = icon.visible
        let scale = min(1, Self.iconMaxWidth / drawn.width)
        let boxHeight = max(iconBoxHeight, drawn.height * scale)
        // The top edge lands on a whole screen pixel, otherwise a thin flat line is smeared across
        // two pixel rows and looks thinner and lighter than it is.
        let pixel = window?.backingScaleFactor ?? 2
        let top = ((centerY + boxHeight / 2) * pixel).rounded() / pixel
        let size = icon.image.size
        return NSRect(x: Self.iconLeft - drawn.minX * scale, y: top - drawn.maxY * scale,
                      width: size.width * scale, height: size.height * scale)
    }

    // MARK: Icon animation

    /// Starts drawing the new icon in along its own line while the old one fades out.
    private func startIconChange(from old: RowIcon, to new: RowIcon, leftToRight: Bool) {
        // Respect the "Reduce motion" accessibility setting.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        startTrace(from: old, leftToRight: leftToRight)
    }

    /// How far along the trace is, from 0 to 1 (it starts fast and slows down), or nil when there isn't one.
    private var traceProgress: CGFloat? {
        guard let start = traceStart else { return nil }
        let t = min(1, Date().timeIntervalSince(start) / Self.traceDuration)
        return t >= 1 ? nil : CGFloat(1 - pow(1 - t, 3))
    }

    private func startTrace(from old: RowIcon, leftToRight: Bool) {
        previousIcon = old
        traceLeftToRight = leftToRight
        traceStart = Date()
        traceTimer?.invalidate()
        // .common, so it keeps running while the menu is open.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.traceProgress == nil { self.endTrace() }
            self.needsDisplay = true
        }
        RunLoop.main.add(timer, forMode: .common)
        traceTimer = timer
    }

    private func endTrace() {
        traceTimer?.invalidate()
        traceTimer = nil
        traceStart = nil
        previousIcon = nil
    }

    /// Shows the tooltip in a box right next to this row, on the side of the menu.
    private func showTooltip() {
        guard let window else { return }
        let row = window.convertToScreen(convert(bounds, to: nil))
        let anchor = NSRect(x: window.frame.minX, y: row.minY, width: window.frame.width, height: row.height)
        MenuTooltip.shared.show(reason: reason, hint: hint, beside: anchor)
    }

    // The highlight is drawn by hand, because menus don't draw it for custom views.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
        showTooltip()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
        MenuTooltip.shared.hide()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            MenuTooltip.shared.hide()
            endTrace()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}   // handled on mouseUp, like a real menu item

    override func mouseUp(with event: NSEvent) {
        guard let onClick else { return }
        onClick()
        reload()        // refresh the row; the menu stays open
        showTooltip()   // the hint just changed, so show the new one
    }
}

/// Draws the tooltip text itself, so the box is always exactly as big as the text.
private final class TooltipTextView: NSView {
    var text = NSAttributedString() { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        text.draw(with: bounds, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }
}

/// A small tooltip window. Menus don't show the normal tooltips for rows that are custom views,
/// so the rows ask this to show theirs: after a short delay, in a box beside the menu.
final class MenuTooltip {
    static let shared = MenuTooltip()

    private let panel: NSPanel
    private let textView = TooltipTextView()
    private var timer: Timer?
    private let font = NSFont.menuFont(ofSize: 0)   // the same size as the rows
    private let maxTextWidth: CGFloat = 260   // the widest the tooltip text gets; longer text wraps
    private let reasonGap: CGFloat = 4   // extra space between the reason line and the hint below it
    private let minLastLineFill: CGFloat = 0.3   // a last line shorter than this much of the width counts as a stub
    // The hint is the reason's color, but fainter (1 = the same). It's a dynamic color, worked out each
    // time the text is drawn, so it follows light and dark mode. Calling withAlphaComponent on labelColor
    // when the tooltip is made would instead fix it to whichever mode was in effect at that moment,
    // which came out dark on the dark tooltip.
    private static let hintOpacity: CGFloat = 0.72
    private static let hintColor = NSColor(name: nil) { _ in
        NSColor.labelColor.withAlphaComponent(MenuTooltip.hintOpacity)
    }
    private let padding = NSSize(width: 8, height: 5)

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        // One level above menus, otherwise the tooltip would be hidden behind the menu.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1)

        let background = NSVisualEffectView()
        background.material = .toolTip
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 5
        background.layer?.masksToBounds = true
        background.addSubview(textView)
        panel.contentView = background
    }

    /// Shows the reason (and, in a lighter color, the hint on a second line) after a short delay.
    /// `anchor` is the row's rectangle in screen coordinates; the box goes to its right.
    func show(reason: String, hint: String, beside anchor: NSRect) {
        hide()
        let text = NSMutableAttributedString()
        if !reason.isEmpty {
            text.append(NSAttributedString(string: reason, attributes: [
                .font: font, .foregroundColor: NSColor.labelColor]))
        }
        if !hint.isEmpty {
            let style = NSMutableParagraphStyle()
            if text.length > 0 {
                // The line break gets the same font as the text. With no font it's measured in a
                // default (bigger) one, which added uneven space under the reason line.
                text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                // Extra space between the reason and the hint, so the reason stands apart and the
                // hint's own lines stay closer together.
                style.paragraphSpacingBefore = reasonGap
            }
            text.append(NSAttributedString(string: hint, attributes: [
                .font: font, .foregroundColor: Self.hintColor,
                .paragraphStyle: style]))
        }
        guard text.length > 0 else { return }

        let t = Timer(timeInterval: 0.6, repeats: false) { [weak self] _ in
            self?.display(text, beside: anchor)
        }
        RunLoop.main.add(t, forMode: .common)   // .common, so it also fires while a menu is open
        timer = t
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
    }

    private let layoutOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]

    private func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        text.boundingRect(with: NSSize(width: width, height: 10_000), options: layoutOptions, context: nil).height
    }

    /// The tooltip is only as wide as its text needs, up to maxTextWidth. Text wraps to fill that
    /// width, except when that would leave a stub of a word or two alone on the last line. In that
    /// case the paragraph is wrapped narrower instead, at the narrowest width that still fits in the
    /// same number of lines (like CSS "text-wrap: balance"), so the lines come out about equally
    /// long. Each paragraph wraps at its own width inside the box, and the box is as wide as the
    /// widest line, so there's no empty space on the right. Returns the text with that applied and
    /// the width of the text area.
    private func balanced(_ text: NSAttributedString) -> (text: NSAttributedString, width: CGFloat) {
        var paragraphs: [(range: NSRange, wrapWidth: CGFloat)] = []
        var widest: CGFloat = 0
        var start = 0
        for paragraph in text.string.components(separatedBy: "\n") {
            let range = NSRange(location: start, length: (paragraph as NSString).length)
            start += range.length + 1
            guard range.length > 0 else { continue }

            // Measured without the paragraph style, whose extra space above would skew the line count.
            let plain = NSMutableAttributedString(attributedString: text.attributedSubstring(from: range))
            plain.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: plain.length))
            let oneLine = height(of: plain, width: 100_000)
            let target = height(of: plain, width: maxTextWidth)
            let lines = max(1, Int((target / oneLine).rounded()))

            var wrapWidth = maxTextWidth
            if lines > 1 {
                var low: CGFloat = 20, high = maxTextWidth   // narrowest width that keeps the same line count
                for _ in 0..<12 {
                    let middle = (low + high) / 2
                    if height(of: plain, width: middle) <= target + 0.5 { high = middle } else { low = middle }
                }
                // About how full the last line is when the text wraps at the full width.
                let lastLineFill = CGFloat(lines) * high / maxTextWidth - CGFloat(lines - 1)
                if lastLineFill < minLastLineFill { wrapWidth = high + 1 }   // +1: room for rounding
            }
            let used = plain.boundingRect(with: NSSize(width: wrapWidth, height: 10_000),
                                          options: layoutOptions, context: nil).width
            widest = max(widest, ceil(used))
            paragraphs.append((range, wrapWidth))
        }
        let boxWidth = (widest > 0 ? widest : maxTextWidth) + 2

        // A negative tail indent pulls a paragraph's right edge in from the edge of the box.
        let result = NSMutableAttributedString(attributedString: text)
        for (range, wrapWidth) in paragraphs {
            let existing = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            style.tailIndent = min(0, wrapWidth - boxWidth)
            result.addAttribute(.paragraphStyle, value: style, range: range)
        }
        return (result, boxWidth)
    }

    private func display(_ original: NSAttributedString, beside anchor: NSRect) {
        let (text, textWidth) = balanced(original)
        let box = text.boundingRect(with: NSSize(width: textWidth, height: 10_000),
                                    options: layoutOptions, context: nil)
        let textSize = NSSize(width: textWidth, height: ceil(box.height) + 2)
        let size = NSSize(width: textSize.width + padding.width * 2,
                          height: textSize.height + padding.height * 2)

        textView.text = text
        textView.frame = NSRect(origin: NSPoint(x: padding.width, y: padding.height), size: textSize)

        // To the right of the menu, level with the row. If there's no room on that side of the
        // screen, it goes to the left of the menu instead.
        var origin = NSPoint(x: anchor.maxX + 4, y: anchor.midY - size.height / 2)
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            if origin.x + size.width > visible.maxX { origin.x = anchor.minX - 4 - size.width }
            origin.x = max(origin.x, visible.minX)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        panel.orderFrontRegardless()
    }
}

/// An icon for a list row, plus where its drawing is inside its image and where its line runs.
/// Symbol images have empty space around the drawing (wide side margins, mostly), which would
/// throw off where the icon lines up, so this works out which part of the image actually has
/// something drawn in it, how thick the line is, and where the stepped icon drops.
struct RowIcon {
    let image: NSImage
    /// The part of the image that has something drawn in it, in points from the image's bottom left.
    let visible: NSRect
    /// How thick the line is, in points.
    let thickness: CGFloat
    /// Where the stepped icon drops, in points from the image's left edge.
    let dropX: CGFloat

    init(_ image: NSImage) {
        self.image = image
        let measured = RowIcon.measure(image)
        visible = measured.visible
        thickness = max(0.5, measured.thickness)
        dropX = measured.dropX
    }

    /// Whether this is the stepped icon (a drop between two bars) and not the flat line.
    private var isStepped: Bool { visible.height > thickness * 2.5 }

    /// The middle of the icon's line from its left end to its right end, in points from the image's
    /// bottom left: along the upper bar, down the drop and along the lower bar, or straight across.
    var centerline: [CGPoint] {
        let half = thickness / 2
        let left = visible.minX + half, right = visible.maxX - half
        guard isStepped else {
            return [CGPoint(x: left, y: visible.midY), CGPoint(x: right, y: visible.midY)]
        }
        let upper = visible.maxY - half, lower = visible.minY + half
        return [CGPoint(x: left, y: upper), CGPoint(x: dropX, y: upper),
                CGPoint(x: dropX, y: lower), CGPoint(x: right, y: lower)]
    }

    /// Half the width of a stroke along `centerline` that covers the whole line, including the
    /// rounded bends, which cut the corners of the straight path, but never reaches the other bar.
    var traceHalfWidth: CGFloat {
        let bend = isStepped ? 0.25 * (visible.height - thickness) : 0
        return thickness / 2 + 0.45 * bend + 0.75
    }

    private static func measure(_ image: NSImage) -> (visible: NSRect, thickness: CGFloat, dropX: CGFloat) {
        let whole = NSRect(origin: .zero, size: image.size)
        let fallback = (visible: whole, thickness: max(1, whole.height / 2), dropX: whole.midX)
        let density: CGFloat = 4   // measured at 4 pixels per point
        let wide = Int(ceil(image.size.width * density)), high = Int(ceil(image.size.height * density))
        guard wide > 0, high > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return fallback }
        rep.size = image.size   // so a point is `density` pixels
        guard let context = NSGraphicsContext(bitmapImageRep: rep), let pixels = rep.bitmapData else { return fallback }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: whole)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        // Row 0 is the top row.
        let bytesPerRow = rep.bytesPerRow
        func opaque(_ x: Int, _ y: Int) -> Bool { pixels[y * bytesPerRow + x * 4 + 3] > 32 }

        // The rows and columns that have anything visible in them.
        var minX = wide, maxX = -1, minY = high, maxY = -1
        for y in 0..<high {
            for x in 0..<wide where opaque(x, y) {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return fallback }
        let visible = NSRect(x: CGFloat(minX) / density, y: CGFloat(high - 1 - maxY) / density,
                             width: CGFloat(maxX - minX + 1) / density, height: CGFloat(maxY - minY + 1) / density)

        // How thick the line is: how tall the drawing is in a column a little way in from its left end.
        let probe = min(maxX, minX + max(1, (maxX - minX) * 12 / 100))
        var top = high, bottom = -1
        for y in 0..<high where opaque(probe, y) { top = min(top, y); bottom = max(bottom, y) }
        let thickness = bottom >= top ? CGFloat(bottom - top + 1) / density : fallback.thickness

        // Where the drop is: the middle of the drawing on the middle row (for the flat line, that's
        // the middle of the line, which isn't used).
        let middle = (minY + maxY) / 2
        var first = wide, last = -1
        for x in 0..<wide where opaque(x, middle) { first = min(first, x); last = max(last, x) }
        let dropX = last >= first ? CGFloat(first + last + 1) / 2 / density : fallback.dropX

        return (visible, thickness, dropX)
    }
}


/// A rounded box with a thin outline, like the lists in System Settings (Login Items, for example).
final class RoundedListBox: NSView {
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Colors are set here so they follow light and dark mode.
    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}

/// The Preferences window, with a General and an About tab. General has the Launch at login and "deassert
/// everything by default" switches and the list of apps that are still allowed to keep the display on,
/// styled like System Settings (rounded boxes, a switch on the right of each option).
/// The window grows as apps are added, up to a limit, and then the list scrolls.
final class SettingsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowHeight: CGFloat = 36
    private static let iconSize: CGFloat = 24
    private static let barHeight: CGFloat = 28
    private static let pathsKey = "allowedAppPaths"   // where each added app lives, for its icon

    private static let minRows = 8       // the list is always at least this tall
    private static let maxRows = 15      // and grows to this many rows (less on a small screen), then scrolls
    private static let margin: CGFloat = 20
    private static let listWidth: CGFloat = 400
    private static let topSpace: CGFloat = 264   // from the top of the window down to the top of the list (General tab)
    private static let aboutHeight: CGFloat = 328   // how tall the window is on the About tab
    /// The line under the name on the About tab.
    private static let tagline = "Have your Mac sleep when you expect it to."

    private let window: NSWindow
    private let tabBar = TabBarView()
    private let aboutIcon = NSImageView()
    private var generalViews: [NSView] = []   // what the General tab shows
    private var aboutViews: [NSView] = []     // what the About tab shows
    private let launchSwitch = NSSwitch()
    private let overrideAllSwitch = NSSwitch()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let listBox = RoundedListBox(frame: .zero)
    private let addButton = NSButton()
    private let removeButton = NSButton()
    private let emptyNote = NSTextField(labelWithString: "No apps added yet")
    private var pinned: [(view: NSView, fromTop: CGFloat)] = []   // views that stay put relative to the top edge

    private let getOverrideAll: () -> Bool
    private let setOverrideAll: (Bool) -> Void
    private let getAllowed: () -> [String]
    private let setAllowed: ([String]) -> Void
    private var allowed: [String] = []

    init(getOverrideAll: @escaping () -> Bool, setOverrideAll: @escaping (Bool) -> Void,
         getAllowed: @escaping () -> [String], setAllowed: @escaping ([String]) -> Void) {
        self.getOverrideAll = getOverrideAll
        self.setOverrideAll = setOverrideAll
        self.getAllowed = getAllowed
        self.setAllowed = setAllowed
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 488),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        build()
    }

    /// Brings the window forward with the current settings.
    func show() {
        overrideAllSwitch.state = getOverrideAll() ? .on : .off
        refreshLaunchState()
        allowed = getAllowed().sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        reloadList()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    /// Updates the list while the window is open, after it was changed from the menu.
    func refresh() {
        guard window.isVisible else { return }
        allowed = getAllowed().sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        reloadList()
        window.displayIfNeeded()   // redraw now, even though the menu is still open
    }

    private func build() {
        window.title = "Deassert Preferences"
        window.isReleasedWhenClosed = false
        guard let content = window.contentView else { return }
        let width = Self.listWidth

        // The options: a rounded box with a switch on the right of each row, like System Settings.
        launchSwitch.target = self
        launchSwitch.action = #selector(launchAtLoginChanged)
        overrideAllSwitch.target = self
        overrideAllSwitch.action = #selector(overrideAllChanged)

        let optionsCard = RoundedListBox(frame: NSRect(x: Self.margin, y: 0, width: width, height: 81))
        func addOption(_ title: String, _ toggle: NSSwitch, y: CGFloat) {   // each row is 40 tall
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            label.frame = NSRect(x: 14, y: y + 11.5, width: width - 14 - 70, height: 17)
            toggle.sizeToFit()
            toggle.frame.origin = NSPoint(x: width - 14 - toggle.frame.width, y: y + (40 - toggle.frame.height) / 2)
            optionsCard.addSubview(label)
            optionsCard.addSubview(toggle)
        }
        addOption("Launch at login", launchSwitch, y: 41)
        addOption("Deassert everything by default", overrideAllSwitch, y: 0)
        let optionsDivider = NSBox(frame: NSRect(x: 14, y: 40, width: width - 14, height: 1))
        optionsDivider.boxType = .separator
        optionsCard.addSubview(optionsDivider)

        let explanation = NSTextField(wrappingLabelWithString:
            "The display goes to sleep even while something is asking to keep it on, such as a video or a call.")
        explanation.font = .systemFont(ofSize: 11)
        explanation.textColor = .secondaryLabelColor
        explanation.frame = NSRect(x: Self.margin, y: 0, width: width, height: 32)

        let listTitle = NSTextField(labelWithString: "Allowed to keep the display on")
        listTitle.font = .boldSystemFont(ofSize: 13)
        listTitle.frame = NSRect(x: Self.margin, y: 0, width: width, height: 17)

        let listNote = NSTextField(wrappingLabelWithString:
            "These apps can still keep the display on. You can also click an item in the menu to add it.")
        listNote.font = .systemFont(ofSize: 11)
        listNote.textColor = .secondaryLabelColor
        listNote.frame = NSRect(x: Self.margin, y: 0, width: width, height: 30)

        // The tabs, in a glass capsule. Then the About tab: the app's icon, its name, version, a line about
        // it and the copyright.
        tabBar.titles = ["General", "About"]
        tabBar.onSelect = { [weak self] _ in self?.showSelectedTab() }
        let tabsHolder = makeTabHolder(for: tabBar)

        aboutIcon.image = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage
        aboutIcon.imageScaling = .scaleProportionallyUpOrDown
        aboutIcon.frame = NSRect(x: (440 - 96) / 2, y: 0, width: 96, height: 96)

        func centered(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor, height: CGFloat) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: size, weight: weight)
            label.textColor = color
            label.alignment = .center
            label.frame = NSRect(x: Self.margin, y: 0, width: width, height: height)
            return label
        }
        let info = Bundle.main.infoDictionary
        let appName = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? "Deassert"
        let nameLabel = centered(appName, size: 20, weight: .semibold, height: 24)
        let versionLabel = centered(Self.versionText(), size: 11, color: .secondaryLabelColor, height: 16)
        let taglineLabel = centered(Self.tagline, size: 13, height: 34)
        let copyrightLabel = centered((info?["NSHumanReadableCopyright"] as? String) ?? "",
                                      size: 11, color: .tertiaryLabelColor, height: 14)

        // How far each one sits below the top edge of the window (the y of its bottom edge is height - this).
        pinned = [(tabsHolder, 52),
                  (optionsCard, 149), (explanation, 189), (listTitle, 224), (listNote, 256),
                  (aboutIcon, 172), (nameLabel, 208), (versionLabel, 228), (taglineLabel, 274), (copyrightLabel, 298)]
        generalViews = [optionsCard, explanation, listTitle, listNote, listBox]
        aboutViews = [aboutIcon, nameLabel, versionLabel, taglineLabel, copyrightLabel]

        // The list: a rounded box with the rows on top and a bar with + and - at the bottom.
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        column.width = width
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .fullWidth
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        listBox.addSubview(scroll)

        emptyNote.font = .systemFont(ofSize: 13)
        emptyNote.textColor = .tertiaryLabelColor
        emptyNote.alignment = .center
        listBox.addSubview(emptyNote)

        let line = NSBox(frame: NSRect(x: 0, y: Self.barHeight, width: width, height: 1))
        line.boxType = .separator
        listBox.addSubview(line)

        configure(addButton, symbol: "plus", label: "Add an app", action: #selector(addApps), x: 0)
        configure(removeButton, symbol: "minus", label: "Remove the selected apps", action: #selector(removeSelected), x: 35)
        removeButton.isEnabled = false
        let divider = NSBox(frame: NSRect(x: 34, y: 7, width: 1, height: Self.barHeight - 14))
        divider.boxType = .separator
        listBox.addSubview(addButton)
        listBox.addSubview(divider)
        listBox.addSubview(removeButton)

        content.addSubview(tabsHolder)
        for view in generalViews + aboutViews { content.addSubview(view) }
        showSelectedTab()
    }

    /// Sizes the window and the list for the number of apps: the list shows all of them, but never
    /// fewer than minRows or more than maxRows rows (or what fits on the screen). The window's top edge stays put.
    private func layoutContent() {
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let fits = Int(((screen?.height ?? 800) - Self.topSpace - Self.margin - Self.barHeight - 1 - 40) / Self.rowHeight)
        let cap = max(4, min(Self.maxRows, fits))
        let rows = min(max(allowed.count, Self.minRows), cap)
        let listHeight = CGFloat(rows) * Self.rowHeight + Self.barHeight + 1
        let general = tabBar.selected == 0
        let height = general ? Self.topSpace + listHeight + Self.margin : Self.aboutHeight

        let old = window.frame
        let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 440, height: height)).size
        var frame = NSRect(x: old.minX, y: old.maxY - size.height, width: size.width, height: size.height)
        if let screen, frame.minY < screen.minY { frame.origin.y = screen.minY }   // don't run off the bottom
        window.setFrame(frame, display: true)

        for (view, fromTop) in pinned { view.frame.origin.y = height - fromTop }
        listBox.frame = NSRect(x: Self.margin, y: Self.margin, width: Self.listWidth, height: listHeight)
        let scrollHeight = listHeight - Self.barHeight - 1
        scroll.frame = NSRect(x: 0, y: Self.barHeight + 1, width: Self.listWidth, height: scrollHeight)
        emptyNote.frame = NSRect(x: 0, y: Self.barHeight + 1 + (scrollHeight - 17) / 2, width: Self.listWidth, height: 17)
    }

    /// A flat + or - button for the bar under the list.
    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector, x: CGFloat) {
        button.frame = NSRect(x: x, y: 0, width: 34, height: Self.barHeight)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.toolTip = label
        button.target = self
        button.action = action
    }

    private func reloadList() {
        layoutContent()
        table.reloadData()
        emptyNote.isHidden = !allowed.isEmpty
        removeButton.isEnabled = !table.selectedRowIndexes.isEmpty
    }

    @objc private func overrideAllChanged() {
        setOverrideAll(overrideAllSwitch.state == .on)
    }

    /// The capsule behind the tabs: Liquid Glass where the system has it, a blurred capsule before that.
    private func makeTabHolder(for bar: NSView) -> NSView {
        let frame = NSRect(x: (440 - 200) / 2, y: 0, width: 200, height: 32)
        bar.frame = NSRect(origin: .zero, size: frame.size)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.cornerRadius = frame.height / 2
            glass.contentView = bar
            return glass
        }
        let blur = NSVisualEffectView(frame: frame)
        blur.material = .popover
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = frame.height / 2
        blur.layer?.masksToBounds = true
        blur.addSubview(bar)
        return blur
    }

    /// Shows the General or the About tab and sizes the window for it.
    private func showSelectedTab() {
        let general = tabBar.selected == 0
        for view in generalViews { view.isHidden = !general }
        for view in aboutViews { view.isHidden = general }
        layoutContent()
    }

    /// "Version 1.0 (1)", from the app's Info.plist (the build number is left out if there isn't one).
    private static func versionText() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        if version.isEmpty { return "" }
        return build.isEmpty ? "Version \(version)" : "Version \(version) (\(build))"
    }

    /// Shows whether Deassert opens at login. It stays off while it waits for approval in System Settings.
    private func refreshLaunchState() {
        launchSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func launchAtLoginChanged() {
        let service = SMAppService.mainApp
        do {
            // Goes by what it is now, not by what the click did to the switch: clicking again while it waits for approval asks again.
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
                // The user may have to allow it once under System Settings > General > Login Items.
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
        }
        refreshLaunchState()
    }

    @objc private func addApps() {
        let panel = NSOpenPanel()
        panel.message = "Choose the apps that may keep the display on"
        panel.prompt = "Add"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .OK else { return }
            var list = self.allowed
            var paths = self.savedPaths()
            for url in panel.urls {
                let name = url.deletingPathExtension().lastPathComponent
                paths[name.lowercased()] = url.path
                if !list.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { list.append(name) }
            }
            UserDefaults.standard.set(paths, forKey: Self.pathsKey)
            self.allowed = list.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            self.setAllowed(self.allowed)
            self.reloadList()
        }
    }

    @objc private func removeSelected() {
        let rows = table.selectedRowIndexes
        guard !rows.isEmpty else { return }
        var paths = savedPaths()
        for row in rows { paths[allowed[row].lowercased()] = nil }
        UserDefaults.standard.set(paths, forKey: Self.pathsKey)
        allowed = allowed.enumerated().filter { !rows.contains($0.offset) }.map { $0.element }
        setAllowed(allowed)
        reloadList()
    }

    // MARK: - Icons

    private func savedPaths() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.pathsKey) as? [String: String] ?? [:]
    }

    /// Where the app with this name lives: where it was added from, an app that is running now, or
    /// the usual Applications folders. Nil if it can't be found (it may be a process, not an app).
    private func appPath(named name: String) -> String? {
        let fm = FileManager.default
        if let path = savedPaths()[name.lowercased()], fm.fileExists(atPath: path) { return path }
        if let url = NSWorkspace.shared.runningApplications
            .first(where: { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame })?.bundleURL {
            return url.path
        }
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications",
                       "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        return folders.map { "\($0)/\(name).app" }.first { fm.fileExists(atPath: $0) }
    }

    private func icon(for name: String) -> NSImage {
        let base = appPath(named: name).map { NSWorkspace.shared.icon(forFile: $0) }
            ?? NSWorkspace.shared.icon(for: .application)
        let image = (base.copy() as? NSImage) ?? base
        image.size = NSSize(width: Self.iconSize, height: Self.iconSize)
        return image
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { allowed.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("appCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? makeCell(id)
        cell.textField?.stringValue = allowed[row]
        cell.imageView?.image = icon(for: allowed[row])
        return cell
    }

    /// One row: the app's icon and its name.
    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let size = Self.iconSize
        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: Self.listWidth, height: Self.rowHeight))
        cell.identifier = id

        let imageView = NSImageView(frame: NSRect(x: 14, y: (Self.rowHeight - size) / 2, width: size, height: size))
        imageView.imageScaling = .scaleProportionallyUpOrDown

        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        let labelX = 14 + size + 10
        label.frame = NSRect(x: labelX, y: (Self.rowHeight - 17) / 2, width: Self.listWidth - labelX - 14, height: 17)
        label.autoresizingMask = [.width]

        cell.addSubview(imageView)
        cell.addSubview(label)
        cell.imageView = imageView
        cell.textField = label
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton.isEnabled = !table.selectedRowIndexes.isEmpty
    }
}



/// The two tabs at the top of the Preferences window: the names side by side, with a lighter pill behind
/// the selected one. It sits inside a glass capsule.
final class TabBarView: NSView {
    var titles: [String] = [] { didSet { needsDisplay = true } }
    var selected = 0 { didSet { needsDisplay = true } }
    var onSelect: ((Int) -> Void)?

    private static let inset: CGFloat = 3   // space between the capsule's edge and the pill

    override func draw(_ dirtyRect: NSRect) {
        guard !titles.isEmpty else { return }
        let inset = Self.inset
        let segment = (bounds.width - 2 * inset) / CGFloat(titles.count)

        let pill = NSRect(x: inset + CGFloat(selected) * segment, y: inset,
                          width: segment, height: bounds.height - 2 * inset)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        for (i, title) in titles.enumerated() {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: i == selected ? .semibold : .regular),
                .foregroundColor: i == selected ? NSColor.labelColor : NSColor.secondaryLabelColor]
            let size = (title as NSString).size(withAttributes: attributes)
            (title as NSString).draw(at: NSPoint(x: inset + CGFloat(i) * segment + (segment - size.width) / 2,
                                                 y: (bounds.height - size.height) / 2),
                                     withAttributes: attributes)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}   // so the click reaches mouseUp

    override func mouseUp(with event: NSEvent) {
        guard !titles.isEmpty else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let index = min(titles.count - 1, max(0, Int(x / (bounds.width / CGFloat(titles.count)))))
        if index != selected {
            selected = index
            onSelect?(index)
        }
    }
}
