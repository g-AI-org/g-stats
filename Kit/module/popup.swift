//
//  popup.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 11/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

public final class PopupCache<T> {
    private let lock = NSLock()
    private var _value: T?
    private var _initialized: Bool = false
    
    public var value: T? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self._value
    }
    public var initialized: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self._initialized
    }
    
    public init() {}
    
    public func apply(_ value: T, visible: Bool, render: (T) -> Void) {
        if self.store(value, visible: visible) {
            render(value)
        }
    }
    
    /// Keeps the latest value and reports whether it should be drawn now.
    fileprivate func store(_ value: T, visible: Bool) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        self._value = value
        let render = visible || !self._initialized
        self._initialized = true
        return render
    }
    
    public func replay(render: (T) -> Void) {
        if let v = self.value { render(v) }
    }
}

public protocol Popup_p: NSView {
    var keyboardShortcut: [UInt16] { get }
    var sizeCallback: ((NSSize) -> Void)? { get set }
    
    func settings() -> NSView?
    
    func appear()
    func disappear()
    func setKeyboardShortcut(_ binding: [UInt16])
}

open class PopupWrapper: NSStackView, Popup_p {
    public var title: String
    public var keyboardShortcut: [UInt16] = []
    open var sizeCallback: ((NSSize) -> Void)? = nil
    
    private let shownLock = NSLock()
    private var shownState: Bool = false
    /// Whether the popup is on screen. Safe to read from reader threads.
    public var isShown: Bool {
        self.shownLock.lock()
        defer { self.shownLock.unlock() }
        return self.shownState
    }
    fileprivate func setShown(_ value: Bool) {
        self.shownLock.lock()
        self.shownState = value
        self.shownLock.unlock()
    }
    
    public init(_ typ: ModuleType, frame: NSRect) {
        self.title = typ.stringValue
        self.keyboardShortcut = Store.shared.array(key: "\(typ.stringValue)_popup_keyboardShortcut", defaultValue: []) as? [UInt16] ?? []
        
        super.init(frame: frame)
    }
    
    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    open func settings() -> NSView? { return nil }
    open func appear() {}
    open func disappear() {}

    /// The popup's history charts, so the module keeps reading for those that record in the
    /// background while nobody can see the screen.
    open var historyRecordings: [HistoryRecording] { [] }

    open func setKeyboardShortcut(_ binding: [UInt16]) {
        self.keyboardShortcut = binding
        Store.shared.set(key: "\(self.title)_popup_keyboardShortcut", value: binding)
        NotificationCenter.default.post(name: .keyboardShortcutsChanged, object: nil)
    }
    
    /// Draws a value if the popup is visible. A hidden popup only keeps it, without waking the main
    /// thread, and `appear()` replays the latest one.
    public func apply<T>(_ value: T, to cache: PopupCache<T>, render: @escaping (T) -> Void) {
        guard cache.store(value, visible: self.isShown) else { return }
        DispatchQueue.main.async {
            if let latest = cache.value {
                render(latest)
            }
        }
    }
    
    public func replay<T>(_ cache: PopupCache<T>, render: (T) -> Void) {
        cache.replay(render: render)
    }
}

public class PopupWindow: NSPanel, NSWindowDelegate {
    public static var makeComputeControls: ((@escaping () -> Void) -> NSView)?

    private let viewController: PopupViewController
    internal var locked: Bool = false
    internal var openedBy: widget_t? = nil
    
    public init(title: String, module: ModuleType, view: Popup_p?, visibilityCallback: @escaping (_ state: Bool) -> Void) {
        self.viewController = PopupViewController(module: module)
        self.viewController.setup(title: title, view: view)
        
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: self.viewController.view.frame.width,
                height: self.viewController.view.frame.height
            ),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        
        self.viewController.visibilityCallback = { [weak self] state in
            self?.locked = false
            visibilityCallback(state)
        }
        
        self.title = title
        self.titleVisibility = .hidden
        self.contentViewController = self.viewController
        self.titlebarAppearsTransparent = true
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.collectionBehavior = .moveToActiveSpace
        self.backgroundColor = .clear
        self.hasShadow = true
        self.setIsVisible(false)
        self.delegate = self
    }
    
    public func setComputeSlider(_ enabled: Bool, page: String) {
        self.viewController.setComputeSlider(enabled, page: page)
    }

    public func showComputeContent(_ view: Popup_p?) {
        self.viewController.showComputeContent(view)
    }

    public func restoreOwnContent() {
        self.viewController.restoreOwnContent()
    }

    public func windowWillMove(_ notification: Notification) {
        self.viewController.setCloseButton(true)
        self.locked = true
    }
    
    public func windowDidResignKey(_ notification: Notification) {
        if self.locked {
            return
        }
        
        self.viewController.setCloseButton(false)
        self.setIsVisible(false)
    }
}

internal class PopupViewController: NSViewController {
    fileprivate var visibilityCallback: (_ state: Bool) -> Void = {_ in }
    private var popup: PopupView
    
    public init(module: ModuleType) {
        self.popup = PopupView(frame: NSRect(
            x: 0,
            y: 0,
            width: Constants.Popup.width + (Constants.Popup.margins * 2),
            height: Constants.Popup.height+Constants.Popup.headerHeight
        ), module: module)
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func loadView() {
        self.view = self.popup
    }
    
    override func viewWillAppear() {
        super.viewWillAppear()
        
        self.popup.appear()
        self.visibilityCallback(true)
        NotificationCenter.default.post(name: .popupVisibilityChanged, object: nil, userInfo: ["state": true])
    }
    
    override func viewWillDisappear() {
        super.viewWillDisappear()
        
        self.popup.disappear()
        self.visibilityCallback(false)
        NotificationCenter.default.post(name: .popupVisibilityChanged, object: nil, userInfo: ["state": false])
    }
    
    fileprivate func setup(title: String, view: Popup_p?) {
        self.title = title
        self.popup.setTitle(title)
        self.popup.setView(view)
    }
    
    fileprivate func setCloseButton(_ state: Bool) {
        self.popup.setCloseButton(state)
    }

    fileprivate func setComputeSlider(_ enabled: Bool, page: String) {
        self.popup.setComputeSlider(enabled, page: page)
    }

    fileprivate func showComputeContent(_ view: Popup_p?) {
        self.popup.showComputeContent(view)
    }

    fileprivate func restoreOwnContent() {
        self.popup.restoreOwnContent()
    }
}

internal class PopupView: NSView {
    private var view: Popup_p? = nil
    private var originalView: Popup_p? = nil
    
    private var foreground: NSVisualEffectView
    private var background: NSView
    
    private let header: HeaderView
    private let body: NSScrollView
    private var computeNavigation: NSStackView?
    private var computePages: NSSegmentedControl?
    private var computePage: String?
    private var computeNavigationHeight: CGFloat {
        guard let navigation = self.computeNavigation, !navigation.isHidden else { return 0 }
        return navigation.fittingSize.height
    }
    private var headerHeight: CGFloat { Constants.Popup.headerHeight + self.computeNavigationHeight }
    
    override var intrinsicContentSize: CGSize {
        return CGSize(width: self.frame.width, height: self.frame.height)
    }
    private var windowHeight: CGFloat?
    private var containerHeight: CGFloat?
    
    init(frame: NSRect, module: ModuleType) {
        self.header = HeaderView(frame: NSRect(
            x: 0,
            y: frame.height - Constants.Popup.headerHeight,
            width: frame.width,
            height: Constants.Popup.headerHeight
        ), module: module)
        self.body = NSScrollView(frame: NSRect(
            x: Constants.Popup.margins,
            y: Constants.Popup.margins,
            width: frame.width - Constants.Popup.margins*2,
            height: frame.height - self.header.frame.height - Constants.Popup.margins*2
        ))
        self.windowHeight = NSScreen.main?.visibleFrame.height
        self.containerHeight = self.body.documentView?.frame.height
        
        self.foreground = NSVisualEffectView(frame: frame)
        self.foreground.material = .titlebar
        self.foreground.blendingMode = .behindWindow
        self.foreground.state = .active
        self.foreground.wantsLayer = true
        self.foreground.layer?.backgroundColor = NSColor.red.cgColor
        self.foreground.layer?.cornerRadius = 6
        
        self.background = NSView(frame: frame)
        self.background.wantsLayer = true
        self.foreground.addSubview(self.background)
        
        super.init(frame: frame)
        
        self.body.drawsBackground = false
        self.body.translatesAutoresizingMaskIntoConstraints = true
        self.body.borderType = .noBorder
        self.body.hasVerticalScroller = true
        self.body.hasHorizontalScroller = false
        self.body.autohidesScrollers = true
        self.body.horizontalScrollElasticity = .none
        
        self.addSubview(self.foreground, positioned: .below, relativeTo: .none)
        self.addSubview(self.header)
        self.addSubview(self.body)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func updateLayer() {
        self.background.layer?.backgroundColor = self.isDarkMode ? .clear : NSColor.white.cgColor
    }
    
    fileprivate func setView(_ view: Popup_p?) {
        self.originalView = view
        self.applyContent(view, appear: false)
    }

    fileprivate func setComputeSlider(_ enabled: Bool, page: String) {
        let wasEnabled = self.computePage != nil
        self.computePage = enabled ? page : nil
        self.header.setComputePage(self.computePage)
        if enabled {
            if self.computeNavigation == nil {
                self.makeComputeNavigation()
            }
            self.computeNavigation?.isHidden = false
            self.computePages?.selectedSegment = page == "GPU" ? 1 : 0
        } else {
            self.computeNavigation?.isHidden = true
        }
        if wasEnabled != enabled { self.resizeForCurrentContent() }
    }

    private func makeComputeNavigation() {
        let pages = NSSegmentedControl(labels: [localizedString("CPU"), localizedString("GPU")],
                                       trackingMode: .selectOne, target: self, action: #selector(self.changeComputePage(_:)))
        pages.segmentStyle = .capsule
        pages.setWidth(72, forSegment: 0)
        pages.setWidth(72, forSegment: 1)
        pages.setAccessibilityLabel(localizedString("CPU/GPU selector"))

        let navigation = NSStackView()
        navigation.orientation = .vertical
        navigation.alignment = .centerX
        navigation.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: Constants.Popup.margins, right: 0)
        navigation.spacing = 8
        if let controls = PopupWindow.makeComputeControls?({ [weak self] in self?.resizeForCurrentContent() }) {
            navigation.addArrangedSubview(controls)
        }
        navigation.addArrangedSubview(pages)
        self.computePages = pages
        self.computeNavigation = navigation
        self.addSubview(navigation)
    }

    @objc private func changeComputePage(_ sender: NSSegmentedControl) {
        guard sender.selectedSegment >= 0 else { return }
        let page = sender.selectedSegment == 1 ? "GPU" : "CPU"
        guard page != self.computePage, let view = Module.computeContent?(page) else { return }
        self.computePage = page
        self.header.setComputePage(page)
        Store.shared.set(key: "Compute_popupPage", value: page)
        self.showComputeContent(view)
        NotificationCenter.default.post(name: .computePopupPage, object: nil, userInfo: ["module": page])
    }

    private func resizeForCurrentContent() {
        guard let view = self.view else { return }
        let top = self.window?.isVisible == true ? self.window?.frame.maxY : nil
        self.recalculateHeight(view.frame.size)
        if let top, let window = self.window {
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: top - window.frame.height))
        }
    }

    fileprivate func showComputeContent(_ view: Popup_p?) {
        self.applyContent(view, appear: true)
    }

    fileprivate func restoreOwnContent() {
        guard let originalView = self.originalView,
              self.view !== originalView || originalView.superview !== self.body.contentView else { return }
        self.applyContent(originalView, appear: false)
    }

    private func applyContent(_ view: Popup_p?, appear: Bool) {
        let previous = self.view
        if appear, let previous, previous !== view {
            (previous as? PopupWrapper)?.setShown(false)
            previous.disappear()
        }
        self.view = view
        
        var isScrollVisible: Bool = false
        var size: NSSize = NSSize(
            width: (view?.frame.width ?? Constants.Popup.width) + (Constants.Popup.margins*2),
            height: (view?.frame.height ?? 0) + self.headerHeight + (Constants.Popup.margins*2)
        )
        
        self.windowHeight = NSScreen.main?.visibleFrame.height // for height recalculate when appear/disappear
        self.containerHeight = self.body.documentView?.frame.height // for scroll diff calculation
        if let screenHeight = NSScreen.main?.visibleFrame.height, size.height > screenHeight {
            size.height = screenHeight - Constants.Widget.height
            isScrollVisible = true
        }
        if let screenWidth = NSScreen.main?.visibleFrame.width, size.width > screenWidth {
            size.width = screenWidth
        }
        
        self.setFrameSize(size)
        self.foreground.setFrameSize(size)
        self.background.setFrameSize(size)
        self.resizeBody(size, scrollVisible: isScrollVisible)
        self.layoutHeader(size)
        
        if let view = view {
            self.body.documentView = view
            view.sizeCallback = { [weak self] size in
                self?.recalculateHeight(size)
            }
            if appear {
                (view as? PopupWrapper)?.setShown(true)
                view.appear()
            }
        }

        let keepTop = appear && self.window?.isVisible == true
        let top = keepTop ? self.window?.frame.maxY : nil
        self.window?.setContentSize(size)
        if let top, let window = self.window {
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x, y: top - window.frame.height))
        }
    }
    
    fileprivate func setTitle(_ newTitle: String) {
        self.header.setTitle(newTitle)
    }
    
    fileprivate func setCloseButton(_ state: Bool) {
        self.header.setCloseButton(state)
    }
    
    internal func appear() {
        (self.view as? PopupWrapper)?.setShown(true)
        self.view?.appear()
        
        self.display()
        self.body.subviews.first?.display()
        
        if let screenHeight = NSScreen.main?.visibleFrame.height, let size = self.body.documentView?.frame.size {
            if screenHeight != self.windowHeight {
                self.recalculateHeight(size)
            }
        }
        
        if let documentView = self.body.documentView {
            documentView.scroll(NSPoint(x: 0, y: documentView.bounds.size.height))
        }
    }
    internal func disappear() {
        self.header.setCloseButton(false)
        (self.view as? PopupWrapper)?.setShown(false)
        self.view?.disappear()
        if self.computePage != nil {
            self.setComputeSlider(false, page: "CPU")
            self.restoreOwnContent()
            NotificationCenter.default.post(name: .computePopupClosed, object: nil)
        }
    }
    
    private func recalculateHeight(_ size: NSSize) {
        var isScrollVisible: Bool = false
        var windowSize: NSSize = NSSize(
            width: size.width + (Constants.Popup.margins*2),
            height: size.height + self.headerHeight + (Constants.Popup.margins*2)
        )
        let h0 = self.containerHeight ?? 0
        
        self.windowHeight = NSScreen.main?.visibleFrame.height // for height recalculate when appear/disappear
        self.containerHeight = self.body.documentView?.frame.height // for scroll diff calculation
        if let screenHeight = NSScreen.main?.visibleFrame.height, windowSize.height > screenHeight {
            windowSize.height = screenHeight - Constants.Widget.height
            isScrollVisible = true
        }
        if let screenWidth = NSScreen.main?.visibleFrame.width, windowSize.width > screenWidth {
            windowSize.width = screenWidth
        }
        
        self.window?.setContentSize(windowSize)
        self.foreground.setFrameSize(windowSize)
        self.background.setFrameSize(windowSize)
        self.resizeBody(windowSize, scrollVisible: isScrollVisible)
        self.layoutHeader(windowSize)
        
        if let documentView = self.body.documentView {
            let diff = h0 - (self.body.documentView?.frame.height ?? 0)
            documentView.scroll(NSPoint(
                x: 0,
                y: self.body.documentVisibleRect.origin.y - (diff < 0 ? diff : 0)
            ))
        }
    }

    private func layoutHeader(_ size: NSSize) {
        self.header.setFrameOrigin(NSPoint(x: 0, y: size.height - Constants.Popup.headerHeight))
        if let navigation = self.computeNavigation, !navigation.isHidden {
            let height = self.computeNavigationHeight
            navigation.frame = NSRect(x: 0, y: self.header.frame.minY - height, width: size.width, height: height)
        }
    }
    
    private func resizeBody(_ windowSize: NSSize, scrollVisible: Bool) {
        let offset: CGFloat = scrollVisible ? 20 : 0
        let isRTL = self.body.userInterfaceLayoutDirection == .rightToLeft
        self.body.frame = NSRect(
            x: Constants.Popup.margins - (isRTL ? offset : 0),
            y: Constants.Popup.margins,
            width: windowSize.width - (Constants.Popup.margins*2) + offset,
            height: windowSize.height - self.headerHeight - (Constants.Popup.margins*2)
        )
    }
}

internal class HeaderView: NSStackView {
    private var titleView: NSTextField? = nil
    private var activityButton: NSButton?
    private var computePage: String?
    
    private var title: String = ""
    private var isCloseAction: Bool = false
    private let activityMonitor: URL?
    private let calendar: URL?
    private var module: ModuleType
    
    init(frame: NSRect, module: ModuleType) {
        self.module = module
        self.activityMonitor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
        self.calendar = URL(fileURLWithPath: "/System/Applications/Calendar.app")
        
        super.init(frame: CGRect(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height))
        
        self.orientation = .horizontal
        self.distribution = .gravityAreas
        self.spacing = 0
        
        let activity = NSButtonWithPadding()
        activity.frame = CGRect(x: 0, y: 0, width: 24, height: self.frame.height)
        activity.horizontalPadding = activity.frame.height - 24
        activity.bezelStyle = .regularSquare
        activity.translatesAutoresizingMaskIntoConstraints = false
        activity.imageScaling = .scaleNone
        activity.contentTintColor = .lightGray
        activity.isBordered = false
        activity.target = self
        activity.focusRingType = .none
        self.activityButton = activity
        self.setupActionButton()
        
        let title = NSTextField(frame: NSRect(x: 0, y: 0, width: frame.width/2, height: 18))
        title.isEditable = false
        title.isSelectable = false
        title.isBezeled = false
        title.wantsLayer = true
        title.textColor = .textColor
        title.backgroundColor = .clear
        title.canDrawSubviewsIntoLayer = true
        title.alignment = .center
        title.font = NSFont.systemFont(ofSize: 16, weight: .regular)
        title.stringValue = ""
        self.titleView = title
        
        let settings = NSButtonWithPadding()
        settings.frame = CGRect(x: 0, y: 0, width: 24, height: self.frame.height)
        settings.horizontalPadding = activity.frame.height - 24
        settings.bezelStyle = .regularSquare
        settings.translatesAutoresizingMaskIntoConstraints = false
        settings.imageScaling = .scaleNone
        settings.image = iconFromSymbol(name: "command", scale: .large)
        settings.contentTintColor = .lightGray
        settings.isBordered = false
        settings.action = #selector(self.openSettings)
        settings.target = self
        settings.toolTip = localizedString("Open module")
        settings.focusRingType = .none
        
        self.addArrangedSubview(activity)
        self.addArrangedSubview(title)
        self.addArrangedSubview(settings)
        
        NSLayoutConstraint.activate([
            title.widthAnchor.constraint(
                equalToConstant: self.frame.width - activity.intrinsicContentSize.width - settings.intrinsicContentSize.width
            )
        ])
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    fileprivate func setTitle(_ newTitle: String) {
        self.title = newTitle
        self.titleView?.stringValue = localizedString(self.computePage == nil ? newTitle : "Compute")
    }

    fileprivate func setComputePage(_ page: String?) {
        self.computePage = page
        self.titleView?.stringValue = localizedString(page == nil ? self.title : "Compute")
    }
    
    private func setupActionButton() {
        guard let button = self.activityButton else { return }
        
        if self.isCloseAction {
            button.action = #selector(self.closePopup)
            button.image = iconFromSymbol(name: "xmark.circle.fill", scale: .xlarge)
            button.toolTip = localizedString("Close")
            return
        }
        
        if self.module == .clock {
            button.action = #selector(self.openCalendar)
            button.image = iconFromSymbol(name: "calendar", scale: .large)
            button.toolTip = localizedString("Open Calendar")
            return
        } else if self.module == .remote {
            button.action = #selector(self.openSystemStats)
            button.image = iconFromSymbol(name: "globe", scale: .large)
            button.toolTip = localizedString("Open System Stats")
            return
        }
        
        button.action = #selector(self.openActivityMonitor)
        button.image = iconFromSymbol(name: "chart.bar.fill", scale: .medium)
        button.toolTip = localizedString("Open Activity Monitor")
    }
    
    @objc func openActivityMonitor() {
        guard let app = self.activityMonitor else { return }
        if let tab = self.module.activityMonitorTab {
            UserDefaults(suiteName: "com.apple.ActivityMonitor")?.set(tab, forKey: "SelectedTab")
        }
        NSWorkspace.shared.open([], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    
    @objc func openCalendar() {
        guard let app = self.calendar else { return }
        NSWorkspace.shared.open([], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    
    @objc func openSystemStats() {
        guard let url = URL(string: "https://app.system-stats.com") else { return }
        NSWorkspace.shared.open(url)
    }
    
    @objc func openSettings() {
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": self.computePage ?? self.title])
    }
    
    @objc private func closePopup() {
        self.window?.setIsVisible(false)
        self.setCloseButton(false)
        return
    }
    
    fileprivate func setCloseButton(_ state: Bool) {
        guard state != self.isCloseAction else { return }
        self.isCloseAction = state
        self.setupActionButton()
    }
}
