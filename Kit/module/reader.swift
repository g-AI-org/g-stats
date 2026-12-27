//
//  reader.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 10/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

public protocol Reader_p {
    var popup: Bool { get }
    var preview: Bool { get }
    var sleep: Bool { get }
    /// Consumers outside the popup and settings page (widgets, notifications, background history).
    /// When set, the reader runs only while a visible view or this closure needs it.
    var demand: (() -> Bool)? { get }
    /// Whether the reader is running, between `start()` and `pause()` or `stop()`.
    var active: Bool { get }

    func setup()
    func read()
    func terminate()
    
    func start()
    func pause()
    func stop()
    
    func lock()
    func unlock()
    
    func initStoreValues(title: String)
    func setInterval(_ value: Int)
    func sleepMode(state: Bool)
}

public protocol ReaderInternal_p {
    associatedtype T
    
    var value: T? { get }
    func read()
}

open class Reader<T: Codable>: NSObject, ReaderInternal_p {
    public var log: NextLog {
        NextLog.shared.copy(category: "\(String(describing: self))")
    }
    private let valueQueue = DispatchQueue(label: "eu.exelban.readerActiveQueue")
    private var _value: T?
    public var value: T? {
        get { self.valueQueue.sync { self._value } }
        set { self.valueQueue.sync { self._value = newValue } }
    }
    public private(set) lazy var name: String = String(NSStringFromClass(type(of: self)).split(separator: ".").last ?? "unknown")
    private lazy var moduleKey: String = "\(self.module.stringValue)@\(self.name)"
    
    public var interval: Double? = nil
    public var defaultInterval: Int = 1
    public var popup: Bool = false
    public var preview: Bool = false
    public var sleep: Bool = false
    public var demand: (() -> Bool)? = nil
    
    public var alignToSecondBoundary: Bool = false
    public var alignOffset: TimeInterval = 0
    
    public var callbackHandler: (T?) -> Void
    
    private let module: ModuleType
    private var history: Bool
    private var repeatTask: Repeater?
    private var locked: Bool = true
    private var initlizalized: Bool = false
    
    private let activeQueue = DispatchQueue(label: "eu.exelban.readerActiveQueue")
    private var _active: Bool = false
    public var active: Bool {
        get { self.activeQueue.sync { self._active } }
        set { self.activeQueue.sync { self._active = newValue } }
    }
    
    private var lastDBWrite: Date? = nil
    private let historyQueue = DispatchQueue(label: "eu.exelban.readerHistoryQueue")
    private var lastHistoryRead: (uptime: TimeInterval, date: Date)? = nil
    
    private var alignGeneration: UInt = 0
    private let alignQueue = DispatchQueue(label: "eu.exelban.readerAlignQueue")
    
    public init(_ module: ModuleType, popup: Bool = false, preview: Bool = false, history: Bool = false, callback: @escaping (T?) -> Void = {_ in }) {
        self.popup = popup
        self.preview = preview
        self.module = module
        self.history = history
        self.callbackHandler = callback
        
        super.init()
        DB.shared.setup(T.self, self.moduleKey)
        // Show the last saved value at once, before the first read completes.
        if let lastValue = DB.shared.findOne(T.self, key: self.moduleKey) {
            self.value = lastValue
            callback(lastValue)
        }
        self.setup()
        
        debug("Successfully initialize reader", log: self.log)
    }
    
    deinit {
        DB.shared.insert(key: self.moduleKey, value: self.value)
    }
    
    public func initStoreValues(title: String) {
        guard self.interval == nil else { return }
        let updateInterval = Store.shared.int(key: "\(title)_updateInterval", defaultValue: self.defaultInterval)
        self.interval = Double(updateInterval)
    }
    
    public func callback(_ value: T?) {
        let moduleKey = self.moduleKey
        self.value = value
        if let value {
            self.recordHistory(value)
            self.callbackHandler(value)
            SystemStats.shared.send(key: moduleKey, value: value)
            if let ts = self.lastDBWrite, let interval = self.interval, Date().timeIntervalSince(ts) > interval * 10 {
                DB.shared.insert(key: moduleKey, value: value)
                self.lastDBWrite = Date()
            } else if self.lastDBWrite == nil {
                DB.shared.insert(key: moduleKey, value: value)
                self.lastDBWrite = Date()
            }
        }
    }
    
    open func read() {}
    open func setup() {}
    open func terminate() {}
    
    private func recordHistory(_ value: T) {
        guard self.history, self.active else { return }
        
        self.historyQueue.sync {
            guard self.active else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let date = Date()
            let interval = self.interval ?? Double(self.defaultInterval)
            let previous = self.lastHistoryRead
            self.lastHistoryRead = (now, date)
            guard let previous else { return }
            
            let elapsed = now - previous.uptime
            guard elapsed > 0, elapsed <= interval * 3 else { return }
            guard abs(date.timeIntervalSince(previous.date) - elapsed) < max(interval, 1) else { return }
            
            DB.shared.recordHistory(key: self.moduleKey, value: value, at: date, duration: elapsed)
        }
    }
    
    open func start() {
        // A reader that nothing needs stays idle. The last saved value is already shown. The module
        // unlocks each reader it needs before starting it.
        if self.locked {
            return
        }
        
        self.active = true
        self.alignQueue.sync {
            if self.alignToSecondBoundary {
                if self.repeatTask == nil {
                    self.startAlignedRepeater()
                } else {
                    self.repeatTask?.start()
                }
            } else if !self.initlizalized {
                self.startNormalRepeater()
                self.repeatTask?.start()
                // The first read runs at once, on the reader's queue so it never overlaps a tick.
                self.repeatTask?.fireNow()
                self.initlizalized = true
            } else {
                self.repeatTask?.start()
            }
        }
    }
    
    open func pause() {
        self.alignQueue.sync {
            self.alignGeneration &+= 1
            self.repeatTask?.pause()
        }
        self.active = false
        self.historyQueue.sync { self.lastHistoryRead = nil }
    }
    
    open func stop() {
        self.alignQueue.sync {
            self.alignGeneration &+= 1
            self.repeatTask?.pause()
            self.repeatTask = nil
            self.initlizalized = false
        }
        self.active = false
        self.historyQueue.sync { self.lastHistoryRead = nil }
    }
    
    public func setInterval(_ value: Int) {
        debug("Set update interval: \(value) sec", log: self.log)
        self.interval = Double(value)
        
        self.alignQueue.sync {
            if self.alignToSecondBoundary {
                self.alignGeneration &+= 1
                self.repeatTask?.pause()
                self.repeatTask = nil
                if self.active {
                    self.startAlignedRepeater()
                }
            } else {
                self.repeatTask?.reset(seconds: value, restart: self.active)
            }
        }
    }
    
    /// Reads now on the reader's own queue, so the read never overlaps a scheduled one. Does nothing
    /// while the reader is paused.
    public func readSoon() {
        self.alignQueue.sync {
            self.repeatTask?.fireNow()
        }
    }

    public func save(_ value: T) {
        DB.shared.insert(key: self.moduleKey, value: value, force: true)
    }
    
    private func delayToNextSecondBoundary() -> TimeInterval {
        let now = Date().addingTimeInterval(self.alignOffset)
        let fractional = now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1.0)
        let baseDelay = (fractional == 0) ? 0.0 : (1.0 - fractional)
        let safety: TimeInterval = 0.005 // 5ms past the boundary
        return baseDelay + safety
    }
    
    private func startNormalRepeater() {
        guard let interval = self.interval, self.repeatTask == nil else { return }
        
        if !self.popup && !self.preview {
            debug("Set up update interval: \(Int(interval)) sec", log: self.log)
        }
        
        self.repeatTask = Repeater(seconds: Int(interval)) { [weak self] in
            self?.read()
        }
    }
    
    private func startAlignedRepeater() {
        guard let interval = self.interval, self.repeatTask == nil else { return }
        
        if !self.popup && !self.preview {
            debug("Set up update interval: \(Int(interval)) sec (aligned)", log: self.log)
        }
        
        self.alignGeneration &+= 1
        let generation = self.alignGeneration
        self.alignQueue.asyncAfter(deadline: .now() + self.delayToNextSecondBoundary()) { [weak self] in
            guard let self, self.alignGeneration == generation, self.repeatTask == nil else { return }

            self.repeatTask = Repeater(seconds: Int(interval)) { [weak self] in
                self?.read()
            }
            self.repeatTask?.start()
            self.repeatTask?.fireNow()
        }
    }
    
    public func sleepMode(state: Bool) {
        guard state != self.sleep else { return }

        debug("Sleep mode: \(state ? "on" : "off")", log: self.log)
        self.sleep = state
        // A sleeping reader runs only while the popup or the settings page is open. The module
        // re-checks the reader and starts or pauses it.
        refreshReaderDemand(self.module.stringValue)
    }
}

extension Reader: Reader_p {
    public func lock() {
        self.locked = true
    }
    
    public func unlock() {
        self.locked = false
    }
}
