//
//  popup.swift
//  CPU
//
//  Created by Serhiy Mytrovtsiy on 15/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class Popup: PopupWrapper {
    private let dashboardHeight: CGFloat = 90
    private let chartHeight: CGFloat = 120 + Constants.Popup.separatorHeight + Constants.Popup.spacing*2
    private var detailsHeight: CGFloat {
        get {
            var count: CGFloat = isARM ? 4 : 6
            if SystemKit.shared.device.info.cpu?.eCores != nil {
                count += 1
            }
            if SystemKit.shared.device.info.cpu?.sCores != nil {
                count += 1
            }
            if SystemKit.shared.device.info.cpu?.pCores != nil {
                count += 1
            }
            return (22*count) + Constants.Popup.separatorHeight
        }
    }
    private let averageHeight: CGFloat = (22*3) + Constants.Popup.separatorHeight
    private var frequencyHeight: CGFloat {
        get {
            var count: CGFloat = 1
            if SystemKit.shared.device.info.cpu?.eCores != nil {
                count += 1
            }
            if SystemKit.shared.device.info.cpu?.sCores != nil {
                count += 1
            }
            if SystemKit.shared.device.info.cpu?.pCores != nil {
                count += 1
            }
            return (22*count) + Constants.Popup.separatorHeight
        }
    }
    private let processHeight: CGFloat = 22
    
    private var systemField: NSTextField? = nil
    private var userField: NSTextField? = nil
    private var idleField: NSTextField? = nil
    private var shedulerLimitField: NSTextField? = nil
    private var speedLimitField: NSTextField? = nil
    private var eCoresField: NSTextField? = nil
    private var pCoresField: NSTextField? = nil
    private var sCoresField: NSTextField? = nil
    private var uptimeField: NSTextField? = nil
    private var average1Field: NSTextField? = nil
    private var average5Field: NSTextField? = nil
    private var average15Field: NSTextField? = nil
    private var coresFreqField: NSTextField? = nil
    private var eCoresFreqField: NSTextField? = nil
    private var pCoresFreqField: NSTextField? = nil
    private var sCoresFreqField: NSTextField? = nil
    private var eCoresFreqColorView: NSView? = nil
    private var pCoresFreqColorView: NSView? = nil
    private var sCoresFreqColorView: NSView? = nil
    
    private var systemColorView: NSView? = nil
    private var userColorView: NSView? = nil
    private var idleColorView: NSView? = nil
    private var eCoresColorView: NSView? = nil
    private var pCoresColorView: NSView? = nil
    private var sCoresColorView: NSView? = nil
    
    private var usageHistory: CPUUsageHistoryView?
    private var usageHistoryBox: NSView?
    private var stockCharts: NSStackView?
    private var stockLineChart: LineChartView?
    private var historyInput: NSStackView?
    private var historyMetric: ComputeMetric { isARM ? .cpuHistory : .usage }
    var needsPowerHistory: Bool { self.historyMetric == .power }
    private var showStockCharts: Bool {
        get { Store.shared.bool(key: "CPU_popup_stockCharts", defaultValue: false) }
        set { Store.shared.set(key: "CPU_popup_stockCharts", value: newValue) }
    }
    private var columnChart: ColumnChartView? = nil
    private var circle: PieChartView? = nil
    private var temperatureCircle: PieChartView? = nil
    private var frequencyCircle: PieChartView? = nil
    private var initializedProcesses: Bool = false
    
    private let loadCache = PopupCache<CPU_Load>()
    private let temperatureCache = PopupCache<Double>()
    private let frequencyCache = PopupCache<CPU_Frequency>()
    private let limitCache = PopupCache<CPU_Limit>()
    private let averageCache = PopupCache<CPU_AverageLoad>()
    
    private var processes: ProcessesView? = nil
    private var maxFreq: Double = 0
    
    private var systemColorState: SColor = .secondRed
    private var systemColor: NSColor { self.systemColorState.additional as? NSColor ?? NSColor.systemRed }
    private var userColorState: SColor = .secondBlue
    private var userColor: NSColor { self.userColorState.additional as? NSColor ?? NSColor.systemBlue }
    private var idleColorState: SColor = .lightGray
    private var idleColor: NSColor { self.idleColorState.additional as? NSColor ?? NSColor.lightGray }
    private var eCoresColorState: SColor = .teal
    private var eCoresColor: NSColor { self.eCoresColorState.additional as? NSColor ?? NSColor.systemTeal }
    private var pCoresColorState: SColor = .indigo
    private var pCoresColor: NSColor { self.pCoresColorState.additional as? NSColor ?? NSColor.systemBlue }
    private var sCoresColorState: SColor = .orange
    private var sCoresColor: NSColor { self.sCoresColorState.additional as? NSColor ?? NSColor.systemOrange }
    
    private var processesView: NSView? = nil
    
    private var numberOfProcesses: Int {
        Store.shared.int(key: "\(self.title)_processes", defaultValue: 8)
    }
    private var processesHeight: CGFloat {
        (self.processHeight*CGFloat(self.numberOfProcesses)) + (self.numberOfProcesses == 0 ? 0 : Constants.Popup.separatorHeight + 22)
    }
    private var uptimeValue: String {
        let form = DateComponentsFormatter()
        form.maximumUnitCount = 2
        form.unitsStyle = .full
        form.allowedUnits = [.day, .hour, .minute]
        var value = localizedString("Unknown")
        if let bootDate = SystemKit.shared.device.bootDate {
            if let duration = form.string(from: bootDate, to: Date()) {
                value = duration
            }
        }
        return value
    }
    
    public init(_ module: ModuleType) {
        super.init(module, frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))
        
        self.spacing = 0
        self.orientation = .vertical
        
        self.systemColorState = SColor.fromString(Store.shared.string(key: "\(self.title)_systemColor", defaultValue: self.systemColorState.key))
        self.userColorState = SColor.fromString(Store.shared.string(key: "\(self.title)_userColor", defaultValue: self.userColorState.key))
        self.idleColorState = SColor.fromString(Store.shared.string(key: "\(self.title)_idleColor", defaultValue: self.idleColorState.key))
        self.eCoresColorState = SColor.fromString(Store.shared.string(key: "\(self.title)_eCoresColor", defaultValue: self.eCoresColorState.key))
        self.pCoresColorState = SColor.fromString(Store.shared.string(key: "\(self.title)_pCoresColor", defaultValue: self.pCoresColorState.key))
        self.sCoresColorState = SColor.fromString(Store.shared.string(key: "\(self.title)_sCoresColor", defaultValue: self.sCoresColorState.key))
        
        self.addArrangedSubview(self.initDashboard())
        self.addArrangedSubview(self.initChart())
        self.addArrangedSubview(self.initDetails())
        self.addArrangedSubview(self.initAverage())
        self.addArrangedSubview(self.initProcesses())
        
        self.recalculateHeight()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func updateLayer() {
        self.usageHistory?.needsDisplay = true
    }
    
    public override func appear() {
        self.uptimeField?.stringValue = self.uptimeValue
        self.replay(self.loadCache, render: self.renderLoad)
        self.replay(self.temperatureCache, render: self.renderTemperature)
        self.replay(self.frequencyCache, render: self.renderFrequency)
        self.replay(self.limitCache, render: self.renderLimit)
        self.replay(self.averageCache, render: self.renderAverage)
    }
    
    public override func disappear() {
        self.processes?.setLock(false)
        self.usageHistory?.clearHover()
    }
    
    private func recalculateHeight() {
        var h: CGFloat = 0
        self.arrangedSubviews.forEach { v in
            if let v = v as? NSStackView {
                h += v.arrangedSubviews.map({ $0.bounds.height + v.spacing }).reduce(0, +)
            } else {
                h += v.bounds.height
            }
        }
        if self.frame.size.height != h {
            self.setFrameSize(NSSize(width: self.frame.width, height: h))
            self.sizeCallback?(self.frame.size)
        }
    }
    
    private func initDashboard() -> NSView {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.dashboardHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        
        let usageSize = self.dashboardHeight-20
        let usageX = (view.frame.width - usageSize)/2
        
        let usage = NSView(frame: NSRect(x: usageX, y: (view.frame.height - usageSize)/2, width: usageSize, height: usageSize))
        let temperature = NSView(frame: NSRect(x: (usageX - 50)/2, y: (view.frame.height - 50)/2 - 3, width: 50, height: 50))
        let frequency = NSView(frame: NSRect(x: (usageX+usageSize) + (usageX - 50)/2, y: 0, width: 50, height: self.dashboardHeight))
        
        self.circle = PieChartView(frame: NSRect(x: 0, y: 0, width: usage.frame.width, height: usage.frame.height), segments: [], drawValue: true)
        self.circle!.toolTip = localizedString("CPU usage")
        usage.addSubview(self.circle!)
        
        self.temperatureCircle = PieChartView(frame: NSRect(x: 0, y: 0, width: temperature.frame.width, height: temperature.frame.height))
        self.temperatureCircle!.toolTip = localizedString("CPU temperature")
        (self.temperatureCircle! as NSView).isHidden = true
        temperature.addSubview(self.temperatureCircle!)
        
        self.frequencyCircle = PieChartView(frame: NSRect(x: 0, y: 0, width: frequency.frame.width, height: frequency.frame.height))
        self.frequencyCircle!.toolTip = localizedString("CPU frequency")
        (self.frequencyCircle! as NSView).isHidden = true
        frequency.addSubview(self.frequencyCircle!)
        
        view.addSubview(temperature)
        view.addSubview(usage)
        view.addSubview(frequency)
        
        return view
    }
    
    private func initChart() -> NSView {
        let view: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.chartHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        view.orientation = .vertical
        view.spacing = Constants.Popup.spacing
        
        let secondsField = NSTextField(string: "\(ComputeHistory.seconds)")
        secondsField.controlSize = .small
        secondsField.font = .systemFont(ofSize: 11)
        secondsField.alignment = .right
        secondsField.target = self
        secondsField.action = #selector(self.changeHistoryDuration(_:))
        secondsField.cell?.sendsActionOnEndEditing = true
        secondsField.widthAnchor.constraint(equalToConstant: 42).isActive = true
        secondsField.setAccessibilityLabel(localizedString("History duration in seconds"))
        secondsField.toolTip = localizedString("Set both Compute streamgraphs’ time window in seconds (1–600).")

        let units = NSTextField(labelWithString: localizedString("s"))
        units.font = .systemFont(ofSize: 11)
        units.textColor = .secondaryLabelColor
        let historyInput = NSStackView(views: [secondsField, units])
        historyInput.alignment = .centerY
        historyInput.spacing = 3
        self.historyInput = historyInput

        let separator = separatorView(localizedString("History"), width: self.frame.width, leadingAccessory: historyInput)
        view.addArrangedSubview(separator)

        let chartArea = NSView(frame: NSRect(
            x: 0, y: 0, width: self.frame.width,
            height: self.chartHeight - Constants.Popup.separatorHeight - Constants.Popup.spacing
        ))
        chartArea.heightAnchor.constraint(equalToConstant: chartArea.frame.height).isActive = true

        let historyBox = self.chartBox(height: chartArea.bounds.height)
        let history = CPUUsageHistoryView(frame: historyBox.bounds, duration: TimeInterval(ComputeHistory.seconds))
        history.autoresizingMask = [.width, .height]
        historyBox.addSubview(history)
        self.usageHistoryBox = historyBox
        self.usageHistory = history
        history.setMetric(self.historyMetric)
        NotificationCenter.default.addObserver(self, selector: #selector(self.refreshHistoryMetric),
                                               name: .computeModeChanged, object: nil)
        chartArea.addSubview(historyBox)

        let stock = NSStackView(frame: chartArea.bounds)
        stock.orientation = .vertical
        stock.spacing = Constants.Popup.spacing
        let lineBox = self.chartBox(height: 70)
        let oldDuration = Store.shared.int(key: "CPU_lineChartHistory", defaultValue: 180)
        let scale = Scale.fromString(Store.shared.string(key: "CPU_lineChartScale", defaultValue: Scale.none.key))
        let fixedScale = Double(Store.shared.int(key: "CPU_lineChartFixedScale", defaultValue: 100)) / 100
        let colorKey = Store.shared.string(key: "CPU_chartColor", defaultValue: SColor.systemAccent.key)
        let line = LineChartView(frame: lineBox.bounds.insetBy(dx: 1, dy: 0), num: oldDuration,
                                 color: SColor.fromString(colorKey).additional as? NSColor ?? .controlAccentColor,
                                 scale: scale, fixedScale: fixedScale)
        self.stockLineChart = line
        lineBox.addSubview(line)
        stock.addArrangedSubview(lineBox)

        if let cores = SystemKit.shared.device.info.cpu?.logicalCores {
            let barBox = self.chartBox(height: 50)
            let chart = ColumnChartView(frame: barBox.bounds.insetBy(dx: Constants.Popup.spacing, dy: Constants.Popup.spacing), num: Int(cores))
            self.columnChart = chart
            barBox.addSubview(chart)
            stock.addArrangedSubview(barBox)
        }
        self.stockCharts = stock
        chartArea.addSubview(stock)
        view.addArrangedSubview(chartArea)
        self.refreshHistoryStyle()

        return view
    }
    
    private func chartBox(height: CGFloat) -> NSView {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: height))
        box.heightAnchor.constraint(equalToConstant: height).isActive = true
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.lightGray.withAlphaComponent(0.1).cgColor
        box.layer?.cornerRadius = Constants.Popup.radius
        return box
    }

    private func refreshHistoryStyle() {
        let stock = self.showStockCharts && self.historyMetric == .usage
        self.usageHistoryBox?.isHidden = stock
        self.stockCharts?.isHidden = !stock
        self.historyInput?.isHidden = stock
        if stock {
            self.usageHistory?.clearHover()
            self.replay(self.loadCache, render: self.renderLoad)
        }
    }

    private func initDetails() -> NSView {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.detailsHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        let separator = separatorView(localizedString("Details"), origin: NSPoint(
            x: 0,
            y: self.detailsHeight-Constants.Popup.separatorHeight
        ), width: self.frame.width)
        let container: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: view.frame.width, height: separator.frame.origin.y))
        container.orientation = .vertical
        container.spacing = 0
        
        (self.systemColorView, _, self.systemField) = popupWithColorRow(container, color: self.systemColor, title: "\(localizedString("System")):", value: "")
        (self.userColorView, _, self.userField) = popupWithColorRow(container, color: self.userColor, title: "\(localizedString("User")):", value: "")
        (self.idleColorView, _, self.idleField) = popupWithColorRow(container, color: self.idleColor.withAlphaComponent(0.5), title: "\(localizedString("Idle")):", value: "")
        
        if !isARM {
            self.shedulerLimitField = popupRow(container, title: "\(localizedString("Scheduler limit")):", value: "").1
            self.speedLimitField = popupRow(container, title: "\(localizedString("Speed limit")):", value: "").1
        }
        
        if SystemKit.shared.device.info.cpu?.eCores != nil {
            (self.eCoresColorView, _, self.eCoresField) = popupWithColorRow(container, color: self.eCoresColor, title: "\(localizedString("Efficiency cores")):", value: "")
        }
        if SystemKit.shared.device.info.cpu?.pCores != nil {
            (self.pCoresColorView, _, self.pCoresField) = popupWithColorRow(container, color: self.pCoresColor, title: "\(localizedString("Performance cores")):", value: "")
        }
        if SystemKit.shared.device.info.cpu?.sCores != nil {
            (self.sCoresColorView, _, self.sCoresField) = popupWithColorRow(container, color: self.sCoresColor, title: "\(localizedString("Super cores")):", value: "")
        }
        
        self.uptimeField = popupRow(container, title: "\(localizedString("Uptime")):", value: self.uptimeValue).1
        self.uptimeField?.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        
        view.addSubview(separator)
        view.addSubview(container)
        
        return view
    }
    
    private func initAverage() -> NSView {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.averageHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        let separator = separatorView(localizedString("Average load"), origin: NSPoint(x: 0, y: self.averageHeight-Constants.Popup.separatorHeight), width: self.frame.width)
        let container: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: view.frame.width, height: separator.frame.origin.y))
        container.orientation = .vertical
        container.spacing = 0
        
        self.average1Field = popupRow(container, title: "\(localizedString("1 minute")):", value: "").1
        self.average5Field = popupRow(container, title: "\(localizedString("5 minutes")):", value: "").1
        self.average15Field = popupRow(container, title: "\(localizedString("15 minutes")):", value: "").1
        
        view.addSubview(separator)
        view.addSubview(container)
        
        return view
    }
    
    private func initFrequency() -> NSView {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.frequencyHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        let separator = separatorView(localizedString("Frequency"), origin: NSPoint(x: 0, y: self.frequencyHeight-Constants.Popup.separatorHeight), width: self.frame.width)
        let container: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: view.frame.width, height: separator.frame.origin.y))
        container.orientation = .vertical
        container.spacing = 0
        
        self.coresFreqField = popupRow(container, title: "\(localizedString("All cores")):", value: "").1
        
        if isARM {
            if SystemKit.shared.device.info.cpu?.eCores != nil {
                (self.eCoresFreqColorView, _, self.eCoresFreqField) = popupWithColorRow(container, color: self.eCoresColor, title: "\(localizedString("Efficiency cores")):", value: "")
            }
            if SystemKit.shared.device.info.cpu?.pCores != nil {
                (self.pCoresFreqColorView, _, self.pCoresFreqField) = popupWithColorRow(container, color: self.pCoresColor, title: "\(localizedString("Performance cores")):", value: "")
            }
            if SystemKit.shared.device.info.cpu?.sCores != nil {
                (self.sCoresFreqColorView, _, self.sCoresFreqField) = popupWithColorRow(container, color: self.sCoresColor, title: "\(localizedString("Super cores")):", value: "")
            }
        }
        
        view.addSubview(separator)
        view.addSubview(container)
        
        return view
    }
    
    private func initProcesses() -> NSView {
        if self.numberOfProcesses == 0 {
            let v = NSView()
            self.processesView = v
            return v
        }
        
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.processesHeight))
        let separator = separatorView(localizedString("Top processes"), origin: NSPoint(x: 0, y: self.processesHeight-Constants.Popup.separatorHeight), width: self.frame.width)
        let container: ProcessesView = ProcessesView(
            frame: NSRect(x: 0, y: 0, width: self.frame.width, height: separator.frame.origin.y),
            values: [(localizedString("Usage"), nil)],
            n: self.numberOfProcesses
        )
        self.processes = container
        
        view.addSubview(separator)
        view.addSubview(container)
        
        self.processesView = view
        return view
    }
    
    public func loadCallback(_ value: CPU_Load) {
        self.apply(value, to: self.loadCache, render: self.renderLoad)
        self.stockLineChart?.addValue(value.totalUsage)
        let time = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let count = value.usagePerCore.count
            let types = self.coreTypes(count: count)
            self.usageHistory?.record(value.usagePerCore, at: time, colors: self.coreColors(types), types: types)
        }
    }
    
    private func renderLoad(_ value: CPU_Load) {
        self.systemField?.stringValue = "\(Int(value.systemLoad.rounded(toPlaces: 2) * 100))%"
        self.userField?.stringValue = "\(Int(value.userLoad.rounded(toPlaces: 2) * 100))%"
        self.idleField?.stringValue = "\(Int(value.idleLoad.rounded(toPlaces: 2) * 100))%"
        
        self.circle?.toolTip = "\(localizedString("CPU usage")): \(Int(value.totalUsage.rounded(toPlaces: 2) * 100))%"
        self.circle?.setValue(value.totalUsage)
        self.circle?.setSegments([
            ColorValue(value.systemLoad, color: self.systemColor),
            ColorValue(value.userLoad, color: self.userColor)
        ])
        self.circle?.setNonActiveSegmentColor(self.idleColor)
        self.circle?.display()
        
        if let field = self.eCoresField, let usage = value.usageECores {
            field.stringValue = "\(Int(usage * 100))%"
        }
        if let field = self.pCoresField, let usage = value.usagePCores {
            field.stringValue = "\(Int(usage * 100))%"
        }
        if let field = self.sCoresField, let usage = value.usageSCores {
            field.stringValue = "\(Int(usage * 100))%"
        }
        
        if self.showStockCharts {
            let usagePerCore = zip(value.usagePerCore, self.coreColors(self.coreTypes(count: value.usagePerCore.count)))
                .map { ColorValue($0.0, color: $0.1) }
            self.columnChart?.setValues(usagePerCore)
            self.columnChart?.display()
            self.stockLineChart?.display()
        }
        
        self.usageHistory?.needsDisplay = true
    }
    
    private func coreTypes(count: Int) -> [coreType] {
        let cores = SystemKit.shared.device.info.cpu?.cores ?? []
        return (0..<count).map { index in cores.first { $0.id == index }?.type ?? .unknown }
    }

    private func coreColors(_ types: [coreType]) -> [NSColor] {
        types.map { type in
            switch type {
            case .efficiency: return self.eCoresColor
            case .performance: return self.pCoresColor
            case .super: return self.sCoresColor
            case .unknown: return .systemBlue
            }
        }
    }

    public func temperatureCallback(_ value: Double?) {
        guard let value else { return }
        self.apply(value, to: self.temperatureCache, render: self.renderTemperature)
    }
    
    private func renderTemperature(_ value: Double) {
        if let view = self.temperatureCircle, (view as NSView).isHidden {
            view.isHidden = false
        }
        
        self.temperatureCircle?.toolTip = "\(localizedString("CPU temperature")): \(temperature(value))"
        self.temperatureCircle?.setValue(value/100)
        self.temperatureCircle?.setText(temperature(value))
        self.temperatureCircle?.display()
    }
    
    public func frequencyCallback(_ value: CPU_Frequency?) {
        guard let value else { return }
        self.apply(value, to: self.frequencyCache, render: self.renderFrequency)
    }
    
    private func renderFrequency(_ value: CPU_Frequency) {
        if !self.frequencyCache.initialized {
            self.insertArrangedSubview(self.initFrequency(), at: 4)
            self.recalculateHeight()
        }
        if let view = self.frequencyCircle, (view as NSView).isHidden {
            view.isHidden = false
        }
        
        if let v = value.value {
            if v > self.maxFreq {
                self.maxFreq = v
            }
            
            self.coresFreqField?.stringValue = "\(Int(v)) MHz"
            if let circle = self.frequencyCircle {
                circle.setValue((100*v)/self.maxFreq)
                circle.setText("\((v/1000).rounded(toPlaces: 2))")
                circle.toolTip = "\(localizedString("CPU frequency")): \(Int(v)) MHz - \(((100*v)/self.maxFreq).rounded(toPlaces: 2))%"
                circle.display()
            }
        }
        
        if let v = value.eCore {
            self.eCoresFreqField?.stringValue = "\(Int(v)) MHz"
        }
        if let v = value.pCore {
            self.pCoresFreqField?.stringValue = "\(Int(v)) MHz"
        }
        if let v = value.sCore {
            self.sCoresFreqField?.stringValue = "\(Int(v)) MHz"
        }
    }
    
    public func processCallback(_ list: [TopProcess]?) {
        guard let list else { return }
        
        DispatchQueue.main.async(execute: {
            if !(self.window?.isVisible ?? false) && self.initializedProcesses {
                return
            }
            let list = list.map { $0 }
            if list.count != self.processes?.count { self.processes?.clear() }
            
            for i in 0..<list.count {
                let process = list[i]
                self.processes?.set(i, process, ["\(process.usage)%"])
            }
            
            self.initializedProcesses = true
        })
    }
    
    public func numberOfProcessesUpdated() {
        if self.processes?.count == self.numberOfProcesses { return }
        
        DispatchQueue.main.async(execute: {
            self.processesView?.removeFromSuperview()
            self.processesView = nil
            self.processes = nil
            self.addArrangedSubview(self.initProcesses())
            self.initializedProcesses = false
            self.recalculateHeight()
        })
    }
    
    public func limitCallback(_ value: CPU_Limit?) {
        guard let value else { return }
        self.apply(value, to: self.limitCache, render: self.renderLimit)
    }
    
    private func renderLimit(_ value: CPU_Limit) {
        self.shedulerLimitField?.stringValue = "\(value.scheduler)%"
        self.speedLimitField?.stringValue = "\(value.speed)%"
    }
    
    public func averageCallback(_ value: CPU_AverageLoad?) {
        guard let value else { return }
        self.apply(value, to: self.averageCache, render: self.renderAverage)
    }
    
    private func renderAverage(_ value: CPU_AverageLoad) {
        self.average1Field?.stringValue = "\(value.load1)"
        self.average5Field?.stringValue = "\(value.load5)"
        self.average15Field?.stringValue = "\(value.load15)"
    }
    
    // MARK: - Settings
    
    public override func settings() -> NSView? {
        let view = SettingsContainerView()
        
        view.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Keyboard shortcut"), component: KeyboardShartcutView(
                callback: self.setKeyboardShortcut,
                value: self.keyboardShortcut
            ))
        ]))
        
        view.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("System color"), component: colorSelectView(
                action: #selector(self.toggleSystemColor),
                items: SColor.allColors,
                selected: self.systemColorState.key
            )),
            PreferencesRow(localizedString("User color"), component: colorSelectView(
                action: #selector(self.toggleUserColor),
                items: SColor.allColors,
                selected: self.userColorState.key
            )),
            PreferencesRow(localizedString("Idle color"), component: colorSelectView(
                action: #selector(self.toggleIdleColor),
                items: SColor.allColors,
                selected: self.idleColorState.key
            ))
        ]))
        
        view.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Efficiency cores color"), component: colorSelectView(
                action: #selector(self.toggleECoresColor),
                items: SColor.allColors,
                selected: self.eCoresColorState.key
            )),
            PreferencesRow(localizedString("Performance cores color"), component: colorSelectView(
                action: #selector(self.togglePCoresColor),
                items: SColor.allColors,
                selected: self.pCoresColorState.key
            )),
            PreferencesRow(localizedString("Super cores color"), component: colorSelectView(
                action: #selector(self.toggleSCoresColor),
                items: SColor.allColors,
                selected: self.sCoresColorState.key
            ))
        ]))
        
        view.addArrangedSubview(PreferencesSection([
            PreferencesRow(
                localizedString("Use stock CPU charts"),
                localizedString("Shows the original usage line chart and per-core bars."),
                component: switchView(action: #selector(self.toggleStockCharts(_:)), state: self.showStockCharts)
            )
        ]))

        return view
    }
    
    @objc private func toggleSystemColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.systemColorState = SColor.fromString(key, defaultValue: self.systemColorState)
        Store.shared.set(key: "\(self.title)_systemColor", value: self.systemColorState.key)
        self.systemColorView?.layer?.backgroundColor = (self.systemColorState.additional as? NSColor)?.cgColor
    }
    @objc private func toggleUserColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.userColorState = SColor.fromString(key, defaultValue: self.userColorState)
        Store.shared.set(key: "\(self.title)_userColor", value: self.userColorState.key)
        self.userColorView?.layer?.backgroundColor = (self.userColorState.additional as? NSColor)?.cgColor
    }
    @objc private func toggleIdleColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.idleColorState = SColor.fromString(key, defaultValue: self.idleColorState)
        Store.shared.set(key: "\(self.title)_idleColor", value: self.idleColorState.key)
        self.idleColorView?.layer?.backgroundColor = (self.idleColorState.additional as? NSColor)?.cgColor
    }
    @objc private func toggleECoresColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.eCoresColorState = SColor.fromString(key, defaultValue: self.eCoresColorState)
        Store.shared.set(key: "\(self.title)_eCoresColor", value: self.eCoresColorState.key)
        if let color = (self.eCoresColorState.additional as? NSColor) {
            self.eCoresColorView?.layer?.backgroundColor = color.cgColor
            self.eCoresFreqColorView?.layer?.backgroundColor = color.cgColor
        }
    }
    @objc private func togglePCoresColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.pCoresColorState = SColor.fromString(key, defaultValue: self.pCoresColorState)
        Store.shared.set(key: "\(self.title)_pCoresColor", value: self.pCoresColorState.key)
        if let color = (self.pCoresColorState.additional as? NSColor) {
            self.pCoresColorView?.layer?.backgroundColor = color.cgColor
            self.pCoresFreqColorView?.layer?.backgroundColor = color.cgColor
        }
    }
    @objc private func toggleSCoresColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        self.sCoresColorState = SColor.fromString(key, defaultValue: self.sCoresColorState)
        Store.shared.set(key: "\(self.title)_sCoresColor", value: self.sCoresColorState.key)
        if let color = (self.sCoresColorState.additional as? NSColor) {
            self.sCoresColorView?.layer?.backgroundColor = color.cgColor
            self.sCoresFreqColorView?.layer?.backgroundColor = color.cgColor
        }
    }
    @objc private func toggleStockCharts(_ sender: NSControl) {
        self.showStockCharts = controlState(sender)
        self.refreshHistoryStyle()
        NotificationCenter.default.post(name: .computeModeChanged, object: nil)
    }

    @objc private func refreshHistoryMetric() {
        self.usageHistory?.setMetric(self.historyMetric)
        self.refreshHistoryStyle()
    }

    func recordPowerHistory(_ sample: ComputePowerSample?, at time: TimeInterval,
                            utilization: [ComputePowerBand: Double]) {
        self.usageHistory?.recordPower(sample, at: time, utilization: utilization)
    }

    @objc private func changeHistoryDuration(_ sender: NSTextField) {
        let input = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let duration = Int(input), ComputeHistory.range.contains(duration) {
            ComputeHistory.seconds = duration
            self.usageHistory?.setDuration(TimeInterval(duration))
        } else {
            NSSound.beep()
        }
        sender.stringValue = "\(ComputeHistory.seconds)"
    }
}

private final class CPUUsageHistoryView: NSView {
    private var graph: Streamgraph
    private var powerGraph: Streamgraph
    private var powerColors: [NSColor] = []
    private var powerIsEstimated = false
    private var metric: ComputeMetric = .usage
    private var colors: [NSColor] = []
    private var coreTypes: [coreType] = []
    private var coreLabels: [String] = []
    private var cursor: CGPoint?

    init(frame: NSRect, duration: TimeInterval) {
        self.graph = Streamgraph(duration: duration)
        self.powerGraph = Streamgraph(duration: duration)
        super.init(frame: frame)
        self.setAccessibilityLabel(localizedString("Per-core CPU usage history"))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func record(_ usage: [Double], at time: TimeInterval, colors: [NSColor], types: [coreType]) {
        guard !usage.isEmpty else { return }
        self.setCoreTypes(types)
        self.colors = colors
        self.graph.record(usage.map { $0.isFinite ? min(1, max(0, $0)) : nil }, at: time)
        if self.window?.isVisible == true {
            self.needsDisplay = true
        }
    }

    func setDuration(_ duration: TimeInterval) {
        self.graph.setDuration(duration)
        self.powerGraph.setDuration(duration)
        self.needsDisplay = true
    }

    func recordPower(_ sample: ComputePowerSample?, at time: TimeInterval, utilization: [ComputePowerBand: Double]) {
        let bands = ComputePowerBand.cpuBands
        self.powerGraph.record(bands.map { $0.watts(in: sample) }, at: time, colorValues: bands.map { utilization[$0] })
        self.powerColors = bands.map { $0.color.additional as? NSColor ?? .controlAccentColor }
        if let sample { self.powerIsEstimated = sample.cpuPowerIsEstimated }
        if self.metric == .power && self.window?.isVisible == true { self.needsDisplay = true }
    }

    func setMetric(_ metric: ComputeMetric) {
        guard metric != self.metric else { return }
        self.metric = metric
        self.setAccessibilityLabel(localizedString(metric == .power ? "CPU power history by core type" : "Per-core CPU usage history"))
        self.clearHover()
    }

    private func setCoreTypes(_ types: [coreType]) {
        guard self.coreTypes != types else { return }
        self.graph.clear()
        self.coreTypes = types
        var counts: [coreType: Int] = [:]
        self.coreLabels = types.map { type in
            counts[type, default: 0] += 1
            let letter: String
            switch type {
            case .efficiency: letter = "E"
            case .performance: letter = "P"
            case .super: letter = "S"
            case .unknown: letter = "C"
            }
            return "\(localizedString("CPU")) \(letter)\(counts[type, default: 0])"
        }
    }

    override func updateTrackingAreas() {
        self.trackingAreas.forEach { self.removeTrackingArea($0) }
        self.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self, userInfo: nil
        ))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        self.mouseMoved(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        self.clearHover()
    }

    func clearHover() {
        self.cursor = nil
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = self.bounds.insetBy(dx: Constants.Popup.spacing, dy: Constants.Popup.spacing)
        let plot = NSRect(
            x: inset.minX,
            y: inset.minY,
            width: inset.width,
            height: max(1, inset.height - 14)
        )
        let isPower = self.metric == .power
        let graph = isPower ? self.powerGraph : self.graph
        let colors = isPower ? self.powerColors : self.colors
        if isPower && !graph.latest.contains(where: { $0 != nil }) {
            let label = localizedString("CPU power data unavailable") as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor
            ]
            let size = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: plot.midX - size.width / 2, y: plot.midY - size.height / 2), withAttributes: attributes)
            return
        }
        graph.draw(in: plot, colors: colors, maximum: max(0.5, graph.peak * 1.1),
                        separatesBands: true, cursor: self.cursor,
                        valueColor: { _, usage, baseColor in Streamgraph.utilizationColor(usage, basedOn: baseColor) },
                        tooltip: { band, age, value in
            let time = String(format: "T-%02d", Int(age.rounded()))
            if isPower {
                let watts = String(format: "%.2f", locale: Locale.current, value)
                let prefix = self.powerIsEstimated ? "≈" : ""
                return (ComputePowerBand.cpuBands[band].label, "\(time): \(prefix)\(watts) W")
            }
            let percent = String(format: "%.1f%%", locale: Locale.current, value * 100)
            return (self.coreLabels[band], "\(time): \(percent)")
        })

        self.drawUsageLegend(in: inset, baseColor: colors.first ?? .controlAccentColor)
    }

    private func drawUsageLegend(in area: NSRect, baseColor: NSColor) {
        let font = NSFont.systemFont(ofSize: 9)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let usage = localizedString("Usage") as NSString
        let zero = "0%" as NSString
        let full = "100%" as NSString
        let usageSize = usage.size(withAttributes: attributes)
        let zeroSize = zero.size(withAttributes: attributes)
        let fullSize = full.size(withAttributes: attributes)
        let swatchWidth: CGFloat = 36
        let gap: CGFloat = 4
        let totalWidth = usageSize.width + gap + zeroSize.width + gap + swatchWidth + gap + fullSize.width
        var x = area.maxX - totalWidth
        let textY = area.maxY - font.ascender - 1

        usage.draw(at: CGPoint(x: x, y: textY), withAttributes: attributes)
        x += usageSize.width + gap
        zero.draw(at: CGPoint(x: x, y: textY), withAttributes: attributes)
        x += zeroSize.width + gap

        let swatch = NSBezierPath(roundedRect: NSRect(x: x, y: textY + 2, width: swatchWidth, height: 6), xRadius: 2, yRadius: 2)
        if let gradient = NSGradient(colors: [Streamgraph.utilizationColor(0, basedOn: baseColor), baseColor]) {
            gradient.draw(in: swatch, angle: 0)
        }
        NSColor.separatorColor.setStroke()
        swatch.lineWidth = 0.5
        swatch.stroke()
        x += swatchWidth + gap
        full.draw(at: CGPoint(x: x, y: textY), withAttributes: attributes)
    }

}
