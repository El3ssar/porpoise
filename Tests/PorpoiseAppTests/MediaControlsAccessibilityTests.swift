import AVFoundation
import AppKit
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

@MainActor @Suite(.isolatedSettings) struct MediaControlsAccessibilityTests {
    @Test func unknownDurationAndDetachClearPreviousPosition() throws {
        _ = NSApplication.shared
        let controls = MediaControls(frame: .zero)
        let slider = try #require(controls.subviews.compactMap { $0 as? NSSlider }.first)
        let player = AVPlayer()
        defer { controls.detach(); withExtendedLifetime(player) {} }

        func checkReset() {
            #expect(!slider.isEnabled)
            #expect(slider.doubleValue == 0)
            #expect(slider.toolTip == nil)
            #expect(slider.accessibilityValueDescription()?.contains("1:20") != true)
        }

        for detach in [false, true] {
            controls.attach(player, duration: 80)
            try #require(slider.isEnabled)
            #expect(slider.toolTip?.contains("1:20") == true)
            #expect(slider.accessibilityValueDescription()?.contains("1:20") == true)
            slider.doubleValue = 0.5
            if detach {
                controls.detach()
            } else {
                controls.attach(player, duration: nil)
            }
            checkReset()
        }
    }
}
