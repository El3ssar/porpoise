import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import Testing

@testable import Porpoise

/// Compares the actual browser's backdrop renderer against exposed pixels from the
/// original 2x reference images. This is intentionally a component test only.
@MainActor @Suite(.serialized, .isolatedSettings) struct GlassReferenceTests {
    private static let key = "PORPOISE_GLASS_REFERENCES"
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PORPOISE_GLASS_REFERENCES"] != nil))
    func backdrop() throws {
        _ = NSApplication.shared
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment[Self.key]))
        let oldContrast = Theme.systemIncreasesContrast, oldOpaque = TintedMaterialView.reducesTransparency
        Theme.systemIncreasesContrast = { false }
        TintedMaterialView.reducesTransparency = { false }
        defer { Theme.systemIncreasesContrast = oldContrast; TintedMaterialView.reducesTransparency = oldOpaque }
        let root = RootView(frame: CGRect(x: 0, y: 0, width: 1200, height: 750))
        for dark in [false, true] {
            for id in 1...7 {
                let bitmap = try #require(
                    NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1500, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                        isPlanar: false,
                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                let ctx = try #require(NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext)
                let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
                ctx.translateBy(x: 0, y: 1500); ctx.scaleBy(x: 2, y: -2)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                appearance.performAsCurrentDrawingAppearance { root.draw(root.bounds) }
                // The conflict scene composites a neutral scrim. This is reference setup,
                // not a check of the actual modal presentation.
                if id == 7 {
                    let overlay = NSColor(rgb: 11, 18, 30, dark ? 0.42 : 0.23)
                    ctx.setFillColor(overlay.cgColor)
                    ctx.fill(root.bounds)
                }
                NSGraphicsContext.restoreGraphicsState()
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                let capture = try #require(NSBitmapImageRep(data: png))
                let name = "A-\(id)-\(dark ? "dark":"light").png"
                let reference = try #require(NSBitmapImageRep(data: Data(contentsOf: dir.appendingPathComponent(name))))
                #expect(reference.pixelsWide == 2400 && reference.pixelsHigh == 1500)
                for x in [125, 350, 527, 695, 931, 1090] {
                    let actual = try #require(capture.colorAt(x: x * 2, y: 2)?.usingColorSpace(.sRGB))
                    let expected = try #require(reference.colorAt(x: x * 2, y: 2)?.usingColorSpace(.sRGB))
                    #expect(actual.hexString == expected.hexString, "\(name), x=\(x) · \(actual.hexString) vs \(expected.hexString)")
                }
            }
        }
    }
}
