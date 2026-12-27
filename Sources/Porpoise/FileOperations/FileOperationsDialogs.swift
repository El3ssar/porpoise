import AppKit
import PorpoiseCore
import PorpoiseServices

/// The file operations' dialogs and progress panel (`FileOperationsController.ui`).
final class FileOperationsDialogs: FileOperationsUI {
    private let jobsPanel = JobsPanel()
    private var diskFullAlerts: [ObjectIdentifier: NSAlert] = [:]
    private var conflicts: [ObjectIdentifier: ConflictDialog] = [:]
    private let activeJobs = NSMapTable<JobControl, Activity>.weakToWeakObjects()
    private var risks: [ObjectIdentifier: (alert: NSAlert, reply: (Bool) -> Void)] = [:]
    var presentRisk: ((NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?

    static func explicitDecision(_ title: String, detail: String, action: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let proceed = alert.addButton(withTitle: action)
        proceed.hasDestructiveAction = true
        proceed.keyEquivalent = ""
        return alert
    }

    func confirmTransferRisk(
        _ notice: TransferNotice, sources: [URL], window: AnyObject?, job: JobControl, completion: @escaping (Bool) -> Void
    ) {
        guard notice.needsConfirmation, !sources.isEmpty, !job.isCancelled, !job.isInterrupted else {
            completion(false)
            return
        }
        let activity = activeJobs.object(forKey: job)
        let affected = Set(sources)
        let messages =
            activity.map { activity in
                zip(activity.sources, activity.transferNotices).compactMap { source, item in
                    affected.contains(source) ? source.path + "\n" + item.message : nil
                }
            } ?? []
        let alert = Self.explicitDecision(
            "Continue with possible metadata loss?",
            detail: (messages.count > 1 ? "Review the risks for each item." : notice.message)
                + " Undo cannot restore lost metadata or replaced items.",
            action: "Continue")
        let details = messages.count > 1 ? messages : sources.map(\.path)
        alert.accessoryView = Self.detailsView(details.joined(separator: "\n\n"), label: "Affected items")
        let key = ObjectIdentifier(job)
        risks[key] = (alert, completion)
        let respond: (NSApplication.ModalResponse) -> Void = { [weak self, weak alert] result in
            guard let self, self.risks[key]?.alert === alert, let pending = self.risks.removeValue(forKey: key) else { return }
            pending.reply(result == .alertSecondButtonReturn && !job.isCancelled && !job.isInterrupted)
        }
        if let presentRisk {
            presentRisk(alert, respond)
        } else if let owner = sheetOwner(window, requiresVisible: true) {
            alert.beginSheetModal(for: owner, completionHandler: respond)
        } else {
            respond(.abort)
        }
    }

    func cancelTransferRisk(for job: JobControl) {
        guard let pending = risks.removeValue(forKey: ObjectIdentifier(job)) else { return }
        let sheet = pending.alert.window
        sheet.sheetParent?.endSheet(sheet, returnCode: .abort)
        sheet.orderOut(nil)
        pending.reply(false)
    }

    var reviewsAppCleanup: Bool { true }

    /// Disk-space sheets need an on-screen owner; an explicitly requested error list retains its supplied owner.
    private func sheetOwner(_ value: AnyObject?, requiresVisible: Bool = false) -> NSWindow? {
        if let window = value as? NSWindow, !requiresVisible || window.isVisible { return window }
        ActivityWindowController.shared.show()
        return ActivityWindowController.shared.window
    }

    func reviewAppCleanup(_ items: [URL], window: AnyObject?, completion: @escaping (ReviewedTrash?) -> Void) {
        let applications = items.filter { $0.pathExtension.lowercased() == "app" }
        let env = ProcessInfo.processInfo.environment
        let libraries = Settings.isTesting ? TestEnvironment.cleanupLibrary.value(in: env).map { [URL(fileURLWithPath: $0)] } : nil
        let roots = Settings.isTesting ? TestEnvironment.cleanupApps.value(in: env).map { [URL(fileURLWithPath: $0)] } : nil
        AppCleanupWindow(
            applications: applications, originals: items, libraries: libraries ?? AppCleanupScanner.libraries,
            catalogRoots: roots ?? (AppLibrary.roots + [URL(fileURLWithPath: "/System/Library/CoreServices")]),
            completion: completion
        ).present(over: window as? NSWindow)
    }

    func confirm(_ q: Confirmation, window: AnyObject?) -> (confirmed: Bool, dontAskAgain: Bool) {
        let a = NSAlert()
        if q.warning { a.alertStyle = .warning }
        a.messageText = q.message
        a.informativeText = q.detail
        if let title = q.confirmTitle {
            a.addButton(withTitle: title)
            a.addButton(withTitle: "Cancel")
            if q.destructive { a.buttons[0].hasDestructiveAction = true }
        }
        if q.suppressible {
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "Don’t ask again"
        }
        let confirmed = a.runModal() == .alertFirstButtonReturn
        return (confirmed, a.suppressionButton?.state == .on)
    }

    func trashCloud(_ urls: [URL], window: AnyObject?) {
        let w = (window as? NSWindow)?.windowController as? MainWindowController
        guard let controller = w ?? AppDelegate.shared.windows.first else { return }
        controller.trashCloud(urls)
    }

    func showErrors(_ errs: [String], window: AnyObject?) {
        Self.errorAlert(errs).runSheet(for: window as? NSWindow)  // a job can outlive its window
    }

    /// Recovery errors can contain every affected path. Keep their full, copyable text
    /// without letting an unbounded message make the alert taller than the screen.
    static func errorAlert(_ errs: [String]) -> NSAlert {
        let a = NSAlert()
        a.alertStyle = .warning
        if let message = errs.first, errs.count == 1, message.utf16.count <= 160, message.rangeOfCharacter(from: .newlines) == nil {
            a.messageText = message
            return a
        }
        a.messageText = errs.count > 1 ? "\(errs.count) items could not be processed." : "The operation could not be completed."
        a.informativeText = "Review the details below."
        a.accessoryView = detailsView(errs.joined(separator: "\n\n"), label: "Operation error details")
        return a
    }

    static func detailsView(_ text: String, label: String) -> NSScrollView {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 500, height: 180))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let details = NSTextView(frame: CGRect(origin: .zero, size: scroll.contentSize))
        details.isEditable = false
        details.isSelectable = true
        details.isRichText = false
        details.font = Tokens.font(.body)
        details.textContainerInset = NSSize(width: 8, height: 8)
        details.isVerticallyResizable = true
        details.isHorizontallyResizable = false
        details.autoresizingMask = [.width]
        details.textContainer?.widthTracksTextView = true
        details.textContainer?.lineBreakMode = .byCharWrapping
        details.layoutManager?.allowsNonContiguousLayout = true
        details.setAccessibilityLabel(label)
        details.string = text
        scroll.documentView = details
        return scroll
    }

    static func conflictDialog(_ info: ConflictInfo, kind: FileOperationKind) -> ConflictDialog {
        let dialog = ConflictDialog(info: info, kind: kind)
        if info.source.url.isFileURL && info.destination.url.isFileURL, let content = dialog.window.contentView {
            let size = content.bounds.size
            dialog.window.setContentSize(CGSize(width: size.width, height: size.height + 24))
            let warning = NSTextField(labelWithString: "Undo cannot restore replaced items, including replacements inside merged folders.")
            warning.font = .systemFont(ofSize: Tokens.FontSize.small)
            warning.frame = CGRect(x: 20, y: size.height - 6, width: size.width - 40, height: 18)
            content.addSubview(warning)
        }
        return dialog
    }

    func resolveConflict(_ info: ConflictInfo, kind: FileOperationKind) -> ConflictAnswer {
        Self.conflictDialog(info, kind: kind).run()
    }

    func resolveConflict(
        _ info: ConflictInfo, kind: FileOperationKind, window: AnyObject?, job: JobControl, completion: @escaping (ConflictAnswer) -> Void
    ) {
        let key = ObjectIdentifier(job)
        let began = ProcessInfo.processInfo.systemUptime
        let dialog = Self.conflictDialog(info, kind: kind)
        let constructed = ProcessInfo.processInfo.systemUptime
        conflicts[key] = dialog
        dialog.present(on: window as? NSWindow) { [weak self] answer in
            self?.conflicts.removeValue(forKey: key)
            completion(answer)
        }
        if Settings.isTesting {
            let line = String(
                format: "construct=%.3fms beginSheet=%.3fms", (constructed - began) * 1000,
                (ProcessInfo.processInfo.systemUptime - constructed) * 1000)
            DispatchQueue.global(qos: .utility).async {
                try? line.write(toFile: NSTemporaryDirectory() + "porpoise-conflict-phases.txt", atomically: true, encoding: .utf8)
            }
        }
    }

    func cancelConflict(for job: JobControl) {
        let key = ObjectIdentifier(job)
        conflicts[key]?.cancel()
        if let alert = diskFullAlerts.removeValue(forKey: key) {
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .alertSecondButtonReturn)
            alert.window.orderOut(nil)
        }
    }

    func resolveDiskFull(
        destination: URL?, source: URL?, neededBytes: Int64, window: AnyObject?, job: JobControl, completion: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(destination.map(Activity.name) ?? "The destination") is full."
        alert.informativeText =
            "Free space for “\(source.map(Activity.name) ?? "this item")” (up to \(FileFormat.size(neededBytes))), then try again. Finished files stay in place."
        alert.addButton(withTitle: "Try Again"); alert.addButton(withTitle: "Stop")
        let key = ObjectIdentifier(job)
        diskFullAlerts[key] = alert
        // A sheet (it's dismissed when the job ends), on the job's window while that is on screen, else on Activity.
        guard let owner = sheetOwner(window, requiresVisible: true) else { completion(false); return }
        alert.beginSheetModal(for: owner) { [weak self] response in
            self?.diskFullAlerts.removeValue(forKey: key)
            completion(response == .alertFirstButtonReturn)
        }
    }

    func showTransferErrors(_ activity: Activity, window: AnyObject?) {
        if activity.requiresReviewBeforeRetry {
            showErrors(activity.errors, window: window)
            return
        }
        // Google Forms and the like can't be copied out: a calm line in the window, not an error sheet.
        if let notice = CloudExportSkip.notice(errors: activity.errors, names: activity.failedSources.map(Activity.name)),
            let c = ((window as? NSWindow)?.windowController as? MainWindowController)?.view
        {
            let source = activity.failedSources.count == 1 ? activity.failedSources[0] : nil
            let link = source.flatMap { CloudAccounts.shared.info(for: $0)?.webLink }
            c.messageBar.show(notice, error: false, action: link == nil ? nil : "Open in Browser") { [weak c] in
                if let link, let source { NSWorkspace.shared.open(AccountActions.webLink(link, account: CloudAccounts.shared.account(for: source))) }
                c?.messageBar.dismiss()
            }
            c.needsLayout = true
            return
        }
        let count = max(1, activity.failedSources.count)
        let failures = activity.errorDetails
        let listHeight = min(196, CGFloat(failures.count) * 28)
        let height = 138 + listHeight
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "Transfer Errors"
        sheet.isReleasedWhenClosed = false
        sheet.contentView = ConflictBackdropView(frame: CGRect(x: 0, y: 0, width: 560, height: height))
        func label(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular) {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = .systemFont(ofSize: size, weight: weight); field.textColor = Theme.windowText
            field.frame = CGRect(x: 20, y: y, width: 520, height: 32)
            sheet.contentView?.addSubview(field)
        }
        label(
            "\(count) \(count == 1 ? "item couldn’t" : "items couldn’t") be \(activity.kind == .move ? "moved" : "copied")", y: height - 50, size: 13,
            weight: .semibold)
        label("Finished files stay in place. Try Again retries the items that failed.", y: height - 82, size: 12)
        let scroll = NSScrollView(frame: CGRect(x: 20, y: 54, width: 520, height: listHeight))
        scroll.hasVerticalScroller = failures.count > 7
        scroll.drawsBackground = false
        scroll.wantsLayer = true; scroll.layer?.cornerRadius = Tokens.Radius.row; scroll.layer?.borderWidth = 1
        Theme.whenChanged(scroll) { [weak scroll] in
            scroll?.layer?.backgroundColor = Theme.viewBackground.cgColor
            scroll?.layer?.borderColor = Theme.frame.cgColor
        }
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 504, height: CGFloat(failures.count) * 28))
        for (index, failure) in failures.enumerated() {
            let error = failure.message
            let y = document.bounds.height - CGFloat(index + 1) * 28
            let source = failure.source
            let icon = NSImageView(frame: CGRect(x: 8, y: y + 6, width: 16, height: 16))
            icon.image = NSImage(systemSymbolName: "doc", accessibilityDescription: "Couldn't copy")
            icon.contentTintColor = Theme.transferDanger
            document.addSubview(icon)
            let path = NSTextField(labelWithString: source.map(Activity.name) ?? "Item \(index + 1)")
            path.font = .systemFont(ofSize: Tokens.FontSize.small); path.lineBreakMode = .byTruncatingMiddle
            path.frame = CGRect(x: 32, y: y + 6, width: 150, height: 16); path.toolTip = source?.absoluteString
            document.addSubview(path)
            let kind = FileErrorKind.classify(message: error)
            let reason = NSTextField(labelWithString: kind.reason ?? error)
            reason.font = .systemFont(ofSize: Tokens.FontSize.small); reason.textColor = Theme.windowTextInactive
            reason.lineBreakMode = .byTruncatingTail; reason.alignment = .right
            reason.frame = CGRect(x: 190, y: y + 6, width: 236, height: 16); reason.toolTip = error
            document.addSubview(reason)
            if let source, kind != .notFound {
                let reveal = ClosureButton(title: "Reveal") { _ in AppDelegate.shared.newWindow(at: source.deletingLastPathComponent()) }
                reveal.isBordered = false; reveal.font = .systemFont(ofSize: Tokens.FontSize.small); reveal.contentTintColor = Theme.activeText
                reveal.frame = CGRect(x: 436, y: y + 2, width: 60, height: 24)
                document.addSubview(reveal)
            }
        }
        let list = TransferErrorListView(frame: scroll.frame)
        scroll.frame.origin = .zero
        scroll.documentView = document
        list.addSubview(scroll); sheet.contentView?.addSubview(list)
        guard let owner = sheetOwner(window) else { return }
        func button(_ title: String, x: CGFloat, primary: Bool, action: @escaping () -> Void) {
            // AppKit's own buttons: Return for the primary one, Escape for the other.
            let button = ClosureButton(title: title) { _ in action() }
            button.bezelStyle = .push
            button.keyEquivalent = primary ? "\r" : "\u{1b}"
            button.frame = CGRect(x: x, y: 14, width: 100, height: 28)
            sheet.contentView?.addSubview(button)
        }
        button("Skip", x: 326, primary: false) { [weak owner, weak sheet] in
            guard let owner, let sheet else { return }
            owner.endSheet(sheet); sheet.orderOut(nil)
        }
        button("Try Again", x: 436, primary: true) { [weak owner, weak sheet] in
            guard let owner, let sheet else { return }
            owner.endSheet(sheet); sheet.orderOut(nil)
            FileOperationsController.shared.retry(activity, window: owner)
        }
        Theme.dress(sheet)  // a palette theme's look and accent; the native theme keeps macOS's
        owner.beginSheet(sheet)
    }

    func jobStarted(_ activity: Activity) {
        if let job = activity.job {
            if Settings.isTesting, let delay = TestEnvironment.transferPreparationDelay.value().flatMap(Double.init) {
                job.inventoryDelay = min(0.01, max(0, delay))
            }
            if Settings.isTesting, let delay = TestEnvironment.transferDelay.value().flatMap(Double.init) {
                job.allowsClone = false
                job.resumableSize = 1
                job.chunkDelay = min(1, max(0, delay))
            }
        }
        activeJobs.setObject(activity, forKey: activity.control)
        jobsPanel.add()
        let window = activity.originWindow as? NSWindow
        SystemIntegration.FirstNeed.appManagement(activity.kind, activity.sources) { Self.explainAppManagement(on: window) }
    }

    /// The first app moved or deleted while App Management is off: what it is, and where to switch it on.
    static func explainAppManagement(on window: NSWindow?) {
        let a = NSAlert()
        a.messageText = "Allow Porpoise to manage apps"
        a.informativeText =
            "macOS stops one app from moving, updating or deleting another unless you allow it. Switch Porpoise on "
            + "under App Management, then try again."
        a.addButton(withTitle: "Open App Management")
        a.addButton(withTitle: "Not Now")
        a.runSheet(for: window) { r in
            if r == .alertFirstButtonReturn { SystemIntegration.openPrivacyPane("Privacy_AppBundles") }
        }
    }
    func jobProgressed(_ activity: Activity, _ progress: JobProgress) {}
    func jobFinished(_ activity: Activity) {
        activeJobs.removeObject(forKey: activity.control)
        jobsPanel.finish()
        DispatchQueue.main.async {
            guard FileOperationsController.shared.activities.contains(where: { $0 === activity }), activity.state == .completed
            else { return }
            let owner = (activity.originWindow as? NSWindow)?.windowController as? MainWindowController
            let outcome = ActivityPresentation.summary(activity)
            owner?.view.statusBar.showMessage(outcome, duration: 4)
            guard let announcementTarget = owner?.window ?? NSApp else { return }
            NSAccessibility.post(
                element: announcementTarget, notification: .announcementRequested,
                userInfo: [.announcement: activity.title + ". " + outcome, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    func showAuthorizationError(_ msg: String) {
        let e = NSAlert()
        e.alertStyle = .warning
        guard msg.contains("Operation not permitted") else { e.messageText = msg; e.runModal(); return }
        // Blocked by macOS's privacy protection: name the switch that's off, and open its list.
        if PrivilegedHelper.isEnabled, PrivilegedHelper.hasFullDiskAccess != true {
            DispatchQueue.global(qos: .userInitiated).async { _ = PrivilegedHelper.checkFullDiskAccess(timeout: 3) }  // lists it
            e.messageText = "Switch on Porpoise Helper under Full Disk Access"
            e.informativeText =
                "Porpoise Helper does the work on items that belong to the system. macOS lets it into "
                + "your Trash and other private folders once it's switched on (next to Porpoise in the same list). Then try again."
        } else {
            e.messageText = "macOS blocked this"
            e.informativeText =
                "Check that Porpoise and Porpoise Helper are switched on under Full Disk Access (and Porpoise under App Management for apps), then try again."
        }
        e.addButton(withTitle: "Open Full Disk Access")
        e.addButton(withTitle: "Cancel")
        if e.runModal() == .alertFirstButtonReturn { SystemIntegration.openPrivacyPane("Privacy_AllFiles") }
    }
}

/// The system clipboard, shared with Finder. Test instances use a private one, so automated tests never replace
/// what the user copied.
final class SystemClipboard: FileClipboard {
    private let pasteboard: NSPasteboard =
        Settings.isTesting
        ? NSPasteboard(
            name: NSPasteboard.Name("app.porpoise.Porpoise.test-clipboard." + (TestEnvironment.bridge.value() ?? "test")))
        : .general

    var changeCount: Int { pasteboard.changeCount }

    /// One file URL per item, as Finder writes them, so Finder (and other apps) can paste; plus the locations as
    /// text for text fields and terminals.
    func write(_ urls: [URL]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        pasteboard.setString(LocationNaming.clipboardText(for: urls), forType: .string)
    }

    func readURLs() -> [URL] { (pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? [] }

    func clear() { pasteboard.clearContents() }
}

private final class TransferErrorListView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Tokens.Radius.row, yRadius: Tokens.Radius.row)
        Theme.viewBackground.setFill(); box.fill()
        Theme.frame.setStroke(); box.lineWidth = 1; box.stroke()
    }
}
