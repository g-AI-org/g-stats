//
//  readers.swift
//  Net
//
//  Created by Serhiy Mytrovtsiy on 24/05/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit
import SystemConfiguration
import CoreWLAN
import CoreLocation

// swiftlint:disable control_statement
extension CWPHYMode: @retroactive CustomStringConvertible {
    public var description: String {
        switch(self) {
        case .mode11a:  return "802.11a"
        case .mode11ac: return "802.11ac"
        case .mode11b:  return "802.11b"
        case .mode11g:  return "802.11g"
        case .mode11n:  return "802.11n"
        case .mode11ax: return "802.11ax"
        case .mode11be: return "802.11be"
        case .modeNone: return "none"
        @unknown default: return "unknown"
        }
    }
}

extension CWInterfaceMode: @retroactive CustomStringConvertible {
    public var description: String {
        switch(self) {
        case .hostAP:       return "AP"
        case .IBSS:         return "Adhoc"
        case .station:      return "Station"
        case .none:         return "none"
        @unknown default:   return "unknown"
        }
    }
}

extension CWSecurity: @retroactive CustomStringConvertible {
    public var description: String {
        switch(self) {
        case .none:               return "none"
        case .WEP:                return "WEP"
        case .wpaPersonal:        return "WPA Personal"
        case .wpaPersonalMixed:   return "WPA Personal Mixed"
        case .wpa2Personal:       return "WPA2 Personal"
        case .personal:           return "Personal"
        case .dynamicWEP:         return "Dynamic WEP"
        case .wpaEnterprise:      return "WPA Enterprise"
        case .wpaEnterpriseMixed: return "WPA Enterprise Mixed"
        case .wpa2Enterprise:     return "WPA2 Enterprise"
        case .enterprise:         return "Enterprise"
        case .unknown:            return "unknown"
        case .wpa3Personal:       return "WPA3 Personal"
        case .wpa3Enterprise:     return "WPA3 Enterprise"
        case .wpa3Transition:     return "WPA3 Transition"
        default:                  return "unknown"
        }
    }
}

extension CWChannelBand: @retroactive CustomStringConvertible {
    public var description: String {
        switch(self) {
        case .band2GHz:     return "2 GHz"
        case .band5GHz:     return "5 GHz"
        case .band6GHz:     return "6 GHz"
        case .bandUnknown:  return "unknown"
        @unknown default:   return "unknown"
        }
    }
}

extension CWChannelWidth: @retroactive CustomStringConvertible {
    public var description: String {
        switch(self) {
        case .width20MHz:   return "20 MHz"
        case .width40MHz:   return "40 MHz"
        case .width80MHz:   return "80 MHz"
        case .width160MHz:  return "160 MHz"
        case .widthUnknown: return "unknown"
        @unknown default:   return "unknown"
        }
    }
}
// swiftlint:enable control_statement

extension CWChannel {
    override public var description: String {
        return "\(channelNumber) (\(channelBand), \(channelWidth))"
    }
}

internal class UsageReader: Reader<Network_Usage>, CWEventDelegate, CLLocationManagerDelegate {
    private var reachability: Reachability = Reachability(start: true)
    private let variablesQueue = DispatchQueue(label: "eu.exelban.NetworkUsageReader")
    private var _usage: Network_Usage = Network_Usage()
    public var usage: Network_Usage {
        get { self.variablesQueue.sync { self._usage } }
        set { self.variablesQueue.sync { self._usage = newValue } }
    }
    
    private let virtualInterfacePrefixes = ["utun", "ipsec", "ppp", "tun", "tap", "gif", "stf", "wg"]
    
    /// The primary interface from configd, kept for 10 s and dropped when reachability changes, so
    /// a read does not ask configd once per interface it walks.
    private let primaryLock = NSLock()
    private var primaryCache: (name: String, at: TimeInterval)? = nil
    
    private var primaryInterface: String {
        let now = ProcessInfo.processInfo.systemUptime
        self.primaryLock.lock()
        if let cache = self.primaryCache, now - cache.at < 10 {
            self.primaryLock.unlock()
            return cache.name
        }
        self.primaryLock.unlock()
        
        var name = ""
        if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString), let primary = global["PrimaryInterface"] as? String {
            name = primary
            if self.isVirtualInterface(name), let physical = self.physicalInterface() {
                name = physical
            }
        }
        
        self.primaryLock.lock()
        self.primaryCache = (name, now)
        self.primaryLock.unlock()
        return name
    }
    
    private func invalidatePrimaryInterface() {
        self.primaryLock.lock()
        self.primaryCache = nil
        self.primaryLock.unlock()
    }
    
    /// The interface chosen in settings, or the primary one with autodetection.
    private var interfaceID: String {
        let selected = Store.shared.string(key: "Network_interface", defaultValue: "")
        return selected.isEmpty ? self.primaryInterface : selected
    }
    private var lastInterfaceID: String = ""
    /// When the counters were last read. Reads run one at a time on the reader's queue.
    private var lastReadUptime: TimeInterval? = nil

    private func isVirtualInterface(_ name: String) -> Bool {
        return self.virtualInterfacePrefixes.contains(where: { name.hasPrefix($0) })
    }
    
    private func physicalInterface() -> String? {
        if let setup = SCDynamicStoreCopyValue(nil, "Setup:/Network/Global/IPv4" as CFString), let order = setup["ServiceOrder"] as? [String] {
            for serviceID in order {
                guard let service = SCDynamicStoreCopyValue(nil, "State:/Network/Service/\(serviceID)/IPv4" as CFString) as? [String: Any],
                      service["Router"] != nil, let name = service["InterfaceName"] as? String, !self.isVirtualInterface(name) else {
                    continue
                }
                return name
            }
        }
        
        var interfaceAddresses: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&interfaceAddresses) == 0 else { return nil }
        defer { freeifaddrs(interfaceAddresses) }
        
        var pointer = interfaceAddresses
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            if !self.isVirtualInterface(name) {
                return name
            }
        }
        
        return nil
    }
    
    private var reader: String {
        get { Store.shared.string(key: "Network_reader", defaultValue: "interface") }
    }
    
    /// Set by the reachability callback and applied by the next read, so the usage value is only
    /// changed on the reader's queue.
    private var _resetPending: Bool = false
    private var resetPending: Bool {
        get { self.variablesQueue.sync { self._resetPending } }
        set { self.variablesQueue.sync { self._resetPending = newValue } }
    }
    
    /// When the link rate was last stored on `_usage.interface`. The rate is re-read from CoreWLAN or
    /// the Ethernet media at most every 10 s, and at once for a newly detected interface. Guarded by
    /// `variablesQueue`.
    private var _transmitRateReadAt: TimeInterval? = nil
    
    private var vpnConnection: Bool {
        if let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any], let scopes = settings["__SCOPED__"] as? [String: Any] {
            return !scopes.filter({ $0.key.contains("tap") || $0.key.contains("tun") || $0.key.contains("ppp") || $0.key.contains("ipsec") || $0.key.contains("ipsec0")}).isEmpty
        }
        return false
    }
    
    private var VPNMode: Bool {
        get { Store.shared.bool(key: "Network_VPNMode", defaultValue: false) }
    }
    private var publicIPState: Bool {
        get { Store.shared.bool(key: "Network_publicIP", defaultValue: true) }
    }
    
    private var usageResetInterval: AppUpdateInterval? {
        AppUpdateInterval(rawValue: Store.shared.string(key: "Network_usageReset", defaultValue: AppUpdateInterval.never.rawValue))
    }
    private var nextUsageResetDate: Date? {
        get {
            let ts = Store.shared.int(key: "Network_usageReset_next", defaultValue: 0)
            return ts == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(ts))
        }
        set {
            if let newValue {
                Store.shared.set(key: "Network_usageReset_next", value: Int(newValue.timeIntervalSince1970))
            } else {
                Store.shared.remove("Network_usageReset_next")
            }
        }
    }
    
    private let wifiClient = CWWiFiClient.shared()
    private var listeningForWifiEvents: Bool = false
    
    private var locationManager: CLLocationManager?
    
    private var lastDetailsReadTS: Date = .distantPast
    
    private let detailsWatchLock = NSLock()
    private var _detailsWatched: Bool = true
    /// Whether something on screen shows interface details (names, DNS, Wi-Fi), so they refresh every
    /// 15 seconds. Otherwise they refresh only when the interface, reachability or SSID changes.
    public var detailsWatched: Bool {
        get {
            self.detailsWatchLock.lock()
            defer { self.detailsWatchLock.unlock() }
            return self._detailsWatched
        }
        set {
            self.detailsWatchLock.lock()
            self._detailsWatched = newValue
            self.detailsWatchLock.unlock()
        }
    }
    
    private var _publicIPWatched: Bool = true
    private var publicIPPending: Bool = false
    /// Whether anything shows or acts on the public IP. Otherwise a due lookup is only remembered,
    /// and runs as soon as something starts watching.
    public var publicIPWatched: Bool {
        get {
            self.detailsWatchLock.lock()
            defer { self.detailsWatchLock.unlock() }
            return self._publicIPWatched
        }
        set {
            self.detailsWatchLock.lock()
            self._publicIPWatched = newValue
            let fetch = newValue && self.publicIPPending
            if fetch { self.publicIPPending = false }
            self.detailsWatchLock.unlock()
            if fetch { self.getPublicIP() }
        }
    }
    
    private func deferPublicIP() -> Bool {
        self.detailsWatchLock.lock()
        defer { self.detailsWatchLock.unlock() }
        self.publicIPPending = !self._publicIPWatched
        return self.publicIPPending
    }
    
    private let detailsQueue = DispatchQueue(label: "eu.exelban.NetworkDetailsReader")
    private var _detailsInProgress: Bool = false
    private var detailsInProgress: Bool {
        get { self.variablesQueue.sync { self._detailsInProgress } }
        set { self.variablesQueue.sync { self._detailsInProgress = newValue } }
    }
    
    public override func setup() {
        self.reachability.reachable = { [weak self] in
            guard let self else { return }
            self.invalidatePrimaryInterface()
            if self.active {
                self.getPublicIP()
                self.lastDetailsReadTS = .distantPast
                self.requestDetails()
            }
        }
        self.reachability.unreachable = { [weak self] in
            guard let self else { return }
            self.invalidatePrimaryInterface()
            if self.active {
                self.resetPending = true
                self.readSoon()
            }
        }
        
        NotificationCenter.default.addObserver(self, selector: #selector(refreshPublicIP), name: .refreshPublicIP, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resetTotalNetworkUsage), name: .resetTotalNetworkUsage, object: nil)
        
        // Interface details load with the first read; the public IP needs the network, so it waits.
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.active else { return }
            self.getPublicIP()
        }
        
        if let usage = self.value {
            self.usage = usage
            self.usage.bandwidth = Bandwidth()
        }
        
        self.checkUsageReset()
    }
    
    public override func terminate() {
        self.resetWiFiDetails()
        self.reachability.stop()
        self.reachability.reachable = {}
        self.reachability.unreachable = {}
        self.stopListeningForWifiEvents()
        self.wifiClient.delegate = nil
    }
    
    public override func start() {
        self.variablesQueue.sync {
            self._usage.wifiLocationAuthorization = nil
        }
        super.start()
        self.wifiClient.delegate = self
        self.startListeningForWifiEvents()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.observeWiFiLocationAuthorization()
        }
    }
    
    public override func stop() {
        super.stop()
        self.resetWiFiDetails()
        self.stopListeningForWifiEvents()
        self.wifiClient.delegate = nil
    }
    
    public override func read() {
        self.checkUsageReset()
        
        if self.resetPending {
            self.resetPending = false
            self.resetWiFiDetails()
            self.usage.reset()
        }
        
        let interfaceID = self.interfaceID
        if interfaceID != self.lastInterfaceID {
            self.lastInterfaceID = interfaceID
            self.resetWiFiDetails()
            self.usage.bandwidth = Bandwidth()
            self.lastDetailsReadTS = .distantPast
        }
        
        self.requestDetails()
        
        let current: Bandwidth
        if self.reader == "interface" {
            current = self.readInterfaceBandwidth(interfaceID)
        } else {
            self.readInterfaceStatus(interfaceID)
            current = self.readProcessBandwidth()
        }
        
        // allows to reset the value to 0 when first read
        if self.usage.bandwidth.upload != 0 {
            self.usage.bandwidth.upload = current.upload - self.usage.bandwidth.upload
        }
        if self.usage.bandwidth.download != 0 {
            self.usage.bandwidth.download = current.download - self.usage.bandwidth.download
        }
        
        self.usage.bandwidth.upload = max(self.usage.bandwidth.upload, 0) // prevent negative upload value
        self.usage.bandwidth.download = max(self.usage.bandwidth.download, 0) // prevent negative download value
        
        // After a pause, the counters moved by everything sent and received meanwhile. The totals
        // count it, but the gap shows no speed.
        let interval = self.interval ?? 1
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(interval, now - (self.lastReadUptime ?? now))
        self.lastReadUptime = now
        let resumed = elapsed > interval * 3

        // drop one-shot counter jumps (e.g. on reconnect) that exceed what the link can physically deliver
        let maxDelta: Int64 = {
            if let rate = self.usage.interface?.transmitRate, rate > 0 {
                return Int64(rate * 1_000_000 / 8 * 1.5 * elapsed) // 50% headroom over negotiated link rate
            }
            return Int64(12_500_000_000 * elapsed) // 100 Gbps fallback when link rate is unknown
        }()
        if self.usage.bandwidth.upload > maxDelta { self.usage.bandwidth.upload = 0 }
        if self.usage.bandwidth.download > maxDelta { self.usage.bandwidth.download = 0 }

        self.usage.total.upload += self.usage.bandwidth.upload
        self.usage.total.download += self.usage.bandwidth.download
        if resumed {
            self.usage.bandwidth = Bandwidth()
        }

        self.usage.status = self.reachability.isReachable
        
        if self.VPNMode && self.vpnConnection {
            self.usage.bandwidth.upload /= 2
            self.usage.bandwidth.download /= 2
        }
        
        self.callback(self.usage)
        
        self.usage.bandwidth.upload = current.upload
        self.usage.bandwidth.download = current.download
    }
    
    private func readInterfaceBandwidth(_ interfaceID: String) -> Bandwidth {
        self.readInterfaceStatus(interfaceID)
        return self.getBytesInfo(interfaceID) ?? Bandwidth()
    }
    
    private func readInterfaceStatus(_ interfaceID: String) {
        var interfaceAddresses: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&interfaceAddresses) == 0 else { return }
        defer { freeifaddrs(interfaceAddresses) }
        
        let now = ProcessInfo.processInfo.systemUptime
        // The rate can only be stored once the details reader has set up this interface.
        let refreshRate = self.variablesQueue.sync { () -> Bool in
            guard self._usage.interface?.BSDName == interfaceID else { return false }
            return self._transmitRateReadAt.map { now - $0 >= 10 } ?? true
        }
        var rateRead = false

        var pointer = interfaceAddresses
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard strcmp(current.pointee.ifa_name, interfaceID) == 0 else { continue }
            if self.updateInterfaceInfo(current, readRate: refreshRate && !rateRead) {
                rateRead = true
            }
        }
        if rateRead {
            self.variablesQueue.sync { self._transmitRateReadAt = now }
        }
    }

    /// Updates the status and addresses from one ifaddrs entry. Returns whether it stored a new link rate.
    @discardableResult
    private func updateInterfaceInfo(_ pointer: UnsafeMutablePointer<ifaddrs>, readRate: Bool) -> Bool {
        let interfaceID = String(cString: pointer.pointee.ifa_name)
        let status = (pointer.pointee.ifa_flags & UInt32(IFF_UP)) != 0
        var transmitRate: Double? = nil
        
        // The link rate goes through CoreWLAN or configd, so it is read once per AF_LINK entry
        // every 10 s; the status and addresses below come from the local ifaddrs list.
        let isLink = pointer.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK)
        if !readRate || !isLink {
            transmitRate = nil
        } else if let wifiInterface = self.wifiClient.interface(withName: interfaceID) {
            transmitRate = wifiInterface.transmitRate()
        } else if let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK) {
            transmitRate = 0
            if let raw = pointer.pointee.ifa_data {
                let dataPtr = raw.assumingMemoryBound(to: if_data.self)
                let ifData = dataPtr.pointee
                let baud = UInt64(ifData.ifi_baudrate)
                if baud > 0 && baud < UInt32.max {
                    transmitRate = Double(baud) / 1_000_000.0
                }
            }
            if transmitRate == 0 {
                transmitRate = self.readEthernetTransmitRate(interfaceID) ?? 0
            }
        }
        
        let stored = self.variablesQueue.sync { () -> Bool in
            guard self._usage.interface?.BSDName == interfaceID else { return false }
            self._usage.interface?.status = status
            guard let transmitRate else { return false }
            self._usage.interface?.transmitRate = transmitRate
            return true
        }

        self.getLocalIP(pointer)
        return stored
    }
    
    private func readEthernetTransmitRate(_ interfaceID: String) -> Double? {
        for interface in SCNetworkInterfaceCopyAll() as NSArray {
            let interface = interface as! SCNetworkInterface
            guard let name = SCNetworkInterfaceGetBSDName(interface), name as String == interfaceID,
                  SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeEthernet else {
                continue
            }
            
            var active: Unmanaged<CFDictionary>?
            guard SCNetworkInterfaceCopyMediaOptions(interface, nil, &active, nil, false),
                  let media = active?.takeRetainedValue() as? [String: Any],
                  let subType = media[kSCPropNetEthernetMediaSubType as String] as? String else {
                return nil
            }
            
            return ethernetTransmitRate(from: subType)
        }
        
        return nil
    }
    
    private func readProcessBandwidth() -> Bandwidth {
        guard let output = process(
            path: "/usr/bin/nettop",
            arguments: ["-P", "-L", "1", "-n", "-k", "time,interface,state,rx_dupe,rx_ooo,re-tx,rtt_avg,rcvsize,tx_win,tc_class,tc_mgt,cc_algo,P,C,R,W,arch"],
            environment: [
                "NSUnbufferedIO": "YES",
                "LC_ALL": "en_US.UTF-8"
            ],
            timeout: 5
        ) else { return Bandwidth() }
        
        var totalUpload: Int64 = 0
        var totalDownload: Int64 = 0
        var firstLine = false
        output.enumerateLines { (line, _) in
            if !firstLine {
                firstLine = true
                return
            }
            
            let parsedLine = line.split(separator: ",")
            guard parsedLine.count >= 3 else {
                return
            }
            
            if let download = Int64(parsedLine[1]) {
                totalDownload += download
            }
            if let upload = Int64(parsedLine[2]) {
                totalUpload += upload
            }
        }
        
        return Bandwidth(upload: totalUpload, download: totalDownload)
    }
    
    private func requestDetails() {
        guard self.interfaceID != "", !self.detailsInProgress else { return }
        // A network event resets the timestamp; the periodic refresh runs only while details are seen.
        if self.lastDetailsReadTS != .distantPast && !self.detailsWatched { return }
        if Date().timeIntervalSince(self.lastDetailsReadTS) < 15 { return }
        
        self.detailsInProgress = true
        self.detailsQueue.async { [weak self] in
            guard let self else { return }
            self.getDetails()
            self.detailsInProgress = false
        }
    }
    
    /// Re-reads interface details and usage on the reader's queues, after a settings change.
    public func refreshDetails() {
        self.lastDetailsReadTS = .distantPast
        self.requestDetails()
        self.readSoon()
    }
    
    public func getDetails() {
        guard self.interfaceID != "" else { return }
        
        let now = Date()
        if now.timeIntervalSince(self.lastDetailsReadTS) < 15 { return }
        
        let interfaceID = self.interfaceID
        var found = false
        for interface in SCNetworkInterfaceCopyAll() as NSArray {
            if let bsdName = SCNetworkInterfaceGetBSDName(interface as! SCNetworkInterface), bsdName as String == interfaceID,
               let type = SCNetworkInterfaceGetInterfaceType(interface as! SCNetworkInterface),
               let displayName = SCNetworkInterfaceGetLocalizedDisplayName(interface as! SCNetworkInterface),
               let address = SCNetworkInterfaceGetHardwareAddressString(interface as! SCNetworkInterface) {
                self.variablesQueue.sync {
                    if self._usage.interface?.BSDName != interfaceID {
                        self._usage.interface = Network_interface(BSDName: interfaceID)
                        self._transmitRateReadAt = nil
                    }
                    self._usage.interface?.displayName = displayName as String
                    self._usage.interface?.address = address as String
                }
                found = true
                
                switch type {
                case kSCNetworkInterfaceTypeEthernet:
                    self.usage.connectionType = .ethernet
                case kSCNetworkInterfaceTypeIEEE80211, kSCNetworkInterfaceTypeWWAN:
                    self.usage.connectionType = .wifi
                case kSCNetworkInterfaceTypeBluetooth:
                    self.usage.connectionType = .bluetooth
                default:
                    self.usage.connectionType = .other
                }
            }
        }
        
        if let prefs = SCPreferencesCreate(nil, "Stats" as CFString, nil), let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] {
            for service in services {
                if let interface = SCNetworkServiceGetInterface(service), let name = SCNetworkInterfaceGetBSDName(interface), name as String == interfaceID,
                   let serviceID = SCNetworkServiceGetServiceID(service) {
                    let key = "State:/Network/Service/\(serviceID)/DNS" as CFString
                    if let settings = SCDynamicStoreCopyValue(nil, key) as? [String: Any] {
                        self.usage.dns = settings["ServerAddresses"] as? [String] ?? []
                    }
                }
            }
        }
        
        guard found else {
            self.usage.interface = nil
            self.usage.connectionType = nil
            self.usage.wifiDetails.reset()
            self.lastDetailsReadTS = Date()
            return
        }
        
        if self.usage.connectionType != .wifi {
            self.usage.wifiDetails.reset()
        }
        
        if !isUsableSSID(self.usage.wifiDetails.ssid) {
            self.usage.wifiDetails.ssid = nil
        }
        
        if self.usage.connectionType == .wifi && self.usage.wifiDetails.ssid == nil || self.usage.wifiDetails.ssid == "" {
            self.getWiFiDetails()
        }
        
        self.lastDetailsReadTS = Date()
    }
    
    private func getWiFiDetails() {
        guard self.usage.connectionType == .wifi else { return }
        let interfaceID = self.interfaceID
        
        if let interface = CWWiFiClient.shared().interface(withName: interfaceID) {
            if self.usage.wifiLocationAuthorization == .authorized {
                if let ssid = interface.ssid(), isUsableSSID(ssid) {
                    if ssid != self.usage.wifiDetails.ssid {
                        self.resetWiFiDetails()
                    }
                    self.usage.wifiDetails.ssid = ssid
                }
                if let bssid = interface.bssid() {
                    self.usage.wifiDetails.bssid = bssid
                }
            } else {
                self.usage.wifiDetails.ssid = nil
                self.usage.wifiDetails.bssid = nil
            }
            if let cc = interface.countryCode() {
                self.usage.wifiDetails.countryCode = cc
            }
            
            self.usage.wifiDetails.RSSI = interface.rssiValue()
            self.usage.wifiDetails.noise = interface.noiseMeasurement()
            
            self.usage.wifiDetails.standard = interface.activePHYMode().description
            self.usage.wifiDetails.mode = interface.interfaceMode().description
            self.usage.wifiDetails.security = interface.security().description
            
            if let ch = interface.wlanChannel() {
                self.usage.wifiDetails.channel = ch.description
                
                self.usage.wifiDetails.channelBand = ch.channelBand.description
                self.usage.wifiDetails.channelWidth = ch.channelWidth.description
                self.usage.wifiDetails.channelNumber = ch.channelNumber.description
            }
        }
    }
    
    private func observeWiFiLocationAuthorization() {
        if self.locationManager == nil {
            let manager = CLLocationManager()
            self.locationManager = manager
            manager.delegate = self
        }
        if let manager = self.locationManager {
            self.locationManagerDidChangeAuthorization(manager)
        }
    }
    
    public func requestWiFiLocationAuthorization() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active,
                  self.wifiClient.interfaces()?.contains(where: { $0.interfaceName == self.interfaceID }) == true else { return }
            self.observeWiFiLocationAuthorization()
            guard let manager = self.locationManager else { return }
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .denied, .restricted:
                self.openWiFiLocationSettings()
            default:
                break
            }
        }
    }
    
    private func openWiFiLocationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }
    
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let authorization: WiFiLocationAuthorization
        switch manager.authorizationStatus {
        case .notDetermined: authorization = .notDetermined
        case .authorizedAlways, .authorizedWhenInUse: authorization = .authorized
        default: authorization = .denied
        }
        self.detailsQueue.async { [weak self] in
            guard let self, self.active else { return }
            let changed = self.variablesQueue.sync { () -> Bool in
                guard self._usage.wifiLocationAuthorization != authorization else { return false }
                self._usage.wifiLocationAuthorization = authorization
                return true
            }
            guard changed else { return }
            self.resetWiFiDetails()
            self.getWiFiDetails()
            // Between reads the usage value holds raw byte counters, so publish through a read.
            self.readSoon()
        }
    }
    
    private func resetWiFiDetails() {
        self.variablesQueue.sync {
            self._usage.wifiDetails.reset()
        }
    }
    
    private func getLocalIP(_ pointer: UnsafeMutablePointer<ifaddrs>) {
        guard let ifaAddr = pointer.pointee.ifa_addr else { return }
        let family = ifaAddr.pointee.sa_family
        guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { return }
        
        var ip = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(ifaAddr, socklen_t(ifaAddr.pointee.sa_len), &ip, socklen_t(ip.count), nil, socklen_t(0), NI_NUMERICHOST) == 0 else { return }
        
        let ipStr = String(cString: ip)
        guard !ipStr.isEmpty else { return }
        // Changed in place, without copying the whole usage value out and back.
        self.variablesQueue.sync {
            if family == UInt8(AF_INET) {
                self._usage.laddr.v4 = ipStr
            } else {
                self._usage.laddr.v6 = ipStr
            }
        }
    }
    
    private func getPublicIP() {
        guard self.publicIPState, !self.deferPublicIP() else { return }
        
        struct Addr_s: Decodable {
            let ipv4: String?
            let ipv6: String?
            let country: String?
        }
        
        DispatchQueue.global(qos: .userInitiated).async {
            let response = syncShell("curl -s -4 https://ip.mac-stats.com")
            if !response.isEmpty, let data = response.data(using: .utf8),
               let addr = try? JSONDecoder().decode(Addr_s.self, from: data) {
                if let ip = addr.ipv4, self.isIPv4(ip) {
                    self.usage.raddr.v4 = ip
                }
                if let countryCode = addr.country {
                    self.usage.raddr.countryCode = countryCode
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let response = syncShell("curl -s -6 https://ip.mac-stats.com")
            if !response.isEmpty, let data = response.data(using: .utf8),
               let addr = try? JSONDecoder().decode(Addr_s.self, from: data) {
                if let ip = addr.ipv6, !self.isIPv4(ip) {
                    self.usage.raddr.v6 = ip
                }
                if let countryCode = addr.country {
                    self.usage.raddr.countryCode = countryCode
                }
            }
        }
    }
    
    private func getBytesInfo(_ interfaceID: String) -> Bandwidth? {
        let index = if_nametoindex(interfaceID)
        guard index != 0 else { return nil }
        
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(index)]
        var size: size_t = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        
        var offset = 0
        while offset + MemoryLayout<if_msghdr>.size <= size {
            var header = if_msghdr()
            buffer.withUnsafeBytes { src in
                _ = memcpy(&header, src.baseAddress?.advanced(by: offset), MemoryLayout<if_msghdr>.size)
            }
            guard header.ifm_msglen > 0 else { return nil }
            
            if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= size {
                var header2 = if_msghdr2()
                buffer.withUnsafeBytes { src in
                    _ = memcpy(&header2, src.baseAddress?.advanced(by: offset), MemoryLayout<if_msghdr2>.size)
                }
                if UInt32(header2.ifm_index) == index {
                    return Bandwidth(
                        upload: Int64(clamping: header2.ifm_data.ifi_obytes),
                        download: Int64(clamping: header2.ifm_data.ifi_ibytes)
                    )
                }
            }
            
            offset += Int(header.ifm_msglen)
        }
        
        return nil
    }
    
    private func isIPv4(_ ip: String) -> Bool {
        let arr = ip.split(separator: ".").compactMap{ Int($0) }
        return arr.count == 4 && arr.filter{ $0 >= 0 && $0 < 256}.count == 4
    }
    
    @objc func refreshPublicIP() {
        // While nothing shows the address, the refresh is only marked as due and the old address stays.
        if self.publicIPState && self.deferPublicIP() { return }
        self.usage.raddr.v4 = nil
        self.usage.raddr.v6 = nil
        
        DispatchQueue.global(qos: .background).async {
            self.getPublicIP()
        }
    }
    
    private func nextUsageReset(after date: Date) -> Date? {
        let cal = Calendar.current
        switch self.usageResetInterval {
        case .oncePerDay:
            return cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: date))
        case .oncePerWeek:
            guard let start = cal.dateInterval(of: .weekOfYear, for: date)?.start else { return nil }
            return cal.date(byAdding: .weekOfYear, value: 1, to: start)
        case .oncePerMonth:
            guard let start = cal.dateInterval(of: .month, for: date)?.start else { return nil }
            return cal.date(byAdding: .month, value: 1, to: start)
        default:
            return nil
        }
    }
    
    private func checkUsageReset() {
        switch self.usageResetInterval {
        case .oncePerDay, .oncePerWeek, .oncePerMonth: break
        default: return
        }
        
        guard let next = self.nextUsageResetDate else {
            self.nextUsageResetDate = self.nextUsageReset(after: Date())
            return
        }
        
        if Date().timeIntervalSinceReferenceDate >= next.timeIntervalSinceReferenceDate {
            self.resetTotalNetworkUsage()
        }
    }
    
    @objc func resetTotalNetworkUsage() {
        self.usage.total = Bandwidth()
        self.save(self.usage)
        self.nextUsageResetDate = self.nextUsageReset(after: Date())
    }
    
    private func startListeningForWifiEvents() {
        guard !self.listeningForWifiEvents else { return }
        do {
            try self.wifiClient.startMonitoringEvent(with: .ssidDidChange)
            self.listeningForWifiEvents = true
        } catch let err as NSError {
            error("failed to start monitoring Wi-Fi events: \(err.localizedDescription)")
        }
    }
    
    private func stopListeningForWifiEvents() {
        guard self.listeningForWifiEvents else { return }
        do {
            try self.wifiClient.stopMonitoringEvent(with: .ssidDidChange)
            self.listeningForWifiEvents = false
        } catch let err as NSError {
            error("failed to stop monitoring Wi-Fi events: \(err.localizedDescription)")
        }
    }
    
    public func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        guard interfaceName == self.interfaceID else { return }
        self.resetWiFiDetails()
        self.getWiFiDetails()
    }
    
    private func isUsableSSID(_ ssid: String?) -> Bool {
        guard let ssid else { return false }
        return !ssid.isEmpty && ssid != "<redacted>"
    }
    
    private func ethernetTransmitRate(from mediaSubType: String) -> Double? {
        let components = mediaSubType.lowercased().components(separatedBy: "base")
        guard components.count == 2, !components[1].isEmpty else { return nil }
        
        let gigabits = components[0].hasSuffix("g")
        let value = gigabits ? String(components[0].dropLast()) : components[0]
        guard let rate = Double(value), rate.isFinite, rate > 0 else { return nil }
        
        return rate * (gigabits ? 1_000 : 1)
    }
}

public class ProcessReader: Reader<[Network_Process]> {
    private let title: String = "Network"
    private var previous: [Network_Process] = []
    
    private var numberOfProcesses: Int {
        get {
            return Store.shared.int(key: "\(self.title)_processes", defaultValue: 8)
        }
    }
    
    public override func setup() {
        self.popup = true
        self.preview = true
    }
    
    public override func read() {
        if self.numberOfProcesses == 0 {
            return
        }
        
        guard let output = process(
            path: "/usr/bin/nettop",
            arguments: ["-P", "-L", "1", "-n", "-k", "time,interface,state,rx_dupe,rx_ooo,re-tx,rtt_avg,rcvsize,tx_win,tc_class,tc_mgt,cc_algo,P,C,R,W,arch"],
            environment: [
                "NSUnbufferedIO": "YES",
                "LC_ALL": "en_US.UTF-8"
            ],
            timeout: 5
        ) else { return }
        
        var list: [Network_Process] = []
        var firstLine = false
        output.enumerateLines { (line, _) in
            if !firstLine {
                firstLine = true
                return
            }
            
            let parsedLine = line.split(separator: ",")
            guard parsedLine.count >= 3 else {
                return
            }
            
            var process = Network_Process()
            process.time = Date()
            
            let nameArray = parsedLine[0].split(separator: ".")
            if let pid = nameArray.last {
                process.pid = Int(pid) ?? 0
            }
            if let app = NSRunningApplication(processIdentifier: pid_t(process.pid) ) {
                process.name = app.localizedName ?? nameArray.dropLast().joined(separator: ".")
            } else {
                process.name = nameArray.dropLast().joined(separator: ".")
            }
            
            if process.name == "" {
                process.name = "\(process.pid)"
            }
            
            if let download = Int(parsedLine[1]) {
                process.download = download
            }
            if let upload = Int(parsedLine[2]) {
                process.upload = upload
            }
            
            list.append(process)
        }
        
        var processes: [Network_Process] = []
        if self.previous.isEmpty {
            self.previous = list
            processes = list
        } else {
            self.previous.forEach { (pp: Network_Process) in
                if let i = list.firstIndex(where: { $0.pid == pp.pid }) {
                    let p = list[i]
                    
                    var download = p.download - pp.download
                    var upload = p.upload - pp.upload
                    let time = download == 0 && upload == 0 ? pp.time : Date()
                    list[i].time = time
                    
                    if download < 0 {
                        download = 0
                    }
                    if upload < 0 {
                        upload = 0
                    }
                    
                    processes.append(Network_Process(pid: p.pid, name: p.name, time: time, download: download, upload: upload))
                }
            }
            self.previous = list
        }
        
        processes.sort {
            let firstMax = max($0.download, $0.upload)
            let secondMax = max($1.download, $1.upload)
            let firstMin = min($0.download, $0.upload)
            let secondMin = min($1.download, $1.upload)
            
            if firstMax == secondMax && firstMin == secondMin { // download and upload values are the same, sort by time
                return $0.time < $1.time
            } else if firstMax == secondMax && firstMin != secondMin { // max values are the same, min not. Sort by min values
                return firstMin < secondMin
            }
            return firstMax < secondMax // max values are not the same, sort by max value
        }
        
        self.callback(processes.suffix(self.numberOfProcesses).reversed())
    }
}

// inspired by https://github.com/samiyr/SwiftyPing
internal class ConnectivityReader: Reader<Network_Connectivity> {
    private let identifier = UInt16.random(in: 0..<UInt16.max)
    private let fingerprint: UUID = UUID()
    private let timeout: TimeInterval = 5
    
    private var ICMPHost: String {
        Store.shared.string(key: "Network_ICMPHost", defaultValue: "1.1.1.1")
    }
    private var HTTPHost: String {
        Store.shared.string(key: "Network_HTTPHost", defaultValue: "https://google.com")
    }
    
    public enum ConnectivityMode: String {
        case icmp
        case http
    }
    
    private var connectivityMode: ConnectivityMode {
        ConnectivityMode(rawValue: Store.shared.string(key: "Network_connectivityMode", defaultValue: "icmp")) ?? .icmp
    }
    
    // Everything below is confined to `pingQueue`. Replies arrive on the same queue, never on the main thread.
    private let pingQueue = DispatchQueue(label: "eu.exelban.ConnectivityReader.ping", qos: .utility)
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead? = nil
    private var lastHost: String = ""
    private var addr: Data? = nil
    private var lastResolve: TimeInterval = 0
    private var sequence: UInt16 = 0
    private var inFlight: [UInt16: UInt64] = [:]
    private var httpInFlight: Bool = false
    private var previousLatency: Double? = nil
    private var jitter: Double? = nil
    private var result: Network_Connectivity = Network_Connectivity(status: false)
    
    private struct ICMPHeader {
        public var type: UInt8
        public var code: UInt8
        public var checksum: UInt16
        public var identifier: UInt16
        public var sequenceNumber: UInt16
        public var payload: uuid_t
    }
    
    private struct IPHeader {
        public var versionAndHeaderLength: UInt8
        public var differentiatedServices: UInt8
        public var totalLength: UInt16
        public var identification: UInt16
        public var flagsAndFragmentOffset: UInt16
        public var timeToLive: UInt8
        public var `protocol`: UInt8
        public var headerChecksum: UInt16
        public var sourceAddress: (UInt8, UInt8, UInt8, UInt8)
        public var destinationAddress: (UInt8, UInt8, UInt8, UInt8)
    }
    
    override func setup() {
        // The socket and address are prepared on the first read, so an unused checker costs nothing.
        self.setInterval(Store.shared.int(key: "Network_updateICMPInterval", defaultValue: 1))
    }
    
    deinit {
        if let source = self.readSource {
            source.cancel()
        } else if self.socketFD >= 0 {
            close(self.socketFD)
        }
    }
    
    override func read() {
        let mode = self.connectivityMode
        let icmpHost = self.ICMPHost
        let httpHost = self.HTTPHost
        self.pingQueue.async {
            if mode == .http {
                self.closeConnection()
                self.httpCheck(httpHost)
            } else if icmpHost.isEmpty {
                self.closeConnection()
            } else {
                self.icmpCheck(icmpHost)
            }
        }
    }
    
    override func pause() {
        super.pause()
        self.pingQueue.async { self.closeConnection() }
    }
    
    override func stop() {
        super.stop()
        self.pingQueue.async { self.closeConnection() }
    }
    
    private func report(status: Bool, latency: Double? = nil) {
        if let latency {
            if let previous = self.previousLatency {
                let d = abs(latency - previous)
                self.jitter = self.jitter.map { $0 + (d - $0) / 16.0 } ?? d
            }
            self.previousLatency = latency
            self.result.latency = latency
        }
        if let jitter = self.jitter {
            self.result.jitter = jitter
        }
        self.result.status = status
        self.callback(self.result)
    }
    
    private func httpCheck(_ host: String) {
        guard !self.httpInFlight else { return }
        
        let urlString = host.hasPrefix("http://") || host.hasPrefix("https://") ? host : "https://\(host)"
        guard let url = URL(string: urlString) else {
            self.report(status: false)
            return
        }
        self.httpInFlight = true
        
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: self.timeout)
        request.httpMethod = "HEAD"
        
        let startTime = DispatchTime.now().uptimeNanoseconds
        let task = URLSession.shared.dataTask(with: request) { _, response, error in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000
            self.pingQueue.async {
                self.httpInFlight = false
                if let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode), error == nil {
                    self.report(status: true, latency: elapsed)
                } else {
                    self.report(status: false)
                }
            }
        }
        task.resume()
    }
    
    private func icmpCheck(_ host: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        let timeout = UInt64(self.timeout * 1_000_000_000)
        
        // Pings without a reply inside the timeout count as a lost connection.
        let expired = self.inFlight.filter { now - $0.value >= timeout }
        if !expired.isEmpty {
            expired.keys.forEach { self.inFlight[$0] = nil }
            self.report(status: false)
        }
        
        if host != self.lastHost || (self.addr == nil && ProcessInfo.processInfo.systemUptime - self.lastResolve >= 5) {
            self.lastHost = host
            self.lastResolve = ProcessInfo.processInfo.systemUptime
            self.addr = self.resolve(host)
        }
        guard let addr = self.addr else {
            self.report(status: false)
            return
        }
        if self.socketFD < 0 {
            self.openConnection()
        }
        guard self.socketFD >= 0, self.inFlight.count < 8 else { return }
        
        self.sequence &+= 1
        let sequence = self.sequence
        guard let data = self.request(sequence: sequence) else { return }
        self.inFlight[sequence] = DispatchTime.now().uptimeNanoseconds
        
        let sent = data.withUnsafeBytes { packet in
            addr.withUnsafeBytes { address in
                sendto(self.socketFD, packet.baseAddress, packet.count, 0,
                       address.baseAddress?.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count))
            }
        }
        if sent < 0 {
            self.inFlight[sequence] = nil
            self.report(status: false)
        }
    }
    
    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { recv(self.socketFD, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { break }
            let end = DispatchTime.now().uptimeNanoseconds
            guard let sequence = self.validateResponse(Data(buffer[0..<count])),
                  let start = self.inFlight.removeValue(forKey: sequence) else { continue }
            self.report(status: true, latency: Double(end - start) / 1_000_000)
        }
    }
    
    // MARK: - helpers
    
    /// Returns the sequence number of a valid echo reply to one of our pings.
    private func validateResponse(_ data: Data) -> UInt16? {
        guard data.count >= MemoryLayout<ICMPHeader>.size + MemoryLayout<IPHeader>.size,
              let headerOffset = icmpHeaderOffset(of: data) else { return nil }
        
        let payloadSize = data.count - headerOffset - MemoryLayout<ICMPHeader>.size
        let icmpHeader = data.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: headerOffset, as: ICMPHeader.self) })
        let payload = data.subdata(in: (data.count - payloadSize)..<data.count)
        let uuid = UUID(uuid: icmpHeader.payload)
        
        guard uuid == self.fingerprint else { return nil }
        guard icmpHeader.checksum == computeChecksum(header: icmpHeader, additionalPayload: [UInt8](payload)) else { return nil }
        guard icmpHeader.type == 0 else { return nil }
        guard icmpHeader.code == 0 else { return nil }
        
        return CFSwapInt16BigToHost(icmpHeader.sequenceNumber)
    }
    
    private func request(sequence: UInt16) -> Data? {
        var header = ICMPHeader(
            type: 8,
            code: 0,
            checksum: 0,
            identifier: CFSwapInt16HostToBig(self.identifier),
            sequenceNumber: CFSwapInt16HostToBig(sequence),
            payload: self.fingerprint.uuid
        )
        
        guard let checksum = computeChecksum(header: header, additionalPayload: []) else { return nil }
        header.checksum = checksum
        
        return Data(bytes: &header, count: MemoryLayout<ICMPHeader>.size)
    }
    
    private func computeChecksum(header: ICMPHeader, additionalPayload: [UInt8]) -> UInt16? {
        let typecode = Data([header.type, header.code]).withUnsafeBytes { $0.load(as: UInt16.self) }
        var sum = UInt64(typecode) + UInt64(header.identifier) + UInt64(header.sequenceNumber)
        let payload = convert(payload: header.payload) + additionalPayload
        guard payload.count % 2 == 0 else { return nil }
        
        var i = 0
        while i < payload.count {
            guard payload.indices.contains(i + 1) else { return nil }
            sum += Data([payload[i], payload[i + 1]]).withUnsafeBytes { UInt64($0.load(as: UInt16.self)) }
            i += 2
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        guard sum < UInt16.max else { return nil }
        
        return ~UInt16(sum)
    }
    
    private func convert(payload: uuid_t) -> [UInt8] {
        let p = payload
        return [p.0, p.1, p.2, p.3, p.4, p.5, p.6, p.7, p.8, p.9, p.10, p.11, p.12, p.13, p.14, p.15].map { UInt8($0) }
    }
    
    private func icmpHeaderOffset(of packet: Data) -> Int? {
        if packet.count >= MemoryLayout<IPHeader>.size + MemoryLayout<ICMPHeader>.size {
            let ipHeader = packet.withUnsafeBytes({ $0.loadUnaligned(as: IPHeader.self) })
            if ipHeader.versionAndHeaderLength & 0xF0 == 0x40 && ipHeader.protocol == IPPROTO_ICMP {
                let headerLength = Int(ipHeader.versionAndHeaderLength) & 0x0F * MemoryLayout<UInt32>.size
                if packet.count >= headerLength + MemoryLayout<ICMPHeader>.size {
                    return headerLength
                }
            }
        }
        return nil
    }
    
    private func openConnection() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return }
        var value: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout.size(ofValue: value)))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.pingQueue)
        source.setEventHandler { [weak self] in self?.receive() }
        source.setCancelHandler { close(fd) }
        source.activate()
        self.socketFD = fd
        self.readSource = source
    }
    
    private func closeConnection() {
        self.readSource?.cancel()
        self.readSource = nil
        self.socketFD = -1
        self.inFlight.removeAll()
    }
    
    private func resolve(_ host: String) -> Data? {
        var streamError = CFStreamError()
        let cfhost = CFHostCreateWithName(nil, host as CFString).takeRetainedValue()
        let status = CFHostStartInfoResolution(cfhost, .addresses, &streamError)
        guard status else { return nil }
        var success: DarwinBoolean = false
        guard let addresses = CFHostGetAddressing(cfhost, &success)?.takeUnretainedValue() as? [Data] else {
            return nil
        }
        var data: Data?
        for address in addresses {
            let addrin = address.socketAddress
            if address.count >= MemoryLayout<sockaddr>.size && addrin.sa_family == UInt8(AF_INET) {
                data = address
                break
            }
        }
        guard let data = data, !data.isEmpty else { return nil }
        return data
    }
}
