import AppKit
import PorpoiseCore
import PorpoiseServices

/// Calm states for cloud folders: an inline message with the one thing to do, never an alert.
extension ViewContainer {
    /// `retry`: the account's status may follow the failed listing by a moment; look once more.
    func showCloudState(retry: Bool = true) {
        let accounts = CloudAccounts.shared
        guard let account = accounts.account(for: model.location) else {
            if model.loadError != nil {
                messageBar.show("The account this folder belongs to isn’t connected.", error: false, action: "Connect…") { [weak self] in
                    ConnectSheet.run(window: self?.window) { [weak self] in self?.setURL($0) }
                }
            }
            return
        }
        let name = "\(accounts.title(account.id)) (\(account.email))"
        switch account.status {
        case .signInNeeded:
            offlineNotice = nil
            let folder = model.location, visit = visits
            reconnectVisit = (folder, account.id)
            messageBar.show("Sign in to \(name) again to continue.", error: false, action: "Sign In…") { [weak self] in
                guard let self, self.isCurrentVisit(visit, folder, account), self.reconnectVisit?.location == folder else { return }
                _ = accounts.signInAgain(account.id, openBrowser: ConnectSheet.openBrowser) { [weak self] result in
                    guard let self, self.isCurrentVisit(visit, folder, account),
                        self.reconnectVisit?.account == account.id, self.reconnectVisit?.location == folder
                    else { return }
                    switch result {
                    case .success: self.cloudAccountsChanged()
                    case .failure(.failed(let message)): self.messageBar.show(message, error: true)
                    default: break
                    }
                }
            }
        case .offline:
            // The saved listing stays browsable; the message goes by itself when the connection is back.
            messageBar.show(accounts.offlineMessage(for: model.location, hasListing: model.loadError == nil), error: false)
            offlineNotice = account.id
            reconnectVisit = (model.location, account.id)
        case .ok:
            guard let e = model.loadError else {
                if !account.canWrite, !Self.writeBannerDismissed.contains(account.id), messageBar.isHidden { showWriteAccessBanner() }
                return
            }
            if retry {
                // Only if the pane is still there: by then it may show a local folder that failed in its own way.
                let location = model.location
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.model.location == location else { return }
                    self.showCloudState(retry: false)
                }
                return
            }
            // A shared folder kept as a place that went away (unshared or deleted): offer to remove the place.
            if let place = PlacesModel.shared.userEntries.first(where: { $0.url == model.location }) {
                messageBar.show("“\(place.title)” is no longer shared with you, or was deleted.", error: false, action: "Remove from Places") {
                    [weak self] in
                    PlacesModel.shared.remove(place)
                    self?.messageBar.dismiss()
                }
            } else {
                messageBar.show(e, error: true)
            }
        }
    }

    /// An account's status changed (offline, back online, signed out): the folder's message follows, and a folder shown
    /// from its saved listing while offline is read again once the connection is back.
    func cloudAccountsChanged() {
        guard PlacesModel.isCloud(model.location), let account = CloudAccounts.shared.account(for: model.location) else { return }
        switch account.status {
        case .offline:
            // The listing's own failure (shown before the account was known to be offline) gives way to the calm line.
            let listingError = model.loadError.map { messageBar.text == $0 } ?? false
            if offlineNotice == nil, messageBar.isHidden || !messageBar.isError || listingError { showCloudState(retry: false) }
        case .signInNeeded:
            if offlineNotice != nil || reconnectVisit?.account != account.id || reconnectVisit?.location != model.location {
                showCloudState(retry: false)
                needsLayout = true
            }
        case .ok:
            guard let visit = reconnectVisit else { return }
            reconnectVisit = nil
            offlineNotice = nil
            guard visit.location == model.location, visit.account == account.id else { return }
            if messageBar.text.hasPrefix("You’re offline") || messageBar.text.hasPrefix("Sign in to ") { messageBar.dismiss() }
            needsLayout = true
            if let reconnectReload { reconnectReload(visit.location) } else { reload() }
        }
        updateStatus()
    }

    /// Drive found changes made elsewhere in this account: the folder shows them in place (a search keeps its results).
    func driveChanged(account: String) {
        guard CloudAccounts.shared.backend?.accountID(for: model.location) == account, !model.isSearching else { return }
        // Coalesced: one poll can report several pages of changes.
        let visit = visits, folder = model.location
        guard driveReloadPending != visit else { return }
        driveReloadPending = visit
        DispatchQueue.main.async { [weak self] in
            guard let self, self.driveReloadPending == visit else { return }
            self.driveReloadPending = nil
            guard self.visits == visit, self.model.location == folder, !self.model.isSearching,
                CloudAccounts.shared.backend?.accountID(for: folder) == account
            else { return }
            self.reload()
        }
    }

    private func isCurrentVisit(_ visit: Int, _ folder: URL, _ account: CloudAccount) -> Bool {
        guard visits == visit, model.location == folder,
            let current = CloudAccounts.shared.account(for: folder)
        else { return false }
        return current.id == account.id && current.provider == account.provider
    }

    /// Accounts whose "Allow changes" banner was closed this session (it then shows again only when a change is tried).
    nonisolated(unsafe) static var writeBannerDismissed: Set<String> = []

    /// The account was connected when Porpoise could only read: one calm line, and the browser step to allow changes.
    func showWriteAccessBanner() {
        let accounts = CloudAccounts.shared
        guard let account = accounts.account(for: model.location) else { return }
        let id = account.id, visit = visits, folder = model.location
        messageBar.show(
            "Allow Porpoise to make changes to \(accounts.title(id)) (\(account.email)) to create, rename and move items here.", error: false,
            action: "Allow Changes…",
            handler: { [weak self] in
                guard let self, self.isCurrentVisit(visit, folder, account) else { return }
                self.messageBar.show("Continue in your browser to allow changes…", error: false)
                _ = accounts.requestWriteAccess(id, openBrowser: ConnectSheet.openBrowser) { [weak self] result in
                    guard let self, self.isCurrentVisit(visit, folder, account) else { return }
                    switch result {
                    case .success:
                        self.messageBar.show("Porpoise can now make changes to \(accounts.title(id)).", error: false)
                        self.reload()
                    case .failure(.failed(let message)): self.messageBar.show(message, error: true)
                    case .failure: self.showWriteAccessBanner()
                    }
                    self.needsLayout = true
                }
            })
        messageBar.closeHandler = { Self.writeBannerDismissed.insert(id) }
        needsLayout = true
    }
}
