//
//  main.swift
//  Sensors
//
//  Created by Serhiy Mytrovtsiy on 17/06/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

public class Sensors: Module {
    private var sensorsReader: SensorsReader?
    private let popupView: Popup
    private let settingsView: Settings
    private let portalView: Portal
    private let notificationsView: Notifications
    
    private var fanValueState: FanValue {
        FanValue(rawValue: Store.shared.string(key: "\(self.config.name)_fanValue", defaultValue: "percentage")) ?? .percentage
    }
    
    private var selectedSensor: String
    
    /// Sensors chosen for the stack and bar widgets, refreshed when the selection changes instead of
    /// being looked up for every sensor on every read.
    private let widgetKeysLock = NSLock()
    private var widgetKeys: Set<String> = []
    
    public init() {
        self.settingsView = Settings(.sensors)
        self.popupView = Popup()
        self.portalView = Portal(.sensors)
        self.notificationsView = Notifications(.sensors)
        self.selectedSensor = Store.shared.string(key: "\(ModuleType.sensors.stringValue)_sensor", defaultValue: "Average System Total")
        
        super.init(
            moduleType: .sensors,
            popup: self.popupView,
            settings: self.settingsView,
            portal: self.portalView,
            notifications: self.notificationsView
        )
        guard self.available else { return }
        
        self.sensorsReader = SensorsReader { [weak self] value in
            self?.usageCallback(value)
        }
        
        self.settingsView.setList(self.sensorsReader?.list.sensors)
        self.popupView.setup(self.sensorsReader?.list.sensors)
        self.portalView.setup(self.sensorsReader?.list.sensors)
        self.notificationsView.setup(self.sensorsReader?.list.sensors)
        
        self.settingsView.callback = { [weak self] in
            self?.refreshReaderDemand()
            self?.sensorsReader?.readSoon()
        }
        self.settingsView.setInterval = { [weak self] value in
            self?.sensorsReader?.setInterval(value)
        }
        self.settingsView.HIDcallback = { [weak self] in
            DispatchQueue.global(qos: .background).async {
                self?.sensorsReader?.HIDCallback()
                DispatchQueue.main.async {
                    self?.popupView.setup(self?.sensorsReader?.list.sensors)
                    self?.portalView.setup(self?.sensorsReader?.list.sensors)
                    self?.settingsView.setList(self?.sensorsReader?.list.sensors)
                    self?.notificationsView.setup(self?.sensorsReader?.list.sensors)
                    self?.refreshReaderDemand()
                }
            }
        }
        self.settingsView.unknownCallback = { [weak self] in
            DispatchQueue.global(qos: .background).async {
                self?.sensorsReader?.unknownCallback()
                DispatchQueue.main.async {
                    self?.popupView.setup(self?.sensorsReader?.list.sensors)
                    self?.portalView.setup(self?.sensorsReader?.list.sensors)
                    self?.settingsView.setList(self?.sensorsReader?.list.sensors)
                    self?.notificationsView.setup(self?.sensorsReader?.list.sensors)
                    self?.refreshReaderDemand()
                }
            }
        }
        self.selectedSensor = Store.shared.string(key: "\(ModuleType.sensors.stringValue)_sensor", defaultValue: self.selectedSensor)
        self.settingsView.selectedHandler = { [weak self] value in
            self?.selectedSensor = value
            self?.refreshReaderDemand()
            self?.sensorsReader?.readSoon()
        }
        
        self.setReaders([self.sensorsReader])
    }
    
    public override func willTerminate() {
        guard SMCHelper.shared.isActive(), let reader = self.sensorsReader else { return }
        
        reader.list.sensors.filter({ $0 is Fan }).forEach { (s: Sensor_p) in
            if let f = s as? Fan, let mode = f.customMode {
                if !mode.isAutomatic {
                    SMCHelper.shared.setFanMode(f.id, mode: FanMode.automatic.rawValue)
                }
            }
        }
    }
    
    /// The energy total adds up the system power over time, so it keeps reading while nobody can see
    /// the screen. Scoped to the notifications, that is one sensor per read.
    public override var needsReadingsWhileUnseen: Bool {
        self.sensorsReader?.list.sensors.contains(where: { $0.key == "PSTR" }) ?? false
    }

    /// While the popup and the combined popup are closed, reads only what the widgets and
    /// notifications show, unless the popup history records in the background or Stats Remote
    /// receives every sensor. While nobody can see the screen, only the notifications count.
    public override func readerDemandDidChange() {
        guard let reader = self.sensorsReader else { return }
        let sensors = reader.list.sensors
        let selected = Set(sensors.filter({ $0.state }).map(\.key))
        self.widgetKeysLock.lock()
        self.widgetKeys = selected
        self.widgetKeysLock.unlock()

        let seen = ScreenPresence.isSeen
        let onScreen = seen && (self.isPopupVisible || Module.portalsVisible)
        var scope: Set<String>? = nil
        if !onScreen && !self.popupView.history.needsDataWhileHidden && !SystemStats.shared.wantsMetrics(module: self.config.name) {
            var keys = self.notificationsView.watchedKeys
            for widget in seen ? self.menuBar.activeWidgets : [] {
                switch widget.item {
                case is Mini:
                    keys.insert(self.selectedSensor)
                case is StackWidget:
                    keys.formUnion(selected)
                case is BarChart:
                    keys.formUnion(sensors.filter({ $0 is Fan && selected.contains($0.key) }).map(\.key))
                case is IconWidget:
                    keys.formUnion(sensors.filter({ $0 is Fan && !$0.isComputed }).map(\.key))
                default: break
                }
            }
            scope = keys
        }
        if reader.setScope(scope) {
            reader.readSoon()
        }
    }
    
    private func usageCallback(_ raw: Sensors_List?) {
        guard let value = raw, self.enabled else { return }
        
        self.popupView.usageCallback(value.sensors)
        self.portalView.usageCallback(value.sensors)
        self.notificationsView.usageCallback(value.sensors)
        
        let activeWidgets = self.menuBar.widgets.filter{ $0.isActive }
        self.widgetKeysLock.lock()
        let widgetKeys = self.widgetKeys
        self.widgetKeysLock.unlock()
        self.sensorsReader?.sleepMode(state: activeWidgets.contains(where: {$0.item is Label}) && activeWidgets.count == 1)
        
        activeWidgets.forEach { (w: SWidget) in
            switch w.item {
            case let widget as Mini:
                if let active = value.sensors.first(where: { $0.key == self.selectedSensor }) {
                    var value: Double = active.localValue/100
                    var unit: String = active.miniUnit
                    if let fan = active as? Fan, self.fanValueState == .percentage {
                        value = Double(fan.percentage)/100
                        unit = "%"
                    }
                    if value > 999 {
                        unit = ""
                    }
                    widget.setValue(value)
                    widget.setSuffix(unit)
                }
            case let widget as StackWidget:
                var list: [Stack_t] = []
                
                value.sensors.forEach { (s: Sensor_p) in
                    if widgetKeys.contains(s.key) {
                        var value = s.formattedMiniValue
                        if let f = s as? Fan {
                            if self.fanValueState == .percentage {
                                value = "\(f.percentage)%"
                            }
                        }
                        list.append(Stack_t(key: s.key, value: value))
                    }
                }
                
                widget.setValues(list)
            case let widget as BarChart:
                var flatList: [[ColorValue]] = []
                value.sensors.filter{ $0 is Fan }.forEach { (s: Sensor_p) in
                    if widgetKeys.contains(s.key), let f = s as? Fan {
                        flatList.append([ColorValue(Double(f.percentage) / 100)])
                    }
                }
                widget.setValue(flatList)
            case let widget as IconWidget:
                widget.setValue(value.sensors.contains(where: { $0 is Fan && !$0.isComputed && $0.value > 0 }))
            default: break
            }
        }
    }
}
