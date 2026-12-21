import AppKit
import PorpoiseServices

/// Closing the window has no journal side effects. Each button addresses one snapshot.
final class RecoverySummary: NSObject, NSWindowDelegate {
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 620, height: 440),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let controller: FileOperationsController
    private let document = FlippedView()
    private var closed = false
    var presentDecision: ((NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?

    init(
        controller: FileOperationsController, plans: [RecoveryPlan], retained: [TransferStageJournal.Retained] = [],
        open: @escaping ([URL]) -> Void = { _ in }
    ) {
        self.controller = controller
        super.init()
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "Interrupted Operations"
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 54, width: 620, height: 386))
        scroll.hasVerticalScroller = true
        window.contentView?.addSubview(scroll)
        let later = ClosureButton(title: "Later") { [weak self] _ in self?.window.close() }
        later.keyEquivalent = "\r"
        later.frame = CGRect(x: 490, y: 12, width: 110, height: 30)
        window.contentView?.addSubview(later)
        var y: CGFloat = 16
        func label(_ text: String, heading: Bool = false) {
            let field = NSTextField(wrappingLabelWithString: text)
            field.isSelectable = true
            field.font = Tokens.font(heading ? .headline : .body)
            field.preferredMaxLayoutWidth = 560
            field.frame = CGRect(x: 20, y: y, width: 560, height: ceil(field.intrinsicContentSize.height) + 4)
            document.addSubview(field)
            y = field.frame.maxY + 4
        }
        if !retained.isEmpty {
            label("Files kept after interrupted transfers", heading: true)
            for item in retained { label(item.message) }
            let review = ClosureButton(title: "Open in Porpoise") { _ in open(retained.map(\.url)) }
            review.frame = CGRect(x: 16, y: y, width: 180, height: 30)
            document.addSubview(review)
            y += 46
        }
        for plan in plans {
            label(plan.summary, heading: true)
            let counts =
                "\(plan.completedCount) completed · \(plan.remainingCount) remaining · \(plan.failedCount) failed · \(plan.skippedCount) skipped"
            label(counts + " · \(plan.cancelledCount) cancelled" + (plan.isDeferred ? " · Deferred" : ""))
            if let destination = plan.destination, destination.isFileURL { label(destination.path) }
            if plan.canResume {
                let names = Self.items(plan)
                label("Resume \(names.count) of \(plan.remainingCount) remaining after checking again.\n" + names.joined(separator: "\n"))
                if plan.kind == .move { label("Finishing a move can remove the original. Undo may be unavailable.") }
            }
            for note in plan.notes { label(note) }
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = Tokens.Space.s
            func button(_ title: String, _ action: Action) {
                let button = ClosureButton(title: title) { [weak self, weak row] _ in
                    guard let row else { return }
                    self?.handle(action, plan: plan, row: row)
                }
                button.bezelStyle = .push
                button.hasDestructiveAction = action == .discard || (action == .resume && plan.isDestructive)
                row.addArrangedSubview(button)
            }
            if plan.canResume { button("Resume", .resume) }
            button("Later", .later)
            button("Discard…", .discard)
            row.frame = CGRect(x: 20, y: y, width: 560, height: 32)
            row.distribution = .gravityAreas
            document.addSubview(row)
            y += 52
        }
        document.frame = CGRect(x: 0, y: 0, width: 590, height: y)
        scroll.documentView = document
    }

    private static func items(_ plan: RecoveryPlan) -> [String] {
        (plan.sources + plan.unfinishedMoves.map(\.source)).map { $0.isFileURL ? $0.path : Activity.name($0) }
    }

    func windowWillClose(_ notification: Notification) { closed = true }

    private enum Action { case resume, later, discard }

    private func handle(_ action: Action, plan: RecoveryPlan, row: NSStackView) {
        guard !closed, row.arrangedSubviews.first is NSButton else { return }
        func finish(_ message: String) {
            row.arrangedSubviews.forEach { $0.removeFromSuperview() }
            row.addArrangedSubview(NSTextField(labelWithString: message))
        }
        func apply() {
            guard !closed, row.arrangedSubviews.first is NSButton else { return }
            switch action {
            case .later: finish("Kept for later.")
            case .discard:
                finish("Discard requested.")
                controller.discard(plan, confirmDeferred: true)
            case .resume:
                // Never expand consent to newly eligible sources. The worker also
                // claims the original journal and rechecks its pinned generations.
                guard plan.canResume, let now = controller.recoveryPlans().first(where: { $0.id == plan.id }),
                    now.canResume, now.kind == plan.kind, now.destination == plan.destination,
                    now.sources == plan.sources, now.unfinishedMoves.elementsEqual(plan.unfinishedMoves, by: ==),
                    now.resumePoints == plan.resumePoints, now.notes == plan.notes
                else {
                    finish("This job changed or is unavailable. Review it again next launch.")
                    return
                }
                finish("Resume requested. Check Activity for results.")
                controller.recover(plan, window: nil)
            }
        }
        let alert: NSAlert
        if action == .discard {
            alert = FileOperationsDialogs.explicitDecision(
                "Discard this recovery record?",
                detail: plan.summary
                    + (plan.isDeferred || plan.isEmpty
                        ? " Files will stay in place."
                        : " Verified partial copies may be removed. Finished files stay in place. You cannot resume from this record afterward."),
                action: "Discard")
        } else if action == .resume && plan.isDestructive {
            let trash = plan.kind == .trash
            alert = FileOperationsDialogs.explicitDecision(
                trash ? "Move these items to the Trash?" : "Permanently delete these items?",
                detail: trash ? "Review the remaining items. Undo may be unavailable." : "This cannot be undone.",
                action: trash ? "Move to Trash" : "Delete Permanently")
            alert.accessoryView = FileOperationsDialogs.detailsView(Self.items(plan).joined(separator: "\n"), label: "Remaining items")
        } else {
            apply()
            return
        }
        let respond: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertSecondButtonReturn { apply() }
        }
        if let presentDecision { presentDecision(alert, respond) } else { alert.beginSheetModal(for: window, completionHandler: respond) }
    }
}
