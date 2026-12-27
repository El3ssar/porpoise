import CoreGraphics
import Foundation
import ImageIO

// swift scripts/compare-glass.swift <gallery root> <capture directory>
// Compare every RGBA pixel in the same color space. Missing captures and any differences fail.
enum ComparisonError: Error { case unreadable(URL), dimensions(URL), context }
let width = 2400, height = 1500
func pixels(_ url: URL) throws -> [UInt8] {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { throw ComparisonError.unreadable(url) }
    guard image.width == width && image.height == height else { throw ComparisonError.dimensions(url) }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    try bytes.withUnsafeMutableBytes { raw in
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ComparisonError.context }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}
guard CommandLine.arguments.count == 3 else { print("Expected gallery root and capture directory"); exit(2) }
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let dir = URL(fileURLWithPath: CommandLine.arguments[2])
var matches = 0, compared = 0
for id in 1...38 {
    for mode in ["light", "dark"] {
        let file = "A-\(id)-\(mode).png"
        autoreleasepool {
            do {
                let reference = try pixels(root.appendingPathComponent(id <= 7 ? "v2" : "glass").appendingPathComponent(file))
                let actual = try pixels(dir.appendingPathComponent(file))
                var changed = 0, absolute = 0
                for i in stride(from: 0, to: actual.count, by: 4) {
                    var error = 0
                    for j in i..<(i + 4) { error += abs(Int(reference[j]) - Int(actual[j])) }
                    if error > 0 { changed += 1 }
                    absolute += error
                }
                compared += 1
                if changed == 0 { matches += 1 }
                print(file, changed, "different pixels, mean absolute channel error", String(format: "%.3f", Double(absolute) / Double(actual.count)))
            } catch { print(file, error) }
        }
    }
}
print("\(compared)/76 compared, \(matches)/76 exact")
exit(matches == 76 ? 0 : 1)
