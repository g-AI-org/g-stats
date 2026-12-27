//
//  AppDelegate.swift
//  Stats
//
//  Created by Serhiy Mytrovtsiy on 28.05.2019.
//  Copyright © 2019 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

import Kit
import UserNotifications

import CPU
import RAM
import Disk
import Net
import Battery
import Sensors
import GPU
import Bluetooth
import Clock
import Remote

let updater = Updater(github: "exelban/stats", url: "https://api.mac-stats.com/release/latest")
var modules: [Module] = [
    CPU(),
    GPU(),
    RAM(),
    Disk(),
    Sensors(),
    Network(),
    Battery(),
    Bluetooth(),
    Clock(),
    Remote()
]

@main
class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    internal var settingsWindow: SettingsWindow?
    internal var updateWindow: UpdateWindow?
    internal var setupWindow: SetupWindow?
    internal var supportWindow: SupportWindow?
    
    internal var menuBarItem: NSStatusItem? = nil
    internal var combinedView: CombinedView = CombinedView()
    internal var modulesMounted: Bool = false
    
    internal let updateActivity = NSBackgroundActivityScheduler(identifier: "eu.exelban.Stats.updateCheck")
    internal let supportActivity = NSBackgroundActivityScheduler(identifier: "eu.exelban.Stats.support")
    internal let supportRetryActivity = NSBackgroundActivityScheduler(identifier: "eu.exelban.Stats.supportRetry")
    
    internal var clickInNotification: Bool = false
    
    internal var pauseState: Bool {
        Store.shared.bool(key: "pause", defaultValue: false)
    }
    
    private var startTS: Date?
    private var launchStart: Date?
    private var keyMonitors: [Any] = []

    static func main() {
        #if DEBUG
        if CommandLine.arguments == [CommandLine.arguments[0], "--register-local-login"] {
            do {
                if try LaunchAtLogin.registerLocalInstall() {
                    print("Start at login is enabled for \(Bundle.main.bundlePath)")
                    exit(0)
                }
                print("Check g-stats in System Settings → General → Login Items & Extensions.")
            } catch {
                print("Could not register g-stats at login: \(error.localizedDescription)")
            }
            exit(1)
        }
        #endif
        let launchStart = Date()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        delegate.launchStart = launchStart
        app.delegate = delegate
        app.run()
    }
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        let startingPoint = self.launchStart ?? Date()
        
        self.suppressStatusBarTilingConstraintUpdates()
        self.parseArguments()
        self.parseVersion()
        SMCHelper.shared.checkForUpdate()
        // Before the readers start, so they know whether anyone can see their results.
        ScreenPresence.start()
        self.setup {
            ComputeBar.shared.install()
            modules.reversed().forEach{ $0.mount() }
            self.modulesMounted = true
            self.showSettingsIfNoActiveWidgets()
            self.ensureSettingsWindow().open(module: "Dashboard")
            #if DEBUG
            DispatchQueue.main.async { self.reportHILReadiness() }
            #endif
        }
        self.defaultValues()
        self.icon()
        
        NotificationCenter.default.addObserver(self, selector: #selector(listenForAppPause), name: .pause, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleToggleSettings), name: .toggleSettings, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleRemoteAuthenticated), name: .remoteAuthenticated, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleRemoteUpdate), name: .remoteUpdate, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handlePopupVisibility), name: .popupVisibilityChanged, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(updateKeyMonitors), name: .keyboardShortcutsChanged, object: nil)
        self.updateKeyMonitors()
        self.observeDockIconWindows()
        
        info("Stats started in \((startingPoint.timeIntervalSinceNow * -1).rounded(toPlaces: 4)) seconds")
        self.startTS = Date()
    }

    #if DEBUG
    private func reportHILReadiness(attempt: Int = 0, didOpenCompute: Bool = false) {
        let args = CommandLine.arguments
        func argument(_ flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
            return args[index + 1]
        }
        guard let receipt = argument("--hil-receipt"),
              let launch = Bundle.main.object(forInfoDictionaryKey: "GStatsHILLaunch") as? String,
              let source = Bundle.main.object(forInfoDictionaryKey: "GStatsHILSource") as? String else { return }

        var page = ""
        var controls: [String] = []
        if argument("--hil-page") == "Compute popup" {
            let compute = ComputeBar.shared
            var opened = didOpenCompute
            if !opened, compute.canOpenPopupForHIL {
                compute.openPopup(page: "CPU")
                opened = true
            }
            (page, controls) = compute.hilPopupSnapshot()
            if page.isEmpty, attempt < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.reportHILReadiness(attempt: attempt + 1, didOpenCompute: opened)
                }
                return
            }
        } else if let requested = argument("--hil-page"), requested.hasSuffix(" popup"),
                  let module = modules.first(where: { "\($0.config.name) popup" == requested && $0.enabled }) {
            var opened = didOpenCompute
            if !opened {
                opened = module.menuBar.clickForPopup()
            }
            if let window = NSApp.windows.first(where: { $0 is PopupWindow && $0.title == module.config.name && $0.isVisible }),
               let content = window.contentView {
                content.layoutSubtreeIfNeeded()
                let visibleBounds = content.convert(content.bounds, to: nil)
                func labeledControls(in view: NSView) -> [String] {
                    guard !view.isHidden, view.convert(view.bounds, to: nil).intersects(visibleBounds) else { return [] }
                    if let control = view as? NSControl, let label = control.accessibilityLabel() {
                        return [label]
                    }
                    return view.subviews.flatMap(labeledControls(in:))
                }
                (page, controls) = (requested, labeledControls(in: content))
            }
            if page.isEmpty, attempt < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.reportHILReadiness(attempt: attempt + 1, didOpenCompute: opened)
                }
                return
            }
        } else if let requested = argument("--hil-page"), !requested.isEmpty {
            let settings = self.ensureSettingsWindow()
            settings.open(module: requested)
            (page, controls) = settings.hilSnapshot()
        }

        let payload: [String: Any] = [
            "launch": launch, "source": source, "pid": ProcessInfo.processInfo.processIdentifier,
            "bundle": Bundle.main.bundleURL.resolvingSymlinksInPath().path,
            "page": page, "controls": controls
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: receipt), options: .atomic)
        } catch {
            print("HIL readiness receipt failed: \(error.localizedDescription)")
        }
    }
    #endif
    
    func applicationWillTerminate(_ aNotification: Notification) {
        ComputeBar.shared.remove()
        modules.forEach{ $0.terminate() }
        DB.shared.flush()
        SystemStats.shared.terminate()
    }
    
    /// Key events are monitored only while some popup has a keyboard shortcut. Without one, the
    /// global monitor would wake the app on every keystroke in every application for nothing.
    @objc private func updateKeyMonitors() {
        let needed = modules.contains { !$0.popupKeyboardShortcut.isEmpty }
        guard needed == self.keyMonitors.isEmpty else { return }
        guard needed else {
            self.keyMonitors.forEach { NSEvent.removeMonitor($0) }
            self.keyMonitors = []
            return
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            self?.handleKeyEvent(event)
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            self?.handleKeyEvent(event)
            return event
        }
        self.keyMonitors = [global, local].compactMap { $0 }
    }
    
    /// The dock icon depends only on which windows exist, so it is re-checked when one of them changes.
    private func observeDockIconWindows() {
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification
        ]
        names.forEach {
            NotificationCenter.default.addObserver(self, selector: #selector(windowStateChanged), name: $0, object: nil)
        }
    }
    
    @objc private func windowStateChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.canBecomeMain else { return }
        // a closing window is still visible while its notification is delivered
        DispatchQueue.main.async { self.updateDockIcon() }
    }
    
    internal func updateDockIcon() {
        let showDockIcon = Store.shared.bool(key: "dockIcon", defaultValue: false) && NSApp.windows.contains {
            $0.isMiniaturized || ($0.isVisible && $0.canBecomeMain)
        }
        let policy: NSApplication.ActivationPolicy = showDockIcon ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if self.clickInNotification {
            self.clickInNotification = false
            return true
        }
        guard let startTS = self.startTS, Date().timeIntervalSince(startTS) > 2 else { return false }
        
        let window = self.ensureSettingsWindow()
        if flag {
            window.makeKeyAndOrderFront(self)
        } else {
            window.setIsVisible(true)
        }
        
        return true
    }
    
    @objc private func handleToggleSettings(_ notification: Notification) {
        let module = notification.userInfo?["module"] as? String
        self.ensureSettingsWindow().open(module: module)
    }
    
    @objc private func handleRemoteAuthenticated() {
        DispatchQueue.main.async {
            self.checkIfShouldShowSupportWindow()
        }
    }
    
    @objc private func handleRemoteUpdate() {
        DispatchQueue.main.async {
            self.checkForNewVersion(silent: true)
        }
    }
    
    @objc private func handlePopupVisibility(_ notification: Notification) {
        guard let state = notification.userInfo?["state"] as? Bool, !state else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.tryToShowSupportWindow(interaction: true)
        }
    }
    
    private func showSettingsIfNoActiveWidgets() {
        if self.pauseState { return }
        if Store.shared.bool(key: "CombinedModules", defaultValue: false), CombinedModulesWidget.current != .widgets { return }
        let hasActive = modules.contains(where: { $0.enabled != false && $0.available != false && !$0.menuBar.widgets.filter({ $0.isActive }).isEmpty })
        if hasActive { return }
        self.ensureSettingsWindow().setIsVisible(true)
    }
    
    internal func ensureSettingsWindow() -> SettingsWindow {
        if let w = self.settingsWindow { return w }
        let w = SettingsWindow()
        w.onClose = { [weak self] in
            self?.settingsWindow = nil
            self?.tryToShowSupportWindow(interaction: true)
        }
        self.settingsWindow = w
        return w
    }
    
    internal func ensureUpdateWindow() -> UpdateWindow {
        if let w = self.updateWindow { return w }
        let w = UpdateWindow()
        w.onClose = { [weak self] in self?.updateWindow = nil }
        self.updateWindow = w
        return w
    }
    
    internal func ensureSetupWindow() -> SetupWindow {
        if let w = self.setupWindow { return w }
        let w = SetupWindow()
        w.onClose = { [weak self] in self?.setupWindow = nil }
        self.setupWindow = w
        return w
    }
    
    internal func ensureSupportWindow() -> SupportWindow {
        if let w = self.supportWindow { return w }
        let w = SupportWindow()
        w.onClose = { [weak self] in self?.supportWindow = nil }
        self.supportWindow = w
        return w
    }
    
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        self.clickInNotification = true
        
#if !SYSTEM_MANAGER_HOST
        if let uri = response.notification.request.content.userInfo["url"] as? String {
            debug("Downloading new version of app...")
            if let url = URL(string: uri) {
                updater.download(url, completion: { path in
                    updater.install(path: path) { error in
                        if let error {
                            showAlert("Error update Stats", error, .critical)
                        }
                    }
                })
            }
        }
#endif
        
        completionHandler()
    }
}
