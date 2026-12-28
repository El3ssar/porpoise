import Foundation

// Consume actual service records from a synthetic producer. Do not start a
// daemon, inspect a device, launch System Settings or grant a permission.
@main
struct NativeAccessTest {
    static func main() {
        for state: DriveSetup.Access in [.denied, .unconfirmed, .verified] {
            let text = readLine()!
            let pid = Int32(text.split(separator: " ")[0])!
            let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            precondition(DriveSetup.decode(text, pid: pid, user: getuid(), now: now) == state)
            precondition(DriveSetup.decode(text, pid: pid + 1, user: getuid(), now: now) == .unknown)
            precondition(DriveSetup.decode(text, pid: pid, user: getuid() + 1, now: now) == .unknown)
            precondition(DriveSetup.decode(text, pid: pid, user: getuid(), now: now + 901 * NSEC_PER_SEC) == .unknown)
            precondition(DriveSetup.decode(text, pid: pid, user: getuid(), now: 0) == .unknown)
        }
        for text in ["", "1 501 1 verified extra", "1 501 1 granted", "1 501 invalid verified"] {
            precondition(DriveSetup.decode(text, pid: 1, user: 501, now: 2) == .unknown)
        }
        precondition(!DriveSetup.verified([.unknown, .unknown]))
        for failed: DriveSetup.Access in [.denied, .checking, .unconfirmed, .offline] {
            precondition(!DriveSetup.verified([failed, .verified]))
            precondition(!DriveSetup.verified([.verified, failed]))
        }
        precondition(DriveSetup.verified([.verified, .unknown]))
        precondition(DriveSetup.verified([.unknown, .verified]))
        precondition(DriveSetup.verified([.verified, .verified]))
        precondition(DriveSetup.quietUpgrade(ready: true, states: [.unknown, .unknown]))
        precondition(DriveSetup.quietUpgrade(ready: true, states: [.verified, .unknown]))
        precondition(!DriveSetup.quietUpgrade(ready: false, states: [.unknown, .unknown]))
        precondition(!DriveSetup.quietUpgrade(ready: true, states: [.verified]))
        for failed: DriveSetup.Access in [.denied, .offline] {
            precondition(!DriveSetup.quietUpgrade(ready: true, states: [.unknown, failed]))
            precondition(!DriveSetup.quietUpgrade(ready: true, states: [failed, .verified]))
        }
        print("Drive access checks passed")
    }
}
