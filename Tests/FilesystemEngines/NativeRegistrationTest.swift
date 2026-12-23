import Foundation

@main
struct NativeRegistrationTest {
    static func main() {
        let id = "top.qisw.volisle.filesystem"
        let path = "/Applications/Porpoise Drivers/Volisle.app/Contents/Extensions/VolisleFS.appex"
        let row = "    \(id)(0.9.28)    UUID    2026-01-01 +0000    \(path)"
        func eligible(_ output: String) -> Bool {
            Registration.registered(output, identifier: id, path: path)
        }
        precondition(eligible(row + "\n  (1 plug-in)\n"))
        precondition(eligible("+" + row))
        for marker in ["-", "!", "=", "?"] { precondition(!eligible(marker + row)) }
        precondition(!eligible(row + "\n" + row))
        precondition(!eligible(row + ".other"))
        precondition(!eligible(row.replacingOccurrences(of: id, with: id + ".other")))
        precondition(!eligible(""))
    }
}
