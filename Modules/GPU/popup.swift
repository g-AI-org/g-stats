//
//  popup.swift
//  GPU
//
//  Created by Serhiy Mytrovtsiy on 17/08/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class Popup: PopupWrapper {
    private let dashboardHeight: CGFloat = 90
    private var chartHeight: CGFloat { (self.history.isShown ? 90 : 0) + Constants.Popup.separatorHeight }
    private let detailsHeight: CGFloat = (22*6) + Constants.Popup.separatorHeight

    public private(set) lazy var history = HistoryRecording(module: self.title, key: "usage")
    override var historyRecordings: [HistoryRecording] { [self.history] }
    private var chartContainer: NSView? = nil
    private var chartSection: NSStackView? = nil
    /// When the Compute menu bar chart last supplied a utilization sample for the history.
    private var externalSampleAt: TimeInterval = -.infinity
    
    private let loadCache = PopupCache<GPU_Info>()
    private let processesCache = PopupCache<[TopProcess]>()
    private var processes: ProcessesView? = nil
    private var processesView: NSView? = nil
    
    private var numberOfProcesses: Int {
        #if arch(arm64)
        Store.shared.int(key: "\(self.title)_processes", defaultValue: 8)
        #else
        0
        #endif
    }
    private var processesHeight: CGFloat {
        (22*CGFloat(self.numberOfProcesses)) + (self.numberOfProcesses == 0 ? 0 : Constants.Popup.separatorHeight + 22)
    }
    
    private var usageCircle: PieChartView? = nil
    private var aneCircle: PieChartView? = nil
    private var memoryCircle: PieChartView? = nil
    
    private var historyChart: GPUUsageHistoryView?
    private var stockChart: LineChartView?
    private var activeHistoryStyle: Bool?
    private var lineChartHistory: Int = 180
    private var lineChartScale: Scale = .none
    private var lineChartFixedScale: Double = 1
    private var memoryLimit: Double = 0
    
    private var utilizationField: NSTextField? = nil
    private var renderUtilizationField: NSTextField? = nil
    private var tilerUtilizationField: NSTextField? = nil
    private var aneField: NSTextField? = nil
    private var memoryField: NSTextField? = nil
    private var fpsField: NSTextField? = nil
    
    public init(_ module: ModuleType) {
        super.init(module, frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))
        
        self.orientation = .vertical
        self.distribution = .fill
        self.spacing = 0
        
        self.addArrangedSubview(self.initDashboard())
        self.addArrangedSubview(self.initChart())
        self.addArrangedSubview(self.initDetails())
        self.addArrangedSubview(self.initProcesses())
        
        self.recalculateHeight()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func updateLayer() {
        self.historyChart?.needsDisplay = true
        self.stockChart?.display()
    }
    
    public override func appear() {
        self.replay(self.loadCache, render: self.renderLoad)
        self.replay(self.processesCache, render: self.renderProcesses)
    }
    
    public override func disappear() {
        self.processes?.setLock(false)
    }
    
    private func recalculateHeight() {
        let h = self.dashboardHeight + self.chartHeight + self.detailsHeight + self.processesHeight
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
        let render = NSView(frame: NSRect(x: (usageX - 50)/2, y: (view.frame.height - 50)/2 - 3, width: 50, height: 50))
        let tiler = NSView(frame: NSRect(x: (usageX+usageSize) + (usageX - 50)/2, y: 0, width: 50, height: self.dashboardHeight))
        
        self.usageCircle = PieChartView(frame: NSRect(x: 0, y: 0, width: usage.frame.width, height: usage.frame.height), drawValue: true)
        self.usageCircle!.toolTip = localizedString("Utilization")
        usage.addSubview(self.usageCircle!)
        
        self.aneCircle = PieChartView(frame: NSRect(x: 0, y: 0, width: render.frame.width, height: render.frame.height), drawValue: true)
        self.aneCircle!.toolTip = localizedString("ANE utilization")
        render.addSubview(self.aneCircle!)
        
        self.memoryCircle = PieChartView(frame: NSRect(x: 0, y: 0, width: tiler.frame.width, height: tiler.frame.height), drawValue: true)
        self.memoryCircle!.toolTip = localizedString("Memory usage")
        tiler.addSubview(self.memoryCircle!)
        
        view.addSubview(render)
        view.addSubview(usage)
        view.addSubview(tiler)
        
        return view
    }
    
    private func initChart() -> NSView  {
        let view = NSStackView()
        view.orientation = .vertical
        view.spacing = 0
        view.addArrangedSubview(HistoryHeader(title: localizedString("Usage history"), history: self.history) { [weak self] _ in
            self?.historyChanged()
        })
        self.chartSection = view

        let container: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 90))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.heightAnchor.constraint(equalToConstant: 90).isActive = true
        container.widthAnchor.constraint(equalToConstant: self.frame.width).isActive = true
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.lightGray.withAlphaComponent(0.1).cgColor
        container.layer?.cornerRadius = Constants.Popup.radius
        self.chartContainer = container

        let chartFrame = NSRect(x: 1, y: 0, width: self.frame.width - 2, height: container.frame.height)
        let historyChart = GPUUsageHistoryView(frame: chartFrame, duration: TimeInterval(ComputeHistory.seconds))
        historyChart.autoresizingMask = [.width, .height]
        self.historyChart = historyChart
        container.addSubview(historyChart)

        let stockChart = LineChartView(frame: chartFrame, num: self.lineChartHistory, scale: self.lineChartScale,
                                       fixedScale: self.lineChartFixedScale)
        self.stockChart = stockChart
        container.addSubview(stockChart)
        self.refreshHistoryStyle()

        if self.history.isShown {
            view.addArrangedSubview(container)
        }

        return view
    }

    private func historyChanged() {
        guard let section = self.chartSection, let container = self.chartContainer else { return }
        if self.history.isShown {
            if container.superview == nil {
                section.addArrangedSubview(container)
            }
        } else {
            container.removeFromSuperview()
            self.historyChart?.clear()
            self.stockChart?.clear()
        }
        self.recalculateHeight()
    }

    /// Adds a utilization sample from the Compute menu bar chart, which reads the GPU every second
    /// anyway, so the history fills without the GPU reader running while the popup is closed.
    public func recordExternalUtilization(_ utilization: Double, at time: TimeInterval) {
        guard self.history.shouldRecord(visible: self.isShown) else { return }
        self.externalSampleAt = time
        self.historyChart?.record(utilization, at: time)
        self.stockChart?.addValue(utilization)
    }
    
    private func initDetails() -> NSView  {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.detailsHeight))
        view.heightAnchor.constraint(equalToConstant: self.detailsHeight).isActive = true
        let separator = separatorView(localizedString("Details"), origin: NSPoint(x: 0, y: self.detailsHeight-Constants.Popup.separatorHeight), width: self.frame.width)
        let container: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: view.frame.width, height: separator.frame.origin.y))
        container.orientation = .vertical
        container.spacing = 0
        
        self.utilizationField = popupRow(container, title: "\(localizedString("Utilization")):", value: "").1
        self.renderUtilizationField = popupRow(container, title: "\(localizedString("Renderer utilization")):", value: "").1
        self.tilerUtilizationField = popupRow(container, title: "\(localizedString("Tiler utilization")):", value: "").1
        self.aneField = popupRow(container, title: "\(localizedString("ANE utilization")):", value: "").1
        self.memoryField = popupRow(container, title: "\(localizedString("Memory usage")):", value: "").1
        self.fpsField = popupRow(container, title: "\("FPS"):", value: "").1
        
        view.addSubview(separator)
        view.addSubview(container)
        
        return view
    }
    
    private func initProcesses() -> NSView {
        if self.numberOfProcesses == 0 {
            let v = NSView()
            v.heightAnchor.constraint(equalToConstant: 0).isActive = true
            self.processesView = v
            return v
        }
        
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.processesHeight))
        view.heightAnchor.constraint(equalToConstant: self.processesHeight).isActive = true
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
    
    // MARK: - Callback
    
    public func processCallback(_ list: [TopProcess]?) {
        guard let list else { return }
        self.apply(list, to: self.processesCache, render: self.renderProcesses)
    }
    
    private func renderProcesses(_ list: [TopProcess]) {
        guard let view = self.processes else { return }
        
        for i in 0..<view.count {
            if list.indices.contains(i) {
                let process = list[i]
                view.set(i, process, [String(format: "%.1f%%", process.usage)])
            } else {
                view.set(i, nil, [])
            }
        }
    }
    
    public func numberOfProcessesUpdated() {
        if self.processes?.count == self.numberOfProcesses { return }
        
        self.processesView?.removeFromSuperview()
        self.processesView = nil
        self.processes = nil
        self.addArrangedSubview(self.initProcesses())
        self.replay(self.processesCache, render: self.renderProcesses)
        self.recalculateHeight()
    }
    
    public func loadCallback(_ value: GPU_Info) {
        self.apply(value, to: self.loadCache, render: self.renderLoad)
        if let utilization = value.utilization, self.history.shouldRecord(visible: self.isShown) {
            let time = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // The Compute menu bar chart already supplies this history.
                guard time - self.externalSampleAt > 2.5 else { return }
                self.historyChart?.record(utilization, at: time)
                self.stockChart?.addValue(utilization)
            }
        }
    }
    
    private func renderLoad(_ value: GPU_Info) {
        self.refreshHistoryStyle()
        if let utilization = value.utilization {
            self.usageCircle?.toolTip = "\(localizedString("GPU utilization")): \(Int(utilization.rounded(toPlaces: 2) * 100))%"
            self.usageCircle?.setValue(utilization)
            self.usageCircle?.display()
            self.utilizationField?.stringValue = "\(Int(utilization*100))%"
        }
        if let utilization = value.renderUtilization {
            self.renderUtilizationField?.stringValue = "\(Int(utilization*100))%"
        }
        if let utilization = value.tilerUtilization {
            self.tilerUtilizationField?.stringValue = "\(Int(utilization*100))%"
        }
        if let utilization = value.aneUtilization {
            self.aneCircle?.toolTip = "\(localizedString("ANE utilization")): \(Int(utilization.rounded(toPlaces: 2) * 100))%"
            self.aneCircle?.setValue(utilization)
            self.aneCircle?.display()
            self.aneField?.stringValue = "\(Int(utilization*100))%"
        }
        if let v = value.memory {
            let str = Units(bytes: Int64(v)).getReadableMemory(style: .memory)
            self.memoryField?.stringValue = str
            
            if let limit = value.memoryLimit, limit != 0 {
                self.memoryLimit = limit
            } else if v > self.memoryLimit {
                self.memoryLimit = v
            }
            
            if let circle = self.memoryCircle {
                circle.setValue((100*v)/self.memoryLimit)
                circle.toolTip = "\(localizedString("Memory usage")): \(str)%"
                circle.display()
            }
        }
        if let fps = value.fps {
            self.fpsField?.stringValue = "\(Int(fps.rounded()))"
        }
        
        self.historyChart?.needsDisplay = true
        self.stockChart?.display()
    }

    private func refreshHistoryStyle() {
        let useStockChart = Store.shared.bool(key: "GPU_popup_stockCharts", defaultValue: false)
        guard self.activeHistoryStyle != useStockChart else { return }
        self.activeHistoryStyle = useStockChart
        self.historyChart?.isHidden = useStockChart
        self.stockChart?.isHidden = !useStockChart
        self.historyChart?.clearHover()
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
        
        return view
    }
}

private final class GPUUsageHistoryView: NSView {
    private var graph: Streamgraph
    private var cursor: CGPoint?
    private var historyObserver: NSObjectProtocol?

    init(frame: NSRect, duration: TimeInterval) {
        self.graph = Streamgraph(duration: duration)
        super.init(frame: frame)
        self.setAccessibilityLabel(localizedString("GPU utilization history"))
        self.historyObserver = NotificationCenter.default.addObserver(
            forName: .computeHistoryChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.setDuration(TimeInterval(ComputeHistory.seconds))
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let historyObserver = self.historyObserver {
            NotificationCenter.default.removeObserver(historyObserver)
        }
    }

    func record(_ utilization: Double, at time: TimeInterval) {
        guard utilization.isFinite else { return }
        self.graph.record([min(1, max(0, utilization))], at: time)
        self.needsDisplay = true
    }

    func setDuration(_ duration: TimeInterval) {
        self.graph.setDuration(duration)
        self.needsDisplay = true
    }

    func clear() {
        self.graph.clear()
        self.needsDisplay = true
    }

    override func updateTrackingAreas() {
        self.trackingAreas.forEach { self.removeTrackingArea($0) }
        self.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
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
        let plot = self.bounds.insetBy(dx: Constants.Popup.spacing, dy: Constants.Popup.spacing)
        self.graph.draw(in: plot, colors: [.controlAccentColor], maximum: max(0.1, self.graph.peak * 1.1),
                        cursor: self.cursor, tooltip: { _, age, utilization in
            let title = localizedString("GPU")
            let detail = String(format: "T-%02d: %04.1f%%", locale: Locale.current, Int(age.rounded()), utilization * 100)
            return (title, detail)
        })
    }
}
