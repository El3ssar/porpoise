import AppKit
import PorpoiseCore
import PorpoiseServices

/// One compact operation, not a file table. Expanding Details reveals only measured throughput over time.
final class TransferProgressView: NSView {
    private let title = NSTextField(labelWithString: "")
    private let counts = NSTextField(labelWithString: "")
    private let current = NSTextField(labelWithString: "")
    private let progress = ThinProgressView(thickness: 7, label: "Transfer progress", track: { Theme.frame }, fill: { Theme.selection })
    private let thumbnail = TransferThumbnail(frame: .zero)
    private let route = NSTextField(labelWithString: "")
    private let speed = NSTextField(labelWithString: "")
    private let trend = SpeedHistoryView(frame: .zero)
    private let destination = NSButton(title: "Open Destination", target: nil, action: nil)
    var showsTrend = false
    private var hasTrend = false
    private var overviewID: UUID?
    private var showsOverview: Bool { hasTrend && !isExpanded }
    private var bodyHeight: CGFloat { isExpanded ? 268 : showsOverview ? 238 : 164 }
    private let amount = NSTextField(labelWithString: "")
    private let percentage = NSTextField(labelWithString: "")
    private let remaining = NSTextField(labelWithString: "")
    private let safety = FileOperationsDialogs.detailsView("", label: "Transfer details")
    private let controls = NSStackView()
    private let disclosure = NSButton(title: "Details", target: nil, action: nil)
    let speedHistory = SpeedHistoryView(frame: .zero)
    private weak var activity: Activity?
    private weak var parentWindow: NSWindow?
    private var actions: [ActivityAction] = []
    private var hasFailures = false
    private(set) var isExpanded = false
    var onHeightChanged: (() -> Void)?
    var onDismiss: (() -> Void)?
    var preferredHeight: CGFloat { bodyHeight + (safety.isHidden ? 0 : 80) }
    override var isFlipped: Bool { true }

    init(window: NSWindow?) {
        parentWindow = window
        super.init(frame: .zero)
        wantsLayer = true
        title.font = DesignStyle.font(size: 14.5, weight: .semibold)
        route.font = DesignStyle.font(size: 12.5)
        route.lineBreakMode = .byTruncatingMiddle
        speed.font = .monospacedSystemFont(ofSize: Tokens.FontSize.callout, weight: .medium)
        trend.compact = true
        destination.target = self
        destination.action = #selector(openDestination)
        destination.isBordered = false
        destination.font = DesignStyle.font(size: 12.5, weight: .medium)
        for v in [thumbnail, route, speed, trend, destination] as [NSView] {
            v.isHidden = true
            addSubview(v)
        }
        counts.font = Tokens.font(.body, digits: true)
        current.font = Tokens.font(.callout)
        amount.font = Tokens.font(.footnote, digits: true)
        percentage.font = Tokens.font(.footnote, digits: true)
        remaining.font = Tokens.font(.footnote)
        for label in [title, counts, current, amount, percentage, remaining] {
            label.lineBreakMode = .byTruncatingMiddle
            addSubview(label)
        }
        safety.isHidden = true
        addSubview(safety)
        percentage.alignment = .right
        remaining.alignment = .right
        controls.orientation = .horizontal
        controls.spacing = Tokens.Space.s
        disclosure.bezelStyle = .inline
        disclosure.controlSize = .small
        disclosure.target = self; disclosure.action = #selector(toggleSpeed)
        disclosure.setAccessibilityLabel("Show transfer details")
        disclosure.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        disclosure.imagePosition = .imageLeading
        disclosure.toolTip = "Show transfer speed and timing"
        for view in [progress, controls, disclosure, speedHistory] as [NSView] { addSubview(view) }
        speedHistory.isHidden = true
        Theme.whenChanged(self) { [weak self] in self?.applyTheme() }
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.clear.cgColor
            title.textColor = Theme.viewText
            counts.textColor = Theme.viewTextInactive
            current.textColor = hasFailures ? Theme.transferDanger : Theme.viewText
            for label in [amount, remaining, route] { label.textColor = Theme.viewTextInactive }
            percentage.textColor = Theme.activeText
            speed.textColor = Theme.windowText
            destination.contentTintColor = Theme.activeText
        }
        speedHistory.needsDisplay = true
        trend.needsDisplay = true
    }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width)
        let controlsSize = controls.fittingSize
        disclosure.sizeToFit()
        for v in [thumbnail, route, speed, trend] as [NSView] { v.isHidden = !showsOverview }
        destination.isHidden = !showsOverview || activity?.destination?.isFileURL != true
        counts.isHidden = showsOverview
        safety.frame = CGRect(x: 0, y: bodyHeight + 2, width: width, height: safety.isHidden ? 0 : 76)
        safety.documentView?.frame.size.width = safety.contentSize.width
        if showsOverview {
            let textWidth = max(0, width - controlsSize.width - 92)
            thumbnail.frame = CGRect(x: 3, y: 0, width: 66, height: 44)
            title.frame = CGRect(x: 82, y: 0, width: textWidth, height: 20)
            route.frame = CGRect(x: 82, y: 23, width: textWidth, height: 20)
            controls.frame = CGRect(x: max(0, width - controlsSize.width), y: 6, width: controlsSize.width, height: 30)
            current.frame = CGRect(x: 1, y: 65, width: max(0, width - 58), height: 20)
            percentage.frame = CGRect(x: max(0, width - 54), y: 65, width: 53, height: 20)
            progress.frame = CGRect(x: 3, y: 94, width: max(0, width - 6), height: 7)
            amount.frame = CGRect(x: 1, y: 112, width: width * 0.48, height: 18)
            remaining.frame = CGRect(x: width * 0.48, y: 112, width: width * 0.52, height: 18)
            trend.frame = CGRect(x: 3, y: 140, width: max(0, width - 6), height: 62)
            speed.frame = CGRect(x: 1, y: 218, width: width * 0.32, height: 18)
            destination.frame = CGRect(x: max(0, width - 128), y: 215, width: 128, height: 22)
            disclosure.frame = CGRect(x: (width - disclosure.frame.width) / 2, y: 216, width: disclosure.frame.width, height: 22)
            return
        }
        title.frame = CGRect(x: 0, y: 0, width: width, height: 20)
        current.frame = CGRect(x: 0, y: 26, width: width, height: 18)
        counts.frame = CGRect(x: 0, y: 52, width: width, height: 18)
        progress.frame = CGRect(x: 0, y: 82, width: max(0, width - 48), height: 8)
        percentage.frame = CGRect(x: max(0, width - 44), y: 76, width: 44, height: 18)
        speedHistory.frame = CGRect(x: 0, y: 78, width: width, height: 116)
        let metricsY: CGFloat = isExpanded ? 208 : 104
        amount.frame = CGRect(x: 0, y: metricsY, width: width * 0.42, height: 18)
        remaining.frame = CGRect(x: width * 0.42, y: metricsY, width: width * 0.58, height: 18)
        controls.frame = CGRect(x: max(0, width - controlsSize.width), y: metricsY + 32, width: controlsSize.width, height: 24)
        disclosure.frame = CGRect(x: 0, y: metricsY + 34, width: disclosure.frame.width, height: 20)
    }

    @objc private func openDestination() { run(.reveal) }

    @objc private func toggleSpeed() {
        isExpanded.toggle()
        speedHistory.isHidden = !isExpanded
        progress.isHidden = isExpanded
        percentage.isHidden = isExpanded || progress.isIndeterminate
        disclosure.image = NSImage(systemSymbolName: isExpanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        disclosure.setAccessibilityLabel(isExpanded ? "Hide transfer details" : "Show transfer details")
        disclosure.toolTip = isExpanded ? "Hide transfer speed and timing" : "Show transfer speed and timing"
        disclosure.setAccessibilityValue(isExpanded ? 1 : 0)
        if let activity { update(activity) }
        needsLayout = true
        onHeightChanged?()
    }

    func update(_ activity: Activity) {
        self.activity = activity
        let presentation = ActivityPresentation(activity)
        let summary = presentation.transfer
        hasTrend =
            showsTrend && activity.state.isActive && activity.isQueued && summary.speedSamples.count >= 2 && !presentation.hasFailures
            && activity.destination != nil && !activity.sources.isEmpty
        title.stringValue = presentation.title
        if showsOverview, let first = activity.sources.first, let folder = activity.destination {
            if overviewID != activity.id {
                overviewID = activity.id
                // Bound the cost of describing a large mixed selection on the main thread.
                let source = first.deletingLastPathComponent()
                let origin =
                    activity.sources.count > 128
                    ? "Selected items"
                    : activity.sources.allSatisfy { $0.deletingLastPathComponent() == source } ? Activity.name(source) : "Multiple locations"
                route.stringValue = origin + "   →   " + Activity.name(folder)
                route.toolTip = route.stringValue
                let model = ((activity.originWindow as? NSWindow)?.windowController as? MainWindowController)?.view.model
                let item = model?.rows.prefix(256).first { $0.item.url == first }?.item
                thumbnail.show(item, fallback: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil), size: 66, cachedOnly: true)
            }
            title.stringValue =
                activity.sources.count == 1 ? presentation.title : "\(activity.kind.verb) \(FileFormat.itemCount(activity.sources.count))"
            trend.samples = summary.speedSamples
            speed.stringValue = summary.speedText ?? ""
        }
        title.toolTip = presentation.title
        func count(_ done: Int?, _ total: Int?, _ name: String) -> String {
            guard let done, let total else {
                let state = activity.state.isEnded ? "not counted" : activity.state == .running ? "counting…" : "not counted yet"
                return "\(name.capitalized): " + state
            }
            let noun = total == 1 ? String(name.dropLast()) : name
            return "\(FileFormat.count(done)) of \(FileFormat.count(total)) \(noun)"
        }
        hasFailures = presentation.hasFailures
        let knownCounts = summary.totalFiles != nil && summary.totalFolders != nil
        counts.stringValue =
            (knownCounts ? "Processed " : "") + count(summary.completedFiles, summary.totalFiles, "files") + " · "
            + count(summary.completedFolders, summary.totalFolders, "folders")
        if activity.state == .queued, !knownCounts { counts.stringValue = "Files and folders not counted yet" }
        if (activity.state == .running || activity.state == .paused), activity.progress?.phase == .preparing, let progress = activity.progress {
            let files = max(0, progress.totalFiles), folders = max(0, progress.totalFolders)
            counts.stringValue =
                "Found \(FileFormat.count(files)) \(files == 1 ? "file" : "files") · \(FileFormat.count(folders)) \(folders == 1 ? "folder" : "folders")"
        }
        if activity.kind == .move, activity.state == .completed, !knownCounts {
            let allMoved = activity.job.map { $0.movedItems.count == activity.sources.count } ?? true
            counts.stringValue = allMoved && !hasFailures ? "Moved · contents not counted" : "Contents not counted"
        }
        let details: String?
        if activity.requiresReviewBeforeRetry && !activity.errors.isEmpty {
            details = activity.errors.joined(separator: "\n\n")
        } else if activity.state.isEnded, activity.job != nil, activity.kind == .move || activity.kind == .copy {
            var lines = [presentation.detailLine] + activity.errors.dropFirst()
            if let notice = activity.notice, activity.state == .cancelled, notice != activity.transferNoticeText {
                lines.append(notice)
            }
            if let preflight = activity.transferNoticeText { lines.append("Before transfer\n" + preflight) }
            details = lines.joined(separator: "\n")
        } else {
            details = activity.transferNoticeText ?? (activity.requiresReviewBeforeRetry ? activity.notice : nil)
        }
        safety.isHidden = details == nil
        if let text = safety.documentView as? NSTextView, text.string != (details ?? "") {
            text.string = details ?? ""
            text.scrollToBeginningOfDocument(nil)
        }
        safety.toolTip = details
        counts.toolTip = counts.stringValue
        current.stringValue =
            activity.state.isEnded || summary.currentName.isEmpty ? presentation.detailLine : summary.currentName
        if activity.state == .failed, let pending = activity.failedSources.first,
            activity.failedSources.count < activity.sources.count
        {
            let left = activity.failedSources.count
            counts.stringValue = "\(activity.sources.count - left) completed, \(left) remaining"
            counts.toolTip = counts.stringValue
            current.stringValue = pending.lastPathComponent
        }
        current.toolTip = activity.state.isEnded ? presentation.detailLine : summary.currentName
        current.textColor = presentation.hasFailures ? Theme.transferDanger : Theme.viewText
        progress.fraction = summary.fraction
        progress.isPaused = presentation.isPaused
        progress.isIndeterminate = presentation.isIndeterminate
        progress.alphaValue = presentation.isPaused ? 0.5 : 1
        percentage.isHidden = isExpanded || presentation.isIndeterminate
        amount.stringValue =
            summary.totalBytes > 0
            ? "\(FileFormat.size(summary.doneBytes)) of \(FileFormat.size(summary.totalBytes))" : FileFormat.size(summary.doneBytes)
        percentage.stringValue = "\(Int((summary.fraction * 100).rounded()))%"
        amount.toolTip = amount.stringValue
        remaining.stringValue = showsOverview ? summary.timeLeftText ?? presentation.compactStatus : presentation.compactStatus
        remaining.toolTip = remaining.stringValue
        speedHistory.currentSpeed = summary.bytesPerSecond
        speedHistory.averageSpeed = summary.averageBytesPerSecond
        speedHistory.samples = summary.speedSamples
        let hasFinishedWithoutSamples = activity.state.isEnded && summary.speedSamples.count < 2
        disclosure.isHidden = hasFinishedWithoutSamples
        if hasFinishedWithoutSamples, isExpanded {
            isExpanded = false
            speedHistory.isHidden = true
            progress.isHidden = false; percentage.isHidden = false
            disclosure.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
            disclosure.setAccessibilityLabel("Show transfer details")
            disclosure.setAccessibilityValue(0)
            onHeightChanged?()
        }
        setActions(presentation.progressActions, allowsDismissal: activity.state.isEnded)
        setAccessibilityLabel(presentation.title + ". " + counts.stringValue + ". " + current.stringValue + (details.map { ". " + $0 } ?? ""))
        setAccessibilityValueDescription(
            (presentation.isIndeterminate ? "" : percentage.stringValue + ". ") + presentation.compactStatus)
        needsLayout = true
    }

    private var offeredDismissal = false
    private var usedIcons = false
    private func setActions(_ desired: [ActivityAction], allowsDismissal: Bool) {
        guard desired != actions || offeredDismissal != allowsDismissal || usedIcons != showsOverview else { return }
        usedIcons = showsOverview
        offeredDismissal = allowsDismissal
        actions = desired
        controls.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let primary = desired.filter { [.pause, .resume, .cancel, .retry, .failures].contains($0) }
        let secondary = desired.filter { !primary.contains($0) }
        for action in primary {
            let label: String
            switch action {
            case .pause: label = "Pause"
            case .resume: label = "Resume"
            case .cancel: label = "Cancel"
            case .failures: label = "Show Errors"
            default: label = "Retry"
            }
            let button = ClosureButton(title: label) { [weak self] _ in self?.run(action) }
            button.controlSize = .small; button.bezelStyle = .rounded
            if showsOverview {
                let symbol = action == .cancel ? "xmark.circle" : action == .pause ? "pause.circle" : "play.circle"
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(
                    .init(pointSize: 20, weight: .regular))
                button.isBordered = false
                button.contentTintColor = action == .cancel ? Theme.windowTextInactive : Theme.activeText
                button.imagePosition = .imageOnly
                button.controlSize = .regular
            }
            button.toolTip = action == .cancel ? "Cancel this transfer" : action.help
            button.setAccessibilityLabel(label); controls.addArrangedSubview(button)
        }
        if !secondary.isEmpty {
            let more = NSPopUpButton(frame: .zero, pullsDown: true)
            more.controlSize = .small
            more.addItem(withTitle: "More")
            more.setAccessibilityLabel("More transfer actions")
            for action in secondary {
                let item = NSMenuItem(title: action.help, action: #selector(runMenuAction(_:)), keyEquivalent: "")
                item.target = self; item.tag = ActivityAction.allCases.firstIndex(of: action) ?? 0
                more.menu?.addItem(item)
            }
            controls.addArrangedSubview(more)
        }
        if allowsDismissal {
            let dismiss = ClosureButton(title: "Dismiss") { [weak self] _ in self?.onDismiss?() }
            dismiss.controlSize = .small; dismiss.bezelStyle = .rounded
            dismiss.toolTip = "Dismiss this transfer without changing your files"
            controls.addArrangedSubview(dismiss)
        }
    }

    @objc private func runMenuAction(_ item: NSMenuItem) {
        guard ActivityAction.allCases.indices.contains(item.tag) else { return }
        run(ActivityAction.allCases[item.tag])
    }

    var operations = FileOperationsController.shared

    func run(_ action: ActivityAction) {
        guard let activity else { return }
        let controller = operations
        switch action {
        case .pause: controller.pause(activity)
        case .resume: controller.resume(activity)
        case .cancel: controller.cancel(activity)
        case .earlier: controller.move(activity, by: -1)
        case .later: controller.move(activity, by: 1)
        case .retry:
            guard !activity.requiresReviewBeforeRetry else { return }
            controller.retry(activity, window: parentWindow)
        case .failures: controller.ui?.showTransferErrors(activity, window: parentWindow)
        case .reveal: if let destination = activity.destination { (NSApp.delegate as? AppDelegate)?.newWindow(at: destination) }
        }
    }
}
