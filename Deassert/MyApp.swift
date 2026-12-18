import Cocoa
import IOKit.pwr_mgt
import ServiceManagement
import Sparkle
import UniformTypeIdentifiers

/// Colors used in more than one place.
enum Theme {
    /// The green of the "overridden" icons in the menu and of the switches in Preferences.
    static let green = NSColor.systemGreen

    /// Composites a translucent color over an opaque base color in sRGB.
    private static func composite(_ top: NSColor, over bottom: NSColor) -> NSColor {
        let base = bottom.usingColorSpace(.sRGB) ?? bottom
        let fill = top.usingColorSpace(.sRGB) ?? top
        let alpha = fill.alphaComponent
        guard alpha < 1 else { return fill }
        return NSColor(srgbRed: base.redComponent * (1 - alpha) + fill.redComponent * alpha,
                       green: base.greenComponent * (1 - alpha) + fill.greenComponent * alpha,
                       blue: base.blueComponent * (1 - alpha) + fill.blueComponent * alpha,
                       alpha: 1)
    }

    /// The tab capsule background: `systemFill` over `controlBackgroundColor` (#343434)
    /// in Dark Mode, and `quaternarySystemFill` over `underPageBackgroundColor` (#efefef) in Light Mode.
    static let tabBackground = NSColor(name: nil) { appearance in
        var resolved: NSColor = .controlBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                resolved = composite(.systemFill, over: .controlBackgroundColor)
            } else {
                resolved = composite(.quaternarySystemFill, over: .underPageBackgroundColor)
            }
        }
        return resolved
    }

    /// The Launch at login card background: matches the list's alternating darker row color
    /// (`alternatingContentBackgroundColors[1]`) in both Light and Dark Mode.
    static let cardBackground = NSColor(name: nil) { appearance in
        var resolved: NSColor = .controlBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            let colors = NSColor.alternatingContentBackgroundColors
            if colors.count > 1 { resolved = colors[1] }
        }
        return resolved
    }

    /// The active tab pill color: `controlBackgroundColor` in both Dark Mode (the darker surface)
    /// and Light Mode (the brighter white surface).
    static let tabPill: NSColor = .controlBackgroundColor
}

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
    private var updaterController: SPUStandardUpdaterController!
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var lastSleepRequest = Date.distantPast
    private var cachedSystemLimit: Int?
    private var lastSystemLimitCheck = Date.distantPast

    // Every row in the menu is a custom view (see MenuTextRow), so the text of all of them lines up and the
    // padding around the menu can be set in MenuLayout. The items below only hold those views.
    private let emptyRow = MenuTextRow(title: "Nothing is asking to keep the display on", clickable: false)
    private let settingsRow = MenuTextRow(title: "Preferences")
    private let quitRow = MenuTextRow(title: "Quit")
    // Only shown when the list is empty. When there are rows it's hidden and the rows go right below it.
    private let emptyNote = NSMenuItem()
    private var holderRows: [NSMenuItem] = []   // rows below emptyNote, rebuilt each time the menu opens
    private var entries: [HolderEntry] = []      // what the list shows, in the order of the rows
    private var rowViews: [HolderRowView] = []   // the views in holderRows, in the same order
    private let settingsItem = NSMenuItem()
    private let quitItem = NSMenuItem()

    // macOS's own power daemon. Its display hold is a "proxy to delay display off", part of how macOS
    // itself times the display, so there's nothing for anyone to override and it's left out of the
    // list. It's only hidden: like any other hold, Deassert still waits for it. Names are lowercase.
    private let hiddenFromList: Set<String> = ["powerd"]

    // The allowed list: names of apps (or processes) that may keep the display on. Everything else that
    // asks to keep it on is overridden: Deassert sleeps the display anyway. Clicking a row in the menu,
    // or adding an app in Preferences, puts it on the list; clicking it again takes it off.
    private var respectedProcesses: [String] {
        get { defaults.stringArray(forKey: "respectedProcesses") ?? [] }
        set {
            defaults.set(newValue, forKey: "respectedProcesses")
            updateIcon()
        }
    }

    // Whether Deassert shows its icon in the macOS menu bar. On by default; when turned off, Deassert
    // runs silently in the background and opening Deassert.app again brings up Preferences.
    private var showMenuBarIcon: Bool {
        get { defaults.object(forKey: "showMenuBarIcon") as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: "showMenuBarIcon")
            statusItem?.isVisible = newValue
            if newValue {
                updateIcon()
            } else {
                menuBarIconAnimator?.reset()
            }
        }
    }

    // Made the first time Settings is opened, and kept so its list can follow clicks in the menu.
    private var settingsWindow: SettingsWindow?
    private var settings: SettingsWindow {
        if let existing = settingsWindow { return existing }
        let created = SettingsWindow(
            updater: updaterController.updater,
            onCheckForUpdates: { [unowned self] in
                self.activateApp()
                self.updaterController.checkForUpdates(nil)
            },
            onQuit: { NSApp.terminate(nil) },
            getShowMenuBarIcon: { [unowned self] in self.showMenuBarIcon },
            setShowMenuBarIcon: { [unowned self] in self.showMenuBarIcon = $0 },
            getAllowed: { [unowned self] in self.respectedProcesses },
            setAllowed: { [unowned self] in self.respectedProcesses = $0 })
        settingsWindow = created
        return created
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        setupMainMenu()

        updaterController = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

        // Earlier versions had a "deassert everything" switch and a second, hidden list of overridden
        // holds. Both are gone, so what they saved is cleared and nothing is left acting out of sight.
        defaults.removeObject(forKey: "overriddenProcesses")
        defaults.removeObject(forKey: "overrideAllByDefault")

        // Square item that matches the menu bar's thickness.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.imageScaling = .scaleProportionallyDown
        statusItem.isVisible = showMenuBarIcon
        updateIcon()

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false   // we decide which items are greyed out

        func add(_ item: NSMenuItem, view: NSView) {
            item.view = view
            menu.addItem(item)
        }

        settingsRow.onClick = { [unowned self] in self.showSettings() }
        quitRow.onClick = { NSApp.terminate(nil) }

        add(NSMenuItem(), view: MenuSpacerView())   // extra room above the first row

        // Whatever is keeping the display on is inserted right below emptyNote each time the menu opens.
        emptyNote.isHidden = true
        add(emptyNote, view: emptyRow)

        menu.addItem(.separator())
        add(settingsItem, view: settingsRow)
        add(quitItem, view: quitRow)
        add(NSMenuItem(), view: MenuSpacerView())   // and below the last one
        statusItem.menu = menu

        timer = Timer.scheduledTimer(timeInterval: 3, target: self, selector: #selector(tick),
                                     userInfo: nil, repeats: true)
        timer?.tolerance = 1

        let workspaceNC = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceNC.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.updateIcon()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    /// Minimal hidden menu bar for an `.accessory` app so standard shortcuts (⌘Q, ⌘W, ⌘,, and Edit
    /// commands inside sheets/panels) work while Preferences is open.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let prefs = NSMenuItem(title: "Preferences…", action: #selector(showSettings), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Deassert", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Core logic

    /// Seconds since the last keyboard, mouse, or trackpad input.
    private func idleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                eventType: CGEventType(rawValue: ~0)!)
    }

    /// The Mac's own "turn display off" timer in minutes, read from `pmset -g`. Cached for up to
    /// 5 minutes during a continuous idle stretch, and invalidated during active use, while the
    /// display is asleep, or when opening the menu so Lock Screen changes take effect on the next
    /// idle period. Returns nil if it's set to "never".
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
    }

    /// Whether this process (or the app it runs inside) is on the user's allowed list.
    private func isAllowed(_ owner: String, app: String? = nil) -> Bool {
        respectedProcesses.contains { name in
            name.caseInsensitiveCompare(owner) == .orderedSame
                || (app.map { name.caseInsensitiveCompare($0) == .orderedSame } ?? false)
        }
    }

    /// Whether Deassert sleeps the display anyway for this hold: all of them, except the ones on the allowed list.
    private func isOverridden(_ owner: String, app: String? = nil) -> Bool {
        // macOS's own power daemon is always waited for (see hiddenFromList).
        !hiddenFromList.contains(owner.lowercased()) && !isAllowed(owner, app: app)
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

    /// Active display-sleep assertions retrieved directly via IOKit (zero subprocess overhead).
    private func currentAssertions() -> [Assertion] {
        var assertionsByPid: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertionsByPid) == kIOReturnSuccess,
              let dict = assertionsByPid?.takeRetainedValue() as? [pid_t: [[String: Any]]] else {
            return []
        }
        var found: [Assertion] = []
        for (pid, list) in dict {
            var app: String?
            var didLookupApp = false
            for a in list {
                let kind = a["AssertType"] as? String ?? ""
                guard kind.contains("DisplaySleep") else { continue }
                // The allowed list can name a whole app, so each display-holding process is matched to its app once.
                if !didLookupApp {
                    app = appName(forPid: pid)
                    didLookupApp = true
                }
                let owner = a["Process Name"] as? String ?? "Unknown"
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
        for a in assertions where !isOverridden(a.owner, app: a.app) {
            if !names.contains(a.owner) { names.append(a.owner) }
        }
        return names
    }

    /// Whether an app or process on the allowed list is actively holding the display on.
    private func hasAllowedDisplayHold(_ assertions: [Assertion]) -> Bool {
        assertions.contains { isAllowed($0.owner, app: $0.app) }
    }

    @objc private func tick() {
        // Cheapest check first: nothing to do if the display is already off.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            lastSystemLimitCheck = .distantPast
            return
        }

        updateIcon()

        let idle = idleSeconds()
        if idle < 60 {
            // Reset the cached Lock Screen timer during active use so any change in System Settings
            // is picked up on the very next idle period without running pmset while you're working.
            lastSystemLimitCheck = .distantPast
            return
        }
        // Respect the Mac's own settings: if its display timer is "Never", do nothing.
        // Wait 6 seconds past the deadline so macOS can turn the display off on its own first.
        guard let limit = systemLimitMinutes(),
              idle >= Double(limit * 60) + 6,
              Date().timeIntervalSince(lastSleepRequest) > 120 else { return }
        let assertions = currentAssertions()
        // Only step in when an overridden hold is actually keeping the display on, and nothing
        // allowed (nor macOS's own powerd timer) is still holding it awake.
        guard assertions.contains(where: { isOverridden($0.owner, app: $0.app) }),
              displaySleepHolders(assertions).isEmpty else { return }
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

    // "deassert.on" is the default symbol in the asset catalog; "deassert.off" is shown while
    // an allowed app or process is actively keeping the display on.
    private lazy var menuBarIcon: NSImage? = makeMenuBarIcon(
        from: loadArtwork(named: "deassert.on", fallback: "moon.zzz.fill"), description: "Deassert")
    private lazy var menuBarIconOff: NSImage? = makeMenuBarIcon(
        from: loadArtwork(named: "deassert.off", fallback: "moon.zzz"),
        description: "Deassert (allowed app keeping display on)")
    private lazy var menuBarIconAnimator: MenuBarIconAnimator? = {
        guard NSImage(named: "deassert.on") != nil, NSImage(named: "deassert.off") != nil,
              let on = menuBarIcon, let off = menuBarIconOff else { return nil }
        return MenuBarIconAnimator(on: on, off: off)
    }()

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
    /// of it), and the room for it is about 18 points: the text starts 42 points in, the icon
    /// starts 20 points in, and it needs a gap before the text (see MenuLayout). So 24 is about the biggest that fits;
    /// anything wider is shrunk to fit. The line thickness grows with the size, so a bigger icon
    /// may want lighter weights below.
    private let rowIconPointSize: CGFloat = 24
    /// Lighter than the menu bar icon (.medium), because the row icons are drawn much larger and
    /// the line thickness grows with the size. Steps from here: .ultraLight, .thin, .light, .regular,
    /// .medium, .semibold, .bold. Both icons use the same weight; they're separate settings so each
    /// can be tuned on its own.
    private let rowIconWeightOverridden: NSFont.Weight = .light
    private let rowIconWeightNotOverridden: NSFont.Weight = .light
    private lazy var rowIconOverridden: RowIcon? = rowIcon("deassert.overridden", color: Theme.green, weight: rowIconWeightOverridden)
    private lazy var rowIconNotOverridden: RowIcon? = rowIcon("deassert.notoverridden", color: .systemRed, weight: rowIconWeightNotOverridden)
    private lazy var rowIconHeight: CGFloat =
        max(rowIconOverridden?.visible.height ?? 0, rowIconNotOverridden?.visible.height ?? 0)

    private func updateIcon(_ assertions: [Assertion]? = nil) {
        guard showMenuBarIcon, let button = statusItem?.button else { return }
        let isAllowedHolding = !respectedProcesses.isEmpty
            && hasAllowedDisplayHold(assertions ?? currentAssertions())
        if let animator = menuBarIconAnimator {
            animator.setActive(!isAllowedHolding, in: button.window) { [weak button] image in
                button?.image = image
                if button?.title != "" { button?.title = "" }
            }
        } else {
            let icon = isAllowedHolding ? (menuBarIconOff ?? menuBarIcon) : menuBarIcon
            if button.image !== icon {
                button.image = icon
            }
            // Safety net: never leave the menu bar item invisible (and impossible to quit).
            let fallbackTitle = icon == nil ? "D" : ""
            if button.title != fallbackTitle {
                button.title = fallbackTitle
            }
        }
    }

    // MARK: - Menu

    /// One line of the list: an app (or standalone process) that is keeping the display on right now.
    private struct HolderEntry {
        let name: String        // display name: the parent app when known, otherwise the process name
        let reason: String      // why it is holding the display on (prefixed with helper name when different)
        let owners: [String]    // underlying process names grouped into this row
    }

    /// Whether every process represented by this row is overridden (none of them or their app is allowed).
    private func isOverridden(_ entry: HolderEntry) -> Bool {
        !isAllowed(entry.name) && entry.owners.allSatisfy { isOverridden($0, app: entry.name) }
    }

    /// Fills in the list each time the menu opens, with only what is keeping the display on right now.
    /// Helpers running inside an `.app` bundle are grouped under their parent app, with the helper name
    /// shown in the tooltip. Two groups, in this order:
    ///   1. Deassert waits for it   (red icon)
    ///   2. overridden              (green icon)
    /// Clicking a row toggles the override and the menu stays open. The row's icon and text update
    /// right away, but the order only changes the next time the menu opens.
    private func rebuildHoldersSection(in menu: NSMenu, _ all: [Assertion]) {
        for row in holderRows { menu.removeItem(row) }
        holderRows.removeAll()
        rowViews.removeAll()

        // One entry per app (or standalone process), keyed by lowercase name, with each reason it gave.
        var names: [String: String] = [:]
        var owners: [String: [String]] = [:]
        var reasons: [String: [String]] = [:]
        for a in all where !hiddenFromList.contains(a.owner.lowercased()) {
            let displayName = a.app ?? a.owner
            let key = displayName.lowercased()
            names[key] = names[key] ?? displayName
            if !(owners[key] ?? []).contains(where: { $0.caseInsensitiveCompare(a.owner) == .orderedSame }) {
                owners[key, default: []].append(a.owner)
            }
            let baseReason = a.reason.isEmpty ? a.kind : a.reason
            let why: String
            if a.owner.caseInsensitiveCompare(displayName) == .orderedSame {
                why = baseReason
            } else if baseReason.caseInsensitiveCompare(a.owner) == .orderedSame {
                why = a.owner
            } else {
                why = "\(a.owner) — \(baseReason)"
            }
            if !(reasons[key] ?? []).contains(why) { reasons[key, default: []].append(why) }
        }
        let list = names.map { key, name in
            HolderEntry(name: name,
                        reason: reasons[key, default: []].joined(separator: "\n"),
                        owners: owners[key, default: [name]])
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
        func group(_ e: HolderEntry) -> Int { isOverridden(e) ? 1 : 0 }
        return list.sorted {
            let a = group($0), b = group($1)
            return a != b ? a < b : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// What a row shows right now. Called again after every click.
    private func rowContent(slot: Int) -> HolderRowView.Content {
        let entry = entries[slot]
        let overridden = isOverridden(entry)
        let hint = overridden
            ? "The display sleeps anyway. Click to add \(entry.name) to the allowed list."
            : "Allowed to keep the display on. Click to remove \(entry.name) from the allowed list."
        return (title: entry.name, reason: entry.reason, hint: hint, overridden: overridden,
                dimmed: false, icon: overridden ? rowIconOverridden : rowIconNotOverridden)
    }

    private func clickRow(slot: Int) {
        toggleOverride(entries[slot])
        // New icon and text; the row stays where it is until the menu reopens.
        for view in rowViews { view.reload() }
        settingsWindow?.refresh()   // if Settings is open, its list changes right away too
    }

    func menuWillOpen(_ menu: NSMenu) {
        lastSystemLimitCheck = .distantPast   // so the next check uses your current sleep settings

        let assertions = currentAssertions()
        updateIcon(assertions)
        rebuildHoldersSection(in: menu, assertions)

        for row in [emptyRow, settingsRow, quitRow] { row.clearHover() }
    }

    func menuDidClose(_ menu: NSMenu) { MenuTooltip.shared.hide() }

    @objc private func showSettings() {
        activateApp()
        settings.show()
    }

    /// Menu bar apps aren't the active app, so bring this one forward or the window opens behind others.
    private func activateApp() {
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Clicking a row adds it to (or removes it from) the allowed list. Also cleans up any
    /// underlying helper process names that may have been saved earlier.
    private func toggleOverride(_ entry: HolderEntry) {
        var allowed = respectedProcesses
        let before = allowed.count
        allowed.removeAll { name in
            name.caseInsensitiveCompare(entry.name) == .orderedSame
                || entry.owners.contains { name.caseInsensitiveCompare($0) == .orderedSame }
        }
        if allowed.count == before { allowed.append(entry.name) }
        respectedProcesses = allowed
    }

}

/// The measurements every row in the menu shares, so all the text lines up and the padding around
/// the menu is set in one place. A plain menu item can't be inset, so every row is a custom view.
enum MenuLayout {
    static let font = NSFont.menuFont(ofSize: 0)
    static let rowHeight: CGFloat = 24
    /// Space between the menu's edge and the highlight of the row under the mouse.
    static let highlightInset: CGFloat = 8
    static let highlightRadius: CGFloat = 6
    /// Where the text of the plain rows starts, counted from the left edge of the rows.
    static let textLeftPlain: CGFloat = 20
    /// Space after the longest text.
    static let textRight: CGFloat = 20
    /// Where an icon's drawing starts: lined up with the text of the plain rows below the list.
    static let iconLeft: CGFloat = textLeftPlain
    /// The widest an icon's drawing can be.
    static let iconWidth: CGFloat = 18
    /// Where the text of a list row starts: after its icon and a 4 point gap.
    static let holderTextLeft: CGFloat = iconLeft + iconWidth + 4
    /// Empty space above the first row and below the last one, on top of what the menu adds itself.
    static let edgePadding: CGFloat = 4
}

/// Empty space at the top or the bottom of the menu.
final class MenuSpacerView: NSView {
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: MenuLayout.edgePadding))
        autoresizingMask = [.width]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// A row of plain text in the menu ("Preferences", "Preferences", "Quit"), drawn the way the list
/// rows are so that its text lines up with theirs. Clicking it closes the menu and then runs onClick.
final class MenuTextRow: NSView {
    var title: String {
        didSet {
            needsDisplay = true
            setAccessibilityLabel(title)
        }
    }
    var onClick: (() -> Void)?

    private let widestTitle: String   // the row is as wide as this, even when the title is shorter
    private let clickable: Bool
    private var textLeft = MenuLayout.textLeftPlain
    private var hovered = false

    /// `widestTitle` is the longest text this row can show, so the menu doesn't change width when the title changes.
    init(title: String, widestTitle: String? = nil, clickable: Bool = true) {
        self.title = title
        self.widestTitle = widestTitle ?? title
        self.clickable = clickable
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: MenuLayout.rowHeight))
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
        setTextLeft(MenuLayout.textLeftPlain)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Moves where the text starts and makes the row exactly wide enough for it. The menu is as wide as its widest row.
    func setTextLeft(_ left: CGFloat) {
        textLeft = left
        let textWidth = (widestTitle as NSString).size(withAttributes: [.font: MenuLayout.font]).width
        frame.size.width = ceil(textWidth) + left + MenuLayout.textRight
        needsDisplay = true
    }

    func clearHover() {
        hovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let lit = clickable && hovered
        if lit {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: MenuLayout.highlightInset, dy: 0),
                         xRadius: MenuLayout.highlightRadius, yRadius: MenuLayout.highlightRadius).fill()
        }
        let color: NSColor = lit ? .selectedMenuItemTextColor : (clickable ? .labelColor : .secondaryLabelColor)
        let attributes: [NSAttributedString.Key: Any] = [.font: MenuLayout.font, .foregroundColor: color]
        let text = title as NSString
        let height = text.size(withAttributes: attributes).height
        text.draw(in: NSRect(x: textLeft, y: (bounds.height - height) / 2,
                             width: max(0, bounds.width - textLeft - MenuLayout.textRight), height: height),
                  withAttributes: attributes)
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
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { clearHover() }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}   // handled on mouseUp, like a real menu item

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        activate()
    }

    override func accessibilityPerformPress() -> Bool {
        activate()
        return clickable
    }

    private func activate() {
        guard clickable, let onClick else { return }
        // Close the menu first, then do the action on the next turn of the run loop. Doing it while the
        // menu is still closing can leave the Preferences window opening behind other windows.
        enclosingMenuItem?.menu?.cancelTracking()
        DispatchQueue.main.async { onClick() }
    }
}

/// One row in the list. It's a custom view because a plain menu item closes the menu as soon
/// as it's clicked, while a view can handle the click itself.
final class HolderRowView: NSView {
    private static let font = MenuLayout.font
    private static let textLeft = MenuLayout.holderTextLeft   // after the icon
    private static let dimmedAlpha: CGFloat = 0.38   // how visible a greyed-out row is (lower = fainter)
    private static let iconLeft = MenuLayout.iconLeft   // where the icon's drawing starts
    private static let iconMaxWidth = MenuLayout.iconWidth   // the widest the icon's drawing can be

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

    // The animation when the icon changes: matches MenuBarIconAnimator's duration, delay,
    // and constant-speed sweep so the menu row and menu bar icons move in sync. See draw(_:).
    private var hasLoaded = false
    private var previousIcon: RowIcon?
    private var traceStart: CFTimeInterval?
    private var traceLeftToRight = true
    private var traceDisplayLink: CADisplayLink?
    private var traceTimer: Timer?

    private var dimmed = false { didSet { needsDisplay = true } }
    private var hovered = false

    /// `widestTitle` is the name this row starts out with. Every name starts in some row, so the
    /// menu is wide enough for the longest one and doesn't change size when the rows regroup.
    init(widestTitle: String) {
        let textWidth = (widestTitle as NSString).size(withAttributes: [.font: Self.font]).width
        super.init(frame: NSRect(x: 0, y: 0,
                                 width: ceil(textWidth) + Self.textLeft + MenuLayout.textRight,
                                 height: MenuLayout.rowHeight))
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        endTrace()
    }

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
        setAccessibilityLabel(title)
        setAccessibilityHelp([reason, hint].filter { !$0.isEmpty }.joined(separator: "\n"))
        needsDisplay = true
        if changed, let old, let new = c.icon {
            startIconChange(from: old, to: new, leftToRight: c.overridden)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let lit = onClick != nil && hovered
        if lit {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: MenuLayout.highlightInset, dy: 0),
                         xRadius: MenuLayout.highlightRadius, yRadius: MenuLayout.highlightRadius).fill()
        }
        let color: NSColor = lit ? .selectedMenuItemTextColor : .labelColor
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let text = title as NSString
        let height = text.size(withAttributes: attributes).height
        let textY = (bounds.height - height) / 2
        text.draw(in: NSRect(x: Self.textLeft, y: textY,
                             width: max(0, bounds.width - Self.textLeft - MenuLayout.textRight), height: height),
                  withAttributes: attributes)

        // The icon is already green or red, and keeps its color when the row is highlighted. It's
        // centered on the middle of the text: halfway between the middle of the capital letters and
        // the middle of the lowercase ones, measured up from the baseline.
        if let icon {
            let centerY = iconCenterY
            if let progress = traceProgress, let old = previousIcon {
                // Mirrors MenuBarIconAnimator: the outgoing line clears linearly across the first
                // half of the transition, then the incoming line traces in across the second half.
                let span = 1 - MenuBarIconAnimator.incomingDelay
                let outT = CGFloat(min(1, max(0, progress / span)))
                let inT = CGFloat(min(1, max(0, (progress - MenuBarIconAnimator.incomingDelay) / span)))

                let wave = traceLeftToRight ? icon : old
                let line = traceLeftToRight ? old : icon
                let flatVisible = traceLeftToRight ? (1 - outT) : inT
                let waveVisible = traceLeftToRight ? inT : (1 - outT)

                if flatVisible > 0 { drawIcon(line, centerY: centerY, trace: (flatVisible, false)) }
                if waveVisible > 0 { drawIcon(wave, centerY: centerY, trace: (waveVisible, true)) }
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

    /// Linear progress from 0 to 1 over `MenuBarIconAnimator.duration`, or nil when not animating.
    private var traceProgress: Double? {
        guard let start = traceStart else { return nil }
        let t = (CACurrentMediaTime() - start) / MenuBarIconAnimator.duration
        return t >= 1 ? nil : max(0, t)
    }

    private func startTrace(from old: RowIcon, leftToRight: Bool) {
        endTrace()
        previousIcon = old
        traceLeftToRight = leftToRight
        traceStart = CACurrentMediaTime()
        // .common, so it keeps running while the menu is open.
        if let window {
            let link = window.displayLink(target: self, selector: #selector(stepTrace(_:)))
            link.add(to: .main, forMode: .common)
            traceDisplayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                self?.advanceTrace()
            }
            RunLoop.main.add(timer, forMode: .common)
            traceTimer = timer
        }
    }

    @objc private func stepTrace(_ link: CADisplayLink) {
        advanceTrace()
    }

    private func advanceTrace() {
        if traceProgress == nil { endTrace() }
        needsDisplay = true
    }

    private func endTrace() {
        traceDisplayLink?.invalidate()
        traceDisplayLink = nil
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
        guard bounds.contains(convert(event.locationInWindow, from: nil)),
              let onClick else { return }
        onClick()
        reload()        // refresh the row; the menu stays open
        showTooltip()   // the hint just changed, so show the new one
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick()
        reload()
        return true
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
    // The hint uses the secondary text color, the same as all the other quiet text in the app. It's a
    // system color, so it follows light and dark mode by itself each time the text is drawn.
    private static let hintColor = NSColor.secondaryLabelColor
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
            guard oneLine > 0 else { continue }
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

/// Animates the menu bar icon between its active state (stepped wave) and waiting state
/// (flat line). Only the line inside the screen moves; the monitor frame stays still.
/// Both states come from the asset catalog symbols, so the line thickness, alignment, and
/// template rendering match the resting icons exactly.
final class MenuBarIconAnimator: NSObject {
    static let duration: TimeInterval = 0.64
    /// Fraction of the transition by which the incoming line trails the outgoing line,
    /// so the outgoing line clears completely before the incoming line begins.
    static let incomingDelay: Double = 0.5

    /// An arc-length-parameterized polyline so a stroke tip moves at a constant speed
    /// across straight segments and rounded corners alike.
    private struct Polyline {
        let points: [CGPoint]
        let segmentLengths: [CGFloat]
        let totalLength: CGFloat

        init?(points rawPoints: [CGPoint]) {
            var filtered: [CGPoint] = []
            var lengths: [CGFloat] = []
            for point in rawPoints {
                if let last = filtered.last {
                    let length = hypot(point.x - last.x, point.y - last.y)
                    guard length > 0.0001 else { continue }
                    lengths.append(length)
                }
                filtered.append(point)
            }
            let total = lengths.reduce(0, +)
            guard filtered.count >= 2, total > 0 else { return nil }
            self.points = filtered
            self.segmentLengths = lengths
            self.totalLength = total
        }

        func subPath(from startFraction: CGFloat, to endFraction: CGFloat) -> CGPath? {
            let startDist = totalLength * min(1, max(0, startFraction))
            let endDist = totalLength * min(1, max(0, endFraction))
            guard endDist - startDist > 0.01 else { return nil }

            let path = CGMutablePath()
            var cursor: CGFloat = 0
            var started = false

            for i in 0..<segmentLengths.count {
                let length = segmentLengths[i]
                let next = cursor + length
                if next <= startDist {
                    cursor = next
                    continue
                }
                if cursor >= endDist { break }

                let a = points[i], b = points[i + 1]
                let f0 = max(0, (startDist - cursor) / length)
                let f1 = min(1, (endDist - cursor) / length)
                let p0 = CGPoint(x: a.x + (b.x - a.x) * f0, y: a.y + (b.y - a.y) * f0)
                let p1 = CGPoint(x: a.x + (b.x - a.x) * f1, y: a.y + (b.y - a.y) * f1)

                if !started {
                    path.move(to: p0)
                    started = true
                }
                path.addLine(to: p1)
                cursor = next
            }
            return started ? path : nil
        }
    }

    private struct Geometry {
        let emptyMonitor: NSImage
        let scaledOn: NSImage
        let scaledOff: NSImage
        let screenRect: NSRect
        let flatLine: Polyline
        let waveLine: Polyline
        let strokeWidth: CGFloat

        /// Measures the screen interior and both line paths at the display's exact backing scale.
        /// SF Symbols snap their vector outlines differently at 1x, 2x, and 4x, so building the
        /// empty monitor at the live backing scale keeps the outer frame pixel-identical to rest.
        static func measure(on: NSImage, off: NSImage, scale: Int) -> Geometry? {
            guard on.size == off.size, on.size.width > 0, on.size.height > 0 else { return nil }
            let density = CGFloat(max(1, scale))
            let wide = Int(round(on.size.width * density))
            let high = Int(round(on.size.height * density))
            guard wide > 0, high > 0,
                  let onRep = rasterize(on, wide: wide, high: high),
                  let offRep = rasterize(off, wide: wide, high: high),
                  let onPixels = onRep.bitmapData,
                  let offPixels = offRep.bitmapData else { return nil }

            // High enough to ignore faint bezel anti-aliasing differences while catching the
            // opaque line (alpha ~255) over the translucent screen fill (alpha ~77).
            let threshold = 64
            var fMinX = wide, fMaxX = -1, fMinY = high, fMaxY = -1
            var wMinX = wide, wMaxX = -1, wMinY = high, wMaxY = -1
            for y in 0..<high {
                for x in 0..<wide {
                    let aOn = Int(onPixels[y * onRep.bytesPerRow + x * 4 + 3])
                    let aOff = Int(offPixels[y * offRep.bytesPerRow + x * 4 + 3])
                    if aOff - aOn > threshold {
                        fMinX = min(fMinX, x); fMaxX = max(fMaxX, x)
                        fMinY = min(fMinY, y); fMaxY = max(fMaxY, y)
                    } else if aOn - aOff > threshold {
                        wMinX = min(wMinX, x); wMaxX = max(wMaxX, x)
                        wMinY = min(wMinY, y); wMaxY = max(wMaxY, y)
                    }
                }
            }
            guard fMaxX >= fMinX, wMaxX >= wMinX else { return nil }

            // Sample the untouched screen row immediately below the lower wave, then walk left
            // along the shared upper stub until it meets the left inner bezel.
            let cleanRow = min(high - 1, wMaxY + 1)
            guard cleanRow > wMaxY else { return nil }

            var sMinX = min(fMinX, wMinX)
            while sMinX > 0 {
                let cleanAlpha = Int(onPixels[cleanRow * onRep.bytesPerRow + (sMinX - 1) * 4 + 3])
                var stubAlpha = cleanAlpha
                for y in fMinY...fMaxY {
                    stubAlpha = max(stubAlpha, Int(onPixels[y * onRep.bytesPerRow + (sMinX - 1) * 4 + 3]))
                }
                if stubAlpha - cleanAlpha > 24 {
                    sMinX -= 1
                } else {
                    break
                }
            }
            let sMaxX = max(fMaxX, wMaxX)
            guard sMaxX > sMinX else { return nil }

            guard let emptyRep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let emptyPixels = emptyRep.bitmapData else { return nil }
            emptyRep.size = on.size

            for y in 0..<high {
                memcpy(emptyPixels + y * emptyRep.bytesPerRow,
                       onPixels + y * onRep.bytesPerRow,
                       wide * 4)
            }
            let clearTop = max(0, fMinY - 1)
            let clearBottom = wMaxY
            for y in clearTop...clearBottom {
                for x in sMinX...sMaxX {
                    memcpy(emptyPixels + y * emptyRep.bytesPerRow + x * 4,
                           onPixels + cleanRow * onRep.bytesPerRow + x * 4,
                           4)
                }
            }

            func wrap(_ rep: NSBitmapImageRep) -> NSImage {
                let image = NSImage(size: on.size)
                image.addRepresentation(rep)
                image.isTemplate = true
                return image
            }

            func pointsRect(_ minX: Int, _ maxX: Int, _ minY: Int, _ maxY: Int) -> NSRect {
                NSRect(x: CGFloat(minX) / density,
                       y: CGFloat(high - 1 - maxY) / density,
                       width: CGFloat(maxX - minX + 1) / density,
                       height: CGFloat(maxY - minY + 1) / density)
            }

            let flatRect = pointsRect(fMinX, fMaxX, fMinY, fMaxY)
            let waveRect = pointsRect(wMinX, wMaxX, wMinY, wMaxY)
            let screenRect = pointsRect(sMinX, sMaxX, clearTop, clearBottom)

            // Center of the vertical drop, measured across the middle row of the wave.
            let midRow = (wMinY + wMaxY) / 2
            var dropFirst = wide, dropLast = -1
            for x in 0..<wide {
                let aOn = Int(onPixels[midRow * onRep.bytesPerRow + x * 4 + 3])
                let aOff = Int(offPixels[midRow * offRep.bytesPerRow + x * 4 + 3])
                if aOn - aOff > threshold {
                    dropFirst = min(dropFirst, x)
                    dropLast = max(dropLast, x)
                }
            }
            guard dropLast >= dropFirst else { return nil }

            let screenLeft = screenRect.minX
            let screenRight = screenRect.maxX
            let strokeWidth = max(1, flatRect.height)
            let upperY = flatRect.midY
            let lowerY = waveRect.minY + strokeWidth / 2
            let dropX = CGFloat(dropFirst + dropLast + 1) / 2 / density
            let maxBendRadius = min(dropX - screenLeft, (upperY - lowerY) / 2)
            let bendRadius = min(strokeWidth * 0.9, max(0, maxBendRadius))

            var wavePoints = [CGPoint(x: screenLeft, y: upperY)]
            if bendRadius > 0.1 {
                let arcSteps = 6
                let topCenterX = dropX - bendRadius
                let topCenterY = upperY - bendRadius
                for i in 0...arcSteps {
                    let angle = (CGFloat.pi / 2) * (1 - CGFloat(i) / CGFloat(arcSteps))
                    wavePoints.append(CGPoint(x: topCenterX + cos(angle) * bendRadius,
                                              y: topCenterY + sin(angle) * bendRadius))
                }
                let bottomCenterX = dropX + bendRadius
                let bottomCenterY = lowerY + bendRadius
                for i in 0...arcSteps {
                    let angle = CGFloat.pi + (CGFloat.pi / 2) * (CGFloat(i) / CGFloat(arcSteps))
                    wavePoints.append(CGPoint(x: bottomCenterX + cos(angle) * bendRadius,
                                              y: bottomCenterY + sin(angle) * bendRadius))
                }
            } else {
                wavePoints.append(CGPoint(x: dropX, y: upperY))
                wavePoints.append(CGPoint(x: dropX, y: lowerY))
            }
            wavePoints.append(CGPoint(x: screenRight, y: lowerY))

            guard let flatLine = Polyline(points: [CGPoint(x: screenLeft, y: upperY),
                                                   CGPoint(x: screenRight, y: upperY)]),
                  let waveLine = Polyline(points: wavePoints) else { return nil }

            return Geometry(emptyMonitor: wrap(emptyRep),
                            scaledOn: wrap(onRep),
                            scaledOff: wrap(offRep),
                            screenRect: screenRect,
                            flatLine: flatLine,
                            waveLine: waveLine,
                            strokeWidth: strokeWidth)
        }

        private static func rasterize(_ image: NSImage, wide: Int, high: Int) -> NSBitmapImageRep? {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            rep.size = image.size
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(origin: .zero, size: image.size))
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
    }

    private let onImage: NSImage
    private let offImage: NSImage
    private let cacheLock = NSLock()
    private var geometries: [Int: Geometry] = [:]
    private let canAnimate: Bool

    private var isActive: Bool?
    private var currentFlatVisible: CGFloat = 0   // fraction anchored to the right bezel: [1 - visible, 1]
    private var currentWaveVisible: CGFloat = 1   // fraction anchored to the left bezel:  [0, visible]
    private var startFlatVisible: CGFloat = 0
    private var startWaveVisible: CGFloat = 1
    private var targetActive = true
    private var startTime: CFTimeInterval = 0
    private var outSpan: Double = 0
    private var inDelay: Double = 0
    private var inSpan: Double = 0
    private var totalSpan: Double = 0
    private var targetImage: NSImage?
    private var onFrame: ((NSImage) -> Void)?
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?

    init(on: NSImage, off: NSImage) {
        self.onImage = on
        self.offImage = off
        let initialScale = max(1, Int(round(NSScreen.main?.backingScaleFactor ?? 2)))
        if let measured = Geometry.measure(on: on, off: off, scale: initialScale) {
            self.geometries[initialScale] = measured
            self.canAnimate = true
        } else {
            self.canAnimate = false
        }
        super.init()
    }

    deinit {
        stop()
    }

    private func geometry(forScale scale: Int) -> Geometry? {
        cacheLock.lock()
        if let cached = geometries[scale] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let measured = Geometry.measure(on: onImage, off: offImage, scale: scale) else {
            return nil
        }
        cacheLock.lock()
        geometries[scale] = measured
        cacheLock.unlock()
        return measured
    }

    /// Updates the icon state. The first call sets the initial image immediately without animating;
    /// subsequent changes sweep the line inside the screen unless Reduce Motion is enabled.
    func setActive(_ active: Bool, in window: NSWindow?, apply: @escaping (NSImage) -> Void) {
        if active == isActive { return }
        let isInitial = isActive == nil
        isActive = active
        let finalImage = active ? onImage : offImage
        let targetFlat: CGFloat = active ? 0 : 1
        let targetWave: CGFloat = active ? 1 : 0

        stop()

        guard !isInitial, canAnimate,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            currentFlatVisible = targetFlat
            currentWaveVisible = targetWave
            apply(finalImage)
            return
        }

        let outStart = active ? currentFlatVisible : currentWaveVisible
        let inStart = active ? currentWaveVisible : currentFlatVisible
        let span = 1 - Self.incomingDelay
        let gap = Self.incomingDelay - span

        outSpan = span * Double(outStart)
        inDelay = outStart > 0.001 ? max(0, outSpan + gap) : 0
        inSpan = span * Double(1 - inStart)
        totalSpan = max(outSpan, inDelay + inSpan)

        guard totalSpan > 0.001 else {
            currentFlatVisible = targetFlat
            currentWaveVisible = targetWave
            apply(finalImage)
            return
        }

        startFlatVisible = currentFlatVisible
        startWaveVisible = currentWaveVisible
        targetActive = active
        startTime = CACurrentMediaTime()
        targetImage = finalImage
        onFrame = apply

        // .common mode so the menu bar icon animates smoothly even while the menu is open.
        if let window {
            let link = window.displayLink(target: self, selector: #selector(stepDisplayLink(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                self?.advance()
            }
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    @objc private func stepDisplayLink(_ link: CADisplayLink) {
        advance()
    }

    private func advance() {
        guard let finalImage = targetImage, let apply = onFrame else {
            stop()
            return
        }
        let u = (CACurrentMediaTime() - startTime) / Self.duration
        if u >= totalSpan {
            stop()
            currentFlatVisible = targetActive ? 0 : 1
            currentWaveVisible = targetActive ? 1 : 0
            apply(finalImage)
            return
        }

        // Linear progress (no easing) so both lines travel at a constant arc-length speed
        // across the entire screen width, with the incoming line waiting until `inDelay`.
        let outT = CGFloat(outSpan > 0 ? min(1, max(0, u / outSpan)) : 1)
        let inT = CGFloat(inSpan > 0 ? min(1, max(0, (u - inDelay) / inSpan)) : 1)

        if targetActive {
            currentFlatVisible = startFlatVisible * (1 - outT)
            currentWaveVisible = startWaveVisible + (1 - startWaveVisible) * inT
        } else {
            currentWaveVisible = startWaveVisible * (1 - outT)
            currentFlatVisible = startFlatVisible + (1 - startFlatVisible) * inT
        }

        apply(renderFrame(flatVisible: currentFlatVisible,
                          waveVisible: currentWaveVisible,
                          fallback: finalImage,
                          description: finalImage.accessibilityDescription))
    }

    /// Stops any running animation and clears cached state so re-showing the icon sets it immediately.
    func reset() {
        stop()
        isActive = nil
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        targetImage = nil
        onFrame = nil
    }

    /// Draws one frame of the transition at the target display's exact backing scale: starts from
    /// the empty monitor screen and clips the visible arc-length slice of each line using `.copy`
    /// so the outer bezel never shifts and the translucent screen fill is never double-blended.
    private func renderFrame(flatVisible: CGFloat, waveVisible: CGFloat,
                             fallback: NSImage, description: String?) -> NSImage {
        let image = NSImage(size: onImage.size, flipped: false) { [weak self] rect in
            guard let self,
                  let context = NSGraphicsContext.current?.cgContext else {
                fallback.draw(in: rect)
                return true
            }
            let scale = max(1, Int(round(abs(context.convertToDeviceSpace(CGSize(width: 1, height: 0)).width))))
            guard let geometry = self.geometry(forScale: scale) else {
                fallback.draw(in: rect)
                return true
            }

            geometry.emptyMonitor.draw(in: rect)

            func drawClipped(_ source: NSImage, along path: CGPath?) {
                guard let path else { return }
                context.saveGState()
                context.clip(to: geometry.screenRect)
                context.addPath(path)
                context.setLineWidth(geometry.strokeWidth + 1.6)
                context.setLineCap(.butt)
                context.setLineJoin(.round)
                context.replacePathWithStrokedPath()
                context.clip()
                source.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
                context.restoreGState()
            }

            drawClipped(geometry.scaledOff, along: geometry.flatLine.subPath(from: 1 - flatVisible, to: 1))
            drawClipped(geometry.scaledOn, along: geometry.waveLine.subPath(from: 0, to: waveVisible))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}


/// A rounded box with a thin outline, like the lists in System Settings (Login Items, for example).
final class RoundedListBox: NSView {
    override var wantsUpdateLayer: Bool { true }
    private let fillColor: NSColor

    init(frame: NSRect, backgroundColor: NSColor = .controlBackgroundColor) {
        self.fillColor = backgroundColor
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Colors are set here so they follow light and dark mode.
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// An on/off switch that looks like the system one but is green when it's on. The system switch always
/// uses the accent color chosen in System Settings, and an app can't change that.
final class GreenSwitch: NSView {
    private static let trackSize = NSSize(width: 38, height: 22)
    private static let knobInset: CGFloat = 2   // space between the track and the knob

    /// Called after the user clicks the switch, with the new value. Not called by setOn.
    var onChange: ((Bool) -> Void)?

    private(set) var isOn = false
    private let track = CALayer()
    private let knob = CALayer()

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.trackSize))
        wantsLayer = true
        track.frame = NSRect(origin: .zero, size: Self.trackSize)
        track.cornerRadius = Self.trackSize.height / 2
        let diameter = Self.trackSize.height - 2 * Self.knobInset
        knob.bounds = NSRect(x: 0, y: 0, width: diameter, height: diameter)
        knob.cornerRadius = diameter / 2
        knob.backgroundColor = NSColor.white.cgColor
        knob.shadowColor = NSColor.black.cgColor
        knob.shadowOpacity = 0.3
        knob.shadowRadius = 1.5
        knob.shadowOffset = CGSize(width: 0, height: -1)
        layer?.addSublayer(track)
        layer?.addSublayer(knob)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        update(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { Self.trackSize }

    /// Sets the switch without calling onChange (for showing what a setting is now).
    func setOn(_ on: Bool, animated: Bool = false) {
        isOn = on
        update(animated: animated)
    }

    private func update(animated: Bool) {
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.18)
        } else {
            CATransaction.setDisableActions(true)
        }
        let diameter = Self.trackSize.height - 2 * Self.knobInset
        let knobX = isOn ? Self.trackSize.width - Self.knobInset - diameter : Self.knobInset
        knob.position = CGPoint(x: knobX + diameter / 2, y: Self.trackSize.height / 2)
        // Layers take fixed colors, so the dynamic ones are resolved for the current light or dark appearance.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            track.backgroundColor = (isOn ? Theme.green : NSColor.labelColor.withAlphaComponent(0.16)).cgColor
        }
        CATransaction.commit()
        setAccessibilityValue(isOn ? 1 : 0)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        update(animated: false)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}   // so the click reaches mouseUp

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        toggle()
    }

    override func accessibilityPerformPress() -> Bool {
        toggle()
        return true
    }

    /// Flips the switch, like a click on it.
    func toggle() {
        setOn(!isOn, animated: true)
        onChange?(isOn)
    }
}

/// The Preferences window, with a General and an About tab. General has the Launch at login switch and the
/// list of apps that are allowed to keep the display on, styled like System Settings (rounded boxes, a
/// switch on the right of each option).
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
    private static let topSpace: CGFloat = 228   // from the top of the window down to the top of the list (General tab)
    private static let aboutHeight: CGFloat = 418   // how tall the window is on the About tab
    /// The line under the name on the About tab.
    private static let tagline = "Have your Mac's display turn off when you expect it to."

    private let window: NSWindow
    private let tabBar = TabBarView()
    private let aboutIcon = NSImageView()
    private var generalViews: [NSView] = []   // what the General tab shows
    private var aboutViews: [NSView] = []     // what the About tab shows
    private let launchSwitch = GreenSwitch()
    private let menuBarIconSwitch = GreenSwitch()
    private let autoUpdatesSwitch = GreenSwitch()
    private let checkUpdatesButton = NSButton()
    private let quitButton = NSButton()
    private var bottomSpace: CGFloat = 58     // from the bottom of the window up to the bottom of the list (General tab)
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let listBox = RoundedListBox(frame: .zero)
    private let addButton = NSButton()
    private let removeButton = NSButton()
    private let emptyNote = NSTextField(labelWithString: "No apps added yet")
    private var pinned: [(view: NSView, fromTop: CGFloat)] = []   // views that stay put relative to the top edge
    private var canCheckObservation: NSKeyValueObservation?

    private let updater: SPUUpdater
    private let onCheckForUpdates: () -> Void
    private let onQuit: () -> Void
    private let getShowMenuBarIcon: () -> Bool
    private let setShowMenuBarIcon: (Bool) -> Void
    private let getAllowed: () -> [String]
    private let setAllowed: ([String]) -> Void
    private var allowed: [String] = []

    init(updater: SPUUpdater,
         onCheckForUpdates: @escaping () -> Void,
         onQuit: @escaping () -> Void,
         getShowMenuBarIcon: @escaping () -> Bool,
         setShowMenuBarIcon: @escaping (Bool) -> Void,
         getAllowed: @escaping () -> [String],
         setAllowed: @escaping ([String]) -> Void) {
        self.updater = updater
        self.onCheckForUpdates = onCheckForUpdates
        self.onQuit = onQuit
        self.getShowMenuBarIcon = getShowMenuBarIcon
        self.setShowMenuBarIcon = setShowMenuBarIcon
        self.getAllowed = getAllowed
        self.setAllowed = setAllowed
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 488),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        build()
        canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            DispatchQueue.main.async {
                self?.checkUpdatesButton.isEnabled = updater.canCheckForUpdates
            }
        }
    }

    /// Brings the window forward with the current settings.
    func show() {
        refreshLaunchState()
        menuBarIconSwitch.setOn(getShowMenuBarIcon())
        refreshUpdateState()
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
        // The title is drawn here instead of by the system, so it's centered and in the main text color
        // (the system's is greyer). The window still has its title, for Mission Control and VoiceOver.
        window.titleVisibility = .hidden
        if let titleBar = window.standardWindowButton(.closeButton)?.superview {
            let title = NSTextField(labelWithString: window.title)
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            title.textColor = .labelColor
            title.alignment = .center
            title.translatesAutoresizingMaskIntoConstraints = false
            titleBar.addSubview(title)
            NSLayoutConstraint.activate([
                title.centerXAnchor.constraint(equalTo: titleBar.centerXAnchor),
                title.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor)])
        }
        guard let content = window.contentView else { return }
        content.wantsLayer = true
        let width = Self.listWidth

        // The options: a rounded box with a switch on the right of each row, like System Settings.
        launchSwitch.onChange = { [weak self] _ in self?.launchAtLoginChanged() }
        menuBarIconSwitch.onChange = { [weak self] isOn in self?.setShowMenuBarIcon(isOn) }

        let optionsCard = RoundedListBox(frame: NSRect(x: Self.margin, y: 0, width: width, height: 81),
                                         backgroundColor: Theme.cardBackground)
        func addOption(_ title: String, _ toggle: GreenSwitch, to card: NSView, y: CGFloat) {   // each row is 40 tall
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            label.frame = NSRect(x: 14, y: y + 11.5, width: width - 14 - 70, height: 17)
            toggle.setAccessibilityLabel(title)
            toggle.frame.origin = NSPoint(x: width - 14 - toggle.frame.width, y: y + (40 - toggle.frame.height) / 2)
            card.addSubview(label)
            card.addSubview(toggle)
        }
        addOption("Launch at login", launchSwitch, to: optionsCard, y: 41)

        let optionsDivider = NSBox(frame: NSRect(x: 14, y: 40, width: width - 28, height: 1))
        optionsDivider.boxType = .separator
        optionsCard.addSubview(optionsDivider)

        addOption("Show menu bar icon", menuBarIconSwitch, to: optionsCard, y: 0)

        let listTitle = NSTextField(labelWithString: "Allowed to keep the display on")
        listTitle.font = .boldSystemFont(ofSize: 13)
        listTitle.frame = NSRect(x: Self.margin, y: 0, width: width, height: 17)

        let listNote = NSTextField(wrappingLabelWithString:
            "The display sleeps even when something asks to keep it on, except for these apps. You can also click an item in the menu to add it.")
        listNote.font = .systemFont(ofSize: 11)
        listNote.textColor = .secondaryLabelColor
        listNote.frame = NSRect(x: Self.margin, y: 0, width: width, height: 30)

        // The tabs, in a capsule with a Liquid Glass active pill. Then the About tab: the app's icon, its
        // name, version, a line about it, update controls, and the copyright.
        tabBar.titles = ["General", "About"]
        tabBar.onSelect = { [weak self] index in self?.switchTab(to: index) }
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
        let taglineLabel = centered(Self.tagline, size: 13, height: 20)

        // Updates card on the About tab: Check for Updates… row on top, Automatically check for updates switch below.
        let updatesCard = RoundedListBox(frame: NSRect(x: Self.margin, y: 0, width: width, height: 81),
                                         backgroundColor: Theme.cardBackground)

        let checkUpdatesLabel = NSTextField(labelWithString: "Software updates")
        checkUpdatesLabel.font = .systemFont(ofSize: 13)
        checkUpdatesLabel.frame = NSRect(x: 14, y: 41 + 11.5, width: width - 14 - 170, height: 17)
        updatesCard.addSubview(checkUpdatesLabel)

        checkUpdatesButton.title = "Check for Updates…"
        checkUpdatesButton.bezelStyle = .push
        checkUpdatesButton.controlSize = .regular
        checkUpdatesButton.font = .systemFont(ofSize: 13)
        checkUpdatesButton.target = self
        checkUpdatesButton.action = #selector(checkForUpdatesClicked)
        checkUpdatesButton.sizeToFit()
        checkUpdatesButton.frame.origin = NSPoint(
            x: width - 14 - checkUpdatesButton.frame.width,
            y: 41 + (40 - checkUpdatesButton.frame.height) / 2)
        updatesCard.addSubview(checkUpdatesButton)

        let updatesDivider = NSBox(frame: NSRect(x: 14, y: 40, width: width - 28, height: 1))
        updatesDivider.boxType = .separator
        updatesCard.addSubview(updatesDivider)

        autoUpdatesSwitch.onChange = { [weak self] isOn in self?.autoUpdatesChanged(isOn) }
        addOption("Automatically check for updates", autoUpdatesSwitch, to: updatesCard, y: 0)

        let copyrightLabel = centered((info?["NSHumanReadableCopyright"] as? String) ?? "",
                                      size: 11, color: .secondaryLabelColor, height: 14)

        // Quit button below the list on the General tab, for quitting when the menu bar icon is hidden.
        quitButton.title = "Quit"
        quitButton.bezelStyle = .push
        quitButton.controlSize = .regular
        quitButton.font = .systemFont(ofSize: 13)
        quitButton.target = self
        quitButton.action = #selector(quitClicked)
        quitButton.sizeToFit()
        let quitInsets = quitButton.alignmentRectInsets
        let quitVisualWidth = quitButton.frame.width - quitInsets.left - quitInsets.right
        let quitVisualHeight = quitButton.frame.height - quitInsets.top - quitInsets.bottom
        let quitVisualX = Self.margin + width - quitVisualWidth
        quitButton.frame.origin = NSPoint(x: quitVisualX - quitInsets.left, y: Self.margin - quitInsets.bottom)
        bottomSpace = (Self.margin + quitVisualHeight + 14).rounded()

        // How far each one sits below the top edge of the window (the y of its bottom edge is height - this).
        pinned = [(tabsHolder, 52),
                  (optionsCard, 149), (listTitle, 188), (listNote, 220),
                  (aboutIcon, 172), (nameLabel, 208), (versionLabel, 228), (taglineLabel, 258),
                  (updatesCard, 358), (copyrightLabel, 392)]
        // While the window changes height, these move with it by themselves (the pinned views stay a fixed
        // distance from the top edge, the list keeps its bottom and top). If the window moved first and the
        // views were put right afterwards, each frame would show them a little off, which looked like jiggling.
        for (view, _) in pinned { view.autoresizingMask = [.minYMargin] }
        listBox.autoresizingMask = [.height]
        scroll.autoresizingMask = [.width, .height]
        generalViews = [optionsCard, listTitle, listNote, listBox, quitButton]
        aboutViews = [aboutIcon, nameLabel, versionLabel, taglineLabel, updatesCard, copyrightLabel]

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
        emptyNote.textColor = .secondaryLabelColor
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

    /// How tall the window's content is on a tab. On General the list shows all the apps, but never
    /// fewer than minRows or more than maxRows rows (or what fits on the screen).
    private func contentHeight(general: Bool) -> CGFloat {
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let fits = Int(((screen?.height ?? 800) - Self.topSpace - bottomSpace - Self.barHeight - 1 - 40) / Self.rowHeight)
        let cap = max(4, min(Self.maxRows, fits))
        let rows = min(max(allowed.count, Self.minRows), cap)
        let listHeight = CGFloat(rows) * Self.rowHeight + Self.barHeight + 1
        return general ? Self.topSpace + listHeight + bottomSpace : Self.aboutHeight
    }

    /// The window's current content height.
    private var currentContentHeight: CGFloat {
        window.contentRect(forFrameRect: window.frame).height
    }

    /// Gives the window this content height. Its top edge stays at `top` (where it is now, if nil).
    private func setContentHeight(_ height: CGFloat, top: CGFloat? = nil, display: Bool = true) {
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let old = window.frame
        let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 440, height: height)).size
        var frame = NSRect(x: old.minX, y: (top ?? old.maxY) - size.height, width: size.width, height: size.height)
        if let screen, frame.minY < screen.minY { frame.origin.y = screen.minY }   // don't run off the bottom
        window.setFrame(frame, display: display)
    }

    /// Puts everything where it belongs in a window whose content is this tall: the views stay a fixed
    /// distance below the top edge, and the list takes whatever room is left.
    private func applyLayout(height: CGFloat) {
        for (view, fromTop) in pinned { view.frame.origin.y = height - fromTop }
        let listHeight = max(Self.barHeight + 1, height - Self.topSpace - bottomSpace)
        listBox.frame = NSRect(x: Self.margin, y: bottomSpace, width: Self.listWidth, height: listHeight)
        let scrollHeight = listHeight - Self.barHeight - 1
        scroll.frame = NSRect(x: 0, y: Self.barHeight + 1, width: Self.listWidth, height: scrollHeight)
        emptyNote.frame = NSRect(x: 0, y: Self.barHeight + 1 + (scrollHeight - 17) / 2, width: Self.listWidth, height: 17)
    }

    /// Sizes the window and the list for the number of apps, right away.
    private func layoutContent() {
        finishTransition()
        let height = contentHeight(general: tabBar.selected == 0)
        setContentHeight(height, display: false)
        applyLayout(height: height)
        window.displayIfNeeded()
    }

    // MARK: Switching tabs

    /// What is going on while the window changes from one tab to the other.
    private struct Transition {
        let start: Date
        let fromHeight: CGFloat
        let toHeight: CGFloat
        let top: CGFloat                       // the y of the window's top edge, which stays put
        let fromPosition: CGFloat              // where the tab's highlight starts and ends (0 is the first tab)
        let toPosition: CGFloat
        let direction: CGFloat                 // 1 when moving to the right-hand tab: the content moves left
        let incoming: [NSView]
        let outgoing: [NSView]
        let baseX: [ObjectIdentifier: CGFloat]  // where each view sits when it isn't sliding
    }
    private var transition: Transition?
    private var transitionLink: CADisplayLink?
    private static let transitionDuration: TimeInterval = 0.32
    private static let slideDistance: CGFloat = 60   // how far the content slides while it fades

    deinit {
        transitionLink?.invalidate()
    }

    /// Moves to a tab: the highlight in the tab bar slides across, the window grows or shrinks, and the
    /// old content slides out while the new content slides in.
    private func switchTab(to index: Int) {
        finishTransition()
        let general = index == 0
        let outgoing = general ? aboutViews : generalViews
        let incoming = general ? generalViews : aboutViews
        guard outgoing.contains(where: { !$0.isHidden }) else { return }   // already showing this tab

        // The window is as tall as the tab it's leaving until the new one takes over.
        let fromHeight = currentContentHeight
        let toHeight = contentHeight(general: general)
        var bases: [ObjectIdentifier: CGFloat] = [:]
        for view in incoming + outgoing { bases[ObjectIdentifier(view)] = view.frame.origin.x }
        bases[ObjectIdentifier(listBox)] = Self.margin

        for view in incoming {
            view.alphaValue = 0
            view.isHidden = false
        }
        let moving = Transition(start: Date(), fromHeight: fromHeight, toHeight: toHeight,
                                top: window.frame.maxY,
                                fromPosition: general ? 1 : 0, toPosition: general ? 0 : 1,
                                direction: general ? -1 : 1,
                                incoming: incoming, outgoing: outgoing, baseX: bases)
        transition = moving

        // Respect the "Reduce motion" accessibility setting: change tabs at once.
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finishTransition()
            return
        }
        show(moving, progress: 0)
        let link = window.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        transitionLink = link
    }

    /// One frame of the transition.
    @objc private func step(_ link: CADisplayLink) {
        guard let t = transition else { finishTransition(); return }
        let linear = min(1, Date().timeIntervalSince(t.start) / Self.transitionDuration)
        if linear >= 1 { finishTransition(); return }
        let e = CGFloat(1 - pow(1 - linear, 3))   // starts fast, ends slowly
        show(t, progress: e)
    }

    /// Everything as it looks when the transition is `progress` (0 to 1) of the way through.
    private func show(_ t: Transition, progress e: CGFloat) {
        // Whole points only, matching NSWindow.setFrame's integer point alignment.
        let height = (t.fromHeight + (t.toHeight - t.fromHeight) * e).rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setContentHeight(height, top: t.top, display: false)
        applyLayout(height: currentContentHeight)
        tabBar.pillPosition = t.fromPosition + (t.toPosition - t.fromPosition) * e
        for view in t.outgoing {
            view.frame.origin.x = (t.baseX[ObjectIdentifier(view)] ?? view.frame.origin.x) - t.direction * Self.slideDistance * e
            view.alphaValue = 1 - e
        }
        for view in t.incoming {
            view.frame.origin.x = (t.baseX[ObjectIdentifier(view)] ?? view.frame.origin.x) + t.direction * Self.slideDistance * (1 - e)
            view.alphaValue = e
        }
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.commit()
    }

    /// Ends a transition that is running, with everything where it ends up.
    private func finishTransition() {
        transitionLink?.invalidate()
        transitionLink = nil
        guard let t = transition else { return }
        transition = nil
        show(t, progress: 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in t.outgoing {
            view.isHidden = true
            view.alphaValue = 1
            // Back to where it normally sits, otherwise it would start from the slid-out spot next time.
            if let x = t.baseX[ObjectIdentifier(view)] { view.frame.origin.x = x }
        }
        for view in t.incoming { view.alphaValue = 1 }
        tabBar.pillPosition = nil
        window.displayIfNeeded()
        CATransaction.commit()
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

    /// The capsule behind the tabs, styled with `Theme.tabBackground`.
    private func makeTabHolder(for bar: NSView) -> NSView {
        let frame = NSRect(x: (440 - 200) / 2, y: 0, width: 200, height: 32)
        return TabCapsuleView(frame: frame, content: bar)
    }

    /// Shows the General or the About tab and sizes the window for it, without any animation.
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
        launchSwitch.setOn(SMAppService.mainApp.status == .enabled)
    }

    private func refreshUpdateState() {
        autoUpdatesSwitch.setOn(updater.automaticallyChecksForUpdates)
        checkUpdatesButton.isEnabled = updater.canCheckForUpdates
    }

    private func autoUpdatesChanged(_ isOn: Bool) {
        updater.automaticallyChecksForUpdates = isOn
        if !isOn {
            updater.automaticallyDownloadsUpdates = false
        }
    }

    @objc private func checkForUpdatesClicked() {
        onCheckForUpdates()
    }

    @objc private func quitClicked() {
        onQuit()
    }

    private func launchAtLoginChanged() {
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



/// A capsule container behind the Preferences tabs, using `Theme.tabBackground`
/// and the same separator border as `RoundedListBox`.
private final class TabCapsuleView: NSView {
    override var wantsUpdateLayer: Bool { true }

    init(frame: NSRect, content: NSView) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = frame.height / 2
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        content.frame = bounds
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Colors are resolved for the current light or dark appearance.
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.tabBackground.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// The two tabs at the top of the Preferences window: the names side by side, with a Liquid Glass pill
/// behind the selected one tinted with `Theme.tabPill`.
final class TabBarView: NSView {
    var titles: [String] = [] { didSet { rebuildLabels() } }
    var selected = 0 { didSet { updatePill() } }
    var onSelect: ((Int) -> Void)?

    /// Where the highlight is while it's sliding, as a position between the tabs (0 is the first tab,
    /// 1 the second, 0.5 halfway). Nil when it's resting on the selected tab.
    var pillPosition: CGFloat? { didSet { updatePill() } }

    private static let inset: CGFloat = 3   // space between the capsule's edge and the pill

    private var labels: [NSTextField] = []
    /// The pill as a piece of Liquid Glass (macOS 26 and later). Before that (or when inactive) the pill is drawn in draw(_:).
    private var glassPill: NSView?
    /// In Dark Mode, softens `glassPill`'s bright interior down to `Theme.tabPill` while preserving the Liquid Glass rim.
    private var darkGlassTint: NSView?
    private let darkGlassFill = CALayer()
    private var keyObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.style = .clear
            addSubview(glass)   // added before the labels, so they sit on top of it
            glassPill = glass

            let tint = NSView(frame: .zero)
            tint.wantsLayer = true
            tint.layer?.masksToBounds = true
            tint.layer?.addSublayer(darkGlassFill)
            addSubview(tint)
            darkGlassTint = tint
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        for token in keyObservers { NotificationCenter.default.removeObserver(token) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for token in keyObservers { NotificationCenter.default.removeObserver(token) }
        keyObservers.removeAll()
        if let window {
            let nc = NotificationCenter.default
            keyObservers = [
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    self?.updatePill()
                },
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    self?.updatePill()
                },
            ]
        }
        updatePill()
    }

    /// Every title has the same weight and the main text color, so nothing changes while the pill slides.
    private func rebuildLabels() {
        for label in labels { label.removeFromSuperview() }
        labels = titles.map { title in
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = .labelColor
            label.alignment = .center
            addSubview(label)
            return label
        }
        needsLayout = true
        updatePill()
    }

    private var segmentWidth: CGFloat {
        titles.isEmpty ? 0 : (bounds.width - 2 * Self.inset) / CGFloat(titles.count)
    }

    /// Where the pill is right now.
    private var pillRect: NSRect {
        let position = pillPosition ?? CGFloat(selected)
        return NSRect(x: Self.inset + position * segmentWidth, y: Self.inset,
                      width: segmentWidth, height: bounds.height - 2 * Self.inset)
    }

    private var isDarkMode: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var showsGlass: Bool {
        !titles.isEmpty && (window?.isKeyWindow ?? false)
    }

    private func updatePill() {
        let rect = pillRect
        let activeGlass = showsGlass
        if #available(macOS 26.0, *), let glass = glassPill as? NSGlassEffectView {
            // Hide NSGlassEffectView when the window is inactive so it does not enter its subdued
            // state and blend into Theme.tabBackground in Light Mode; draw(_:) keeps the pill crisp.
            glass.isHidden = !activeGlass
            glass.frame = rect
            glass.cornerRadius = rect.height / 2
        }
        if let tint = darkGlassTint {
            let showDarkTint = activeGlass && isDarkMode
            tint.isHidden = !showDarkTint
            tint.frame = rect
            tint.layer?.cornerRadius = rect.height / 2
            if showDarkTint {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let fillBounds = NSRect(origin: .zero, size: rect.size).insetBy(dx: 1.5, dy: 1.5)
                let fillRadius = max(0, fillBounds.height / 2)
                darkGlassFill.frame = fillBounds
                darkGlassFill.cornerRadius = fillRadius
                darkGlassFill.shadowOffset = .zero
                darkGlassFill.shadowRadius = 1.5
                darkGlassFill.shadowOpacity = 0.9
                darkGlassFill.shadowPath = CGPath(roundedRect: NSRect(origin: .zero, size: fillBounds.size),
                                                  cornerWidth: fillRadius, cornerHeight: fillRadius, transform: nil)
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    darkGlassFill.backgroundColor = Theme.tabPill.withAlphaComponent(0.85).cgColor
                    darkGlassFill.shadowColor = Theme.tabPill.cgColor
                }
                CATransaction.commit()
            }
        }
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        for (i, label) in labels.enumerated() {
            let height = label.intrinsicContentSize.height
            label.frame = NSRect(x: Self.inset + CGFloat(i) * segmentWidth, y: (bounds.height - height) / 2,
                                 width: segmentWidth, height: height)
        }
        updatePill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePill()
    }

    /// The active tab pill, drawn behind `glassPill` when the window is active and directly when
    /// inactive (or pre-macOS 26) so the pill keeps its color in both Light and Dark Mode.
    override func draw(_ dirtyRect: NSRect) {
        guard !titles.isEmpty else { return }
        let rect = pillRect
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        Theme.tabPill.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        if isDarkMode && (!showsGlass || glassPill == nil) {
            let borderRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let border = NSBezierPath(roundedRect: borderRect, xRadius: borderRect.height / 2, yRadius: borderRect.height / 2)
            border.lineWidth = 1
            NSColor.separatorColor.setStroke()
            border.stroke()
        }
    }

    // The whole bar takes the clicks, not the labels on top of it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}   // so the click reaches mouseUp

    override func mouseUp(with event: NSEvent) {
        guard !titles.isEmpty else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location), bounds.width > 0 else { return }
        let index = min(titles.count - 1, max(0, Int(location.x / (bounds.width / CGFloat(titles.count)))))
        if index != selected {
            selected = index
            onSelect?(index)
        }
    }
}
