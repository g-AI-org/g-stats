import Cocoa

/// Native Storage page backed by the Rust System Manager JSON helper.
/// The helper owns disk records and every planned GPT value shown here.
final class SystemManagerStorageView: NSView {
    private enum TargetMode: String { case simulator, local }

    static let shared = SystemManagerStorageView(frame: .zero)

    private let targetSelector = NSSegmentedControl(labels: ["Simulator", "This Mac"], trackingMode: .selectOne, target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh inventory", target: nil, action: nil)
    private let previewButton = NSButton(title: "Preview sample GPT plan", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let output = NSTextView(frame: .zero)
    private var targetMode: TargetMode = .simulator
    private var snapshotRevision: String?
    private var requestGeneration = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.buildView()
        self.inspectInventory()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildView() {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        root.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            root.topAnchor.constraint(equalTo: self.topAnchor),
            root.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])

        let title = NSTextField(labelWithString: "Storage")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let subtitle = NSTextField(wrappingLabelWithString: "Disk inventory and GPT previews come from one Rust planner. Simulator mode uses an in-memory three-disk fixture.")
        subtitle.textColor = .secondaryLabelColor

        self.targetSelector.selectedSegment = 0
        self.targetSelector.target = self
        self.targetSelector.action = #selector(self.targetChanged(_:))
        self.refreshButton.target = self
        self.refreshButton.action = #selector(self.refreshClicked(_:))
        self.previewButton.target = self
        self.previewButton.action = #selector(self.previewClicked(_:))

        let controls = NSStackView(views: [self.targetSelector, self.refreshButton, self.previewButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 8

        self.statusLabel.textColor = .secondaryLabelColor
        self.statusLabel.font = .systemFont(ofSize: 12)
        self.output.isEditable = false
        self.output.isSelectable = true
        self.output.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        self.output.textContainerInset = NSSize(width: 12, height: 12)
        self.output.backgroundColor = .textBackgroundColor
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = self.output
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true

        root.addArrangedSubview(title)
        root.addArrangedSubview(subtitle)
        root.addArrangedSubview(controls)
        root.addArrangedSubview(self.statusLabel)
        root.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -48).isActive = true
        self.previewButton.isEnabled = false
    }

    @objc private func targetChanged(_ sender: NSSegmentedControl) {
        self.targetMode = sender.selectedSegment == 1 ? .local : .simulator
        self.snapshotRevision = nil
        self.previewButton.isEnabled = false
        self.inspectInventory()
    }

    @objc private func refreshClicked(_ sender: NSButton) { self.inspectInventory() }

    @objc private func previewClicked(_ sender: NSButton) {
        guard let snapshotRevision = self.snapshotRevision else { return }
        self.send(operation: "storage.preview", revision: snapshotRevision, input: [
            "deviceId": "disk6",
            "sizeBytes": 31_914_983_424,
            "blockSize": 512,
            "filesystem": "ext4",
            "label": "sample",
        ])
    }

    private func inspectInventory() {
        self.send(operation: "storage.inspect", revision: "latest", input: [:])
    }

    private func send(operation: String, revision: String, input: [String: Any]) {
        self.requestGeneration += 1
        let generation = self.requestGeneration
        let requestID = UUID().uuidString.lowercased()
        let identity = self.targetMode == .simulator ? "sim:default" : "host:local"
        let request: [String: Any] = [
            "protocolVersion": 1,
            "requestId": requestID,
            "operation": operation,
            "target": ["mode": self.targetMode.rawValue, "identity": identity, "snapshotRevision": revision],
            "input": input,
        ]
        guard JSONSerialization.isValidJSONObject(request), let requestData = try? JSONSerialization.data(withJSONObject: request) else {
            self.showError("Could not encode the Rust bridge request.")
            return
        }

        self.statusLabel.stringValue = operation == "storage.inspect" ? "Reading storage inventory…" : "Calculating the plan in Rust…"
        self.previewButton.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.runBridge(requestData, expectedRequestID: requestID)
            DispatchQueue.main.async {
                guard let self, generation == self.requestGeneration else { return }
                switch result {
                case let .success(response): self.apply(response, operation: operation)
                case let .failure(error): self.showError(error.localizedDescription)
                }
            }
        }
    }

    private func apply(_ response: [String: Any], operation: String) {
        guard response["protocolVersion"] as? Int == 1 else {
            self.showError("The Rust helper returned an unsupported protocol version.")
            return
        }
        guard response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] else {
            let error = response["error"] as? [String: Any]
            self.showError(error?["message"] as? String ?? "The Rust helper returned an invalid response.")
            return
        }
        if operation == "storage.inspect" {
            guard let target = result["target"] as? [String: Any],
                  target["mode"] as? String == self.targetMode.rawValue,
                  target["identity"] as? String == (self.targetMode == .simulator ? "sim:default" : "host:local"),
                  let revision = target["snapshotRevision"] as? String,
                  let disks = result["disks"] as? [[String: Any]] else {
                self.showError("The Rust helper returned an incomplete storage inventory.")
                return
            }
            self.snapshotRevision = revision
            self.previewButton.isEnabled = true
            let rows = disks.map { disk -> String in
                let model = disk["model"] as? String ?? "Unknown disk"
                let id = disk["id"] as? String ?? "unknown-id"
                let path = disk["devicePath"] as? String ?? "unknown path"
                let bytes = disk["sizeBytes"] as? Int64 ?? Int64(disk["sizeBytes"] as? UInt64 ?? 0)
                let parts = (disk["partitions"] as? [Any])?.count ?? 0
                return "• \(model)\n  \(id) · \(path) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) · \(parts) partition(s)"
            }
            self.output.string = "Target: \(self.targetMode == .simulator ? "Simulator" : "This Mac")\nSnapshot: \(revision)\n\n\(rows.joined(separator: "\n\n"))"
            self.statusLabel.stringValue = "\(disks.count) disk(s) · read-only inventory"
        } else {
            let partition = result["partition"] as? [String: Any] ?? [:]
            let hash = result["planHash"] as? String ?? "missing plan hash"
            let first = partition["firstLba"] as? Int64 ?? Int64(partition["firstLba"] as? UInt64 ?? 0)
            let last = partition["lastLba"] as? Int64 ?? Int64(partition["lastLba"] as? UInt64 ?? 0)
            self.output.string = "Rust storage.preview result\n\nSynthetic disk6 planning fixture; it does not select a device.\nPartition LBAs: \(first)–\(last)\nPlan SHA-256: \(hash)\n\n\(Self.prettyJSON(result))"
            self.statusLabel.stringValue = "Read-only preview. The Rust planner did not open a disk or GPT."
        }
    }

    private func showError(_ message: String) {
        self.snapshotRevision = nil
        self.previewButton.isEnabled = false
        self.statusLabel.stringValue = "Storage request failed"
        self.output.string = message
    }

    private static func runBridge(_ request: Data, expectedRequestID: String) -> Result<[String: Any], Error> {
        do {
            guard request.count <= 1_048_576 else { throw BridgeError.payloadTooLarge }
            let helper = try self.bridgeURL()
            let process = Process()
            process.executableURL = helper
            process.arguments = []
            let stdin = Pipe()
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            stdin.fileHandleForWriting.write(request)
            stdin.fileHandleForWriting.closeFile()
            let responseData = stdout.fileHandleForReading.readDataToEndOfFile()
            let diagnostics = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard responseData.count <= 4 * 1_048_576 else { throw BridgeError.responseTooLarge }
            guard process.terminationStatus == 0 else {
                let detail = String(data: diagnostics, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                throw BridgeError.helperFailed(detail?.isEmpty == false ? detail! : "System Manager bridge exited with status \(process.terminationStatus).")
            }
            guard let response = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else { throw BridgeError.invalidResponse }
            guard response["requestId"] as? String == expectedRequestID else { throw BridgeError.requestMismatch }
            return .success(response)
        } catch { return .failure(error) }
    }

    private static func bridgeURL() throws -> URL {
        if let configured = ProcessInfo.processInfo.environment["SYSTEM_MANAGER_BRIDGE"], !configured.isEmpty {
            let url = URL(fileURLWithPath: configured)
            guard FileManager.default.isExecutableFile(atPath: url.path) else { throw BridgeError.helperMissing(url.path) }
            return url
        }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/system-manager-bridge")
        guard FileManager.default.isExecutableFile(atPath: bundled.path) else { throw BridgeError.helperMissing(bundled.path) }
        return bundled
    }

    private static func prettyJSON(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "" }
        return string
    }

    private enum BridgeError: LocalizedError {
        case helperMissing(String), payloadTooLarge, responseTooLarge, invalidResponse, requestMismatch, helperFailed(String)
        var errorDescription: String? {
            switch self {
            case let .helperMissing(path): return "System Manager Rust bridge is missing or not executable at \(path). Rebuild the macOS app or set SYSTEM_MANAGER_BRIDGE."
            case .payloadTooLarge: return "Bridge request exceeds the 1 MiB limit."
            case .responseTooLarge: return "Bridge response exceeds the 4 MiB limit."
            case .invalidResponse: return "Bridge returned invalid JSON."
            case .requestMismatch: return "Bridge response request ID does not match the request."
            case let .helperFailed(detail): return detail
            }
        }
    }
}
