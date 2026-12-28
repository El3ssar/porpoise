import AppKit
import PorpoiseCore
import PorpoiseServices
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import Porpoise

@MainActor func captureSplit(_ dark: Bool, _ wc: MainWindowController) async throws {
    try #require(Settings.isTesting)
    let window = try #require(wc.window)
    let tab = wc.tab
    let pane = tab.primary
    let japan = pane.url
    let pictures = japan.deletingLastPathComponent()
    let home = pictures.deletingLastPathComponent()
    let places = tab.navigators[0].places
    let oldHeight = PanelSize.terminalHeight.stored
    let preview = Settings.shared.columnsShowPreview
    let infoPreview = Settings.shared.infoShowPreview
    let photos = Settings.shared.previewImages
    defer {
        wc.showTerminal = false
        if let oldHeight {
            PanelSize.terminalHeight.restore(oldHeight)
        } else {
            Settings.store.removeObject(forKey: PanelSize.terminalHeight.rawValue)
        }
        Settings.shared.columnsShowPreview = preview
        Settings.shared.infoShowPreview = infoPreview
        Settings.shared.previewImages = photos
        pane.setMode(.details)
        wc.rebuildPanels()
    }
    // Disable the process before any panel attachment can call follow(). SwiftTerm
    // consumes a recorded byte stream directly, with no executable or pseudo-tty.
    wc.terminal.terminate()
    tab.openSplit(url: pictures.appendingPathComponent("Prints"), animated: false)
    let destination = try #require(tab.secondary)
    destination.delegate = wc
    tab.setActive(secondary: false)
    tab.setSplitShare(0.5)
    PanelSize.terminalHeight.restore(172)
    wc.showTerminal = true
    wc.rebuildPanels()
    wc.syncToActiveView()
    window.makeFirstResponder(pane.list)
    window.layoutIfNeeded()
    wc.terminal.attachTerminal(shell: "zsh", directory: "~/Pictures/Japan")
    let accent = Theme.palette(dark: dark)[.accent]
    let muted = Theme.palette(dark: dark)[.secondaryText]
    func ansi(_ color: ThemeColor) -> String { "\u{1B}[38;2;\(color.red);\(color.green);\(color.blue)m" }
    let prompt = ansi(accent) + "\u{1B}[1mJapan\u{1B}[0m " + ansi(muted) + "❯ \u{1B}[0m"
    for _ in 0..<100 where destination.model.items.count < 12 { try await Task.sleep(for: .milliseconds(25)) }
    try #require(destination.model.items.count >= 12)
    try await Task.sleep(for: .milliseconds(180))
    window.layoutIfNeeded()
    let emulator = wc.terminal.terminalView.getTerminal()
    try #require(emulator.cols > 50 && emulator.rows >= 5)
    wc.terminal.terminalView.feed(
        text: prompt + "sips -g pixelWidth -g pixelHeight Fuji.png\r\n" + ansi(muted)
            + "~/Pictures/Japan/Fuji.png\r\n  pixelWidth:  6000\r\n  pixelHeight: 4000\r\n" + prompt)
    try #require(String(decoding: emulator.getBufferAsData(), as: UTF8.self).contains("pixelHeight"))
    wc.terminal.terminalView.needsDisplay = true
    for navigator in tab.navigators { navigator.places = places }
    try GlassCapture.save(window, scene: 2, dark: dark)

    wc.showTerminal = false
    tab.closeSplit(closeActive: false, animated: false)
    wc.rebuildPanels()
    Settings.shared.columnsShowPreview = true
    Settings.shared.infoShowPreview = true
    Settings.shared.previewImages = true
    pane.setURL(home, addToHistory: false)
    for _ in 0..<100 where pane.model.isLoading { try await Task.sleep(for: .milliseconds(25)) }
    pane.setMode(.columns)
    window.layoutIfNeeded()
    let browser = try #require(pane.columnBrowser)
    pane.setURL(japan, addToHistory: false)
    for _ in 0..<100 where pane.model.isLoading || pane.model.items.count < 14 { try await Task.sleep(for: .milliseconds(25)) }
    let fuji = try #require(pane.model.items.first { $0.url.lastPathComponent == "Fuji.png" })
    pane.list.select(fuji.url)
    wc.syncToActiveView()
    window.makeFirstResponder(pane.list)
    window.layoutIfNeeded()
    try #require(await poll(timeout: 12) { Thumbnails.shared.thumbnail(for: fuji, size: 256) != nil })
    try await Task.sleep(for: .milliseconds(260))
    try #require(browser.folders.count == 3)
    tab.navigators[0].places = places
    try GlassCapture.save(window, scene: 13, dark: dark)
}

@MainActor @Suite(.serialized, .isolatedSettings) struct TerminalPresentationTests {
    @Test func switchThemeKeepsTheTerminalSurface() throws {
        _ = NSApplication.shared
        let panel = TerminalPanel(frame: CGRect(x: 0, y: 0, width: 979, height: 172))
        panel.terminate()
        let view = panel.terminalView
        panel.attachTerminal(shell: "zsh", directory: "~/Pictures/Japan")
        panel.layout()
        let header = try #require(panel.subviews.compactMap { $0 as? TerminalHeader }.first)
        #expect(header.frame.height == 36 && !header.isHidden)
        #expect(view.lineSpacing == 1.35)
        #expect(view.frame.minY == 48 && view.frame.minX == 22)
        var alternate = DesignTheme.glass
        alternate.name = "Alternate measurements"
        alternate.metrics["terminalHeaderHeight"] = 46
        Settings.shared.updateAppearance {
            $0.designThemes = [alternate]; $0.themeName = alternate.name
        }
        Theme.lookChanged()
        panel.layout()
        #expect(header.frame.height == 46)
        #expect(view.frame.minY == 58 && panel.terminalView === view)
        Settings.shared.updateAppearance { $0.themeName = AppearanceTheme.systemName }
        Theme.lookChanged()
        panel.layout()
        #expect(header.isHidden && view.frame.minY == 3)
        #expect(view.lineSpacing == 1)
        #expect(view.superview === panel)
    }
}
