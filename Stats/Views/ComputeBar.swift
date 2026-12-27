//
//  ComputeBar.swift
//  Stats
//

import Cocoa
import CPU
import GPU
import Kit

enum ComputeGraphStyle: String, CaseIterable, KeyValue_p {
    case streamgraph, barGraph

    var key: String { self.rawValue }
    var value: String { self == .streamgraph ? "Streamgraph" : "Bar graph" }

    static var current: ComputeGraphStyle {
        get {
            let key = Store.shared.string(key: "Compute_graphStyle", defaultValue: Self.streamgraph.rawValue)
            return Self(rawValue: key) ?? .streamgraph
        }
        set { Store.shared.set(key: "Compute_graphStyle", value: newValue.rawValue) }
    }
}

extension ComputeMetric {
    static var menuBar: ComputeMetric {
        get { Self(rawValue: Store.shared.string(key: "Compute_menuBarMetric", defaultValue: Self.power.key)) ?? .power }
        set { Store.shared.set(key: "Compute_menuBarMetric", value: newValue.key) }
    }
}

final class ComputeBar: NSObject {
    static let shared = ComputeBar()

    private static let chartWidth: CGFloat = 62

    private let samplingQueue = DispatchQueue(label: "org.g-ai.g-stats.compute-power", qos: .utility)
    private var samplingID: UUID?
    private var sampling: TickClock.Subscription?
    private var lastCombinedReading: TimeInterval?
    /// The latest values, for the tooltip, which is built only when it is about to be shown.
    private var latest: (values: [Double?], utilization: [Double?], estimated: Bool)?

    private var item: NSStatusItem?
    private weak var popupControls: ComputePopupControls?
    private let chart = ComputeChartView(frame: .zero)
    private var installed = false
    private var menuEnabled: Bool { Store.shared.bool(key: "Compute_state", defaultValue: true) }

    func install() {
        guard !self.installed else { return }
        self.installed = true

        Module.computeContent = { name in
            modules.first { $0.name == name }?.popupContent
        }
        PopupWindow.makeComputeControls = { [weak self] onResize in
            let controls = ComputePopupControls(onResize: onResize)
            self?.popupControls = controls
            return controls
        }
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(self.modeChanged), name: .computeModeChanged, object: nil)
        notifications.addObserver(self, selector: #selector(self.colorsChanged), name: .computeColorsChanged, object: nil)
        notifications.addObserver(self, selector: #selector(self.historyChanged), name: .computeHistoryChanged, object: nil)
        notifications.addObserver(self, selector: #selector(self.modeChanged), name: .toggleModule, object: nil)
        notifications.addObserver(self, selector: #selector(self.modeChanged), name: .pause, object: nil)
        notifications.addObserver(self, selector: #selector(self.modeChanged), name: .screenPresenceChanged, object: nil)
        notifications.addObserver(self, selector: #selector(self.popupPage(_:)), name: .computePopupPage, object: nil)
        notifications.addObserver(self, selector: #selector(self.popupClosed), name: .computePopupClosed, object: nil)
        self.chart.reloadColors()
        self.historyChanged()
        self.apply()
    }

    func remove() {
        NotificationCenter.default.removeObserver(self)
        Module.computeContent = nil
        PopupWindow.makeComputeControls = nil
        self.installed = false
        self.stopSampling()
    }

    @objc private func popupPage(_ notification: Notification) {
        let page = notification.userInfo?["module"] as? String ?? "CPU"
        modules.first { $0.name == "GPU" }?.setPopupExternallyVisible(page == "GPU")
    }

    @objc private func popupClosed() {
        modules.first { $0.name == "GPU" }?.setPopupExternallyVisible(false)
        modules.first { $0.name == "GPU" }?.restorePopupContent()
    }

    @objc private func modeChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.apply()
        }
    }

    @objc private func colorsChanged() {
        self.chart.reloadColors()
    }

    @objc private func historyChanged() {
        self.chart.setHistoryDuration(TimeInterval(ComputeHistory.seconds))
    }

    private func apply() {
        self.chart.setStyle(ComputeGraphStyle.current)
        self.chart.setMetric(.menuBar)
        let paused = Store.shared.bool(key: "pause", defaultValue: false)
        let cpu = modules.lazy.compactMap { $0 as? CPU }.first
        let menuEnabled = self.menuEnabled
        guard isARM, self.installed, !paused, let cpu, cpu.enabled, menuEnabled || cpu.needsPowerHistory else {
            self.stopSampling()
            return
        }
        if !menuEnabled {
            self.lastCombinedReading = nil
            self.chart.clear()
            self.hide()
        }
        if let sampling = self.sampling {
            self.runWhileSeen(sampling)
            return
        }
        guard self.samplingID == nil else { return }

        let id = UUID()
        self.samplingID = id
        self.samplingQueue.async { [weak self] in
            let reader = ComputePowerReader()
            DispatchQueue.main.async {
                guard let self, self.samplingID == id else { return }
                // The shared clock wakes this together with the module readers on whole seconds.
                let sampling = TickClock.shared.subscribe(interval: 1, queue: self.samplingQueue) { [weak self] in
                    let reading = reader?.read()
                    let gpuUtilization = self?.menuEnabled == true ? GPU.integratedUtilization() : nil
                    let time = ProcessInfo.processInfo.systemUptime
                    DispatchQueue.main.async {
                        guard let self, self.samplingID == id else { return }
                        self.update(reading, gpuUtilization: gpuUtilization, at: time)
                    }
                }
                self.sampling = sampling
                self.runWhileSeen(sampling)
                // The first read only sets the energy baseline, so take it now.
                sampling.fireNow()
            }
        }
    }

    /// Samples while someone can see the screen. Otherwise the chart keeps its place in the menu bar
    /// and reads nothing; the first tick after the pause starts a new energy baseline.
    private func runWhileSeen(_ sampling: TickClock.Subscription) {
        guard ScreenPresence.isSeen else {
            sampling.pause()
            // A missing reading after the pause must not count as power readings having stopped.
            self.lastCombinedReading = nil
            return
        }
        sampling.start()
    }

    private func stopSampling() {
        self.samplingID = nil
        self.sampling?.pause()
        self.sampling = nil
        self.lastCombinedReading = nil
        self.latest = nil
        self.chart.clear()
        self.hide()
    }

    private func update(_ reading: ComputePowerSample?, gpuUtilization: Double?, at time: TimeInterval) {
        let bands = ComputePowerBand.allCases
        let values = bands.map { $0.watts(in: reading) }
        let cpu = modules.lazy.compactMap { $0 as? CPU }.first
        let cpuUtilization = cpu?.computeUtilization ?? [:]
        cpu?.recordPowerHistory(reading, at: time, utilization: cpuUtilization)
        guard self.menuEnabled else { return }
        if let gpuUtilization {
            modules.lazy.compactMap { $0 as? GPU }.first?.recordComputeUtilization(gpuUtilization, at: time)
        }
        let utilization = bands.map { $0 == .gpu ? gpuUtilization : cpuUtilization[$0] }
        let estimated = reading?.cpuPowerIsEstimated == true
        self.chart.record(values, utilization: utilization, at: time)
        self.latest = (values, utilization, estimated)
        let hasPower = reading?.gpu != nil && bands.contains { $0 != .gpu && $0.watts(in: reading) != nil }
        let hasUsage = gpuUtilization != nil && !cpuUtilization.isEmpty
        if hasPower || hasUsage {
            self.lastCombinedReading = time
            self.show()
        } else {
            guard let lastCombinedReading = self.lastCombinedReading else { return }
            if time - lastCombinedReading >= 3 {
                self.lastCombinedReading = nil
                self.hide()
                return
            }
        }

        // VoiceOver reads the label at any time, so keep it current only while VoiceOver runs.
        if NSWorkspace.shared.isVoiceOverEnabled {
            self.item?.button?.setAccessibilityLabel(self.chart.tooltip(values, utilization: utilization, cpuPowerIsEstimated: estimated))
        }
    }

    private func show() {
        guard self.item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: ComputeBar.chartWidth)
        item.autosaveName = "Compute"
        if let button = item.button {
            button.image = NSImage()
            button.target = self
            button.action = #selector(self.click)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            self.chart.frame = button.bounds
            self.chart.autoresizingMask = [.width, .height]
            button.addSubview(self.chart)
            button.addToolTip(button.bounds, owner: self, userData: nil)
            button.setAccessibilityLabel(localizedString("Compute power"))
        }
        item.length = ComputeBar.chartWidth
        self.item = item
        Module.computeModeActive = true
        NotificationCenter.default.post(name: .computeVisibilityChanged, object: nil)
    }

    private func hide() {
        guard let item = self.item else { return }
        self.chart.removeFromSuperview()
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
        Module.computeModeActive = false
        NotificationCenter.default.post(name: .computeVisibilityChanged, object: nil)
    }

    @objc private func click() {
        let page = Store.shared.string(key: "Compute_popupPage", defaultValue: "CPU")
        self.openPopup(page: page)
    }

    func openPopup(page: String) {
        guard let window = self.item?.button?.window else { return }
        NotificationCenter.default.post(name: .togglePopup, object: nil, userInfo: [
            "module": "CPU",
            "computePage": page,
            "origin": window.frame.origin,
            "center": window.frame.width / 2
        ])
    }

    #if DEBUG
    var canOpenPopupForHIL: Bool { self.item?.button?.window != nil }

    func hilPopupSnapshot() -> (String, [String]) {
        guard let window = self.popupControls?.window, window.isVisible, let content = window.contentView else { return ("", []) }
        content.layoutSubtreeIfNeeded()
        let visibleBounds = content.convert(content.bounds, to: nil)
        func controls(in view: NSView) -> [String] {
            guard !view.isHidden, view.convert(view.bounds, to: nil).intersects(visibleBounds) else { return [] }
            if let control = view as? NSControl, let label = control.accessibilityLabel() {
                return [label]
            }
            return view.subviews.flatMap(controls(in:))
        }
        return ("Compute popup", controls(in: content))
    }
    #endif
}

extension ComputeBar: NSViewToolTipOwner {
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let latest = self.latest else { return localizedString("Compute power") }
        return self.chart.tooltip(latest.values, utilization: latest.utilization, cpuPowerIsEstimated: latest.estimated)
    }
}

private final class ComputePopupControls: NSStackView {
    private let onResize: () -> Void
    private var colorSettings: PreferencesSection?

    init(onResize: @escaping () -> Void) {
        self.onResize = onResize
        super.init(frame: .zero)
        self.orientation = .vertical
        self.spacing = 4
        self.widthAnchor.constraint(equalToConstant: Constants.Popup.width).isActive = true

        let menuMetric = self.metricControl(.menuBar, action: #selector(self.changeMenuMetric(_:)), label: "Menu bar metric")
        let popupMetric = self.metricControl(.cpuHistory, action: #selector(self.changePopupMetric(_:)), label: "CPU popup history")
        let style = self.selectView(action: #selector(self.changeStyle(_:)), items: ComputeGraphStyle.allCases,
                                    selected: ComputeGraphStyle.current.key)
        style.controlSize = .small
        style.setAccessibilityLabel(localizedString("Menu bar style"))
        style.select(style.itemArray.first { $0.representedObject as? String == ComputeGraphStyle.current.key })
        let colors = NSButton(title: localizedString("Edit…"), target: self, action: #selector(self.toggleColors(_:)))
        colors.controlSize = .small
        colors.setAccessibilityLabel(localizedString("Edit graph colors"))

        self.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Menu bar metric"), component: menuMetric),
            PreferencesRow(localizedString("CPU popup history"), component: popupMetric),
            PreferencesRow(localizedString("Menu bar style"), component: style),
            PreferencesRow(localizedString("Graph colors"), component: colors)
        ]))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func metricControl(_ metric: ComputeMetric, action: Selector, label: String) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: ComputeMetric.allCases.map { localizedString($0.value) },
                                         trackingMode: .selectOne, target: self, action: action)
        control.controlSize = .small
        control.selectedSegment = ComputeMetric.allCases.firstIndex(of: metric) ?? 0
        control.setAccessibilityLabel(localizedString(label))
        return control
    }

    @objc private func changeMenuMetric(_ sender: NSSegmentedControl) {
        guard ComputeMetric.allCases.indices.contains(sender.selectedSegment) else { return }
        ComputeMetric.menuBar = ComputeMetric.allCases[sender.selectedSegment]
        NotificationCenter.default.post(name: .computeModeChanged, object: nil)
    }

    @objc private func changePopupMetric(_ sender: NSSegmentedControl) {
        guard ComputeMetric.allCases.indices.contains(sender.selectedSegment) else { return }
        ComputeMetric.cpuHistory = ComputeMetric.allCases[sender.selectedSegment]
        NotificationCenter.default.post(name: .computeModeChanged, object: nil)
    }

    @objc private func changeStyle(_ sender: NSPopUpButton) {
        guard let key = sender.selectedItem?.representedObject as? String,
              let style = ComputeGraphStyle(rawValue: key) else { return }
        ComputeGraphStyle.current = style
        NotificationCenter.default.post(name: .computeModeChanged, object: nil)
    }

    @objc private func toggleColors(_ sender: NSButton) {
        guard let cpu = modules.first(where: { $0.name == "CPU" }) as? CPU else { return }
        if let colorSettings = self.colorSettings {
            colorSettings.isHidden.toggle()
        } else {
            let section = cpu.computeColorSettings()
            self.addArrangedSubview(section)
            self.colorSettings = section
        }
        sender.title = localizedString(self.colorSettings?.isHidden == false ? "Done" : "Edit…")
        self.onResize()
    }
}

private final class ComputeChartView: NSView {
    private let drawingCache = DrawingCache()
    private var powerGraph = Streamgraph()
    private var usageGraph = Streamgraph()
    private var metric: ComputeMetric = .power
    private var colors: [NSColor] = []
    private var style: ComputeGraphStyle = .streamgraph
    private lazy var bars: BarChart = {
        let view = BarChart(title: "Compute", config: nil)
        view.widthHandler = { [weak self] in self?.needsLayout = true }
        return view
    }()

    private var graph: Streamgraph { self.metric == .power ? self.powerGraph : self.usageGraph }

    private var scaleMaximum: Double {
        max(0.5, self.graph.peak * 1.1)
    }

    func setMetric(_ metric: ComputeMetric) {
        guard metric != self.metric else { return }
        self.metric = metric
        self.redrawChart()
    }

    func setStyle(_ style: ComputeGraphStyle) {
        guard style != self.style else { return }
        self.style = style
        if style == .barGraph {
            self.addSubview(self.bars)
            self.needsLayout = true
        } else {
            self.bars.removeFromSuperview()
        }
        self.redrawChart()
    }

    func reloadColors() {
        self.colors = ComputePowerBand.allCases.map { $0.color.additional as? NSColor ?? .controlAccentColor }
        self.redrawChart()
    }

    func setHistoryDuration(_ duration: TimeInterval) {
        self.powerGraph.setDuration(duration)
        self.usageGraph.setDuration(duration)
        self.redrawChart()
    }

    func record(_ values: [Double?], utilization: [Double?], at time: TimeInterval) {
        self.powerGraph.record(values, at: time, colorValues: utilization)
        self.usageGraph.record(utilization, at: time)
        self.redrawChart()
    }

    func tooltip(_ values: [Double?], utilization: [Double?], cpuPowerIsEstimated: Bool) -> String {
        let labels = ComputePowerBand.allCases.enumerated().reversed().compactMap { index, band -> String? in
            let power = values[index].map { watts in
                let formatted = String(format: "%.2f", locale: Locale.current, watts)
                let approximate = cpuPowerIsEstimated && band != .gpu ? "≈" : ""
                return "\(approximate)\(formatted) W"
            }
            let usage = utilization[index].map {
                NumberFormatter.localizedString(from: NSNumber(value: $0), number: .percent)
            }
            let measurements = (self.metric == .power ? [power, usage] : [usage, power]).compactMap { $0 }
            guard !measurements.isEmpty else { return nil }
            return ([band.label] + measurements).joined(separator: "  ")
        }
        let title = localizedString(self.metric == .power ? "Compute power" : "Compute usage")
        return ([title] + labels).joined(separator: "\n")
    }

    func clear() {
        self.powerGraph.clear()
        self.usageGraph.clear()
        self.redrawChart()
    }

    private func redrawChart() {
        self.drawingCache.invalidate()
        self.needsDisplay = true
        guard self.style == .barGraph else { return }
        let peak = self.scaleMaximum
        let values = zip(self.graph.latest, self.colors).compactMap { value, color -> [ColorValue]? in
            guard let value else { return nil }
            return [ColorValue(value / peak, color: color)]
        }
        self.bars.setValue(values)
    }

    override func layout() {
        super.layout()
        guard self.style == .barGraph else { return }
        self.bars.setFrameOrigin(NSPoint(
            x: (self.bounds.width - self.bars.frame.width) / 2,
            y: (self.bounds.height - self.bars.frame.height) / 2
        ))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard self.style == .streamgraph else { return }
        self.drawingCache.draw(self) {
            self.graph.draw(in: self.bounds.insetBy(dx: 2, dy: 3), colors: self.colors, maximum: self.scaleMaximum,
                            valueOpacity: { _, usage in Streamgraph.utilizationStrength(usage) })
        }
    }
}
