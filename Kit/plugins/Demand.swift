//
//  Demand.swift
//  Kit
//
//  Work runs only when something will show its result: a visible popup or settings page, an
//  active widget, an enabled notification, or a history chart that records in the background.
//  While nobody can see the screen, only Stats Remote, notifications and background history count.
//

import Cocoa

public extension Notification.Name {
    /// Posted with `["module": name]` when something that consumes a module's readers changes.
    static let readerDemandChanged = Notification.Name("readerDemandChanged")
    /// Posted when a popup keyboard shortcut is set or cleared.
    static let keyboardShortcutsChanged = Notification.Name("keyboardShortcutsChanged")
    /// Posted on the main thread when `ScreenPresence.isSeen` changes.
    static let screenPresenceChanged = Notification.Name("screenPresenceChanged")
}

/// Asks a module to re-check which of its readers must run.
public func refreshReaderDemand(_ module: String) {
    NotificationCenter.default.post(name: .readerDemandChanged, object: nil, userInfo: ["module": module])
}

// MARK: - Shared tick

/// One wall-clock-aligned timer for every periodic task.
///
/// Readers that would each wake the CPU on their own schedule fire together on whole seconds, so
/// the processor wakes once per second at most and the timer sleeps when nothing is subscribed.
public final class TickClock {
    public static let shared = TickClock()

    public final class Subscription {
        fileprivate let queue: DispatchQueue
        fileprivate let handler: () -> Void
        // Guarded by the clock's lock.
        fileprivate var interval: Int
        fileprivate var due: Int
        fileprivate var running: Bool = false
        fileprivate var busy: Bool = false

        fileprivate init(interval: Int, queue: DispatchQueue, handler: @escaping () -> Void) {
            self.interval = max(1, interval)
            self.due = TickClock.now() + self.interval
            self.queue = queue
            self.handler = handler
        }

        /// Starts firing every `interval` seconds. Fires at once if a tick was missed while paused.
        public func start() { TickClock.shared.start(self) }
        public func pause() { TickClock.shared.pause(self) }
        /// Runs the handler now, between ticks, if the subscription is running and idle.
        public func fireNow() { TickClock.shared.fireNow(self) }
        /// Changes the interval; the next tick is one new interval from now.
        public func setInterval(_ seconds: Int) { TickClock.shared.setInterval(self, seconds) }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "org.g-ai.g-stats.tick", qos: .utility)
    private var timer: DispatchSourceTimer? = nil
    private var scheduledFor: Int? = nil
    private var running: [ObjectIdentifier: Subscription] = [:]

    private init() {}

    fileprivate static func now() -> Int {
        Int(Date().timeIntervalSince1970.rounded())
    }

    /// Creates a paused subscription whose handler runs on `queue`.
    public func subscribe(interval: Int, queue: DispatchQueue? = nil, label: String = "org.g-ai.g-stats.tick.task",
                          handler: @escaping () -> Void) -> Subscription {
        Subscription(interval: interval, queue: queue ?? DispatchQueue(label: label, qos: .utility), handler: handler)
    }

    fileprivate func start(_ subscription: Subscription) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !subscription.running else { return }
        subscription.running = true
        self.running[ObjectIdentifier(subscription)] = subscription
        let now = Self.now()
        if subscription.due <= now {
            subscription.due = now + subscription.interval
            self.dispatchLocked(subscription)
        }
        self.rescheduleLocked()
    }

    fileprivate func pause(_ subscription: Subscription) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard subscription.running else { return }
        subscription.running = false
        self.running[ObjectIdentifier(subscription)] = nil
        self.rescheduleLocked()
    }

    /// Runs a running subscription's handler now on its queue, unless it is already busy.
    fileprivate func fireNow(_ subscription: Subscription) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard subscription.running else { return }
        self.dispatchLocked(subscription)
    }

    fileprivate func setInterval(_ subscription: Subscription, _ seconds: Int) {
        self.lock.lock()
        defer { self.lock.unlock() }
        subscription.interval = max(1, seconds)
        subscription.due = Self.now() + subscription.interval
        if subscription.running {
            self.rescheduleLocked()
        }
    }

    private func dispatchLocked(_ subscription: Subscription) {
        // A task still running from the previous tick skips this one instead of queueing up.
        guard !subscription.busy else { return }
        subscription.busy = true
        subscription.queue.async { [weak self] in
            subscription.handler()
            guard let self else { return }
            self.lock.lock()
            subscription.busy = false
            self.lock.unlock()
        }
    }

    private func fire() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.scheduledFor = nil
        let now = Self.now()
        for subscription in self.running.values where subscription.due <= now {
            subscription.due = now + subscription.interval
            self.dispatchLocked(subscription)
        }
        self.rescheduleLocked()
    }

    /// Arms the timer for the earliest due subscription, so long intervals do not wake every second.
    private func rescheduleLocked() {
        let wallNow = Date().timeIntervalSince1970
        let now = Int(wallNow.rounded())
        // If the clock was set back, pull due times in instead of stalling until the old time returns.
        for subscription in self.running.values where subscription.due > now + subscription.interval {
            subscription.due = now + subscription.interval
        }
        guard let next = self.running.values.map(\.due).min() else {
            self.timer?.cancel()
            self.timer = nil
            self.scheduledFor = nil
            return
        }
        let target = max(next, Int(wallNow.rounded(.down)) + 1)
        guard self.scheduledFor != target else { return }

        let timer: DispatchSourceTimer
        if let existing = self.timer {
            timer = existing
        } else {
            timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.setEventHandler { [weak self] in self?.fire() }
            self.timer = timer
            timer.activate()
        }
        // Fire just after the second boundary, so `now()` rounds to the intended second.
        let delay = max(0.001, Double(target) + 0.005 - wallNow)
        timer.schedule(deadline: .now() + delay, repeating: .never, leeway: .milliseconds(100))
        self.scheduledFor = target
    }
}

// MARK: - Screen presence

/// Whether anyone can see this session's menu bar, popups and windows.
///
/// Nobody can while every display sleeps, the screen is locked, the screen saver covers it, or
/// another user's session is in front. Readers whose results only appear on screen pause then, and
/// widgets draw again once the screen can be seen. Stats Remote, notifications and history that
/// records in the background keep their readers running.
public final class ScreenPresence: NSObject {
    private static let shared = ScreenPresence()

    private let lock = NSLock()
    private var seen = true
    // Main thread only.
    private var displaysAsleep = false
    private var screenLocked = false
    private var screenSaverRunning = false
    private var sessionInactive = false
    private var observing = false
    private var recheck: DispatchSourceTimer? = nil

    /// Safe to read from any thread. True until `start()` learns otherwise.
    public static var isSeen: Bool {
        let presence = ScreenPresence.shared
        presence.lock.lock()
        defer { presence.lock.unlock() }
        return presence.seen
    }

    /// Starts following the displays, the screen lock and the session. Call on the main thread.
    public static func start() {
        ScreenPresence.shared.observe()
    }

    /// Something on screen was just used, so the screen can be seen whatever the last notification
    /// said. Call on the main thread.
    public static func noteInteraction() {
        let presence = ScreenPresence.shared
        guard presence.observing, !ScreenPresence.isSeen else { return }
        presence.displaysAsleep = false
        presence.screenLocked = false
        presence.screenSaverRunning = false
        presence.sessionInactive = false
        presence.update()
    }

    private func observe() {
        guard !self.observing else { return }
        self.observing = true

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(self.displaysDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(self.displaysDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(self.sessionDidResignActive), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(self.sessionDidBecomeActive), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(self.systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        // An agent app is rarely active, so ask for these at once rather than when it next activates.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(self.screenDidLock), name: Notification.Name("com.apple.screenIsLocked"),
                                object: nil, suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(self.screenDidUnlock), name: Notification.Name("com.apple.screenIsUnlocked"),
                                object: nil, suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(self.screenSaverDidStart), name: Notification.Name("com.apple.screensaver.didstart"),
                                object: nil, suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(self.screenSaverDidStop), name: Notification.Name("com.apple.screensaver.didstop"),
                                object: nil, suspensionBehavior: .deliverImmediately)

        self.readSession()
        self.update()
    }

    @objc private func displaysDidSleep() { self.onMain { $0.displaysAsleep = true } }
    @objc private func displaysDidWake() { self.onMain { $0.displaysAsleep = false; $0.readSession() } }
    @objc private func sessionDidResignActive() { self.onMain { $0.sessionInactive = true } }
    @objc private func sessionDidBecomeActive() { self.onMain { $0.sessionInactive = false; $0.readSession() } }
    @objc private func systemDidWake() { self.onMain { $0.readSession() } }
    @objc private func screenDidLock() { self.onMain { $0.screenLocked = true } }
    @objc private func screenDidUnlock() { self.onMain { $0.screenLocked = false } }
    @objc private func screenSaverDidStart() { self.onMain { $0.screenSaverRunning = true } }
    // Stopping the screen saver can leave the screen locked.
    @objc private func screenSaverDidStop() { self.onMain { $0.screenSaverRunning = false; $0.readSession() } }

    private func onMain(_ change: @escaping (ScreenPresence) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.onMain(change) }
            return
        }
        change(self)
        self.update()
    }

    /// The window server's lock and console state, which also corrects a missed notification.
    private func readSession() {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return }
        self.sessionInactive = !(info["kCGSSessionOnConsoleKey"] as? Bool ?? true)
        self.screenLocked = info["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Whether every connected display sleeps, by asking the displays themselves.
    private static func allDisplaysAsleep() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    private static func screenSaverEngineRuns() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ScreenSaver.Engine").isEmpty
    }

    private func update() {
        let seen = !self.displaysAsleep && !self.screenLocked && !self.screenSaverRunning && !self.sessionInactive
        self.lock.lock()
        let changed = self.seen != seen
        self.seen = seen
        self.lock.unlock()
        self.scheduleRecheck(seen ? nil : 60)
        guard changed else { return }
        NotificationCenter.default.post(name: .screenPresenceChanged, object: nil)
        refreshReaderDemand("*")
    }

    /// While unseen, checks the real state once a minute, so a lost wake or unlock notification
    /// cannot leave the menu bar frozen.
    private func scheduleRecheck(_ seconds: Int?) {
        guard let seconds else {
            self.recheck?.cancel()
            self.recheck = nil
            return
        }
        guard self.recheck == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(seconds), repeating: .seconds(seconds), leeway: .seconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.displaysAsleep && !Self.allDisplaysAsleep() {
                self.displaysAsleep = false
            }
            if self.screenSaverRunning && !Self.screenSaverEngineRuns() {
                self.screenSaverRunning = false
            }
            self.readSession()
            self.update()
        }
        self.recheck = timer
        timer.activate()
    }
}

// MARK: - History recording

/// A popup chart's history settings.
///
/// The chart is shown when `isShown` is on. While its popup is closed, the chart keeps recording only
/// if `recordsInBackground` is also on; otherwise the readers behind it may stop and the chart shows a
/// gap for the time it was hidden.
public struct HistoryRecording {
    public let module: String
    public let key: String
    private let defaultShown: Bool
    private let defaultBackground: Bool

    public init(module: String, key: String, shown: Bool = true, background: Bool = false) {
        self.module = module
        self.key = key
        self.defaultShown = shown
        self.defaultBackground = background
    }

    public var isShown: Bool {
        get { Store.shared.bool(key: "\(self.module)_\(self.key)_history", defaultValue: self.defaultShown) }
        nonmutating set {
            Store.shared.set(key: "\(self.module)_\(self.key)_history", value: newValue)
            refreshReaderDemand(self.module)
        }
    }

    public var recordsInBackground: Bool {
        get { Store.shared.bool(key: "\(self.module)_\(self.key)_historyBackground", defaultValue: self.defaultBackground) }
        nonmutating set {
            Store.shared.set(key: "\(self.module)_\(self.key)_historyBackground", value: newValue)
            refreshReaderDemand(self.module)
        }
    }

    /// The chart needs data while its popup is closed.
    public var needsDataWhileHidden: Bool {
        self.isShown && self.recordsInBackground
    }

    /// Whether a new value should be added to the chart.
    public func shouldRecord(visible: Bool) -> Bool {
        self.isShown && (visible || self.recordsInBackground)
    }
}

/// A popup section header for a history chart: a button that shows or hides the chart, the title,
/// and a switch that keeps the chart recording while the popup is closed.
public final class HistoryHeader: NSStackView {
    private let history: HistoryRecording
    private let onChange: (HistoryRecording) -> Void
    private var showButton: PopupButton? = nil
    private let backgroundSwitch = NSSwitch()

    public init(title: String, history: HistoryRecording, onChange: @escaping (HistoryRecording) -> Void) {
        self.history = history
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: Constants.Popup.separatorHeight))

        self.orientation = .horizontal
        self.alignment = .centerY
        self.distribution = .fill
        self.spacing = Constants.Popup.margins
        self.translatesAutoresizingMaskIntoConstraints = false

        let button = PopupButton(toolTip: localizedString("Show history"), state: history.isShown, icon: "chart.xyaxis.line") { [weak self] in
            self?.toggleShown()
        }
        button.setAccessibilityLabel(localizedString("\(title): show history"))
        self.showButton = button

        let label = NSTextField(labelWithString: "")
        label.alignment = .center
        label.attributedStringValue = NSAttributedString(string: title.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.tertiaryLabelColor,
            .kern: 1.0
        ])
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        self.backgroundSwitch.controlSize = .mini
        self.backgroundSwitch.state = history.recordsInBackground ? .on : .off
        self.backgroundSwitch.isEnabled = history.isShown
        self.backgroundSwitch.target = self
        self.backgroundSwitch.action = #selector(self.toggleBackground)
        self.backgroundSwitch.toolTip = localizedString("Record in background: keep collecting this history while the popup is closed. Uses more energy.")
        self.backgroundSwitch.setAccessibilityLabel(localizedString("\(title): record in background"))
        self.backgroundSwitch.setContentHuggingPriority(.required, for: .horizontal)

        self.addArrangedSubview(button)
        self.addArrangedSubview(self.line())
        self.addArrangedSubview(label)
        self.addArrangedSubview(self.line())
        self.addArrangedSubview(self.backgroundSwitch)

        NSLayoutConstraint.activate([
            self.heightAnchor.constraint(equalToConstant: Constants.Popup.separatorHeight),
            label.centerXAnchor.constraint(equalTo: self.centerXAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func line() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.separatorColor.cgColor
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return view
    }

    private func toggleShown() {
        self.history.isShown.toggle()
        self.backgroundSwitch.isEnabled = self.history.isShown
        self.onChange(self.history)
    }

    @objc private func toggleBackground(_ sender: NSSwitch) {
        self.history.recordsInBackground = sender.state == .on
        self.onChange(self.history)
    }
}
