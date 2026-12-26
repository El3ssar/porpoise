import Foundation
import PorpoiseCore

extension Activity {
    public var hasTransferFailures: Bool { state == .failed || !errors.isEmpty || verification?.ok == false }

    /// Local Undo and recovery checks have their own records. Replaying their
    /// source URLs as a fresh transfer would bypass those records.
    public var requiresReviewBeforeRetry: Bool {
        if retryUnsafe { return true }
        guard sources.allSatisfy(\.isFileURL), destination?.isFileURL != false, retryTransfer == nil else { return false }
        return kind == .delete || kind == .trash || (job == nil && cloudTitle != nil && openingName == nil)
            || (job != nil && state == .interrupted)
    }
}

/// A transfer's shared text and actions; AppKit surfaces only render this snapshot.
public struct ActivityPresentation {
    public let title: String
    public let detailLine: String
    /// The current network, power or transfer wait, without repeated progress amounts.
    public var notice: String? { transfer.notice }
    public let transfer: TransferSummary
    public let compactStatus: String
    public let progressActions: [ActivityAction]
    public let actions: [ActivityAction]
    public var fraction: Double { transfer.fraction }
    public let hasFailures: Bool
    public let showsProgress: Bool
    public var isIndeterminate: Bool { transfer.isIndeterminate }
    public let isPaused: Bool
    public var compactAction: ActivityAction? { actions.first { $0 == .failures } ?? actions.first { $0 == .pause || $0 == .resume || $0 == .retry } }

    public init(_ activity: Activity) {
        title = Self.title(of: activity)
        transfer = activity.transferSummary
        let hasFailures = activity.hasTransferFailures
        self.hasFailures = hasFailures
        if activity.state == .completed {
            detailLine = Self.summary(activity).replacingOccurrences(of: " — ", with: " · ")
            compactStatus = hasFailures ? "Completed with errors" : "Completed"
        } else {
            let status = Self.status(of: activity, transfer: transfer)
            detailLine = status.detail.replacingOccurrences(of: " — ", with: " · ")
            compactStatus = status.compact
        }
        let actions = Self.actions(for: activity)
        self.actions = actions
        // The progress card also offers manual recovery of interrupted work,
        // unless its sources must first go through Undo or journal review.
        var offered = hasFailures && !actions.contains(.failures) ? [.failures] + actions : actions
        if activity.state == .interrupted && !activity.requiresReviewBeforeRetry { offered.insert(.retry, at: 0) }
        progressActions = offered
        showsProgress = activity.state.isActive || activity.state == .queued
        isPaused = activity.state == .paused
    }

    public static func aggregateFraction(_ activities: [Activity]) -> Double {
        guard !activities.isEmpty else { return 1 }
        let total = activities.reduce(0.0) { $0 + Double($1.progress?.totalBytes ?? 0) }
        let fraction =
            total > 0
            ? activities.reduce(0.0) { $0 + Double($1.progress?.doneBytes ?? 0) } / total
            : activities.reduce(0.0) { $0 + $1.fraction } / Double(activities.count)
        return min(activities.contains(where: \.unconfirmedTransfer) ? 0.99 : 1, max(0, fraction))
    }

    public static func quotedRange(in title: String) -> NSRange? {
        guard let start = title.firstIndex(of: "“"), let end = title[start...].firstIndex(of: "”") else { return nil }
        return NSRange(start...end, in: title)
    }

    static func title(of a: Activity) -> String {
        let cloudTitle = a.cloudTitle, openingName = a.openingName, sources = a.sources, destination = a.destination, kind = a.kind
        if let cloudTitle { return cloudTitle }
        if let openingName { return "Opening “\(openingName)”" }
        let n = sources.count == 1 ? "“\(Activity.name(sources[0]))”" : FileFormat.itemCount(sources.count)
        if kind == .trash { return "Moving \(n) to the Trash" }
        let dest = destination.map { " to \(Activity.name($0))" } ?? ""
        return "\(kind.verb) \(n)\(dest)"
    }

    /// Count selected sources separately from recursive file progress. Placement
    /// precedes verification and source removal, so it cannot establish a move.
    private static func localOutcome(_ a: Activity) -> String? {
        guard a.state.isEnded, let job = a.job, a.kind == .move || a.kind == .copy else { return nil }
        let reused = zip(a.sources, a.transferNotices).filter { source, notice in
            notice.alreadyCompleted && job.completedSources.contains(source)
        }.count
        let results = job.results.count
        let skipped = max(0, job.completedSources.count - results)
        let failed = job.failedSources.count
        let remaining = max(0, a.sources.count - job.completedSources.count - failed)
        var parts: [String] = []
        if a.state != .completed { parts.append(a.state.rawValue.capitalized) }
        if a.kind == .move {
            parts.append("Moved \(FileFormat.itemCount(job.movedItems.count))")
            let incomplete = a.placed.keys.filter { a.sources.indices.contains($0) && job.movedItems[a.sources[$0]] == nil }.count
            if incomplete > 0 { parts.append("\(incomplete) placed without a confirmed move") }
            let partial = max(0, results - job.movedItems.count - reused)
            if partial > 0 { parts.append("\(partial) \(partial == 1 ? "source" : "sources") still in place") }
        } else {
            parts.append("Copied \(FileFormat.itemCount(max(0, results - reused)))")
        }
        if reused > 0 { parts.append("\(reused) already completed") }
        if skipped > 0 { parts.append("\(skipped) skipped") }
        if failed > 0 { parts.append("\(failed) failed") }
        if remaining > 0 { parts.append("\(remaining) unfinished") }
        if let p = a.progress {
            if p.retainedCopies > 0 { parts.append("\(p.retainedCopies) copies retained with originals") }
            if p.replacedItems > 0 { parts.append("Replaced \(p.replacedItems) · Undo cannot restore replaced items") }
            if p.skippedIdenticalItems > 0 { parts.append("Skipped \(p.skippedIdenticalItems) identical (\(a.comparisonMethodTitle))") }
        }
        if a.control.excludedCount > 0 { parts.append("Excluded \(a.control.excludedCount) items") }
        if let first = a.errors.first { parts.append(first) }
        if let verification = a.verification { parts.append(verification.summary) }
        return parts.joined(separator: " · ")
    }

    static func status(of a: Activity) -> String {
        status(of: a, transfer: a.transferSummary).detail
    }

    /// Resolve both labels from one state transition. The compact line omits
    /// amounts and preflight text already shown elsewhere on the card.
    private static func status(of a: Activity, transfer: TransferSummary) -> (detail: String, compact: String) {
        let state = a.state, errors = a.errors, p = a.progress
        if state != .completed, let outcome = localOutcome(a) { return (outcome, state.rawValue.capitalized) }
        let amounts = p.map { $0.totalBytes > 0 ? "\(FileFormat.size($0.doneBytes)) of \(FileFormat.size($0.totalBytes))" : "" } ?? ""
        switch state {
        case .queued: return ("Waiting for other operations to finish", "Queued")
        case .paused: return (["Paused", amounts].filter { !$0.isEmpty }.joined(separator: " — "), "Paused")
        case .waiting: return ("Waiting for your answer", "Waiting for your answer")
        case .verifying: return ("Verifying the copies…", "Verifying…")
        case .running:
            if let wait = transfer.wait { return (wait, wait) }
            let message = transfer.notice.flatMap { $0 == a.transferNoticeText ? nil : $0 }
            if let p, p.phase == .preparing {
                let detail =
                    "Preparing… \(FileFormat.count(p.totalFiles)) \(p.totalFiles == 1 ? "file" : "files") · \(FileFormat.count(p.totalFolders)) \(p.totalFolders == 1 ? "folder" : "folders") · \(FileFormat.size(p.totalBytes))"
                return (detail, message ?? "Preparing…")
            }
            if let p, p.phase == .verifying {
                return ("Verifying move… \(FileFormat.size(p.verifiedBytes)) checked", message ?? "Verifying move…")
            }
            var parts: [String] = []
            if let notice = transfer.notice { parts.append(notice) }
            if let p, p.totalFiles > 0 {
                parts.append("\(FileFormat.count(p.doneFiles)) of \(FileFormat.count(p.totalFiles)) \(p.totalFiles == 1 ? "file" : "files")")
            }
            if !amounts.isEmpty { parts.append(amounts) }
            if let speed = transfer.speedText { parts.append(speed) }
            if let eta = transfer.timeLeftText, let p, p.totalBytes > 0 || p.totalFiles > 0 { parts.append(eta) }
            let detail = parts.joined(separator: " — ")
            let compact = message ?? [transfer.speedText, transfer.timeLeftText].compactMap { $0 }.joined(separator: " · ")
            return (detail, compact.isEmpty ? detail : compact)
        case .completed:
            let base = errors.isEmpty ? "Done" : "Done, with \(FileFormat.count(errors.count)) \(errors.count == 1 ? "error" : "errors")"
            let comparisonMethodTitle = a.comparisonMethodTitle
            var summary: [String] = []
            if a.control.excludedCount > 0 { summary.append("Excluded \(a.control.excludedCount) items") }
            if let p, p.replacedItems > 0 { summary.append("Replaced \(FileFormat.count(p.replacedItems))") }
            if let p, p.skippedIdenticalItems > 0 {
                summary.append("Skipped \(FileFormat.count(p.skippedIdenticalItems)) identical (\(comparisonMethodTitle))")
            }
            return ([([base] + summary).joined(separator: " · "), a.verification?.summary].compactMap { $0 }.joined(separator: ". "), "Completed")
        case .failed: return (errors.first ?? "Failed", "Failed")
        case .cancelled:
            return (errors.first ?? ((p?.retainedCopies ?? 0) > 0 ? "Cancelled — copy complete; original kept" : "Cancelled"), "Cancelled")
        case .interrupted: return ("Interrupted. Review remaining work before retrying.", "Interrupted")
        }
    }

    public static func summary(_ activity: Activity) -> String {
        if let outcome = localOutcome(activity) { return outcome }
        if activity.job == nil && activity.cloudTitle != nil && activity.requiresReviewBeforeRetry {
            return activity.errors.isEmpty ? status(of: activity) : activity.errors.joined(separator: "\n")
        }
        // Opening a cloud file downloads it: nothing was copied anywhere the person chose.
        if activity.state == .completed, activity.openingName != nil, activity.errors.isEmpty {
            let bytes = activity.progress?.doneBytes ?? 0
            return bytes > 0 ? "Downloaded \(FileFormat.size(bytes))" : "Downloaded"
        }
        // What went, by name, as Finder says it.
        if activity.state == .completed, activity.errors.isEmpty, activity.kind == .trash || activity.kind == .delete, !activity.sources.isEmpty {
            let n = activity.sources.count
            let what = n == 1 ? "“\(Activity.name(activity.sources[0]))”" : FileFormat.itemCount(n)
            return activity.kind == .trash ? "Moved \(what) to the Trash" : "Deleted \(what)"
        }
        guard activity.state == .completed, activity.kind == .copy || activity.kind == .move,
            let progress = activity.progress
        else {
            return status(of: activity)
        }
        let count = progress.copiedItems
        var parts = [
            "\(activity.kind == .move ? "Moved" : "Copied") \(FileFormat.itemCount(count))"
                + (activity.destination.map { " to " + Activity.name($0) } ?? "")
        ]
        if !activity.errors.isEmpty {
            parts.append("\(FileFormat.count(activity.errors.count)) couldn’t be \(activity.kind == .move ? "moved" : "copied")")
        }
        if progress.replacedItems > 0 { parts.append("replaced \(FileFormat.count(progress.replacedItems))") }
        if progress.skippedIdenticalItems > 0 {
            parts.append("skipped \(FileFormat.count(progress.skippedIdenticalItems)) identical (\(activity.comparisonMethodTitle))")
        }
        return [parts.joined(separator: " · "), activity.verification?.summary].compactMap { $0 }.joined(separator: ". ")
    }

    private static func actions(for a: Activity) -> [ActivityAction] {
        if a.state.isEnded && a.requiresReviewBeforeRetry {
            return a.errors.isEmpty ? [] : [.failures]
        }
        let actions: [ActivityAction]
        switch a.state {
        case .queued: actions = [.earlier, .later, .cancel]
        case .running: actions = (a.canPause ? [.pause] : []) + [.cancel]
        case .paused: actions = [.resume, .cancel]
        case .waiting, .verifying: actions = [.cancel]
        case .failed: actions = [.failures, .retry]
        case .completed:
            actions =
                (a.errors.isEmpty ? [] : [.failures]) + (a.failedSources.isEmpty ? [] : [.retry])
                + (a.destination?.isFileURL == true ? [.reveal] : [])
        case .cancelled: actions = [.resume] + (a.destination?.isFileURL == true ? [.reveal] : [])
        case .interrupted: actions = a.destination?.isFileURL == true ? [.reveal] : []
        }
        return !a.errors.isEmpty && !actions.contains(.failures) ? [.failures] + actions : actions
    }
}

public enum ActivityAction: CaseIterable, Equatable, Sendable {
    case pause, resume, cancel, earlier, later, failures, retry, reveal
    public var symbol: String {
        switch self {
        case .pause: return "pause.fill"
        case .resume: return "play.fill"
        case .cancel: return "stop.fill"
        case .earlier: return "arrow.up"
        case .later: return "arrow.down"
        case .failures: return "exclamationmark.bubble"
        case .retry: return "arrow.clockwise"
        case .reveal: return "folder"
        }
    }
    public var help: String {
        switch self {
        case .pause: return "Pause (resumes from where it stopped)"
        case .resume: return "Resume"
        case .cancel: return "Stop"
        case .earlier: return "Start earlier"
        case .later: return "Start later"
        case .failures: return "Show failures"
        case .retry: return "Try the failed items again"
        case .reveal: return "Show the destination"
        }
    }
}

public enum EditActivityAction: CaseIterable, Equatable, Sendable {
    case keepBoth, openBoth, replace, send, show
    public func title(service: String) -> String {
        switch self {
        case .keepBoth: return "Keep Both"
        case .openBoth: return "Open Both"
        case .replace: return "Replace with Mine"
        case .send: return "Send Now"
        case .show: return "Show in Folder"
        }
    }
    public func help(service: String) -> String {
        switch self {
        case .keepBoth: return "Add your version next to \(service)’s as a separate file"
        case .openBoth: return "Open your version and \(service)’s side by side to compare them"
        case .replace: return "Make your version the current one; \(service)’s stays in the file’s version history"
        case .send: return "Try sending your saved changes to \(service) again"
        case .show: return "Show the file in its \(service) folder"
        }
    }
    public static func actions(for mark: CloudEditMark) -> [Self] {
        switch mark {
        case .conflict: return [.keepBoth, .openBoth, .replace]
        case .unsent: return [.send]
        default: return [.show]
        }
    }
}
