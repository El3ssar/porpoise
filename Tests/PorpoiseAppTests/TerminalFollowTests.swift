import AppKit
import Testing
@testable import Porpoise

@MainActor @Suite(.serialized) struct TerminalFollowTests {
    private let folder = URL(fileURLWithPath: "/one/two", isDirectory: true)

    @Test func navigationRetiresPendingCommands() throws {
        var state = TerminalFollowState()
        let remote = try #require(URL(string: "sftp://example.invalid/folder"))
        state.navigate(folder, enabled: true)
        #expect(state.command(for: "zsh", enabled: true) == " cd '/one/two'\r")
        state.navigate(remote, enabled: true)
        #expect(!state.local && state.target == nil)
        #expect(state.command(for: "zsh", enabled: true) == nil)
        state.navigate(folder, enabled: true)
        #expect(state.command(for: "zsh", enabled: false) == nil)
        state.navigate(folder, enabled: false)
        #expect(state.local && state.target == nil)
        #expect(state.command(for: "zsh", enabled: true) == nil)
    }

    @Test func commandsRequireKnownShellAndSafePath() {
        var state = TerminalFollowState()
        state.navigate(URL(fileURLWithPath: "/tmp/O'Brien $(input)", isDirectory: true), enabled: true)
        #expect(state.command(for: "bash", enabled: true) == " cd '/tmp/O'\\''Brien $(input)'\r")
        #expect(state.command(for: "fish", enabled: true) == " cd '/tmp/O\\'Brien $(input)'\r")
        #expect(state.command(for: "python", enabled: true) == nil)
        for control in ["\r", "\n", "\u{7f}", "\u{15}", "\u{1b}", "\u{85}"] {
            state.navigate(URL(fileURLWithPath: "/tmp/x" + control + "y", isDirectory: true), enabled: true)
            #expect(state.command(for: "zsh", enabled: true) == nil)
        }
    }

    @Test func swiftTermInputPausesUntilExplicitResume() {
        _ = NSApplication.shared
        // No process is started. Exercise the same SwiftTerm delegate path as keyboard and paste.
        let view = FollowingTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        var state = TerminalFollowState()
        view.onInput = { state.receivedInput() }
        state.navigate(folder, enabled: true)
        view.feed(text: "\u{1b}[6n")
        view.sendDirectory(" cd '/one/two'\r")
        #expect(!state.paused && state.target == folder)
        for input in [["draft"], ["cat <<EOF\r", "line\r"], ["\u{1b}[200~", "a\nb\r", "\u{1b}[201~"], ["\r"]] {
            state.navigate(folder, enabled: true)
            for part in input {
                view.send(txt: part)
                #expect(state.paused && state.target == nil)
            }
            state.navigate(folder, enabled: true)
            #expect(state.command(for: "zsh", enabled: true) == nil)
            state.resume()
            #expect(!state.paused && state.target == nil)
        }
        state.navigate(folder, enabled: true)
        #expect(state.command(for: "zsh", enabled: true) != nil)
    }
}
