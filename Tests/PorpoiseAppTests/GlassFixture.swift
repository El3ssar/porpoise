import AppKit
import PorpoiseServices
import PorpoiseTestSupport

/// Synthetic photo series for the glass comparison scenes. All URLs are owned by the caller's scratch directory.
@MainActor func glassJapan(_ scratch: Scratch) throws -> URL {
    let pictures = "Home/Pictures/"
    for name in ["Desktop", "Documents", "Downloads", "Movies", "Music"] { try scratch.folder("Home/" + name) }
    for name in ["Fieldwork", "Iceland", "Studio"] { try scratch.folder(pictures + name) }
    let source = [
        "Originals", "References", "Sketches", "Cedar.png", "Coast.png", "Dusk.png", "Fuji.png", "Moon.png", "Valley.png", "Palette.ase",
        "Print notes.md", "Series.pdf", "Specs.txt", "Textures.zip",
    ]
    let target = [
        "2024", "2025", "Proofs", "Cedar.png", "Coast.png", "Moon.png", "Valley.png", "Checklist.pdf", "Contact sheet.pdf", "Dimensions.txt",
        "Paper samples.zip", "Press notes.md",
    ]
    let images = ["Fuji.png", "Cedar.png", "Moon.png", "Valley.png", "Coast.png", "Dusk.png"]
    let sizes = [84, 62, 58, 91, 72, 65]
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
    for destination in [false, true] {
        let directory = pictures + (destination ? "Prints/" : "Japan/")
        for (i, name) in (destination ? target : source).enumerated() {
            let path = directory + name
            let idx = source.firstIndex(of: name) ?? i
            let older = destination && name == "Cedar.png"
            let date: Date
            if older || idx >= 8 {
                date = calendar.date(from: DateComponents(year: 2026, month: 6, day: older ? 10 : 12, hour: 12))!
            } else if idx < 3 {
                date = calendar.date(bySettingHour: 10, minute: 32 - idx * 5, second: 0, of: today)!
            } else {
                date = calendar.date(bySettingHour: 16, minute: 48 - idx * 3, second: 0, of: yesterday)!
            }
            let url: URL
            if i < 3 {
                url = try scratch.folder(path)
            } else if let artwork = images.firstIndex(of: name) {
                url = scratch.path(path)
                let bytes = (older ? 54 : sizes[artwork]) * 100_000
                // Keep the original PNG payload. Sparse padding beyond IEND reproduces the displayed file size.
                let data = try autoreleasepool { try glassImage(artwork) }
                try data.write(to: url, options: .withoutOverwriting)
                if bytes > data.count {
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.truncate(atOffset: UInt64(bytes))
                    try handle.close()
                }
                if artwork < 3 { try FinderTags.set([artwork == 1 ? "Orange" : "Green"], on: url) }
            } else {
                url = try scratch.file(path, size: name.hasSuffix(".zip") ? 118_000_000 : name.hasSuffix(".pdf") ? 2_600_000 : 12_000)
            }
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }
    return scratch.path(pictures + "Japan")
}

@MainActor private func glassImage(_ index: Int) throws -> Data {
    let width = index == 0 ? 6000 : 900, height = width * 2 / 3
    guard
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let cg = NSGraphicsContext(bitmapImageRep: rep)?.cgContext
    else { throw CocoaError(.fileWriteUnknown) }
    cg.translateBy(x: 0, y: CGFloat(height))
    cg.scaleBy(x: 1, y: -1)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
    printArt(index, CGRect(x: 0, y: 0, width: width, height: height))
    guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    return data
}

@MainActor private func printArt(_ index: Int, _ rect: CGRect) {
    guard let c = NSGraphicsContext.current?.cgContext, rect.width > 0, rect.height > 0 else { return }
    c.saveGState()
    defer { c.restoreGState() }
    c.clip(to: rect)
    let scale = max(rect.width / 600, rect.height / 400)
    c.translateBy(x: rect.midX - 300 * scale, y: rect.midY - 200 * scale)
    c.scaleBy(x: scale, y: scale)
    var seed = UInt64(index + 100)
    func rnd(_ n: CGFloat = 1) -> CGFloat {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return n * CGFloat(seed >> 40) / 16777216
    }
    func col(_ x: Int, _ a: CGFloat = 1) -> CGColor {
        CGColor(red: CGFloat(x >> 16) / 255, green: CGFloat(x >> 8 & 255) / 255, blue: CGFloat(x & 255) / 255, alpha: a)
    }
    func grad(_ a: Int, _ b: Int, _ y: CGFloat, _ h: CGFloat) {
        let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [col(a), col(b)] as CFArray, locations: [0, 1])!
        c.drawLinearGradient(g, start: CGPoint(x: 0, y: y), end: CGPoint(x: 0, y: y + h), options: [])
    }
    func disk(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ k: Int) {
        c.setFillColor(col(k))
        c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }
    func shape(_ points: [CGFloat], _ k: Int, _ alpha: CGFloat = 1) {
        c.beginPath()
        for i in stride(from: 0, to: points.count, by: 2) {
            let p = CGPoint(x: points[i], y: points[i + 1])
            if i == 0 { c.move(to: p) } else { c.addLine(to: p) }
        }
        c.closePath()
        c.setFillColor(col(k, alpha)); c.fillPath()
    }
    func ridge(_ ys: [CGFloat], _ k: Int, _ amplitude: CGFloat = 4, _ floor: CGFloat = 410) {
        var path: [CGFloat] = [0, floor]
        for x in stride(from: 0, through: 600, by: 3) {
            let pos = CGFloat(ys.count - 1) * CGFloat(x) / 600
            let i = min(Int(pos), ys.count - 2)
            let y = ys[i] + (ys[i + 1] - ys[i]) * (pos - CGFloat(i))
            path += [CGFloat(x), y + rnd(amplitude)]
        }
        path += [600, floor]
        shape(path, k)
    }
    func pine(_ x: CGFloat, _ y: CGFloat, _ height: CGFloat, _ k: Int) {
        let lean = rnd(0.08) - 0.04
        let xt = x + height * lean, yt = y - height
        let w = height * 0.015
        shape([x - w, y, xt, yt, x + w, y], k)
        for i in 0..<18 {
            let t = CGFloat(i) / 20
            let a = yt + t * height, b = xt - t * height * lean
            let d = (i % 2 == 0 ? 1.0 : -1.0) * (0.03 + 0.21 * t) * height
            let length = d * (0.6 + rnd(0.45))
            let dy = (0.1 + rnd(0.06)) * height
            shape(
                [b - w * 0.6, a, b + length, a + dy, b + length * 0.52, a + dy * 0.84, b + length * 0.75, a + dy * 1.14, b - d * 0.13, a + dy * 0.9],
                k)
        }
    }
    func haze(_ k: Int, _ top: CGFloat, _ height: CGFloat) {
        for _ in 0..<13 {
            let x = rnd(800) - 150, y = top + rnd(height), w = 36 + rnd(170)
            shape([x, y, x + w * 0.38, y - 1 - rnd(4), x + w * 0.7, y - 2, x + w, y + 1, x + w * 0.2, y + rnd(3)], k, 0.28 + rnd(0.4))
        }
    }
    func sea(_ y: CGFloat, _ a: Int, _ b: Int, _ sx: CGFloat, _ sun: Int) {
        grad(a, b, y, 401 - y)
        for _ in 0..<270 {
            let x = rnd(600), h = rnd(400 - y)
            c.setFillColor(col(rnd() < 0.52 ? 0xfff9cd : b, 0.08 + rnd(0.27)))
            c.fill(CGRect(x: x, y: y + h, width: rnd(40) + 1, height: 0.6 + rnd(1.7)))
        }
        for _ in 0..<110 {
            let t = rnd(), w = 5 + rnd(75) * (1 - t)
            c.setFillColor(col(sun, 0.08 + rnd(0.7) * (1 - t)))
            c.fill(CGRect(x: sx - w / 2 + (rnd() - 0.5) * (45 + 100 * t), y: y + t * (400 - y), width: w, height: rnd(3) + 0.4))
        }
    }
    func gulls(_ x: CGFloat, _ y: CGFloat, _ k: Int) {
        for j in 0..<4 {
            let a = x + CGFloat(j) * 21, b = y + rnd(28), d = 4 + rnd(8)
            shape([a - d, b - 3, a - 2, b - 2, a, b, a + 4, b - 4, a + d, b - 5, a, b + 2], k)
        }
    }
    switch index % 6 {
    case 0:
        grad(0xf4c593, 0xffecc8, 0, 400)
        disk(406, 117, 77, 0xeb4d2d)
        haze(0xffefd7, 68, 95)
        ridge([133, 111, 144, 167, 158, 180, 158, 171, 140, 130, 128], 0xa9abb0)
        ridge([226, 207, 200, 185, 158, 124, 85, 81, 128, 172, 196, 215, 212], 0x416887, 2)
        shape(
            [
                199, 158, 251, 123, 300, 85, 350, 81, 403, 132, 424, 151, 372, 124, 384, 146, 342, 112, 348, 130, 320, 112, 284, 143, 297, 117, 257,
                148, 270, 121,
            ], 0xffefd9)
        shape([350, 82, 403, 131, 493, 193, 371, 170, 324, 134], 0x202c53, 0.32)
        ridge([139, 144, 164, 185, 209, 221, 229, 199, 191, 182, 156], 0x285777)
        ridge([200, 182, 186, 211, 243, 235, 254, 232, 224, 193], 0x143e58)
        sea(247, 0xb0d0bf, 0x236277, 401, 0xffd097)
        ridge([256, 272, 283, 310, 354, 416, 436, 451, 433, 397, 382, 346, 312], 0x0b263e, 6)
        for _ in 0..<26 { let x = rnd(198); pine(x, 275 + x * 0.44, 25 + rnd(95), 0x0b263e) }
        pine(62, 318, 262, 0x0b263e); pine(153, 346, 192, 0x0b263e)
        pine(566, 382, 119, 0x0b263e)
        gulls(455, 76, 0x3b4053)
    case 1:
        grad(0x9fcbc0, 0xfff4bc, 0, 320)
        disk(242, 125, 58, 0xfff7cc)
        haze(0xfffee5, 50, 128)
        ridge([50, 119, 161, 142, 193, 178, 132, 165, 143], 0x78a896, 6)
        ridge([126, 167, 203, 195, 223, 192, 142, 88, 52], 0x427e6f, 6)
        ridge([125, 153, 197, 245, 242, 273, 325, 339, 382], 0x225d54, 9)
        for _ in 0..<130 { let x = rnd(600); pine(x, 162 + x * 0.46, 15 + rnd(78), 0x225d54) }
        haze(0xe4f6c3, 235, 68)
        ridge([368, 345, 333, 310, 295, 250, 184], 0x103f40)
        for _ in 0..<110 { let x = rnd(600); pine(x, 414 - x * 0.3, 30 + rnd(100), 0x103f40) }
        for x: CGFloat in [24, 75, 136, 446, 521, 579] { pine(x, 420, 220 + rnd(250), 0x092e32) }
        gulls(267, 78, 0x194446)
    case 2:
        grad(0x181935, 0xb383b3, 0, 400)
        for _ in 0..<170 { disk(rnd(600), rnd(220), 0.4 + rnd(1.4), 0xffead5) }
        disk(172, 105, 47, 0xffe6bd)
        ridge([145, 203, 191, 204, 163, 137, 156, 111, 182, 199, 176], 0x755990)
        ridge([159, 192, 219, 218, 191, 160, 197, 160, 100, 159, 186], 0x443d79)
        ridge([203, 236, 255, 254, 251, 221, 209, 194, 163], 0x242448)
        sea(256, 0xb595cf, 0x272455, 172, 0xffebdc)
        ridge([310, 352, 399, 420, 420, 377, 343, 333, 278, 257], 0x121933)
        for _ in 0..<54 { let x = rnd(200); pine(600 - x, 283 + x * 0.61, 42 + rnd(127), 0x121933) }
    case 3:
        grad(0xffcc88, 0xfff7d8, 0, 400)
        disk(394, 114, 64, 0xfff5c5)
        haze(0xfff6dd, 62, 81)
        ridge([140, 134, 164, 142, 128, 168, 173, 136, 152], 0xe39c51)
        ridge([186, 192, 203, 206, 182, 163, 153, 150, 155], 0xbf6933)
        ridge([179, 170, 181, 212, 230, 258, 268, 249, 245], 0xffbf32)
        ridge([310, 295, 282, 260, 223, 211, 203, 179, 174], 0xe57d20)
        ridge([232, 235, 247, 261, 288, 310, 312, 299, 277], 0x8e4829)
        ridge([335, 348, 336, 313, 297, 282, 270, 259, 251], 0x5c392c)
        for i in 0..<14 { pine(328 + CGFloat(i) * 10, 306 - CGFloat(i) * 2, 45 + rnd(51), 0x5c392c) }
        ridge([329, 300, 291, 304, 339, 353, 403], 0x2e3332)
        gulls(150, 82, 0x53332d)
    case 4:
        grad(0x218fa9, 0xc0ebe4, 0, 250)
        disk(330, 102, 50, 0xfff4d0)
        haze(0xfffefa, 33, 96)
        ridge([150, 152, 138, 169, 186, 202, 198, 174, 128], 0x4ea2ad)
        sea(195, 0x1d859f, 0x6feed4, 330, 0xffffee)
        ridge([115, 135, 150, 201, 218, 230, 271, 289, 314, 366, 377], 0x12607a, 5, 243)
        shape([0, 154, 124, 175, 182, 232, 93, 260, 0, 266], 0x123752)
        shape([0, 119, 121, 143, 151, 184, 64, 165, 0, 165], 0x758840)
        shape([0, 270, 96, 272, 186, 299, 70, 287, 145, 324, 238, 363, 342, 400, 0, 400], 0xfff2d6)
        shape([0, 282, 115, 318, 165, 362, 288, 400, 0, 400], 0xf3b772)
        ridge([426, 439, 428, 411, 389, 328, 275, 251, 231], 0x123752)
        gulls(416, 105, 0x0f4361)
    default:
        grad(0x644786, 0xff9394, 0, 194)
        grad(0xff9394, 0xffc497, 194, 112)
        disk(300, 192, 82, 0xffdaae)
        haze(0xff9f9b, 92, 115)
        ridge([140, 193, 191, 211, 235, 241, 232, 214, 178, 153], 0xb25279)
        ridge([156, 207, 225, 230, 254, 263, 259, 227, 232, 212], 0x712e60)
        sea(261, 0xf8848b, 0x562755, 300, 0xffddb4)
        ridge([261, 292, 303, 361, 413, 432, 405, 326, 299, 247], 0x342040)
        for _ in 0..<22 { let x = rnd(145); pine(x, 284 + x * 0.61, 29 + rnd(113), 0x342040) }
        for _ in 0..<16 { let x = rnd(90); pine(600 - x, 257 + x * 0.88, 40 + rnd(130), 0x342040) }
        gulls(226, 117, 0x52254c)
    }
    c.saveGState()
    c.setBlendMode(.softLight)
    c.setAlpha(0.22)
    let w = 750, h = 500
    var noise = [UInt8](repeating: 0, count: w * h)
    var state: UInt32 = 931
    for n in 0..<noise.count { state = state &* 1664525 &+ 1013904223; noise[n] = UInt8(state >> 24) }
    if let src = CGDataProvider(data: Data(noise) as CFData),
        let grain = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: 0), provider: src, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    {
        c.interpolationQuality = .none
        c.draw(grain, in: CGRect(x: 0, y: 0, width: 600, height: 400))
    }
    c.restoreGState()
}
