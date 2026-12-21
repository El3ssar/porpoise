import AppKit
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise
@testable import PorpoiseServices

@MainActor @Suite(.serialized, .isolatedSettings) struct FileSafetyInterfaceTests {
    private func controller(_ scratch: Scratch) -> FileOperationsController {
        _ = NSApplication.shared
        let c = makeController(ScriptedUI())
        c.journals = JournalStore(folder: scratch.path("records"))
        c.transferStages = TransferStageJournal(folder: scratch.path("stages"))
        c.history = OperationHistory(file: scratch.path("history"))
        c.volumeRoots = { [] }
        c.transferProbe.crossVolume = { _, _ in true }
        c.transferProbe.supportsMetadata = { _ in true }
        return c
    }

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        if let match = root as? T { return [match] }
        return root.subviews.flatMap { views($0, type) }
    }

    private func readableViewport(_ view: NSView, through card: NSView) -> Bool {
        guard let window = card.window, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
        // A scrollable document may exceed its viewport. The viewport itself must be entirely visible.
        let viewport = view is NSTextView ? view.visibleRect : view.bounds
        guard viewport.width >= 160, viewport.height >= 32, view.visibleRect.contains(viewport) else { return false }
        var ancestor: NSView? = view
        var opacity: CGFloat = 1
        var backing = Set<ObjectIdentifier>()
        var firstLayer: CALayer?
        var localViewport = CGRect.zero
        while let node = ancestor {
            if let layer = node.layer {
                guard !layer.isHidden else { return false }
                if firstLayer == nil {
                    firstLayer = layer
                    localViewport = node.convertToLayer(view.convert(viewport, to: node))
                }
                backing.insert(ObjectIdentifier(layer))
            }
            opacity *= min(node.alphaValue, CGFloat(node.layer?.opacity ?? 1))
            guard !node.isHidden, opacity >= 0.9, node.bounds.contains(view.convert(viewport, to: node)) else { return false }
            if node === card { break }
            ancestor = node.superview
        }
        guard ancestor === card else { return false }
        // AppKit can insert additional clipping or container layers between view-backed layers.
        guard let firstLayer else { return true }
        var layer: CALayer? = firstLayer
        while let current = layer {
            if current.masksToBounds {
                let rect = current.convert(localViewport, from: firstLayer)
                guard !rect.isEmpty, current.bounds.contains(rect) else { return false }
            }
            if !backing.contains(ObjectIdentifier(current)) { opacity *= CGFloat(current.opacity) }
            guard !current.isHidden, opacity >= 0.9 else { return false }
            if current === card.layer { return true }
            layer = current.superlayer
        }
        return card.layer == nil
    }

    @Test func safetyViewportRejectsHiddenOrClippedAncestors() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 128)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let card = NSView(frame: frame), container = NSView(frame: frame)
        let view = NSView(frame: CGRect(x: 10, y: 10, width: 350, height: 76))
        window.contentView = card
        card.wantsLayer = true
        card.addSubview(container)
        container.addSubview(view)
        card.layoutSubtreeIfNeeded()
        let layer = try #require(card.layer)
        try #require(readableViewport(view, through: card))
        layer.isHidden = true
        #expect(!readableViewport(view, through: card))
        layer.isHidden = false
        layer.opacity = 0
        #expect(!readableViewport(view, through: card))
        layer.opacity = 1
        card.alphaValue = 0.94
        container.alphaValue = 0.94
        #expect(!readableViewport(view, through: card))
        card.alphaValue = 1
        container.alphaValue = 1
        try #require(readableViewport(view, through: card))
        container.frame.origin.x = 100
        #expect(!readableViewport(view, through: card))
        #expect(!window.isVisible)
    }

    @Test func safetyViewportRejectsIndependentClippingLayer() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 128)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let card = NSView(frame: frame)
        window.contentView = card
        card.wantsLayer = true
        let view = NSView(frame: CGRect(x: 18, y: 12, width: 340, height: 76))
        view.wantsLayer = true
        card.addSubview(view)
        card.layoutSubtreeIfNeeded()
        let child = try #require(view.layer)
        // Offscreen windows can defer wiring up layer-backed subviews until first presentation.
        let attach = child.superlayer == nil
        if attach {
            let root = try #require(card.layer)
            child.frame = view.frame
            root.addSublayer(child)
        }
        defer { if attach { child.removeFromSuperlayer() } }
        let parent = try #require(child.superlayer)
        let clip = CALayer()
        clip.anchorPoint = .zero
        clip.position = .zero
        clip.bounds = parent.bounds
        let original = view.convert(view.bounds, to: card)
        let visible = view.visibleRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        parent.replaceSublayer(child, with: clip)
        clip.addSublayer(child)
        defer {
            child.removeFromSuperlayer()
            parent.replaceSublayer(clip, with: child)
            CATransaction.commit()
        }
        try #require(readableViewport(view, through: card))
        clip.bounds.size = CGSize(width: 48, height: 16)
        try #require(readableViewport(view, through: card))
        clip.masksToBounds = true
        try #require(child.superlayer === clip && clip.opacity == 1 && !clip.isHidden)
        try #require(view.convert(view.bounds, to: card) == original && view.visibleRect == visible)
        #expect(!readableViewport(view, through: card))
        clip.bounds = parent.bounds
        #expect(readableViewport(view, through: card))
        #expect(!window.isVisible)
    }

    private func visibleSafetyText(_ card: TransferProgressView) throws -> String {
        let frame = CGRect(x: 0, y: 0, width: 400, height: card.preferredHeight)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = card
        card.frame = frame
        card.layoutSubtreeIfNeeded()
        let text = try #require(views(card, NSTextView.self).first)
        let scroll = try #require(text.enclosingScrollView)
        #expect(scroll.documentView === text)
        #expect((text.textColor?.alphaComponent ?? 0) >= 0.5)
        #expect((text.font?.pointSize ?? 0) >= 10)
        text.textStorage?.enumerateAttributes(in: NSRange(location: 0, length: text.string.utf16.count)) { attributes, _, _ in
            if let color = attributes[.foregroundColor] as? NSColor { #expect(color.alphaComponent >= 0.5) }
            if let font = attributes[.font] as? NSFont { #expect(font.pointSize >= 10) }
        }
        #expect(scroll.isDescendant(of: card))
        #expect(card.bounds.contains(scroll.convert(scroll.bounds, to: card)))
        // The viewport must show a readable line even at the compact card width.
        for view: NSView in [scroll, scroll.contentView, text] {
            #expect(!view.isHiddenOrHasHiddenAncestor && view.alphaValue > 0)
            try #require(readableViewport(view, through: card))
            #expect(view.bounds.width >= 160 && view.bounds.height >= 32)
            #expect(view.visibleRect.width >= 160 && view.visibleRect.height >= 32)
        }
        #expect(!window.isVisible)
        return text.string
    }

    @Test(arguments: [true, false])
    func riskRequiresExplicitAnswerBeforeWriting(allow: Bool) async throws {
        let scratch = try Scratch(), c = controller(scratch)
        let file = try scratch.file("src/a", "original"), folder = try scratch.folder("out")
        c.transferProbe.supportsMetadata = { _ in false }
        let dialogs = FileOperationsDialogs()
        c.ui = dialogs
        var asked = false
        dialogs.presentRisk = { alert, respond in
            asked = true
            #expect(alert.informativeText.contains("metadata") && alert.informativeText.contains("Undo"))
            #expect(alert.buttons.first?.title == "Cancel" && alert.buttons.last?.keyEquivalent == "")
            #expect(scratch.listing("out").isEmpty && scratch.read("src/a") == "original")
            respond(allow ? .alertSecondButtonReturn : .abort)
        }
        let results = try await c.perform(.copy, [file], to: folder)
        #expect(asked && results.count == (allow ? 1 : 0))
        #expect(scratch.read("out/a") == (allow ? "original" : nil))
    }

    @Test func ordinaryMoveShowsVerificationInlineWithoutConsent() async throws {
        let scratch = try Scratch(), c = controller(scratch)
        let file = try scratch.file("src/a", "original"), folder = try scratch.folder("out")
        let dialogs = FileOperationsDialogs()
        dialogs.presentRisk = { _, reply in
            Issue.record("Unexpected consent request"); reply(.abort)
        }
        c.ui = dialogs
        let results = try await c.perform(.move, [file], to: folder)
        #expect(results.count == 1)
        let activity = try #require(c.activities.last)
        let card = TransferProgressView(window: nil)
        card.update(activity)
        let text = try visibleSafetyText(card)
        #expect(text.contains("verify") && text.contains("remove") && text.contains("Moved 1"))
    }

    @Test func blockedAndSuccessfulSourcesHaveSeparateOutcomes() async throws {
        let scratch = try Scratch(), c = controller(scratch)
        let a = try scratch.file("src/a"), b = try scratch.file("src/b"), folder = try scratch.folder("out")
        c.transferProbe.crossVolume = { source, _ in source == a ? nil : true }
        let results = try await c.perform(.move, [a, b], to: folder)
        #expect(results.count == 1 && scratch.read("src/a") != nil)
        let activity = try #require(c.activities.last)
        let card = TransferProgressView(window: nil)
        card.update(activity)
        let text = try visibleSafetyText(card)
        #expect(text.contains("Cannot verify") && text.contains("1 failed") && text.contains("Moved 1"))
    }

    @Test func conflictWarnsAboutUndoAndCancellationIgnoresLateConsent() throws {
        let scratch = try Scratch()
        _ = NSApplication.shared
        let source = FileItem(url: try scratch.file("src/a"), name: "a", isDirectory: false)
        let destination = FileItem(url: try scratch.file("out/a"), name: "a", isDirectory: false)
        let dialog = FileOperationsDialogs.conflictDialog(
            ConflictInfo(source: source, destination: destination, suggestedName: "a (1)"), kind: .move)
        let content = try #require(dialog.window.contentView)
        let warning = try #require(views(content, NSTextField.self).first { $0.stringValue.contains("Undo cannot restore") })
        #expect(content.bounds.contains(warning.frame))
        #expect(content.subviews.allSatisfy { $0 === warning || !$0.frame.intersects(warning.frame) })

        let dialogs = FileOperationsDialogs(), job = JobControl()
        let risk = TransferNotice(
            kind: .move, crossVolume: true, sourceWritable: true, destinationWritable: true,
            metadataAtRisk: true, verificationAvailable: true, canUndo: false, hasConflict: true)
        var respond: ((NSApplication.ModalResponse) -> Void)?
        dialogs.presentRisk = { alert, answer in
            #expect(alert.informativeText.contains("already exists"))
            respond = answer
        }
        var replies: [Bool] = []
        dialogs.confirmTransferRisk(risk, sources: [source.url], window: nil, job: job) { replies.append($0) }
        dialogs.cancelTransferRisk(for: job)
        respond?(.alertSecondButtonReturn)
        #expect(replies == [false])
    }

    @Test func mixedJobsKeepRecordsOnLaterAndClose() throws {
        let scratch = try Scratch(), c = controller(scratch)
        let sources = try (0..<4).map { try scratch.file("src/\($0)") }
        let folder = try scratch.folder("out")
        var copy = JobJournal(id: UUID(), kind: .copy, sources: sources, destination: folder)
        copy.items[0].state = .done
        copy.items[1].state = .failed
        copy.items[2].state = .skipped
        try c.journals.persist(copy)
        try c.journals.persist(JobJournal(id: UUID(), kind: .delete, sources: [sources[0]], destination: nil))
        try FileManager.default.moveItem(at: folder, to: scratch.path("away"))
        let summary = RecoverySummary(controller: c, plans: c.recoveryPlans())
        let content = try #require(summary.window.contentView)
        let labels = views(content, NSTextField.self).map(\.stringValue).joined()
        #expect(labels.contains("1 completed · 1 remaining · 1 failed · 1 skipped") && labels.contains("Deferred"))
        let rows = views(content, NSStackView.self).filter { $0.arrangedSubviews.first is ClosureButton }
        #expect(rows.count == 2)
        let buttons = rows.flatMap { views($0, ClosureButton.self) }
        #expect(buttons.filter { $0.title == "Resume" }.count == 1)
        let later = try #require(buttons.first { $0.title == "Later" })
        later.performClick(nil)
        summary.window.close()
        #expect(c.journals.all().count == 2 && c.activities.isEmpty)
    }

    @Test func deferredDiscardRequiresConfirmation() throws {
        let scratch = try Scratch(), c = controller(scratch)
        let file = try scratch.file("a"), folder = try scratch.folder("out")
        try c.journals.persist(JobJournal(id: UUID(), kind: .copy, sources: [file], destination: folder))
        try FileManager.default.moveItem(at: folder, to: scratch.path("away"))
        let summary = RecoverySummary(controller: c, plans: c.recoveryPlans())
        let content = try #require(summary.window.contentView)
        let discard = try #require(views(content, ClosureButton.self).first { $0.title == "Discard…" })
        var response = NSApplication.ModalResponse.abort
        summary.presentDecision = { alert, answer in
            #expect(alert.buttons.first?.title == "Cancel" && alert.buttons.last?.title == "Discard")
            answer(response)
        }
        discard.performClick(nil)
        #expect(c.journals.all().count == 1)
        response = .alertSecondButtonReturn
        discard.performClick(nil)
        #expect(c.journals.all().isEmpty && scratch.read("a") != nil)
    }

    @Test func destructiveResumeRechecksAfterConfirmation() throws {
        let scratch = try Scratch(), c = controller(scratch)
        let file = try scratch.file("a", "initial")
        try c.journals.persist(JobJournal(id: UUID(), kind: .delete, sources: [file], destination: nil))
        let summary = RecoverySummary(controller: c, plans: c.recoveryPlans())
        let content = try #require(summary.window.contentView)
        let resume = try #require(views(content, ClosureButton.self).first { $0.title == "Resume" })
        #expect(resume.keyEquivalent.isEmpty)
        var respond: ((NSApplication.ModalResponse) -> Void)?
        summary.presentDecision = { alert, answer in
            #expect(alert.buttons.first?.title == "Cancel" && alert.buttons.last?.hasDestructiveAction == true)
            #expect(alert.buttons.last?.keyEquivalent == "")
            respond = answer
        }
        resume.performClick(nil)
        #expect(c.activities.isEmpty)
        try Data("changed".utf8).write(to: file)
        let confirm = try #require(respond)
        confirm(.alertSecondButtonReturn)
        #expect(c.activities.isEmpty && c.journals.all().count == 1 && scratch.read("a") == "changed")
    }

    @Test func verifiedResumeRunsOnlySelectedJob() async throws {
        let scratch = try Scratch(), c = controller(scratch)
        let folder = try scratch.folder("out")
        for name in ["a", "b"] {
            let file = try scratch.file("src/" + name, name)
            try c.journals.persist(JobJournal(id: UUID(), kind: .copy, sources: [file], destination: folder))
        }
        let plans = c.recoveryPlans().sorted { ($0.sources.first?.path ?? "") < ($1.sources.first?.path ?? "") }
        try #require(plans.count == 2 && plans.allSatisfy(\.canResume))
        let summary = RecoverySummary(controller: c, plans: plans)
        let content = try #require(summary.window.contentView)
        let resume = try #require(views(content, ClosureButton.self).first { $0.title == "Resume" })
        resume.performClick(nil)
        let finished = await eventually { scratch.read("out/a") == "a" && c.activities.allSatisfy { $0.state.isEnded } }
        #expect(finished && scratch.read("out/b") == nil)
        #expect(c.journals.all().contains { $0.id == plans[1].id })
    }
}
