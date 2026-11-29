// Touchbridge.app — menu-bar app around the touch engine (Engine.swift).
//
// Lives in the menu bar (no Dock icon). On first launch it asks to start at
// login and shows a setup window that walks through the two permissions macOS
// requires. Settings are kept in UserDefaults.

import AppKit
import ServiceManagement

let helpURL = URL(string: "https://github.com/innamhunzai/touchbridge#readme")!

enum Key {
    static let enabled = "enabled"
    static let invertScroll = "invertScroll"
    static let displayName = "displayName"
    static let launchedBefore = "launchedBefore"
}

func symbol(_ name: String, _ description: String) -> NSImage? {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
    image?.isTemplate = true
    return image
}

// ---------------------------------------------------------------- setup window

final class SetupWindowController: NSWindowController {
    struct Row {
        let icon = NSImageView()
        let button = NSButton()
    }

    private let heading = NSTextField(labelWithString: "")
    private let accessibilityRow = Row()
    private let inputRow = Row()
    private var timer: Timer?
    var onAllGranted: (() -> Void)?

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Set up Touchbridge"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildContent() {
        heading.font = .systemFont(ofSize: 17, weight: .semibold)

        let intro = NSTextField(wrappingLabelWithString:
            "macOS needs your OK before Touchbridge can turn touches into clicks. " +
            "Click each Open Settings button, then switch Touchbridge on in the list that appears.")
        intro.preferredMaxLayoutWidth = 470

        let rows = NSStackView(views: [
            makeRow(accessibilityRow, title: "Accessibility",
                    detail: "Lets touches click, drag and scroll.",
                    action: #selector(openAccessibility)),
            makeRow(inputRow, title: "Input Monitoring",
                    detail: "Lets Touchbridge read the touchscreen.",
                    action: #selector(openInputMonitoring)),
        ])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 14

        let note = NSTextField(wrappingLabelWithString:
            "Also connect the monitor's USB cable (the square USB-B end goes into the monitor). " +
            "Touch data travels over USB, not the video cable.")
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 12)
        note.preferredMaxLayoutWidth = 470

        let done = NSButton(title: "Done", target: self, action: #selector(closeWindow))
        done.keyEquivalent = "\r"
        let buttons = NSStackView(views: [NSView(), done])
        buttons.distribution = .fill

        let stack = NSStackView(views: [heading, intro, rows, note, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 520),
        ])
        window?.contentView = content
    }

    private func makeRow(_ row: Row, title: String, detail: String, action: Selector) -> NSView {
        row.icon.symbolConfiguration = .init(pointSize: 20, weight: .regular)
        row.icon.widthAnchor.constraint(equalToConstant: 26).isActive = true

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.textColor = .secondaryLabelColor
        let text = NSStackView(views: [titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2

        row.button.title = "Open Settings"
        row.button.bezelStyle = .rounded
        row.button.target = self
        row.button.action = action

        let h = NSStackView(views: [row.icon, text, NSView(), row.button])
        h.spacing = 12
        h.widthAnchor.constraint(equalToConstant: 472).isActive = true
        return h
    }

    func present() {
        refresh()
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    private func set(_ row: Row, granted: Bool) {
        row.icon.image = NSImage(systemSymbolName: granted ? "checkmark.circle.fill" : "circle",
                                 accessibilityDescription: granted ? "Allowed" : "Not allowed yet")
        row.icon.contentTintColor = granted ? .systemGreen : .tertiaryLabelColor
        row.button.isHidden = granted
    }

    private func refresh() {
        let ax = accessibilityGranted()
        let im = inputMonitoringGranted()
        set(accessibilityRow, granted: ax)
        set(inputRow, granted: im)
        heading.stringValue = ax && im ? "All set. Touch the screen to try it." : "Allow Touchbridge to use your touchscreen"
        if ax && im { onAllGranted?() }
    }

    @objc private func openAccessibility() {
        _ = accessibilityGranted(prompt: true)   // adds Touchbridge to the list
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    @objc private func openInputMonitoring() {
        requestInputMonitoring()                 // adds Touchbridge to the list
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    private func open(_ s: String) {
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
    }

    @objc private func closeWindow() {
        timer?.invalidate()
        timer = nil
        window?.close()
    }
}

// ---------------------------------------------------------------- app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let defaults = UserDefaults.standard
    var statusItem: NSStatusItem!
    var setup: SetupWindowController?
    var retryTimer: Timer?

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        defaults.register(defaults: [Key.enabled: true, Key.invertScroll: false])
        options.invertScroll = defaults.bool(forKey: Key.invertScroll)
        options.displayName = defaults.string(forKey: Key.displayName)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        onConnectionChange = { [weak self] in self?.updateIcon() }

        if offerMoveToApplications() { return }

        if !defaults.bool(forKey: Key.launchedBefore) {
            defaults.set(true, forKey: Key.launchedBefore)
            try? SMAppService.mainApp.register()   // start at login by default
        }

        if !accessibilityGranted() || !inputMonitoringGranted() { showSetup() }

        // Keep trying to open the device: covers permissions granted later and
        // a monitor plugged in after launch.
        retryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.ensureRunning() }
        ensureRunning()
        updateIcon()
    }

    func applicationWillTerminate(_ note: Notification) {
        stopEngine()
    }

    // Reopening the app from Finder or Launchpad shows the setup window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSetup()
        return false
    }

    func ensureRunning() {
        if enabled && !engineRunning { startEngine() }
        updateIcon()
    }

    // ------------------------------------------------------------ status

    enum Status { case paused, needsPermission, notConnected, working }

    var status: Status {
        if !enabled { return .paused }
        if !engineRunning || !accessibilityGranted() { return .needsPermission }
        if connectedDevices == 0 { return .notConnected }
        return .working
    }

    func updateIcon() {
        guard let button = statusItem?.button else { return }
        switch status {
        case .working:
            button.image = symbol("hand.tap.fill", "Touchbridge: working")
            button.appearsDisabled = false
        case .paused:
            button.image = symbol("hand.raised.slash", "Touchbridge: paused")
            button.appearsDisabled = true
        case .needsPermission:
            button.image = symbol("exclamationmark.triangle", "Touchbridge: needs permission")
            button.appearsDisabled = false
        case .notConnected:
            button.image = symbol("hand.tap", "Touchbridge: touchscreen not connected")
            button.appearsDisabled = true
        }
    }

    // ------------------------------------------------------------ menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusText: String
        switch status {
        case .working: statusText = "Touchscreen connected"
        case .paused: statusText = "Paused"
        case .needsPermission: statusText = "Needs permission. Choose Set Up…"
        case .notConnected: statusText = "Touchscreen not found. Check the USB cable."
        }
        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        add(menu, "Enabled", #selector(toggleEnabled), on: enabled)
        add(menu, "Invert Scrolling", #selector(toggleInvertScroll), on: options.invertScroll)

        let screenItem = NSMenuItem(title: "Touch Screen", action: nil, keyEquivalent: "")
        let screens = NSMenu()
        let auto = NSMenuItem(title: "Automatic" + (options.displayName == nil ? autoSuffix() : ""),
                              action: #selector(chooseScreen(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = options.displayName == nil ? .on : .off
        screens.addItem(auto)
        screens.addItem(.separator())
        for s in NSScreen.screens {
            let item = NSMenuItem(title: s.localizedName, action: #selector(chooseScreen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s.localizedName
            item.state = options.displayName == s.localizedName ? .on : .off
            screens.addItem(item)
        }
        screenItem.submenu = screens
        menu.addItem(screenItem)

        add(menu, "Start at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        add(menu, "Set Up…", #selector(showSetup))
        add(menu, "Help", #selector(openHelp))
        add(menu, "About Touchbridge", #selector(showAbout))
        menu.addItem(.separator())
        add(menu, "Quit Touchbridge", #selector(quit), key: "q")
    }

    private func autoSuffix() -> String {
        if let s = targetScreen() { return " (\(s.localizedName))" }
        return ""
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, on: Bool? = nil, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let on { item.state = on ? .on : .off }
        menu.addItem(item)
        return item
    }

    @objc func toggleEnabled() {
        enabled.toggle()
        if enabled { startEngine() } else { stopEngine() }
        updateIcon()
    }

    @objc func toggleInvertScroll() {
        options.invertScroll.toggle()
        defaults.set(options.invertScroll, forKey: Key.invertScroll)
    }

    @objc func chooseScreen(_ sender: NSMenuItem) {
        options.displayName = sender.representedObject as? String
        defaults.set(options.displayName, forKey: Key.displayName)
    }

    @objc func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    @objc func showSetup() {
        if setup == nil {
            setup = SetupWindowController()
            setup?.onAllGranted = { [weak self] in
                guard let self, self.enabled, !engineRunning else { return }
                startEngine()
                self.updateIcon()
            }
        }
        setup?.present()
    }

    @objc func openHelp() { NSWorkspace.shared.open(helpURL) }

    @objc func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string:
                "Makes USB touchscreen monitors such as the Dell P2418HT work on macOS.\n" +
                "Not affiliated with Dell or LG Display."),
        ])
    }

    @objc func quit() { NSApp.terminate(nil) }

    // ------------------------------------------------------------ install location

    /// Running from the disk image (or a quarantined copy macOS moved aside)
    /// breaks start-at-login and permissions, so ask the user to move it first.
    func offerMoveToApplications() -> Bool {
        let path = Bundle.main.bundlePath
        guard path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Move Touchbridge to Applications"
        alert.informativeText = "Drag Touchbridge into the Applications folder, then open it from there. " +
            "It can't start at login or keep its permissions while it runs from here."
        alert.addButton(withTitle: "Open Applications Folder")
        alert.addButton(withTitle: "Quit")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
        }
        NSApp.terminate(nil)
        return true
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
