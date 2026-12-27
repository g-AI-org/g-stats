//
//  readers.swift
//  CPU
//
//  Created by Serhiy Mytrovtsiy on 10/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class LoadReader: Reader<CPU_Load> {
    private var cpuInfo: processor_info_array_t!
    private var prevCpuInfo: processor_info_array_t?
    private var numCpuInfo: mach_msg_type_number_t = 0
    private var numPrevCpuInfo: mach_msg_type_number_t = 0
    private var numCPUs: uint = 0
    private let CPUUsageLock: NSLock = NSLock()
    private var previousInfo = host_cpu_load_info()
    private var hasHyperthreadingCores = false
    
    private var response: CPU_Load = CPU_Load()
    private var numCPUsU: natural_t = 0
    private var usagePerCore: [Double] = []
    private var cores: [core_s]? = nil
    
    public override func setup() {
        self.hasHyperthreadingCores = sysctlByName("hw.physicalcpu") != sysctlByName("hw.logicalcpu")
        [CTL_HW, HW_NCPU].withUnsafeBufferPointer { mib in
            var sizeOfNumCPUs: size_t = MemoryLayout<uint>.size
            let status = sysctl(processor_info_array_t(mutating: mib.baseAddress), 2, &numCPUs, &sizeOfNumCPUs, nil, 0)
            if status != 0 {
                self.numCPUs = 1
            }
        }
        self.cores = SystemKit.shared.device.info.cpu?.cores
    }
    
    public override func read() {
        self.CPUUsageLock.lock()
        
        let result: kern_return_t = host_processor_info(machHostPort, PROCESSOR_CPU_LOAD_INFO, &self.numCPUsU, &self.cpuInfo, &self.numCpuInfo)
        if result == KERN_SUCCESS {
            self.usagePerCore = []
            
            if let prevCpuInfo = self.prevCpuInfo {
                for i in 0 ..< Int32(self.numCPUs) {
                    let user = UInt32(bitPattern: self.cpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_USER)])
                        &- UInt32(bitPattern: prevCpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_USER)])
                    let system = UInt32(bitPattern: self.cpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_SYSTEM)])
                        &- UInt32(bitPattern: prevCpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_SYSTEM)])
                    let nice = UInt32(bitPattern: self.cpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_NICE)])
                        &- UInt32(bitPattern: prevCpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_NICE)])
                    let idle = UInt32(bitPattern: self.cpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_IDLE)])
                        &- UInt32(bitPattern: prevCpuInfo[Int(CPU_STATE_MAX * i + CPU_STATE_IDLE)])
                    
                    let inUse = UInt64(user) + UInt64(system) + UInt64(nice)
                    let total = inUse + UInt64(idle)
                    self.usagePerCore.append(total == 0 ? 0 : min(1, Double(inUse) / Double(total)))
                }
            }
            let showHyperthratedCores = Store.shared.bool(key: "CPU_hyperhreading", defaultValue: false)
            if showHyperthratedCores || !self.hasHyperthreadingCores {
                self.response.usagePerCore = self.usagePerCore
            } else {
                var i = 0
                var a = 0
                
                self.response.usagePerCore = []
                while i < Int(self.usagePerCore.count/2) {
                    a = i*2
                    if self.usagePerCore.indices.contains(a) && self.usagePerCore.indices.contains(a+1) {
                        self.response.usagePerCore.append((Double(self.usagePerCore[a]) + Double(self.usagePerCore[a+1])) / 2)
                    }
                    i += 1
                }
            }
            
            if let prevCpuInfo = self.prevCpuInfo {
                let prevCpuInfoSize: size_t = MemoryLayout<integer_t>.stride * Int(self.numPrevCpuInfo)
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: prevCpuInfo), vm_size_t(prevCpuInfoSize))
            }
            
            self.prevCpuInfo = self.cpuInfo
            self.numPrevCpuInfo = self.numCpuInfo
            
            self.cpuInfo = nil
            self.numCpuInfo = 0
        } else {
            error("host_processor_info(): \(String(cString: mach_error_string(result), encoding: String.Encoding.ascii) ?? "unknown error")", log: self.log)
        }
        
        let cpuInfo = hostCPULoadInfo()
        if cpuInfo == nil {
            self.CPUUsageLock.unlock()
            self.callback(nil)
            return
        }
        
        let userDiff = Double(cpuInfo!.cpu_ticks.0 &- self.previousInfo.cpu_ticks.0)
        let sysDiff  = Double(cpuInfo!.cpu_ticks.1 &- self.previousInfo.cpu_ticks.1)
        let idleDiff = Double(cpuInfo!.cpu_ticks.2 &- self.previousInfo.cpu_ticks.2)
        let niceDiff = Double(cpuInfo!.cpu_ticks.3 &- self.previousInfo.cpu_ticks.3)
        let totalTicks = sysDiff + userDiff + niceDiff + idleDiff
        
        let system = sysDiff / totalTicks
        let user = userDiff / totalTicks
        let idle = idleDiff / totalTicks
        
        if !system.isNaN {
            self.response.systemLoad  = system
        }
        if !user.isNaN {
            self.response.userLoad = user
        }
        if !idle.isNaN {
            self.response.idleLoad = idle
        }
        self.previousInfo = cpuInfo!
        self.response.totalUsage = self.response.systemLoad + self.response.userLoad
        
        if let cores = self.cores {
            let eCoresList: [Double] = cores.filter({ $0.type == .efficiency }).enumerated().compactMap { (i, c) -> Double? in
                if self.response.usagePerCore.indices.contains(Int(c.id)) {
                    return self.response.usagePerCore[Int(c.id)]
                }
                return i < self.usagePerCore.count ? self.usagePerCore[i] : 0
            }
            let pCoresList: [Double] = cores.filter({ $0.type == .performance }).enumerated().compactMap { (i, c) -> Double? in
                if self.response.usagePerCore.indices.contains(Int(c.id)) {
                    return self.response.usagePerCore[Int(c.id)]
                }
                return i < self.usagePerCore.count ? self.usagePerCore[i] : 0
            }
            let sCoresList: [Double] = cores.filter({ $0.type == .super }).enumerated().compactMap { (i, c) -> Double? in
                if self.response.usagePerCore.indices.contains(Int(c.id)) {
                    return self.response.usagePerCore[Int(c.id)]
                }
                return i < self.usagePerCore.count ? self.usagePerCore[i] : 0
            }
            
            if !eCoresList.isEmpty {
                self.response.usageECores = eCoresList.reduce(0, +)/Double(eCoresList.count)
            }
            if !pCoresList.isEmpty {
                self.response.usagePCores = pCoresList.reduce(0, +)/Double(pCoresList.count)
            }
            if !sCoresList.isEmpty {
                self.response.usageSCores = sCoresList.reduce(0, +)/Double(sCoresList.count)
            }
        }
        
        let response = self.response
        self.CPUUsageLock.unlock()
        self.callback(response)
    }
    
    private func hostCPULoadInfo() -> host_cpu_load_info? {
        let count = MemoryLayout<host_cpu_load_info>.stride/MemoryLayout<integer_t>.stride
        var size = mach_msg_type_number_t(count)
        var cpuLoadInfo = host_cpu_load_info()
        
        let result: kern_return_t = withUnsafeMutablePointer(to: &cpuLoadInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: count) {
                host_statistics(machHostPort, HOST_CPU_LOAD_INFO, $0, &size)
            }
        }
        if result != KERN_SUCCESS {
            error("kern_result_t: \(result)", log: self.log)
            return nil
        }
        
        return cpuLoadInfo
    }
}

public class ProcessReader: Reader<[TopProcess]> {
    private let title: String = "CPU"
    
    private var numberOfProcesses: Int {
        get { Store.shared.int(key: "\(self.title)_processes", defaultValue: 8) }
    }
    
    public override func setup() {
        self.popup = true
        self.preview = true
        self.setInterval(Store.shared.int(key: "\(self.title)_updateTopInterval", defaultValue: 1))
    }
    
    public override func read() {
        if self.numberOfProcesses == 0 {
            return
        }
        
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-Aceo pid,pcpu,comm", "-r"]
        
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        
        defer {
            outputPipe.fileHandleForReading.closeFile()
            errorPipe.fileHandleForReading.closeFile()
        }
        
        task.standardOutput = outputPipe
        task.standardError = errorPipe
        
        do {
            try task.run()
        } catch let err {
            error("error read ps: \(err.localizedDescription)", log: self.log)
            return
        }
        
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: outputData, encoding: .utf8)
        _ = String(data: errorData, encoding: .utf8)
        guard let output, !output.isEmpty else { return }
        
        var index = 0
        var processes: [TopProcess] = []
        output.enumerateLines { (line, stop) in
            if index != 0 {
                let str = line.trimmingCharacters(in: .whitespaces)
                let pidFind = str.findAndCrop(pattern: "^\\d+")
                let usageFind = pidFind.remain.findAndCrop(pattern: "^[0-9,.]+ ")
                let command = usageFind.remain.trimmingCharacters(in: .whitespaces)
                let pid = Int(pidFind.cropped) ?? 0
                let usage = Double(usageFind.cropped.replacingOccurrences(of: ",", with: ".")) ?? 0
                
                var name: String = command
                if let app = NSRunningApplication(processIdentifier: pid_t(pid)), let n = app.localizedName {
                    name = n
                }
                if command.contains("com.apple.Virtua") && name.contains("Docker") {
                    name = "Docker"
                }
                
                processes.append(TopProcess(pid: pid, name: name, usage: usage))
            }
            
            if index == self.numberOfProcesses { stop = true }
            index += 1
        }
        
        self.callback(processes)
    }
}

public class TemperatureReader: Reader<Double> {
    var list: [String] = []
    
    public override func setup() {
        self.popup = true
        switch SystemKit.shared.device.platform {
        case .m1, .m1Pro, .m1Max, .m1Ultra:
            self.list = ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"]
        case .m2, .m2Pro, .m2Max, .m2Ultra:
        self.list = ["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"]
        case .m3, .m3Pro, .m3Max, .m3Ultra:
            self.list = ["Te05", "Te0L", "Te0P", "Te0S", "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E", "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"]
        case .m4, .m4Pro, .m4Max:
            self.list = ["Te05", "Te09", "Te0H", "Te0S", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"]
        case .m5, .m5Pro, .m5Max, .m5Ultra:
            self.list = ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"]
        default: break
        }
    }
    
    public override func read() {
        var temperature: Double? = nil
        
        if let value = SMC.shared.getValue("TC0D"), value < 110 {
            temperature = value
        } else if let value = SMC.shared.getValue("TC0E"), value < 110 {
            temperature = value
        } else if let value = SMC.shared.getValue("TC0F"), value < 110 {
            temperature = value
        } else if let value = SMC.shared.getValue("TC0P"), value < 110 {
            temperature = value
        } else if let value = SMC.shared.getValue("TC0H"), value < 110 {
            temperature = value
        } else {
            var total: Double = 0
            var counter: Double = 0
            self.list.forEach { (key: String) in
                if let value = SMC.shared.getValue(key), value >= 10 && value <= 120 {
                    total += value
                    counter += 1
                }
            }
            if counter != 0 {
                temperature = total / counter
            }
        }
        
        self.callback(temperature)
    }
}

// inspired by https://github.com/shank03/StatsBar/blob/e175aa71c914ce882ce2e90163f3eb18262a8e25/StatsBar/Service/IOReport.swift
public class FrequencyReader: Reader<CPU_Frequency> {
    private var eCoreFreqs: [Int32] = []
    private var pCoreFreqs: [Int32] = []
    private var sCoreFreqs: [Int32] = []
    private var eCoreCount: Double = 0
    private var pCoreCount: Double = 0
    private var sCoreCount: Double = 0
    
    private var channels: CFMutableDictionary? = nil
    private var subscription: IOReportSubscriptionRef? = nil
    private var prev: (samples: CFDictionary, time: TimeInterval)? = nil
    
    private struct IOSample {
        let group: String
        let subGroup: String
        let channel: String
        let unit: String
        let delta: CFDictionary
    }
    
    public override func setup() {
        self.popup = true
        self.preview = true
        self.eCoreFreqs = SystemKit.shared.device.info.cpu?.eCoreFrequencies ?? []
        self.pCoreFreqs = SystemKit.shared.device.info.cpu?.pCoreFrequencies ?? []
        self.sCoreFreqs = SystemKit.shared.device.info.cpu?.sCoreFrequencies ?? []
        self.eCoreCount = Double(SystemKit.shared.device.info.cpu?.eCores ?? 0)
        self.pCoreCount = Double(SystemKit.shared.device.info.cpu?.pCores ?? 0)
        self.sCoreCount = Double(SystemKit.shared.device.info.cpu?.sCores ?? 0)
        self.channels = self.getChannels()
        var dict: Unmanaged<CFMutableDictionary>?
        self.subscription = IOReportCreateSubscription(nil, self.channels, &dict, 0, nil)
        dict?.release()
    }
    
    public override func read() {
        guard !self.eCoreFreqs.isEmpty || !self.pCoreFreqs.isEmpty || !self.sCoreFreqs.isEmpty, self.channels != nil, self.subscription != nil else { return }
        let minECoreFreq = Double(self.eCoreFreqs.min() ?? 0)
        let minPCoreFreq = Double(self.pCoreFreqs.min() ?? 0)
        let minSCoreFreq = Double(self.sCoreFreqs.min() ?? 0)
        
        guard let samples = self.getSamples() else { return }
        var eCore: [Double] = []
        var pCore: [Double] = []
        var sCore: [Double] = []
        
        for sample in samples {
            guard sample.group == "CPU Stats" else { continue }
            if sample.channel.contains("ECPU"), let frequency = self.calculateFrequencies(dict: sample.delta, freqs: self.eCoreFreqs) {
                eCore.append(frequency)
            }
            if sample.channel.contains(self.sCoreCount == 0 ? "PCPU" : "MCPU"), let frequency = self.calculateFrequencies(dict: sample.delta, freqs: self.pCoreFreqs) {
                pCore.append(frequency)
            }
            if self.sCoreCount != 0 {
                if sample.channel.contains("PCPU"), let frequency = self.calculateFrequencies(dict: sample.delta, freqs: self.sCoreFreqs) {
                    sCore.append(frequency)
                }
            }
        }
        
        func average(_ list: [Double], atLeast minimum: Double) -> Double? {
            list.isEmpty ? nil : max(list.reduce(0.0, +) / Double(list.count), minimum)
        }
        let eFreq = average(eCore, atLeast: minECoreFreq)
        let pFreq = average(pCore, atLeast: minPCoreFreq)
        let sFreq = average(sCore, atLeast: minSCoreFreq)
        
        var activeCores: Double = 0
        var totalFreq: Double = 0
        
        if let freq = eFreq {
            activeCores += self.eCoreCount
            totalFreq += freq * self.eCoreCount
        }
        if let freq = pFreq {
            activeCores += self.pCoreCount
            totalFreq += freq * self.pCoreCount
        }
        if let freq = sFreq {
            activeCores += self.sCoreCount
            totalFreq += freq * self.sCoreCount
        }
        let value: Double? = activeCores > 0 ? totalFreq / activeCores : nil
        
        self.callback(CPU_Frequency(value: value, eCore: eFreq, pCore: pFreq, sCore: sFreq))
    }
    
    private func calculateFrequencies(dict: CFDictionary, freqs: [Int32]) -> Double? {
        guard !freqs.isEmpty else { return nil }
        let items = self.getResidencies(dict: dict)
        guard let offset = items.firstIndex(where: { $0.0 != "IDLE" && $0.0 != "DOWN" && $0.0 != "OFF" }), items.count - offset == freqs.count else { return nil }
        let usage = items.dropFirst(offset).reduce(0.0) { $0 + Double($1.f) }
        let count = freqs.count
        var avgFreq: Double = 0
        
        for i in 0..<count {
            let key = i + offset
            if !items.indices.contains(key) { continue }
            let percent = usage == 0 ? 0 : Double(items[key].f) / usage
            avgFreq += percent * Double(freqs[i])
        }
        
        return avgFreq
    }
    
    func getResidencies(dict: CFDictionary) -> [(ns: String, f: Int64)] {
        let count = IOReportStateGetCount(dict)
        var res: [(String, Int64)] = []
        
        for i in 0..<count {
            let name = IOReportStateGetNameForIndex(dict, i)?.takeUnretainedValue() ?? ("" as CFString)
            let val = IOReportStateGetResidency(dict, i)
            res.append((name as String, val))
        }
        
        return res
    }
    
    private func getChannels() -> CFMutableDictionary? {
        let channelNames = [
            ("CPU Stats", "CPU Complex Performance States"),
            ("CPU Stats", "CPU Core Performance States")
        ]
        
        var channels: [CFDictionary] = []
        for (gname, sname) in channelNames {
            let channel = IOReportCopyChannelsInGroup(gname as CFString?, sname as CFString?, 0, 0, 0)
            guard let channel = channel?.takeRetainedValue() else { continue }
            channels.append(channel)
        }
        
        guard let chan = channels.first else { return nil }
        for i in 1..<channels.count {
            IOReportMergeChannels(chan, channels[i], nil)
        }
        
        let size = CFDictionaryGetCount(chan)
        guard let channel = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, size, chan),
              let chan = channel as? [String: Any], chan["IOReportChannels"] != nil else {
            return nil
        }
        
        return channel
    }
    
    /// The residency change since the previous tick. The first read, or one after a pause, has no
    /// recent baseline, so it measures a short window to show a value at once.
    private func getSamples() -> [IOSample]? {
        var baseline = self.prev
        if let last = baseline, ProcessInfo.processInfo.systemUptime - last.time > max(self.interval ?? 1, 1) * 2 {
            baseline = nil
        }
        if baseline == nil {
            baseline = self.getSample()
            Thread.sleep(forTimeInterval: 0.125)
        }
        guard let baseline, let next = self.getSample() else { return nil }
        self.prev = next
        guard let delta = IOReportCreateSamplesDelta(baseline.samples, next.samples, nil)?.takeRetainedValue() else { return nil }
        return self.collectIOSamples(data: delta)
    }
    
    private func getSample() -> (samples: CFDictionary, time: TimeInterval)? {
        guard let sample = IOReportCreateSamples(self.subscription, self.channels, nil)?.takeRetainedValue() else {
            return nil
        }
        return (sample, ProcessInfo.processInfo.systemUptime)
    }
    
    private func collectIOSamples(data: CFDictionary) -> [IOSample] {
        guard let dict = data as? [String: Any],
              let channelsList = dict["IOReportChannels"] as? NSArray else {
            return []
        }
        let items = channelsList as CFArray
        let itemSize = CFArrayGetCount(items)
        
        var samples = [IOSample]()
        
        for index in 0..<itemSize {
            let dict = CFArrayGetValueAtIndex(items, index)
            let item = unsafeBitCast(dict, to: CFDictionary.self)
            
            let group = IOReportChannelGetGroup(item)?.takeUnretainedValue() ?? ("" as CFString)
            let subGroup = IOReportChannelGetSubGroup(item)?.takeUnretainedValue() ?? ("" as CFString)
            let channel = IOReportChannelGetChannelName(item)?.takeUnretainedValue() ?? ("" as CFString)
            let unit = IOReportChannelGetUnitLabel(item)?.takeUnretainedValue() ?? ("" as CFString)
            
            samples.append(IOSample(group: group as String, subGroup: subGroup as String, channel: channel as String, unit: unit as String, delta: item))
        }
        
        return samples
    }
}

/// Average power in watts over the reporting interval.
public struct ComputePowerSample: Sendable {
    public let gpu: Double?
    public let efficiency: Double?
    public let performance: Double?
    public let superCores: Double?
    public let cpuPowerIsEstimated: Bool
}

/// Samples the GPU and CPU power domains. Create and read from a single queue.
public final class ComputePowerReader {
    private enum Domain: Hashable {
        case gpu, efficiency, performance, superCores
    }

    private enum Measurement {
        case energy(joulesPerTick: Double)
        case powerHistogram

        func watts(from sample: CFDictionary, elapsed: TimeInterval) -> Double? {
            switch self {
            case .energy(let joulesPerTick):
                let ticks = IOReportSimpleGetIntegerValue(sample, 0)
                guard ticks >= 0 else { return nil }
                return Double(ticks) * joulesPerTick / elapsed
            case .powerHistogram:
                let count = IOReportStateGetCount(sample)
                guard count > 1 else { return nil }
                var events = 0.0
                var weightedWatts = 0.0
                // Use the PMP watt bins as documented in macmon's power fallback.
                // https://github.com/vladkens/macmon/blob/main/src/fallback.rs
                for index in 0..<count {
                    let residency = IOReportStateGetResidency(sample, index)
                    guard residency >= 0,
                          let name = IOReportStateGetNameForIndex(sample, index)?.takeUnretainedValue() as String?,
                          name.hasSuffix("W"),
                          let watts = Double(name.dropLast().trimmingCharacters(in: .whitespaces)),
                          watts.isFinite, watts >= 0 else { return nil }
                    events += Double(residency)
                    // The lowest bin includes the idle state.
                    if index > 0 {
                        weightedWatts += watts * Double(residency)
                    }
                }
                return events > 0 ? weightedWatts / events : 0
            }
        }
    }

    private struct ChannelID: Hashable {
        let group: String
        let name: String

        init?(_ channel: CFDictionary) {
            guard let group = IOReportChannelGetGroup(channel)?.takeUnretainedValue() as String?,
                  let name = IOReportChannelGetChannelName(channel)?.takeUnretainedValue() as String? else { return nil }
            self.group = group
            self.name = name
        }
    }

    private struct Channel {
        let domain: Domain
        let measurement: Measurement
    }

    private static let channelKey = "IOReportChannels" as CFString

    private let channels: CFMutableDictionary
    private let subscription: IOReportSubscriptionRef
    private let measurements: [ChannelID: Channel]
    private let cpuPowerIsEstimated: Bool
    private var previous: (sample: CFDictionary, time: TimeInterval)?

    public init?() {
        #if arch(arm64)
        let platform = SystemKit.shared.device.platform
        let cpu = SystemKit.shared.device.info.cpu
        let hasSuperCores = cpu?.sCores.map { $0 > 0 } ?? (platform?.isNewerThanOrEqual(.m5) ?? false)
        // macOS 27's named CPU energy registers can stall for unentitled apps.
        let usePowerHistograms = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27

        let selected = NSMutableArray()
        var measurements: [ChannelID: Channel] = [:]
        guard let energy = IOReportCopyChannelsInGroup("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
        for item in Self.items(in: energy) {
            guard let id = ChannelID(item), IOReportChannelGetFormat(item) == 1,
                  let unit = IOReportChannelGetUnitLabel(item)?.takeUnretainedValue() as String?,
                  let joulesPerTick = Self.joulesPerTick(unit) else { continue }
            let domain = id.name == "GPU Energy" ? Domain.gpu :
                (usePowerHistograms ? nil : Self.energyDomain(id.name, hasSuperCores: hasSuperCores))
            guard let domain else { continue }
            selected.add(item)
            measurements[id] = Channel(domain: domain, measurement: .energy(joulesPerTick: joulesPerTick))
        }

        if usePowerHistograms {
            // A single-die machine can publish PMP or PMP0. Ultra hardware can publish one group per die.
            for group in ["PMP", "PMP0", "PMP1"] {
                guard let report = IOReportCopyChannelsInGroup(group as CFString, "Energy" as CFString, 0, 0, 0)?.takeRetainedValue() else { continue }
                var foundCluster = false
                for item in Self.items(in: report) {
                    guard let id = ChannelID(item), IOReportChannelGetFormat(item) == 2,
                          let domain = Self.histogramDomain(id.name, hasSuperCores: hasSuperCores,
                                                            hasSharedHighPowerCluster: platform == .m6) else { continue }
                    selected.add(item)
                    measurements[id] = Channel(domain: domain, measurement: .powerHistogram)
                    foundCluster = true
                }
                if foundCluster && group == "PMP" { break }
            }
        }

        let domains = Set(measurements.values.map(\.domain))
        guard domains.contains(.gpu), domains.count > 1,
              let channels = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, energy) else { return nil }
        CFDictionarySetValue(channels, Unmanaged.passUnretained(Self.channelKey).toOpaque(), Unmanaged.passUnretained(selected).toOpaque())
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = IOReportCreateSubscription(nil, channels, &subscribed, 0, nil) else {
            subscribed?.release()
            return nil
        }
        let activeChannels = subscribed?.takeRetainedValue() ?? channels
        let activeIDs = Set(Self.items(in: activeChannels).compactMap(ChannelID.init))
        let activeMeasurements = measurements.filter { activeIDs.contains($0.key) }
        let activeDomains = Set(activeMeasurements.values.map(\.domain))
        guard activeDomains.contains(.gpu), activeDomains.count > 1 else {
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(subscription)).release()
            return nil
        }
        self.subscription = subscription
        self.channels = activeChannels
        self.measurements = activeMeasurements
        self.cpuPowerIsEstimated = usePowerHistograms
        #else
        return nil
        #endif
    }

    deinit {
        Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(self.subscription)).release()
    }

    /// The first read, and the first after a pause, establishes the energy baseline.
    public func read() -> ComputePowerSample? {
        guard let current = IOReportCreateSamples(self.subscription, self.channels, nil)?.takeRetainedValue() else {
            self.previous = nil
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        let previous = self.previous
        self.previous = (current, now)
        // Across a pause, the delta would be the average over the whole gap, not the current power.
        guard let previous, now > previous.time, now - previous.time <= 3,
              let delta = IOReportCreateSamplesDelta(previous.sample, current, nil)?.takeRetainedValue() else { return nil }

        var watts: [Domain: Double] = [:]
        let channels = Self.items(in: delta)
        var readChannels: Set<ChannelID> = []
        for item in channels {
            guard let id = ChannelID(item), let channel = self.measurements[id],
                  let value = channel.measurement.watts(from: item, elapsed: now - previous.time) else { continue }
            readChannels.insert(id)
            watts[channel.domain, default: 0] += value
        }
        // Leave a domain unavailable if a cluster on that domain could not be sampled.
        for (id, channel) in self.measurements where !readChannels.contains(id) {
            watts.removeValue(forKey: channel.domain)
        }
        guard !watts.isEmpty else { return nil }
        return ComputePowerSample(gpu: watts[.gpu], efficiency: watts[.efficiency],
                                  performance: watts[.performance], superCores: watts[.superCores],
                                  cpuPowerIsEstimated: self.cpuPowerIsEstimated)
    }

    private static func items(in report: CFDictionary) -> [CFDictionary] {
        guard let list = CFDictionaryGetValue(report, Unmanaged.passUnretained(Self.channelKey).toOpaque()) else { return [] }
        let array = Unmanaged<CFArray>.fromOpaque(list).takeUnretainedValue()
        return (0..<CFArrayGetCount(array)).compactMap {
            CFArrayGetValueAtIndex(array, $0).map { Unmanaged<CFDictionary>.fromOpaque($0).takeUnretainedValue() }
        }
    }

    private static func joulesPerTick(_ unit: String) -> Double? {
        switch unit.trimmingCharacters(in: .whitespaces).lowercased() {
        case "j": return 1
        case "mj": return 1e-3
        case "uj", "µj", "μj": return 1e-6
        case "nj": return 1e-9
        case "pj": return 1e-12
        default: return nil
        }
    }

    private static func energyDomain(_ name: String, hasSuperCores: Bool) -> Domain? {
        let cluster = name.replacingOccurrences(of: "^DIE_[0-9]+_", with: "", options: .regularExpression)
        if cluster == "ECPU" || cluster.range(of: "^EACC[0-9]*_CPU$", options: .regularExpression) != nil {
            return .efficiency
        }
        if cluster == "PCPU" || cluster.range(of: "^PACC[0-9]*_CPU$", options: .regularExpression) != nil {
            return hasSuperCores ? .superCores : .performance
        }
        if hasSuperCores, cluster.range(of: "^MCPU[0-9]*$", options: .regularExpression) != nil {
            return .performance
        }
        return nil
    }

    private static func histogramDomain(_ name: String, hasSuperCores: Bool, hasSharedHighPowerCluster: Bool) -> Domain? {
        let cluster = name.hasSuffix(" SRAM") ? name.dropLast(5) : name[...]
        guard cluster.dropFirst(4).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        switch cluster.prefix(4) {
        case "EACC": return .efficiency
        case "MACC": return .performance
        // In the base M6 a PACC cluster mixes Performance and Super cores.
        case "PACC" where !hasSharedHighPowerCluster: return hasSuperCores ? .superCores : .performance
        default: return nil
        }
    }
}

public class LimitReader: Reader<CPU_Limit> {
    private var limits: CPU_Limit = CPU_Limit()
    
    public override func read() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["-g", "therm"]
        
        let outputPipe = Pipe()
        defer {
            outputPipe.fileHandleForReading.closeFile()
        }
        task.standardOutput = outputPipe
        
        do {
            try task.run()
        } catch let err {
            error("error read pmset: \(err.localizedDescription)", log: self.log)
            return
        }
        
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        guard let str = String(data: outputData, encoding: .utf8) else { return }
        var lines = str.split(separator: "\n")
        guard lines.count > 3 else { return }
        lines.removeFirst(3)
        
        lines.forEach { (line: Substring) in
            guard let value = Int(line.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) else {
                return
            }
            if line.contains("Scheduler") {
                self.limits.scheduler = value
            } else if line.contains("CPUs") {
                self.limits.cpus = value
            } else if line.contains("Speed") {
                self.limits.speed = value
            }
        }
        
        self.callback(self.limits)
    }
}

public class AverageLoadReader: Reader<CPU_AverageLoad> {
    private var load: CPU_AverageLoad = CPU_AverageLoad()
    
    public override func setup() {
        // Shown in the popup and the settings preview; Stats Remote adds demand when it publishes.
        self.popup = true
        self.preview = true
        self.setInterval(15)
    }
    
    public override func read() {
        // The kernel's load averages, without spawning `uptime` and parsing its output.
        var values = [Double](repeating: 0, count: 3)
        guard getloadavg(&values, 3) == 3 else { return }
        
        // two decimals, as `uptime` reports them
        values = values.map { ($0 * 100).rounded() / 100 }
        self.load.load1 = values[0]
        self.load.load5 = values[1]
        self.load.load15 = values[2]
        
        self.callback(self.load)
    }
}
