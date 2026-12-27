//
//  notifications.swift
//  Sensors
//
//  Created by Serhiy Mytrovtsiy on 05/12/2023
//  Using Swift 5.0
//  Running on macOS 14.1
//
//  Copyright © 2023 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

class Notifications: NotificationsWrapper {
    private var unknownSensorsState: Bool {
        Store.shared.bool(key: "Sensors_unknown", defaultValue: false)
    }
    
    private var temperatureLevels: [KeyValue_t] = [
        KeyValue_t(key: "", value: "Disabled")
    ]
    private let temperatureList: [String] = ["30", "35", "40", "45", "50", "55", "60", "65", "70", "75", "80", "85", "90", "96", "100", "105", "110"]
    
    /// Thresholds by sensor key, so each read checks only the sensors that have one.
    private let thresholdsLock = NSLock()
    private var thresholds: [String: Double] = [:]
    
    /// The sensors that have a notification threshold.
    internal var watchedKeys: Set<String> {
        self.thresholdsLock.lock()
        defer { self.thresholdsLock.unlock() }
        return Set(self.thresholds.keys)
    }

    override var watchesAnything: Bool {
        self.thresholdsLock.lock()
        defer { self.thresholdsLock.unlock() }
        return !self.thresholds.isEmpty
    }

    public init(_ module: ModuleType) {
        super.init(module)
        for p in self.temperatureList {
            if let v = Double(p) {
                self.temperatureLevels.append(KeyValue_t(key: p, value: temperature(v)))
            }
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    internal func setup(_ values: [Sensor_p]? = nil) {
        guard var values = values else { return }
        values = values.filter({ $0.type == .fan || $0.type == .temperature })
        if !self.unknownSensorsState {
            values = values.filter({ $0.group != .unknown })
        }
        self.subviews.forEach({ $0.removeFromSuperview() })
        self.initIDs(values.map{$0.key})
        self.setThresholds(values.compactMap { s in Double(s.notificationThreshold).map { (s.key, $0) } })
        
        var types: [SensorType] = []
        values.forEach { (s: Sensor_p) in
            if !types.contains(s.type) {
                types.append(s.type)
            }
        }
        
        types.forEach { (typ: SensorType) in
            let filtered = values.filter{ $0.type == typ }
            var groups: [SensorGroup] = []
            filtered.forEach { (s: Sensor_p) in
                if !groups.contains(s.group) {
                    groups.append(s.group)
                }
            }
            
            let section = PreferencesSection(title: localizedString(typ.rawValue))
            groups.forEach { (group: SensorGroup) in
                filtered.filter{ $0.group == group }.forEach { (s: Sensor_p) in
                    let btn = selectView(
                        action: #selector(self.changeSensorNotificaion),
                        items: s.type == .temperature ? temperatureLevels : notificationLevels,
                        selected: s.notificationThreshold
                    )
                    btn.identifier = NSUserInterfaceItemIdentifier(rawValue: s.key)
                    section.add(PreferencesRow(localizedString(s.name), component: btn))
                }
            }
            self.addArrangedSubview(section)
        }
    }
    
    private func setThresholds(_ list: [(String, Double)]) {
        self.thresholdsLock.lock()
        self.thresholds = Dictionary(list, uniquingKeysWith: { first, _ in first })
        self.thresholdsLock.unlock()
    }
    
    internal func usageCallback(_ values: [Sensor_p]) {
        self.thresholdsLock.lock()
        let thresholds = self.thresholds
        self.thresholdsLock.unlock()
        guard !thresholds.isEmpty else { return }
        let title = localizedString("Sensor threshold")
        
        for s in values {
            if let threshold = thresholds[s.key] {
                let subtitle = localizedString("\(localizedString(s.name)): \(s.formattedPopupValue)")
                self.checkDouble(id: s.key, value: s.value, threshold: threshold, title: title, subtitle: subtitle)
            }
        }
    }
    
    @objc private func changeSensorNotificaion(_ sender: NSMenuItem) {
        guard let id = sender.identifier, let key = sender.representedObject as? String else { return }
        Store.shared.set(key: "sensor_\(id.rawValue)_notification", value: key)
        self.thresholdsLock.lock()
        self.thresholds[id.rawValue] = Double(key)
        self.thresholdsLock.unlock()
        refreshReaderDemand(self.module)
    }
}
