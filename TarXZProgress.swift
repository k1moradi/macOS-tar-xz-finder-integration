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

    private func progressImage(fraction: Double?) -> NSImage {
        let image = NSImage(size: NSSize(width: 35, height: 15), flipped: false) { bounds in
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
            if let item = item { NSStatusBar.system.removeStatusItem(item) }
            NSApp.terminate(nil)
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        guard elapsed >= 1 else { return }
        if item == nil {
            let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem.button?.imagePosition = .imageLeft
            let menu = NSMenu()
            menu.autoenablesItems = false
            for _ in 0..<6 {
                let line = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                line.isEnabled = false
                menu.addItem(line)
            }
            statusItem.menu = menu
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
        let lines = ["\(operation): \(archiveName)", status,
                     "\(estimated ? "Compressed input" : "Transferred"): \(bytesText(bytes))" + (total.map { " / \(estimated ? "~" : "")\(bytesText($0))" } ?? ""),
                     "Speed: \(bytesText(rate))/s", "Elapsed: \(duration(elapsed))", "Estimated remaining: \(eta)"]
        for (index, line) in lines.enumerated() { item?.menu?.item(at: index)?.title = line }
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
