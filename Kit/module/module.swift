//
//  module.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 09/04/2020.
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

public struct module_c {
    public var name: String
    public var icon: NSImage?
    
    public var defaultState: Bool = false
    internal var defaultWidget: widget_t = .unknown
    internal var availableWidgets: [widget_t] = []
    
    internal var widgetsConfig: NSDictionary = NSDictionary()
    internal var settingsConfig: NSDictionary = NSDictionary()
    internal var previewConfig: NSDictionary = NSDictionary()
    internal var summaryConfig: NSDictionary = NSDictionary()
    
    public var hasPreview: Bool { self.previewConfig["available"] as? Bool ?? false }
    public var hasSummary: Bool { self.summaryConfig["menu_bar"] as? Bool ?? false }
    
    init(in path: String) {
        let dict: NSDictionary = NSDictionary(contentsOfFile: path)!
        
        if let name = dict["Name"] as? String {
            self.name = name
        } else {
            fatalError("failed to initialize module, name is missing")
        }
        
        if let state = dict["State"] as? Bool {
            self.defaultState = state
        }
        if let symbol = dict["Symbol"] as? String {
            self.icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        if self.icon == nil, let symbol = dict["AlternativeSymbol"] as? String {
            self.icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        
        if let widgetsDict = dict["Widgets"] as? NSDictionary {
            var list: [String: Int] = [:]
            self.widgetsConfig = widgetsDict
            
            for widgetName in widgetsDict.allKeys {
                if let widget = widget_t(rawValue: widgetName as! String) {
                    let widgetDict = widgetsDict[widgetName as! String] as! NSDictionary
                    if widgetDict["Default"] as! Bool {
                        self.defaultWidget = widget
                    }
                    var order = 0
                    if let o = widgetDict["Order"] as? Int {
                        order = o
                    }
                    
                    list[widgetName as! String] = order
                }
            }
            
            self.availableWidgets = list.sorted(by: { $0.1 < $1.1 }).map{ (widget_t(rawValue: $0.key) ?? .unknown) }
        }
        
        if let settingsDict = dict["Settings"] as? NSDictionary {
            self.settingsConfig = settingsDict
        }
        
        if let previewDict = dict["Preview"] as? NSDictionary {
            self.previewConfig = previewDict
        }
        
        if let summaryDict = dict["Summary"] as? NSDictionary {
            self.summaryConfig = summaryDict
        }
    }
}

open class Module {
    public static var computeContent: ((String) -> Popup_p?)?
    public static var computeModeActive = false

    public var config: module_c
    
    public var available: Bool = false
    public var enabled: Bool = false
    
    public var menuBar: MenuBar
    /// The settings page. It is built the first time it is shown, so a launch does not pay for a view
    /// tree, with all its menus, for every module.
    public var window: Window? {
        if let window = self.builtWindow { return window }
        guard self.available else { return nil }
        let window = Window(
            config: self.config,
            widgets: self.menuBar.widgets,
            modulePreview: self.previewView,
            moduleSettings: self.settingsView,
            popupSettings: self.popupView,
            notificationsSettings: self.notificationsView
        )
        window.setState(self.enabled)
        self.builtWindow = window
        return window
    }
    private var builtWindow: Window? = nil
    public let portal: Portal_p?
    
    public var name: String { config.name }
    public var combinedPosition: Int {
        get { Store.shared.int(key: "\(self.name)_position", defaultValue: 0) }
        set { Store.shared.set(key: "\(self.name)_position", value: newValue) }
    }
    public var userDefaults: UserDefaults? = UserDefaults(suiteName: "\(Bundle.main.object(forInfoDictionaryKey: "TeamId") as! String).eu.exelban.Stats.widgets")
    
    public var popupKeyboardShortcut: [UInt16] { self.popupView?.keyboardShortcut ?? [] }
    public var popupContent: Popup_p? { self.popupView }

    public func setPopupExternallyVisible(_ visible: Bool) {
        guard self.available, self.popupVisible != visible else { return }
        self.popupVisible = visible
        self.updateReaderVisibility()
    }

    public func restorePopupContent() {
        self.popup?.restoreOwnContent()
    }
    
    public let moduleType: ModuleType
    
    private var settingsView: Settings_v? = nil
    private var popup: PopupWindow? = nil
    private var popupView: Popup_p? = nil
    private var notificationsView: NotificationsWrapper? = nil
    private var previewView: PreviewWrapper? = nil
    
    private let log: NextLog
    private var readers: [Reader_p] = []
    private var popupVisible = false
    private var settingsVisible = false
    
    public var summaryCallback: ((ModuleType, Double?) -> Void)? = nil
    
    private var pauseState: Bool {
        get { Store.shared.bool(key: "pause", defaultValue: false) }
        set { Store.shared.set(key: "pause", value: newValue) }
    }
    
    public init(
        moduleType: ModuleType,
        popup: Popup_p? = nil,
        settings: Settings_v? = nil,
        portal: Portal_p? = nil,
        notifications: NotificationsWrapper? = nil,
        preview: PreviewWrapper? = nil
    ) {
        self.moduleType = moduleType
        self.portal = portal
        self.config = module_c(in: Bundle(for: type(of: self)).path(forResource: "config", ofType: "plist")!)
        
        self.log = NextLog.shared.copy(category: self.config.name)
        self.settingsView = settings
        self.popupView = popup
        self.notificationsView = notifications
        self.previewView = preview
        self.menuBar = MenuBar(moduleName: self.config.name)
        self.available = self.isAvailable()
        self.enabled = Store.shared.bool(key: "\(self.config.name)_state", defaultValue: self.config.defaultState)
        self.userDefaults?.set(self.enabled, forKey: "\(self.config.name)_state")
        
        if !self.available {
            debug("Module is not available", log: self.log)
            
            if self.enabled {
                self.enabled = false
                Store.shared.set(key: "\(self.config.name)_state", value: false)
            }
            
            return
        } else if self.pauseState {
            self.disable()
        }
        
        NotificationCenter.default.addObserver(self, selector: #selector(listenForMouseDownInSettings), name: .clickInSettings, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForModuleToggle), name: .toggleModule, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForPopupToggle), name: .togglePopup, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForToggleWidget), name: .toggleWidget, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForWindowOpen), name: .openWindow, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForDemandChange), name: .readerDemandChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForComputeVisibility), name: .computeVisibilityChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForSharedConsumers), name: .remoteState, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForSharedConsumers), name: .toggleOneView, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(listenForSharedConsumers), name: .moduleRearrange, object: nil)

        // swiftlint:disable empty_count
        if self.config.widgetsConfig.count != 0 {
            // swiftlint:enable empty_count
            self.initWidgets()
        } else {
            debug("Module started without widget", log: self.log)
        }
        
        self.popup = PopupWindow(title: self.config.name, module: self.moduleType, view: self.popupView, visibilityCallback: self.popupVisibilityCallback)
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    // load function which call when app start
    public func mount() {
        guard self.enabled else { return }
        self.startReaders()
        self.menuBar.enable()
    }
    
    // disable module
    public func unmount() {
        self.enabled = false
        self.available = false
    }
    
    // terminate function which call before app termination
    public func terminate() {
        self.willTerminate()
        self.readers.forEach{
            $0.stop()
            $0.terminate()
        }
        self.menuBar.disable()
        debug("Module terminated", log: self.log)
    }
    
    // function to call before module terminate
    open func willTerminate() {}
    
    // set module state to enabled
    public func enable() {
        guard self.available else { return }
        
        self.enabled = true
        Store.shared.set(key: "\(self.config.name)_state", value: true)
        self.userDefaults?.set(true, forKey: "\(self.config.name)_state")
        self.startReaders()
        self.menuBar.enable()
        self.builtWindow?.setState(self.enabled)
        debug("Module enabled", log: self.log)
    }
    
    // set module state to disabled
    public func disable() {
        guard self.available else { return }
        
        self.enabled = false
        self.summaryCallback(nil)
        if !self.pauseState { // omit saving the disable state when toggle by pause, need for resume state restoration
            Store.shared.set(key: "\(self.config.name)_state", value: false)
            self.userDefaults?.set(false, forKey: "\(self.config.name)_state")
        }
        self.readers.forEach {
            $0.lock()
            $0.stop()
        }
        self.popupVisible = false
        self.menuBar.disable()
        self.builtWindow?.setState(self.enabled)
        self.popup?.setIsVisible(false)
        debug("Module disabled", log: self.log)
    }
    
    public func setReaders(_ list: [Reader_p?]) {
        self.readers = list.filter({ $0 != nil }).map({ $0! as Reader_p })
    }
    
    /// Whether anything shows module summaries. Set by the combined-modules view.
    public static var summaryNeeded: () -> Bool = { true }
    
    public func summaryCallback(_ value: Double?) {
        guard self.config.hasSummary, value == nil || Module.summaryNeeded() else { return }
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.summaryCallback?(self.moduleType, value)
        }
    }
    
    // determine if module is available (can be overrided in module)
    open func isAvailable() -> Bool { return true }
    
    // load the widget and set up. Calls when module init
    private func initWidgets() {
        guard self.available else { return }
        
        self.config.availableWidgets.forEach { (widgetType: widget_t) in
            if let widget = widgetType.new(
                module: self.config.name,
                config: self.config.widgetsConfig,
                defaultWidget: self.config.defaultWidget,
                icon: self.config.icon
            ) {
                self.menuBar.append(widget)
            }
        }
    }
    
    // call when popup appear/disappear
    private func popupVisibilityCallback(_ state: Bool) {
        if state { ScreenPresence.noteInteraction() }
        self.popupVisible = state
        self.updateReaderVisibility()
    }

    @objc private func listenForWindowOpen(_ notification: Notification) {
        guard let state = notification.userInfo?["state"] as? Bool else { return }
        if state { ScreenPresence.noteInteraction() }
        self.settingsVisible = state && (notification.userInfo?["module"] as? String == self.config.name)
        self.updateReaderVisibility()
    }
    
    /// Whether the popup is on screen, including when Compute shows this module's content.
    public var isPopupVisible: Bool { self.popupVisible }
    /// Whether this module's settings page is on screen.
    public var isSettingsVisible: Bool { self.settingsVisible }
    
    /// Whether the combined-modules popup, which shows every module's portal, is on screen.
    public private(set) static var portalsVisible: Bool = false
    
    public static func setPortalsVisible(_ visible: Bool) {
        guard Module.portalsVisible != visible else { return }
        Module.portalsVisible = visible
        NotificationCenter.default.post(name: .readerDemandChanged, object: nil, userInfo: ["module": "*"])
    }
    
    /// Whether something outside the popup and settings page shows this module's main readings:
    /// a menu bar widget, the combined summary, Stats Remote, or the macOS desktop widgets.
    /// Readers add their own consumers (notifications, background history) in `demand`.
    public var hasBackgroundConsumers: Bool {
        self.hasBackgroundConsumers()
    }

    /// `hasBackgroundConsumers`, for a reader that only some widgets, or neither the summary nor the
    /// desktop widgets, use.
    public func hasBackgroundConsumers(widgets: (SWidget) -> Bool = { _ in true }, summary: Bool = true, desktopWidgets: Bool = true) -> Bool {
        if SystemStats.shared.wantsMetrics(module: self.config.name) { return true }
        // Everything else shows the readings on this Mac's screen.
        guard ScreenPresence.isSeen else { return false }
        if self.menuBar.activeWidgets.contains(where: widgets) { return true }
        if summary && self.config.hasSummary && Module.summaryNeeded() { return true }
        return desktopWidgets && (self.userDefaults?.bool(forKey: "systemWidgetsUpdates_state") ?? false)
    }

    /// Whether something needs this module's readings while nobody can see the screen: Stats Remote,
    /// an enabled notification, history that records in the background, or a module's own consumer.
    private var hasUnseenConsumers: Bool {
        if SystemStats.shared.wantsMetrics(module: self.config.name) { return true }
        if self.notificationsView?.watchesAnything == true { return true }
        if let popup = self.popupView as? PopupWrapper, popup.historyRecordings.contains(where: \.needsDataWhileHidden) { return true }
        return self.needsReadingsWhileUnseen
    }

    /// A module's own reason to keep reading while nobody can see the screen, such as a running
    /// total that must not miss time.
    open var needsReadingsWhileUnseen: Bool { false }

    /// A reader runs only while something will show its result: the popup, the settings page, or a
    /// consumer named by the reader's `demand` (widgets, notifications, background history).
    private func readerIsNeeded(_ reader: Reader_p) -> Bool {
        guard self.enabled else { return false }
        let seen = ScreenPresence.isSeen
        guard seen || self.hasUnseenConsumers else { return false }
        // Regular readers can enter sleep mode while either view is already open.
        let shared = reader.sleep || (!reader.popup && !reader.preview)
        if seen && self.popupVisible && (reader.popup || shared) { return true }
        if seen && self.settingsVisible && (reader.preview || shared) { return true }
        if seen && Module.portalsVisible && self.portal != nil && shared { return true }
        if let demand = reader.demand { return demand() }
        return !reader.popup && !reader.preview && !reader.sleep
    }

    private func startReaders() {
        self.readers.forEach { reader in
            reader.initStoreValues(title: self.config.name)
            if self.readerIsNeeded(reader) {
                reader.unlock()
            } else {
                reader.lock()
            }
            // A locked reader stays idle, but still sets up what it listens to, such as power events.
            reader.start()
        }
        self.readerDemandDidChange()
    }
    
    /// Called on the main thread after the module re-checked what its readers must do, for modules
    /// that also narrow what a running reader reads.
    open func readerDemandDidChange() {}
    
    private func updateReaderVisibility() {
        self.readers.forEach { reader in
            let needed = self.readerIsNeeded(reader)
            // Only a change starts or pauses a reader: some readers reset state when they start.
            if needed {
                reader.unlock()
                guard !reader.active else { return }
                reader.initStoreValues(title: self.config.name)
                reader.start()
            } else {
                reader.lock()
                guard reader.active else { return }
                reader.pause()
            }
        }
        self.readerDemandDidChange()
    }
    
    /// Re-checks which readers must run, after a widget, notification or history setting changed.
    public func refreshReaderDemand() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshReaderDemand() }
            return
        }
        guard self.enabled else { return }
        self.updateReaderVisibility()
    }
    
    @objc private func listenForDemandChange(_ notification: Notification) {
        let module = notification.userInfo?["module"] as? String
        guard module == self.config.name || module == "*" else { return }
        self.refreshReaderDemand()
    }
    
    /// Stats Remote, the combined view and the module order can change what any reader serves,
    /// including while nobody can see the screen.
    @objc private func listenForSharedConsumers() {
        self.refreshReaderDemand()
    }

    @objc private func listenForComputeVisibility() {
        guard self.config.name == "CPU" || self.config.name == "GPU" else { return }
        self.refreshReaderDemand()
    }
    
    @objc private func listenForPopupToggle(_ notification: Notification) {
        guard let popup = self.popup,
              let name = notification.userInfo?["module"] as? String,
              let buttonOrigin = notification.userInfo?["origin"] as? CGPoint,
              let buttonCenter = notification.userInfo?["center"] as? CGFloat,
              self.config.name == name else {
            return
        }
        
        var reopen: Bool = false
        if let widget = notification.userInfo?["widget"] as? widget_t {
            reopen = popup.openedBy != nil && popup.openedBy != widget
            popup.openedBy = widget
        }
        
        if popup.occlusionState.rawValue == 8192 || reopen {
            if self.config.name == "CPU" {
                if Module.computeModeActive, let page = notification.userInfo?["computePage"] as? String {
                    popup.setComputeSlider(true, page: page)
                    if let view = Module.computeContent?(page) {
                        popup.showComputeContent(view)
                    }
                    NotificationCenter.default.post(name: .computePopupPage, object: nil, userInfo: ["module": page])
                } else {
                    popup.setComputeSlider(false, page: "CPU")
                    popup.restoreOwnContent()
                }
            }
            popup.contentView?.invalidateIntrinsicContentSize()
            
            let windowCenter = popup.contentView!.intrinsicContentSize.width / 2
            var x = buttonOrigin.x - windowCenter + buttonCenter
            let y = buttonOrigin.y - popup.contentView!.intrinsicContentSize.height - 3
            
            let buttonPoint = NSPoint(x: buttonOrigin.x + buttonCenter, y: buttonOrigin.y)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(buttonPoint) }) ?? NSScreen.main {
                if x + popup.contentView!.intrinsicContentSize.width > screen.frame.maxX {
                    x = screen.frame.maxX - popup.contentView!.intrinsicContentSize.width - 3
                }
                if x < screen.frame.minX {
                    x = screen.frame.minX + 3
                }
            }
            
            popup.setFrameOrigin(NSPoint(x: x, y: y))
            popup.orderFrontRegardless()
            popup.makeKey()
        } else {
            popup.locked = false
            popup.openedBy = nil
            popup.setIsVisible(false)
        }
    }
    
    @objc private func listenForModuleToggle(_ notification: Notification) {
        if let name = notification.userInfo?["module"] as? String {
            if name == self.config.name {
                if let state = notification.userInfo?["state"] as? Bool {
                    if state && !self.enabled {
                        self.enable()
                    } else if !state && self.enabled {
                        self.disable()
                    }
                } else {
                    if self.enabled {
                        self.disable()
                    } else {
                        self.enable()
                    }
                }
            }
            
            if self.pauseState == true {
                self.pauseState = false
                NotificationCenter.default.post(name: .pause, object: nil, userInfo: ["state": false])
            }
        }
    }
    
    @objc private func listenForMouseDownInSettings() {
        if let popup = self.popup, popup.isVisible && !popup.locked {
            self.popup?.setIsVisible(false)
        }
    }
    
    @objc private func listenForToggleWidget(_ notification: Notification) {
        guard let name = notification.userInfo?["module"] as? String, name == self.config.name else {
            return
        }
        let isEmpty = self.menuBar.widgets.filter({ $0.isActive }).isEmpty
        if !isEmpty && !self.enabled {
            NotificationCenter.default.post(name: .toggleModule, object: nil, userInfo: ["module": self.config.name, "state": true])
        }
        self.refreshReaderDemand()
    }
}
