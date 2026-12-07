// CommandH: make Cmd+H work when the frontmost app is the last visible app.
//
// macOS refuses to hide an app when every other regular app is hidden. Every
// route to the hide (NSRunningApplication, AppleScript, Accessibility, private
// LaunchServices calls) is checked in the same place and gets refused, and
// forcing it just unhides the next app in line.
//
// Two ways around it, picked in settings:
//
// Hide the App (default): the rule only counts regular (Dock) apps. So whenever
// at most one other app is visible, CommandH turns itself into a regular app
// with a nearly invisible window. The last real app is then no longer "last",
// and the app's own Cmd+H hides it normally. The cost is a Dock icon while the
// stand-in is active. Regular apps always get one; there is no way around that.
//
// Show Desktop: CommandH stays out of the Dock. While the front app is the last
// visible one, it claims Cmd+H as a global hotkey and triggers the system's
// Show Desktop, which slides the windows to the screen edges. Cmd+H again
// brings them back.
//
// Separately, some apps (CapCut, say) have no Hide command at all, so Cmd+H
// does nothing in them even with other apps showing. For the apps the user
// lists in settings, CommandH claims Cmd+H while one is frontmost and hides it
// with NSRunningApplication.hide(), which works on any app but the last one;
// the stand-in above covers that case.

import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI
import os // DEBUG-STANDIN

let standInLog = Logger(subsystem: "com.mattsenter.CommandH", category: "standin") // DEBUG-STANDIN

// MARK: - Show Desktop (private Dock API, no permissions needed)

#if APP_STORE
// The Mac App Store build (APP_STORE, set in project.yml) leaves Show Desktop
// out: it is a private Dock call, and App Review rejects private API use.
private enum ShowDesktop {
    static let isAvailable = false
    static func toggle() {}
}
#else
private enum ShowDesktop {
    private typealias SendFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void
    private static let send: SendFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW),
              let sym = dlsym(handle, "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(sym, to: SendFn.self)
    }()

    static var isAvailable: Bool { send != nil }

    static func toggle() {
        guard let send else { NSSound.beep(); return }
        send("com.apple.showdesktop.awake" as CFString, nil)
    }
}
#endif

// MARK: - Global Cmd+H hotkey (Carbon, no permissions needed)

private final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            Unmanaged<HotKey>.fromOpaque(userData!).takeUnretainedValue().action()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func register() {
        guard ref == nil else { return }
        let id = EventHotKeyID(signature: OSType(0x434D_4448), id: 1) // "CMDH"
        RegisterEventHotKey(UInt32(kVK_ANSI_H), UInt32(cmdKey), id, GetApplicationEventTarget(), 0, &ref)
    }

    func unregister() {
        guard let ref else { return }
        UnregisterEventHotKey(ref)
        self.ref = nil
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusVisibilityObservation: NSKeyValueObservation?
    private var settingStatusVisibility = false
    private var enabledItem: NSMenuItem!
    private var hideAppItem: NSMenuItem?
    private var showDesktopItem: NSMenuItem?
    private var menuBarItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private lazy var hotKey = HotKey { [weak self] in self?.hotKeyPressed() }
    /// What the claimed Cmd+H does right now; decided in update().
    private var hotKeyShowsDesktop = false

    /// Set only by the explicit Quit items. Every other quit collapses to the menu bar.
    private var isQuitting = false
    private var settingsOpen = false
    private var standingIn = false
    /// The regular app most recently activated, CommandH included.
    private var lastActiveRegularApp: pid_t?
    /// Focus moved from CommandH to another regular app, but CommandH has not
    /// resigned active yet.
    private var reorderPending = false
    /// Apps whose windows a Space switch took off screen: Finder and Spotify on
    /// the desktop while a fullscreen app has its own Space, say. The window
    /// list only covers the current Space, so without this they look invisible
    /// and CommandH stands in next to them.
    private var appsOnOtherSpaces: Set<pid_t> = []
    /// Window owners from the last two updates. The update for an activation can
    /// run after the Space switch it caused, so the one before it still has the
    /// apps the switch left behind.
    private var recentWindowOwners: [Set<pid_t>] = []

    private let defaults = UserDefaults.standard

    private var enabled: Bool {
        get { defaults.object(forKey: Keys.enabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.enabled) }
    }

    private var method: HideMethod {
        get {
            guard ShowDesktop.isAvailable else { return .hideApp }
            return defaults.string(forKey: Keys.method).flatMap(HideMethod.init) ?? .hideApp
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.method) }
    }

    /// Bundle IDs of apps with no Hide command of their own.
    private var forceHideApps: Set<String> {
        Set(defaults.stringArray(forKey: Keys.forceHideApps) ?? [])
    }

    private var showInMenuBar: Bool {
        get { defaults.object(forKey: Keys.showInMenuBar) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.showInMenuBar) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        buildStatusMenu()

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(self, selector: #selector(update), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(otherAppActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(activeSpaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didResignActive), name: NSApplication.didResignActiveNotification, object: nil)
        // The settings window and the menu both write to UserDefaults.
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification, object: nil)
        update()

        // Opened by hand (Finder, Spotlight, Launchpad): show settings. Opened at login: stay quiet.
        if !launchedAtLogin { showSettings() }
    }

    // Opening the app again while it runs, or clicking its Dock icon, shows settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    // A stray Cmd+Q (or Quit from the Dock or a script) collapses to the menu bar
    // instead of terminating. Only the Quit items, and logout, restart or shutdown,
    // actually quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isQuitting || systemIsEndingSession { return .terminateNow }
        collapseToTray()
        return .terminateCancel
    }

    /// Logout, restart and shutdown send a quit event with a reason attached.
    private var systemIsEndingSession: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEQuitApplication else { return false }
        return event.attributeDescriptor(forKeyword: kAEQuitReason) != nil
    }

    @objc private func quitApp() {
        isQuitting = true
        NSApp.terminate(nil)
    }

    private var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    @objc private func settingsChanged() {
        update()
        refreshMenu()
    }

    /// Regular apps other than CommandH that are not hidden and have a window on
    /// screen. A regular app with no windows (a tray app that keeps its Dock
    /// icon, like premail) still counts for macOS's rule, but it can't take focus
    /// after a hide: macOS hands focus to Finder or another hidden app instead and
    /// unhides it. So it must not keep CommandH from standing in.
    ///
    /// Apps with windows on another Space count too (see appsOnOtherSpaces).
    private func visibleOtherApps(withWindows: Set<pid_t>) -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isHidden && !$0.isTerminated && $0.processIdentifier != me
                && withWindows.contains($0.processIdentifier)
        }
    }

    /// Owners of normal (layer 0) windows on screen. Owner and layer need no
    /// Screen Recording permission; only window titles do.
    private static func pidsWithOnScreenWindows() -> Set<pid_t> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else { return [] }
        return Set(list.compactMap { info in
            guard info[kCGWindowLayer] as? Int == 0 else { return nil }
            return (info[kCGWindowOwnerPID] as? Int).map(pid_t.init)
        })
    }

    /// Owners of normal windows anywhere: on screen, on another Space,
    /// minimized or ordered out.
    private static func pidsWithAnyWindow() -> Set<pid_t> {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else { return [] }
        return Set(list.compactMap { info in
            guard info[kCGWindowLayer] as? Int == 0 else { return nil }
            return (info[kCGWindowOwnerPID] as? Int).map(pid_t.init)
        })
    }

    /// The apps that had windows on screen and no longer do were left on the
    /// Space just switched away from. Arriving on their Space puts them back on
    /// screen, and update() takes them out of the set again.
    @objc private func activeSpaceChanged() {
        let left = recentWindowOwners.reduce(into: Set<pid_t>()) { $0.formUnion($1) }
        appsOnOtherSpaces.formUnion(left.subtracting(Self.pidsWithOnScreenWindows()))
        update()
    }

    @objc private func update() {
        let onScreen = Self.pidsWithOnScreenWindows()
        recentWindowOwners = (recentWindowOwners + [onScreen]).suffix(2)
        appsOnOtherSpaces.subtract(onScreen)
        // Quit apps, and apps whose last window closed while on another Space.
        if !appsOnOtherSpaces.isEmpty {
            appsOnOtherSpaces.formIntersection(Self.pidsWithAnyWindow())
        }
        let visible = visibleOtherApps(withWindows: onScreen.union(appsOnOtherSpaces))

        // Hide the App: stand in as a visible regular app while at most one other
        // app is visible. Staying regular after the last app is hidden matters:
        // dropping back to accessory then would make macOS unhide something.
        let standIn = enabled && method == .hideApp && visible.count <= 1
        standingIn = standIn
        // The settings window also needs a Dock icon while it is open.
        let policy: NSApplication.ActivationPolicy = standIn || settingsOpen ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
        // A hidden CommandH does not count as visible, so it can't stand in.
        if standIn && NSApp.isHidden {
            if settingsOpen { settingsWindow.close() }
            NSApp.unhideWithoutActivation()
        }
        // Without a window, macOS hands focus to Finder after the hide and
        // unhides it. A nearly invisible window makes CommandH the next app.
        if standIn { placeholder.orderFront(nil) } else { placeholder.orderOut(nil) }

        // Show Desktop: claim Cmd+H only while the front app is the last visible one.
        let front = NSWorkspace.shared.frontmostApplication
        let frontIsLast = visible.count == 1 && visible[0].processIdentifier == front?.processIdentifier
        hotKeyShowsDesktop = enabled && method == .showDesktop && ShowDesktop.isAvailable && frontIsLast
        // Force hide: claim Cmd+H while the front app is one the user listed as
        // having no Hide command.
        let forceHide = enabled && front?.bundleIdentifier.map(forceHideApps.contains) == true
        if hotKeyShowsDesktop || forceHide {
            hotKey.register()
        } else {
            hotKey.unregister()
        }
        standInLog.notice("update front=\(front?.localizedName ?? "-", privacy: .public) visible=\(visible.map { $0.localizedName ?? "?" }.joined(separator: ","), privacy: .public) standIn=\(standIn) policy=\(NSApp.activationPolicy().rawValue) hidden=\(NSApp.isHidden) active=\(NSApp.isActive) placeholderVisible=\(self.placeholder.isVisible) onScreen=\(self.placeholder.occlusionState.contains(.visible))") // DEBUG-STANDIN
    }

    /// Cmd+H while CommandH holds the hotkey. Show Desktop wins when both apply:
    /// a listed app that is also the last one showing can't be hidden without
    /// the stand-in, which Show Desktop mode never uses.
    private func hotKeyPressed() {
        if hotKeyShowsDesktop {
            ShowDesktop.toggle()
        } else {
            NSWorkspace.shared.frontmostApplication?.hide()
        }
    }

    /// After the last app is hidden, CommandH is the active app. Once the user
    /// switches away, it would sit second in Cmd+Tab, the slot a single Cmd+Tab
    /// lands on, and cost an extra keystroke to skip. Leaving and rejoining the
    /// regular apps puts it at the far end of the switcher instead.
    ///
    /// Only when a regular app takes over. A menu bar app's panel (Weatherling,
    /// say) is not a visible app, so leaving then would make macOS unhide the
    /// last app, which steals focus and closes the panel.
    ///
    /// And only when the switch is away from CommandH. Hiding the second to last
    /// app activates the last one while CommandH was never active; moving it to
    /// the far end then puts the hidden app ahead of it, and hiding the last app
    /// unhides that one instead of landing on CommandH.
    @objc private func otherAppActivated(_ note: Notification) {
        guard let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              activated.activationPolicy == .regular else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        let previous = lastActiveRegularApp
        lastActiveRegularApp = activated.processIdentifier
        reorderPending = false
        guard standingIn && !settingsOpen,
              previous == me,
              activated.processIdentifier != me else { return }
        // This notification usually lands before CommandH itself resigns
        // active, and the flip is ignored while it is still active. Wait for
        // the resign in that case.
        if NSApp.isActive {
            reorderPending = true
        } else {
            moveToEndOfSwitcher()
        }
    }

    @objc private func didResignActive() {
        guard reorderPending else { return }
        reorderPending = false
        moveToEndOfSwitcher()
    }

    private func moveToEndOfSwitcher() {
        DispatchQueue.main.async {
            guard self.standingIn && !self.settingsOpen && !NSApp.isActive else { return }
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async { self.update() }
        }
    }

    private lazy var placeholder: NSWindow = {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless], backing: .buffered, defer: false)
        w.backgroundColor = NSColor.black.withAlphaComponent(0.01)
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        // VoiceOver lands here after the last app hides. Without this it says
        // only "In window, content is empty".
        w.setAccessibilityTitle("CommandH")
        let note = NSView()
        note.setAccessibilityElement(true)
        note.setAccessibilityRole(.staticText)
        note.setAccessibilityValue(String(localized: "CommandH stands in here so the last app can hide. Press Cmd+Tab to switch apps.", comment: "Spoken by VoiceOver only, in CommandH's invisible stand-in window after the last app hides. Cmd+Tab is the key combination; keep it as is."))
        w.contentView = note
        return w
    }()

    // MARK: Settings window

    private lazy var settingsWindow: NSWindow = {
        let view = SettingsView(onQuit: { [weak self] in self?.quitApp() }).toggleStyle(.switch)
        let hosting = NSHostingController(rootView: view)
        // Sizing is left to the window, so it opens at the minimum and can grow.
        hosting.sizingOptions = []
        let w = NSWindow(contentViewController: hosting)
        w.title = String(localized: "CommandH Preferences", comment: "Settings window title.")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(SettingsView.minimumSize)
        w.contentMinSize = SettingsView.minimumSize
        w.titlebarAppearsTransparent = true
        w.backgroundColor = .windowBackgroundColor
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        return w
    }()

    @objc private func showSettings() {
        settingsOpen = true
        update()
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === settingsWindow else { return }
        settingsOpen = false
        // Flip the policy on the next runloop tick; done synchronously while the
        // app is frontmost, the Dock ignores it and the icon lingers.
        DispatchQueue.main.async { self.update() }
    }

    /// Cmd+Q and Cmd+W: close settings and drop out of the Dock and Cmd+Tab,
    /// keeping only the menu bar icon. While standing in, CommandH must stay a
    /// visible regular app, so it only closes the window.
    @objc private func collapseToTray() {
        if settingsOpen { settingsWindow.close() }
        if !standingIn { NSApp.hide(nil) }
        DispatchQueue.main.async { self.update() }
    }

    /// Cmd+H: an ordinary Hide, unless CommandH is standing in for the last
    /// app. Hiding it then would undo the stand-in, so just close the window.
    @objc private func hideFromKeyboard() {
        if standingIn {
            collapseToTray()
        } else {
            NSApp.hide(nil)
        }
    }

    // MARK: Menus

    // Shown while CommandH is the active app (settings open, or standing in).
    private func buildMainMenu() {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "Preferences…", comment: "Menu item that opens the settings window."), action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        // Cmd+H is an ordinary Hide; Cmd+W and Cmd+Q collapse to the menu bar.
        appMenu.addItem(withTitle: String(localized: "Hide CommandH", comment: "App menu item (Cmd+H)."), action: #selector(hideFromKeyboard), keyEquivalent: "h").target = self
        appMenu.addItem(withTitle: String(localized: "Close Window", comment: "App menu item (Cmd+W)."), action: #selector(collapseToTray), keyEquivalent: "w").target = self
        appMenu.addItem(withTitle: String(localized: "Close and Keep Running", comment: "App menu item on Cmd+Q: closes the window but CommandH keeps running."), action: #selector(collapseToTray), keyEquivalent: "q").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit CommandH", comment: "Menu item that really quits the app."), action: #selector(quitApp), keyEquivalent: "").target = self
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        let main = NSMenu()
        main.addItem(appItem)
        NSApp.mainMenu = main
    }

    private func buildStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = makeMenuBarIcon()

        let menu = NSMenu()
        enabledItem = menu.addItem(withTitle: String(localized: "Enabled", comment: "Menu bar menu checkbox and settings switch that turns CommandH on or off."), action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self

        #if !APP_STORE
        let methodMenu = NSMenu()
        let hideAppItem = methodMenu.addItem(withTitle: String(localized: "Hide the App (Dock icon appears)", comment: "Menu bar submenu choice: hide the last app; CommandH briefly shows a Dock icon."), action: #selector(chooseHideApp), keyEquivalent: "")
        let showDesktopItem = methodMenu.addItem(withTitle: String(localized: "Show Desktop (no Dock icon)", comment: "Menu bar submenu choice: use the system Show Desktop instead. Show Desktop is the macOS feature name; use its official localized name."), action: #selector(chooseShowDesktop), keyEquivalent: "")
        hideAppItem.target = self
        showDesktopItem.target = self
        if !ShowDesktop.isAvailable { showDesktopItem.action = nil }
        self.hideAppItem = hideAppItem
        self.showDesktopItem = showDesktopItem
        let methodItem = menu.addItem(withTitle: String(localized: "When Cmd+H Can't Hide", comment: "Menu bar submenu title for choosing how the last app is handled."), action: nil, keyEquivalent: "")
        methodItem.submenu = methodMenu
        #endif

        menu.addItem(.separator())
        menuBarItem = menu.addItem(withTitle: String(localized: "Show in Menu Bar", comment: "Menu bar menu checkbox that shows or hides the menu bar icon."), action: #selector(toggleMenuBar), keyEquivalent: "")
        menuBarItem.target = self
        loginItem = menu.addItem(withTitle: String(localized: "Open at Login", comment: "Menu bar menu checkbox that starts CommandH at login."), action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(withTitle: String(localized: "Preferences…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Quit CommandH"), action: #selector(quitApp), keyEquivalent: "q").target = self
        // Open at Login can change in the settings window or System Settings,
        // neither of which tells the menu. Re-read every state as it opens.
        menu.delegate = self
        statusItem.menu = menu

        statusItem.isVisible = showInMenuBar
        // Cmd-dragging the icon out of the menu bar turns the setting off too.
        statusVisibilityObservation = statusItem.observe(\.isVisible) { [weak self] item, _ in
            guard let self, item.isVisible != self.showInMenuBar else { return }
            self.showInMenuBar = item.isVisible
        }
        refreshMenu()
    }

    private func refreshMenu() {
        // Setting isVisible makes AppKit write its own defaults key, which posts
        // didChangeNotification and lands back here before isVisible reads the new
        // value. Without the guard that loops until the stack overflows.
        if !settingStatusVisibility && statusItem.isVisible != showInMenuBar {
            settingStatusVisibility = true
            statusItem.isVisible = showInMenuBar
            settingStatusVisibility = false
        }
        enabledItem.state = enabled ? .on : .off
        hideAppItem?.state = method == .hideApp ? .on : .off
        showDesktopItem?.state = method == .showDesktop ? .on : .off
        menuBarItem.state = showInMenuBar ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func menuNeedsUpdate(_ menu: NSMenu) { refreshMenu() }

    @objc private func toggleEnabled() { enabled.toggle() }
    @objc private func chooseHideApp() { method = .hideApp }
    @objc private func chooseShowDesktop() { method = .showDesktop }
    @objc private func toggleMenuBar() { showInMenuBar.toggle() }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSSound.beep()
        }
        refreshMenu()
        NotificationCenter.default.post(name: .openAtLoginChanged, object: nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
