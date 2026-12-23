import AppKit
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

@MainActor @Suite(.serialized, .isolatedSettings) struct ProgressMotionTests {
    @Test func bandRespondsToResizeAndReducedMotionWithoutNewProgress() throws {
        _ = NSApplication.shared
        let saved = Animator.reducesMotion
        defer { Animator.reducesMotion = saved }
        Animator.reducesMotion = { false }
        let progress = ThinProgressView(label: "Copy")
        progress.frame = CGRect(x: 0, y: 0, width: 100, height: 8)
        progress.isIndeterminate = true
        progress.layoutSubtreeIfNeeded()
        let layer = try #require(progress.subviews.first?.subviews.first?.layer)
        func end() -> CGFloat? { (layer.animation(forKey: "indeterminate") as? CABasicAnimation)?.toValue as? CGFloat }
        #expect(end() == 115)
        progress.frame.size.width = 400
        progress.layoutSubtreeIfNeeded()
        #expect(end() == 445)
        Animator.reducesMotion = { true }
        progress.redrawAll()
        #expect(end() == nil)
        progress.layoutSubtreeIfNeeded()
        #expect(end() == nil)
        Animator.reducesMotion = { false }
        progress.redrawAll()
        progress.layoutSubtreeIfNeeded()
        #expect(end() == 445)
        progress.isPaused = true
        #expect(end() == nil && progress.accessibilityValueDescription() == "Paused")
        progress.isIndeterminate = false
        progress.fraction = 0.42
        #expect(progress.accessibilityValueDescription() == "Paused, 42 percent")
    }
}
