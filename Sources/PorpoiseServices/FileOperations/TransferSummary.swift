import Foundation
import PorpoiseCore

/// Immutable detail for compact transfer surfaces. Unknown recursive counts remain nil.
public struct TransferSummary: Sendable {
    public let currentName: String
    /// Processed entries, including skips/reuse. Label these as processed, not newly copied/created.
    public let completedFiles: Int
    public let totalFiles: Int?
    public let completedFolders: Int?
    public let totalFolders: Int?
    public let doneBytes: Int64
    public let totalBytes: Int64
    /// The bar, percentage and accessibility value all use this same display fraction.
    public let fraction: Double
    public let isIndeterminate: Bool
    public let notice: String?
    /// A drive or environment wait supersedes even preparation and verification.
    let wait: String?
    public let elapsed: TimeInterval
    public let bytesPerSecond: Double?
    public let averageBytesPerSecond: Double?
    public let speedText: String?
    public let timeLeftText: String?
    public let speedSamples: [TransferSpeedSample]
}

extension Activity {
    public var transferSummary: TransferSummary { transferSummary(at: Date()) }

    public func transferSummary(at date: Date) -> TransferSummary {
        let p = progress
        let driveWait = transferWait
        let wait = environmentNotice ?? driveWait
        let message = wait ?? notice
        let measuring = state == .running && p?.phase == .transferring && message == nil
        let displayed = state == .completed && !hasTransferFailures ? 1 : min(1, max(0, fraction))
        let indeterminate =
            !state.isEnded
            && (driveWait != nil || p?.phase == .preparing || p?.phase == .verifying
                || (displayed <= 0 && state.isActive) || state == .queued)
        let known = p?.countsAreComplete == true
        let elapsed = startedAt.map { max(0, (finishedAt ?? date).timeIntervalSince($0)) } ?? 0
        // A live average based on buffered bytes is misleading during a drive wait.
        // Completed averages include the time spent finishing the transfer.
        let average = elapsed > 0 && driveWait == nil ? Double(p?.transferredBytes ?? 0) / elapsed : nil
        return TransferSummary(
            currentName: p?.currentName ?? "", completedFiles: max(0, p?.doneFiles ?? 0),
            totalFiles: known ? p?.totalFiles : nil, completedFolders: known ? p?.doneFolders : nil,
            totalFolders: known ? p?.totalFolders : nil, doneBytes: max(0, p?.doneBytes ?? 0), totalBytes: max(0, p?.totalBytes ?? 0),
            fraction: displayed, isIndeterminate: indeterminate, notice: message, wait: wait, elapsed: elapsed,
            bytesPerSecond: measuring && rate.hasSpeedEstimate ? rate.bytesPerSecond : nil,
            averageBytesPerSecond: average,
            speedText: measuring && rate.hasSpeedEstimate ? rate.speedText : nil,
            timeLeftText: measuring ? rate.timeLeftText : nil, speedSamples: speedHistory.samples)
    }
}
