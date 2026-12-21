import AppKit
import Metal
import PorpoiseCore
import PorpoiseServices
import PorpoiseTestSupport
import QuartzCore
import Testing

@testable import Porpoise

/// Actual key handling and an adjacent Metal presentation marker in the same
/// Core Animation transaction. The marker is a proxy for the browser frame,
/// not a hardware measurement of key-to-pixel latency.
@MainActor @Suite(.serialized, .isolatedSettings) struct InteractionTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PORPOISE_INTERACTION_TIMING"] == "1"))
    func browsingUnderLoad() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        try #require(screen.maximumFramesPerSecond >= 120)
        let scratch = try Scratch("interaction")
        Settings.shared.showGitStatus = false
        Settings.shared.folderSizeMode = .none
        let pane = ViewContainer(url: scratch.url)
        let model = pane.model
        try #require(await eventually { !model.isLoading })
        model.props.mode = .details
        model.props.previews = false
        model.searchResults = (0..<10000).map { row in
            let name = "Field notes \(row).txt"
            return FileItem(url: scratch.url.appendingPathComponent(name), name: name, isDirectory: false)
        }
        let panel = NSPanel(
            contentRect: CGRect(x: screen.visibleFrame.minX + 16, y: screen.visibleFrame.minY + 16, width: 540, height: 300),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        defer { panel.orderOut(nil); panel.close() }
        let container = try #require(panel.contentView)
        container.wantsLayer = true
        pane.frame = container.bounds
        container.addSubview(pane)
        pane.layoutSubtreeIfNeeded()
        let list = pane.list
        list.computeLayout()
        try #require(list.frames.count == 10000)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let marker = CAMetalLayer()
        marker.device = device
        marker.frame = CGRect(x: 0, y: 0, width: 3, height: 3)
        marker.drawableSize = CGSize(width: 6, height: 6)
        marker.presentsWithTransaction = true
        container.layer?.addSublayer(marker)
        let original = NSApp.activationPolicy()
        if original == .prohibited { NSApp.setActivationPolicy(.accessory) }
        defer { if original == .prohibited { NSApp.setActivationPolicy(original) } }
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        try #require(!NSApp.isActive && panel.ignoresMouseEvents && panel.styleMask.contains(.nonactivatingPanel))
        panel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(150))
        // AppKit's occlusion notifications are not delivered by the Swift test runner.
        // Query only this panel, and require the compositor's presented times below.
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(panel.windowNumber)) as? [[String: Any]]
        try #require(info?.first?[kCGWindowIsOnscreen as String] as? Bool == true)
        try #require(!panel.isKeyWindow)
        for rate in [60, 120] {
            let probe = InteractionProbe()
            let link = screen.displayLink(target: probe, selector: #selector(InteractionProbe.tick))
            let hz = Float(min(rate, screen.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            defer { link.invalidate() }
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: true, keyCode: 125))
            let startIndex = rate * 10
            list.select(model.rows[startIndex].item.url)
            probe.sample = { [weak probe] in
                guard let probe, probe.starts.count < 100,
                    let buffer = queue.makeCommandBuffer(), let drawable = marker.nextDrawable()
                else { return }
                let index = probe.starts.count
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let start = CACurrentMediaTime()
                probe.starts.append(start)
                list.keyDown(with: event)
                probe.keys.append(CACurrentMediaTime() - start)
                panel.displayIfNeeded()
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, index.isMultiple(of: 2) ? 0.8 : 0.9, 1)
                buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
                drawable.addPresentedHandler { [weak probe] frame in
                    let presented = frame.presentedTime
                    Task { @MainActor in probe?.times[index] = presented }
                }
                buffer.commit()
                buffer.waitUntilScheduled()
                drawable.present()
                CATransaction.commit()
            }
            link.add(to: .main, forMode: .common)
            for _ in 0..<600 {
                if probe.times.count == 100 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            link.invalidate()
            try #require(probe.starts.count == 100)
            #expect(model.currentURL == model.rows[startIndex + 100].item.url)
            let valid = (10..<100).filter { (probe.times[$0] ?? 0) > probe.starts[$0] }
            let latency = valid.compactMap { i in probe.times[i].map { $0 - probe.starts[i] } }
            let intervals = valid.compactMap { i -> Double? in
                guard let now = probe.times[i], let previous = probe.times[i - 1], previous > 0 else { return nil }
                return now - previous
            }
            func stats(_ samples: [Double]) -> String {
                guard !samples.isEmpty else { return "unavailable" }
                let ms = samples.sorted().map { $0 * 1000 }
                return String(format: "%.2f/%.2f", ms[ms.count / 2], ms[Int(ceil(Double(ms.count) * 0.95)) - 1])
            }
            print(
                "INTERACTION target=\(rate) screenMax=\(screen.maximumFramesPerSecond) presented=\(valid.count)/90 p50/p95_ms keys=\(stats(Array(probe.keys.dropFirst(10)))) marker=\(stats(latency)) interval=\(stats(intervals))"
            )
            try #require(valid.count >= 89 && intervals.count >= 87)
            #expect(!NSApp.isActive && !panel.isKeyWindow)
            let budget = 1.0 / Double(rate)
            let dropped = 90 - valid.count
            let late = dropped + intervals.filter { $0 > budget * 1.5 }.count
            print(
                "M3 presentation target=\(rate) late=\(late) intervals=\(intervals.count) overBudget=\(dropped + intervals.filter { $0 > budget }.count) dropped=\(dropped)"
            )
            #expect(intervals.allSatisfy { $0.isFinite && $0 > 0 })
            #expect(abs(intervals.sorted()[intervals.count / 2] - budget) < budget * 0.20)
            let period95 = intervals.sorted()[Int(ceil(Double(intervals.count) * 0.95)) - 1]
            #expect(period95 <= budget * 1.5)
            #expect(late <= 9)
            let keys = Array(probe.keys.dropFirst(10))
            #expect(keys.count == 90 && keys.allSatisfy { $0.isFinite && $0 > 0 })
            #expect(keys.sorted()[Int(ceil(Double(keys.count) * 0.95)) - 1] < budget)
            #expect(latency.allSatisfy { $0.isFinite && $0 > 0 })
            #expect(latency.sorted()[Int(ceil(Double(latency.count) * 0.95)) - 1] < 0.080)
        }
    }
}

@MainActor private final class InteractionProbe: NSObject {
    var starts: [Double] = []
    var keys: [Double] = []
    var times: [Int: Double] = [:]
    var sample: () -> Void = {}
    @objc func tick(_ link: CADisplayLink) { sample() }
}
