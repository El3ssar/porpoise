import AppKit
import PorpoiseCore
import PorpoiseServices

/// All automation joins the same UI and Activity flows as commands issued inside the app.
@MainActor final class AppAutomation {
    static let shared = AppAutomation()
    private var server: AutomationServer?
    private var observation: NSObjectProtocol?
    private var generation = 0
    private var startup: Task<Void, Never>?
    private var pendingApprovals = 0
    typealias Approval = @MainActor ([URL], URL, AutomationRequest.Action, NSWindow?, Date) async -> Bool
    var approveTransfer: Approval
    private let windowProvider: @MainActor () -> MainWindowController?
    var window: MainWindowController? { windowProvider() }

    init(
        windowProvider: @escaping @MainActor () -> MainWindowController? = {
            AppAutomation.browserWindow(
                key: NSApp.keyWindow, main: NSApp.mainWindow, ordered: NSApp.orderedWindows, known: AppDelegate.shared.windows)
        },
        approval: @escaping Approval = { sources, destination, action, window, deadline in
            await AppAutomation.confirmTransfer(sources, destination: destination, action: action, window: window, deadline: deadline)
        }
    ) { self.windowProvider = windowProvider; self.approveTransfer = approval }

    /// Secondary windows can become main; preserve the frontmost browser rather than the last one created.
    static func browserWindow(key: NSWindow?, main: NSWindow?, ordered: [NSWindow], known: [MainWindowController]) -> MainWindowController? {
        let identities = Set(known.map { ObjectIdentifier($0) })
        return ([key, main].compactMap { $0 } + ordered).lazy
            .compactMap { $0.windowController as? MainWindowController }
            .first { identities.contains(ObjectIdentifier($0)) } ?? known.last
    }

    func start() {
        if observation == nil {
            observation = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] note in
                guard note.object == nil || note.object as? String == "allowCommandLineControl" else { return }
                Task { @MainActor in self?.updateServer() }
            }
        }
        updateServer()
    }

    private func updateServer() {
        generation += 1
        let current = generation
        server?.stop(); server = nil
        guard Settings.shared.allowCommandLineControl else { return }
        let previous = startup
        startup = Task {
            // A rapid off/on must wait for the obsolete constructor to release its lifetime lock.
            await previous?.value
            guard current == generation, Settings.shared.allowCommandLineControl else { return }
            let result = await Task.detached {
                Result {
                    try AutomationServer { request, deadline in
                        await Self.shared.handle(request, deadline: deadline, commandLine: true)
                    }
                }
            }.value
            if case .success(let server) = result {
                guard current == generation, Settings.shared.allowCommandLineControl else { server.stop(); return }
                self.server = server
            }
        }
    }

    func handle(_ request: AutomationRequest, deadline: Date = .distantFuture, commandLine: Bool = false) async -> AutomationResponse {
        do {
            guard !commandLine || Settings.shared.allowCommandLineControl else { throw AutomationError.unavailable }
            let consentGeneration = generation
            try await Task.detached { try request.validate() }.value
            guard request.action != .runTool else { throw AutomationError.invalidRequest }
            let transfer = request.action == .copy || request.action == .move
            if transfer, request.paths.count > AutomationTransferSnapshot.sourceLimit {
                return AutomationResponse(id: request.id, error: AutomationTransferSnapshot.limitMessage)
            }
            let browser = transfer || request.action == .selection ? window : nil
            let needsSelection = request.action == .selection || request.useSelection
            let selected = needsSelection ? await selectionContext(in: browser) : nil
            if needsSelection, browser != nil, selected == nil {
                return AutomationResponse(
                    id: request.id, error: "The complete selection is unavailable. Wait for the folder to load, then select the items again.")
            }
            let selection = await Task.detached { selected?.items.map(\.url) ?? [] }.value
            let urls = try await Task.detached {
                try AutomationLocations.localURLs(request.paths, folders: request.action == .open || request.action == .split)
            }.value
            let destination = try await Task.detached {
                try request.destination.map { try AutomationLocations.localURLs([$0], folders: true)[0] }
            }.value
            guard deadline > Date(), !Task.isCancelled, !commandLine || Settings.shared.allowCommandLineControl else {
                throw AutomationError.timedOut
            }
            switch request.action {
            case .open:
                if let window { window.addTab(url: urls[0]) } else { AppDelegate.shared.newWindow(at: urls[0]) }
            case .split:
                if let window { window.addTab(url: urls[0], split: urls[1]) } else { AppDelegate.shared.newWindow(at: urls[0], split: urls[1]) }
            case .reveal:
                let groups = Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() })
                guard groups.count <= 20 else { throw AutomationError.invalidRequest }
                for folder in groups.keys.sorted(by: { $0.path < $1.path }) {
                    if window == nil { AppDelegate.shared.newWindow(at: folder) } else { window?.addTab(url: folder) }
                    guard let view = window?.view, let items = groups[folder] else { continue }
                    view.pendingAutomationSelection = (folder, Set(items))
                    view.pendingSelect = items.first
                }
            case .selection:
                let paths = await Task.detached { selection.map { $0.isFileURL ? $0.path : RemoteFS.withoutPassword($0).absoluteString } }.value
                guard !commandLine || Settings.shared.allowCommandLineControl else { throw AutomationError.unavailable }
                return AutomationResponse(id: request.id, paths: paths)
            case .status, .location, .list:
                let browser = window
                let folder = browser?.view.url
                let rows = browser?.view.model.rows ?? []
                let context = AutomationContext(
                    location: folder.map { $0.isFileURL ? $0.path : RemoteFS.withoutPassword($0).absoluteString },
                    windows: AppDelegate.shared.windows.count, tabs: browser?.tabs.count ?? 0,
                    displayedItems: rows.count, selectedItems: browser?.view.model.selection.count ?? 0,
                    loading: browser?.view.model.isLoading ?? false)
                if request.action == .status { return AutomationResponse(id: request.id, context: context) }
                guard let location = context.location else {
                    return AutomationResponse(id: request.id, error: "No browser window is open. Run porpoise open FOLDER first.")
                }
                if request.action == .location { return AutomationResponse(id: request.id, paths: [location], context: context) }
                let start = min(request.offset ?? 0, rows.count)
                let end = start + min(request.limit ?? 100, rows.count - start)
                let paths = await Task.detached {
                    rows[start..<end].map { row in
                        row.item.url.isFileURL ? row.item.url.path : RemoteFS.withoutPassword(row.item.url).absoluteString
                    }
                }.value
                guard deadline > Date(), !Task.isCancelled, !commandLine || Settings.shared.allowCommandLineControl else {
                    throw AutomationError.timedOut
                }
                return AutomationResponse(id: request.id, paths: paths, context: context, total: rows.count, nextOffset: end < rows.count ? end : nil)
            case .copy, .move:
                let sources = request.useSelection ? selection : urls
                guard !sources.isEmpty else {
                    return AutomationResponse(
                        id: request.id, error: "Nothing is selected. Select items in Porpoise or supply source paths, then retry.")
                }
                guard sources.count <= AutomationTransferSnapshot.sourceLimit else {
                    return AutomationResponse(id: request.id, error: AutomationTransferSnapshot.limitMessage)
                }
                guard let destination else { throw AutomationError.invalidRequest }
                guard sources.allSatisfy(\.isFileURL) else {
                    return AutomationResponse(
                        id: request.id,
                        error: "Automation transfers require local files or folders. Transfer remote or virtual items in Porpoise instead.")
                }
                guard let snapshot = await AutomationTransferSnapshot.capture(sources: sources, destination: destination) else {
                    return AutomationResponse(
                        id: request.id,
                        error:
                            "Porpoise couldn’t verify that all items and the destination are available on local disks. Check the paths and try again."
                    )
                }
                guard deadline > Date(), !Task.isCancelled,
                    !commandLine || (consentGeneration == generation && Settings.shared.allowCommandLineControl)
                else { throw AutomationError.timedOut }
                guard pendingApprovals == 0 else {
                    return AutomationResponse(
                        id: request.id,
                        error: "Porpoise is waiting for approval of another transfer. Approve or cancel that request in Porpoise, then retry.")
                }
                if browser == nil { AppDelegate.shared.newWindow(at: destination) }
                guard let parent = (browser ?? window)?.window, parent.attachedSheet == nil else {
                    return AutomationResponse(id: request.id, error: "Finish the open dialog in Porpoise before requesting a transfer.")
                }
                pendingApprovals += 1
                let operations = FileOperationsController.shared
                let pending = operations.queueAutomation(
                    request.action == .copy ? .copy : .move, sources: sources, destination: destination, window: parent)
                let approvalDeadline = Date().addingTimeInterval(120)
                Task {
                    defer { pendingApprovals -= 1 }
                    let approved = await approveTransfer(sources, destination, request.action, parent, approvalDeadline)
                    await operations.finishAutomationApproval(pending, approved: approved, snapshot: snapshot) {
                        approvalDeadline > Date()
                            && (!commandLine || (consentGeneration == self.generation && Settings.shared.allowCommandLineControl))
                    }
                }
                ActivityWindowController.shared.show()
                return AutomationResponse(id: request.id, message: "Queued in Transfers; awaiting approval in Porpoise.", state: .awaitingApproval)
            case .runTool: throw AutomationError.invalidRequest
            }
            return AutomationResponse(id: request.id)
        } catch {
            return AutomationResponse(
                id: request.id,
                error: (error as? AutomationError)?.localizedDescription
                    ?? "The requested location is unavailable. Check that each path exists, folders are used where required, and Porpoise has permission to read it."
            )
        }
    }

    static func confirmTransfer(_ sources: [URL], destination: URL, action: AutomationRequest.Action, window: NSWindow?, deadline: Date) async -> Bool
    {
        guard !sources.isEmpty, sources.count <= AutomationTransferSnapshot.sourceLimit,
            let window, window.attachedSheet == nil, deadline > Date()
        else { return false }
        let alert = NSAlert()
        alert.messageText = "Allow an automation request to \(action.rawValue) \(sources.count) items?"
        alert.informativeText =
            "A command-line request or Shortcut wants to transfer these items using Porpoise’s access. Review the paths below. Administrator access is never used."
        alert.addButton(withTitle: "Allow Transfer"); alert.addButton(withTitle: "Cancel")
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        alert.window.defaultButtonCell = alert.buttons[1].cell as? NSButtonCell
        let review = AutomationTransferReview(sources: sources, destination: destination)
        alert.accessoryView = AutomationTransferDetails(review: review) { [weak panel = alert.window] in
            guard let panel else { return }
            panel.sheetParent?.endSheet(panel, returnCode: .alertSecondButtonReturn)
        }
        window.orderFront(nil)
        return await withCheckedContinuation { continuation in
            let timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, min(120, deadline.timeIntervalSinceNow)) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                window.endSheet(alert.window, returnCode: .abort)
            }
            alert.beginSheetModal(for: window) { response in
                timer.cancel()
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    func selectionContext() async -> CustomToolContext? {
        await selectionContext(in: window)
    }

    private func selectionContext(in window: MainWindowController?) async -> CustomToolContext? {
        guard let window else { return nil }
        let rows = window.view.model.rows, selection = window.view.model.selection
        let folder = window.view.url, other = window.tab.inactive?.url
        return await Task.detached(priority: .userInitiated) { () -> CustomToolContext? in
            let items = rows.compactMap { selection.contains($0.item.url) ? $0.item : nil }
            guard items.count == selection.count, Set(items.map(\.url)) == selection else { return nil }
            return CustomToolContext(folder: folder, otherFolder: other, items: items)
        }.value
    }

}

/// Keeps long paths reviewable within the sheet and gives its Cancel action both native keyboard bindings.
private final class AutomationTransferDetails: NSView {
    private let cancel: () -> Void
    private let review: AutomationTransferReview
    private let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 160))
    private let pages = NSSegmentedControl(
        labels: ["First", "Previous", "Next", "Last"],
        trackingMode: .momentary, target: nil, action: nil)
    private let indicator = NSTextField(labelWithString: "")
    private var page = 0

    init(review: AutomationTransferReview, cancel: @escaping () -> Void) {
        self.review = review
        self.cancel = cancel
        let offset: CGFloat = review.pageCount > 1 ? 34 : 0
        super.init(frame: NSRect(x: 0, y: 0, width: 500, height: 160 + offset))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: offset, width: 500, height: 160))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        addSubview(scroll)
        if review.pageCount > 1 {
            pages.target = self
            pages.action = #selector(changePage)
            pages.sizeToFit()
            pages.setFrameOrigin(NSPoint(x: 0, y: 2))
            pages.setAccessibilityLabel("Review source paths")
            addSubview(pages)
            indicator.frame = NSRect(x: pages.frame.maxX + 8, y: 5, width: 490 - pages.frame.maxX, height: 20)
            indicator.alignment = .right
            addSubview(indicator)
        }
        field.isEditable = false
        field.isRichText = false
        field.font = Tokens.font(.mono)
        field.textContainerInset = NSSize(width: 8, height: 8)
        field.isVerticallyResizable = true
        field.isHorizontallyResizable = false
        field.autoresizingMask = [.width]
        field.textContainer?.widthTracksTextView = true
        field.setAccessibilityLabel("Requested source paths and destination")
        scroll.documentView = field
        renderPage()
    }

    @objc private func changePage() {
        switch pages.selectedSegment {
        case 0: page = 0
        case 1: page = max(0, page - 1)
        case 2: page = min(review.pageCount - 1, page + 1)
        case 3: page = review.pageCount - 1
        default: return
        }
        renderPage()
    }

    private func renderPage() {
        guard let text = review.text(page: page) else { return }
        field.string = text
        field.scrollRangeToVisible(NSRange(location: 0, length: 0))
        indicator.stringValue = "Page \(page + 1) of \(review.pageCount)"
        for index in 0..<4 {
            pages.setEnabled(index < 2 ? page > 0 : page + 1 < review.pageCount, forSegment: index)
        }
    }
    required init?(coder: NSCoder) { return nil }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.charactersIgnoringModifiers == "\u{1b}" || event.charactersIgnoringModifiers == "\r",
            event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        {
            cancel()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
