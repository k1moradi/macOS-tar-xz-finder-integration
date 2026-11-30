import AppKit
import Darwin
import Foundation

// One process per workflow job. All UI and file polling run on the main thread.
@MainActor
final class ProgressController: NSObject {
    private let directory: URL
    private let parentProcess: pid_t
    private let operation: String
    private let archiveName: String
    private let estimated: Bool
    private let started = ProcessInfo.processInfo.systemUptime
    private var item: NSStatusItem?
    private var timer: Timer?
    private let popover = NSPopover()
    private let archiveField = NSTextField(labelWithString: "")
    private let statusField = NSTextField(labelWithString: "")
    private let transferredField = NSTextField(labelWithString: "")
    private let percentageField = NSTextField(labelWithString: "")
    private let speedField = NSTextField(labelWithString: "")
    private let elapsedField = NSTextField(labelWithString: "")
    private let remainingField = NSTextField(labelWithString: "")
    private let progressIndicator = NSProgressIndicator()
    private let cancelButton = NSButton()
    // Hold the advisory slot lock until process exit; concurrent jobs must not
    // save different positions under the same status-item autosave name.
    private var slotFileDescriptor: Int32 = -1
    private var cancelError = false
    private var previousBytes: Double = 0
    private var previousTime: Double = 0
    private var previousRate: Double = 0
    private var lastSampleTime: Double = 0
    private let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter
    }()

    init(directory: URL, parentProcess: pid_t, operation: String, archiveName: String) {
        self.directory = directory
        self.parentProcess = parentProcess
        self.operation = operation
        self.archiveName = archiveName
        self.estimated = operation == "Compressing"
        super.init()
    }

    func start() {
        // Keep small jobs invisible, and poll while the menu is being tracked.
        let timer = Timer(timeInterval: 0.5, target: self,
                          selector: #selector(update(_:)), userInfo: nil, repeats: true)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func lastByteCount() -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: directory.appendingPathComponent("bytes")) else { return nil }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            let offset = end > 4096 ? end - 4096 : 0
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: 4096),
                  let contents = String(data: data, encoding: .utf8) else { return nil }
            var lines = contents.components(separatedBy: "\n")
            // Ignore a partial first or last line during a concurrent write.
            if offset > 0 && !lines.isEmpty { lines.removeFirst() }
            if !lines.isEmpty { lines.removeLast() }
            for line in lines.reversed() {
                if let bytes = Double(line.trimmingCharacters(in: .whitespaces)),
                   bytes.isFinite, bytes >= 0 { return bytes }
            }
        } catch { return nil }
        return nil
    }

    private func totalBytes() -> Double? {
        guard let contents = try? String(contentsOf: directory.appendingPathComponent("total"), encoding: .utf8),
              contents.hasSuffix("\n"),
              let total = Double(contents.trimmingCharacters(in: .whitespacesAndNewlines)),
              total.isFinite, total > 0 else { return nil }
        return total
    }

    private func bytesText(_ value: Double) -> String {
        formatter.string(fromByteCount: Int64(min(max(value, 0), Double(Int64.max).nextDown)))
    }

    private func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max).nextDown else { return "—" }
        let wholeSeconds = Int(seconds)
        return String(format: "%02ld:%02ld:%02ld", wholeSeconds / 3600,
                      wholeSeconds / 60 % 60, wholeSeconds % 60)
    }

    private func reserveStatusItemName() -> String? {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TarXZProgress", isDirectory: true)
        for slot in 0..<32 {
            let path = support.appendingPathComponent("status-slot-\(slot).lock").path
            let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            guard descriptor >= 0 else { continue }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                slotFileDescriptor = descriptor
                return "TarXZProgress.slot.\(slot)"
            }
            Darwin.close(descriptor)
        }
        // An unusual filesystem failure or >32 jobs must not prevent progress.
        return nil
    }

    private var cancellationTitle: String {
        if operation == "Compressing" { return "Cancel compression" }
        if operation == "Decompressing" { return "Cancel decompression" }
        return "Cancel test"
    }

    private var decision: String? {
        try? String(contentsOf: directory.appendingPathComponent("decision"), encoding: .utf8)
    }

    private func configurePopover() {
        let panel = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 254))
        let controller = NSViewController()
        controller.view = panel

        // Normal label colors (not disabled menu rows) adapt to light/dark mode.
        func label(_ field: NSTextField, _ frame: NSRect, size: CGFloat = 13,
                   weight: NSFont.Weight = .regular, alignment: NSTextAlignment = .left,
                   digits: Bool = false) {
            field.frame = frame
            field.textColor = .labelColor
            field.font = digits ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                                : .systemFont(ofSize: size, weight: weight)
            field.alignment = alignment
            field.lineBreakMode = .byTruncatingMiddle
            field.maximumNumberOfLines = 1
            panel.addSubview(field)
        }

        let title = NSTextField(labelWithString: operation == "Testing" ? "Progress self-test" : "\(operation) (tar.xz)")
        label(title, NSRect(x: 16, y: 225, width: 308, height: 21), size: 15, weight: .semibold)
        archiveField.stringValue = archiveName
        archiveField.toolTip = archiveName
        label(archiveField, NSRect(x: 16, y: 204, width: 308, height: 18), size: 13, weight: .medium)
        label(statusField, NSRect(x: 16, y: 179, width: 308, height: 18), size: 12)

        progressIndicator.frame = NSRect(x: 16, y: 155, width: 308, height: 16)
        progressIndicator.style = .bar
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 100
        progressIndicator.isIndeterminate = true
        progressIndicator.startAnimation(nil)
        progressIndicator.setAccessibilityLabel("Archive progress")
        panel.addSubview(progressIndicator)

        label(transferredField, NSRect(x: 16, y: 132, width: 235, height: 18), digits: true)
        label(percentageField, NSRect(x: 255, y: 132, width: 69, height: 18),
              weight: .semibold, alignment: .right, digits: true)
        let separator = NSBox(frame: NSRect(x: 16, y: 120, width: 308, height: 1))
        separator.boxType = .separator
        panel.addSubview(separator)

        for (caption, field, y) in [("Processing speed", speedField, 98),
                                    ("Elapsed time", elapsedField, 76),
                                    ("Estimated remaining", remainingField, 54)] {
            label(NSTextField(labelWithString: caption), NSRect(x: 16, y: CGFloat(y), width: 164, height: 18))
            label(field, NSRect(x: 180, y: CGFloat(y), width: 144, height: 18),
                  weight: .medium, alignment: .right, digits: true)
        }
        cancelButton.frame = NSRect(x: 16, y: 12, width: 308, height: 32)
        cancelButton.setButtonType(.momentaryPushIn)
        cancelButton.isBordered = true
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(requestCancellation(_:))
        cancelButton.setAccessibilityLabel(cancellationTitle)
        panel.addSubview(cancelButton)
        setCancelButton(title: cancellationTitle, enabled: true)

        popover.contentViewController = controller
        popover.contentSize = panel.frame.size
        popover.behavior = .transient
    }

    private func setCancelButton(title: String, enabled: Bool) {
        guard cancelButton.title != title || cancelButton.isEnabled != enabled else { return }
        cancelButton.title = title
        cancelButton.isEnabled = enabled
        cancelButton.bezelColor = enabled ? .systemRed : nil
        cancelButton.attributedTitle = NSAttributedString(
            string: title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                        .foregroundColor: enabled ? NSColor.white : NSColor.secondaryLabelColor])
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown { popover.performClose(nil) }
        else { popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY) }
    }

    @objc private func requestCancellation(_ sender: NSButton) {
        // A hard link is an atomic decision: only cancellation or finalization
        // can win, even if the click arrives just as compression completes.
        // Never send signals from this independently launched GUI process.
        do {
            try FileManager.default.linkItem(at: directory.appendingPathComponent("cancel-token"),
                                             to: directory.appendingPathComponent("decision"))
            cancelError = false
        } catch {
            cancelError = decision == nil
        }
        refreshCancelState()
    }

    private func refreshCancelState() {
        if decision == "cancel\n" {
            statusField.stringValue = "Cancelling…"
            setCancelButton(title: "Cancelling…", enabled: false)
        } else if decision == "finish\n" {
            statusField.stringValue = "Finalizing…"
            setCancelButton(title: "Finalizing…", enabled: false)
        } else if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("cancel-token").path) {
            setCancelButton(title: "Cancellation unavailable", enabled: false)
        } else {
            if cancelError { statusField.stringValue = "Could not request cancellation. Try again." }
            setCancelButton(title: cancellationTitle, enabled: true)
        }
    }

    private func progressImage(fraction: Double?) -> NSImage {
        let image = NSImage(size: NSSize(width: 24, height: 15), flipped: false) { bounds in
            let track = bounds.insetBy(dx: 0.5, dy: 4)
            let outline = NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3)
            NSColor.black.setStroke()
            outline.lineWidth = 1
            outline.stroke()
            let interior = track.insetBy(dx: 2, dy: 2)
            let fill: NSRect
            if let fraction = fraction {
                fill = NSRect(x: interior.minX, y: interior.minY,
                              width: interior.width * CGFloat(fraction), height: interior.height)
            } else {
                let phase = ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 2) / 2
                let width = interior.width / 3
                fill = NSRect(x: interior.minX + (interior.width - width) * CGFloat(phase),
                              y: interior.minY, width: width, height: interior.height)
            }
            NSColor.black.setFill()
            if fill.width > 0 { NSBezierPath(roundedRect: fill, xRadius: 1, yRadius: 1).fill() }
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func update(_ sender: Timer) {
        // Launch Services owns the app process; the workflow is not its Unix parent.
        // The private job directory is the lifetime token; also check the workflow PID.
        guard (kill(parentProcess, 0) == 0 || errno == EPERM), FileManager.default.fileExists(atPath: directory.path) else {
            sender.invalidate()
            timer = nil
            popover.close()
            // Let AppKit remove the item on process exit, retaining its saved
            // position. The slot lock stays held until the OS closes our files.
            NSApp.terminate(nil)
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        guard elapsed >= 1 else { return }
        if item == nil {
            let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let name = reserveStatusItemName() { statusItem.autosaveName = name }
            statusItem.isVisible = true
            statusItem.button?.imagePosition = .imageLeft
            statusItem.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            statusItem.button?.target = self
            statusItem.button?.action = #selector(togglePopover(_:))
            configurePopover()
            item = statusItem
            // Acknowledge actual status-item creation, not merely launch acceptance.
            try? Data("ready\n".utf8).write(to: directory.appendingPathComponent("ready"), options: .atomic)
        }
        let sample = lastByteCount()
        let bytes = max(previousBytes, sample ?? previousBytes)
        if bytes > previousBytes {
            let interval = elapsed - previousTime
            if interval > 0 { previousRate = (bytes - previousBytes) / interval }
            previousTime = elapsed
            previousBytes = bytes
            lastSampleTime = elapsed
        }
        let rate = elapsed - lastSampleTime > 3 ? 0 : previousRate
        let total = totalBytes()
        // An invalidated estimate must not pin the indicator at 99%.
        // XZ's human-readable samples are rounded, so allow a small tolerance.
        let estimateExceeded = estimated && (total.map { bytes > $0 + max(1048576, $0 * 0.001) } ?? false)
        let fraction = (estimateExceeded || sample == nil && previousBytes == 0) ? nil : total.map { min(bytes / $0, 0.99) }
        let label = fraction.map { "\(estimated ? "~" : "")\(Int($0 * 100))%" } ?? "…"
        let button = item?.button
        button?.image = progressImage(fraction: fraction)
        button?.title = label
        button?.toolTip = "\(operation): \(archiveName) — \(label)"
        button?.setAccessibilityLabel("\(operation) \(archiveName), \(label)")
        let reachedTotal = total.map { bytes >= $0 } ?? false
        let eta = total.flatMap { rate > 0 && bytes < $0 ? duration(($0 - bytes) / rate) : nil } ?? "—"
        let status = estimateExceeded ? "Processing… (size estimate exceeded)" : (reachedTotal ? "Still processing / finalizing…" : (sample == nil ? "Preparing / waiting for data…" : "Processing…"))
        statusField.stringValue = status
        transferredField.stringValue = bytesText(bytes) + (total.map { " / \(estimated ? "~" : "")\(bytesText($0))" } ?? "")
        percentageField.stringValue = label
        speedField.stringValue = "\(bytesText(rate))/s"
        elapsedField.stringValue = duration(elapsed)
        remainingField.stringValue = eta
        if let fraction = fraction {
            if progressIndicator.isIndeterminate {
                progressIndicator.stopAnimation(nil)
                progressIndicator.isIndeterminate = false
            }
            progressIndicator.doubleValue = fraction * 100
        } else if !progressIndicator.isIndeterminate {
            progressIndicator.isIndeterminate = true
            progressIndicator.startAnimation(nil)
        }
        refreshCancelState()
    }
}

@main
struct TarXZProgress {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        guard let jobIndex = arguments.firstIndex(of: "--job"),
              arguments.count == jobIndex + 5,
              let parent = pid_t(arguments[jobIndex + 2]), parent > 1 else { return }
        let directory = URL(fileURLWithPath: arguments[jobIndex + 1], isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = ProgressController(directory: directory, parentProcess: parent,
                                            operation: arguments[jobIndex + 3], archiveName: arguments[jobIndex + 4])
        controller.start()
        withExtendedLifetime(controller) { app.run() }
    }
}
