import AppKit
import PorpoiseServices

/// An editing session lives only for the duration of this sheet. Never put a stored secret
/// in a settings control, a placeholder, or a search index.
@MainActor final class BoxRegistrationEditor {
    let client = NSTextField()
    let secret = NSSecureTextField()
    private let alert = NSAlert()
    private let currentID: String

    init() {
        currentID = (Settings.store.string(forKey: "boxClientID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        client.stringValue = currentID.isEmpty ? (BoxApplicationSecret.savedClientID() ?? "") : currentID
        client.isEditable = client.stringValue.isEmpty
        client.isSelectable = true
        client.placeholderString = "Client ID"
        client.setAccessibilityLabel("Box client ID")
        secret.placeholderString = currentID.isEmpty ? "Client secret" : "New client secret"
        secret.setAccessibilityLabel("Box client secret")
        alert.messageText = "Box Registration"
        alert.informativeText =
            "Use an OAuth app you control in the Box Developer Console. Porpoise stores the secret in Keychain and sends it only to Box for authorization."
        let fields = NSStackView(views: [client, secret])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = Tokens.Space.s
        for field in [client, secret] { field.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        fields.frame.size = fields.fittingSize
        alert.accessoryView = fields
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if !currentID.isEmpty {
            let remove = alert.addButton(withTitle: "Remove Registration")
            remove.hasDestructiveAction = true
            remove.isEnabled = !BoxApplicationSecret.hasSavedAccounts()
            if !remove.isEnabled { alert.informativeText += " Disconnect your Box accounts before removing the registration." }
        }
        alert.window.initialFirstResponder = client.isEditable ? client : secret
    }

    func apply(_ response: NSApplication.ModalResponse, registrationInUse: @MainActor () -> Bool) throws {
        defer { secret.stringValue = "" }
        guard response == .alertFirstButtonReturn || response == .alertThirdButtonReturn else { return }
        guard currentID == (Settings.store.string(forKey: "boxClientID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw CloudOAuthError.configuration
        }
        if response == .alertThirdButtonReturn {
            guard !currentID.isEmpty, !BoxApplicationSecret.hasSavedAccounts() else { throw CloudOAuthError.configuration }
            guard !registrationInUse() else { throw CloudConnectionError.busy }
            try BoxApplicationSecret.remove(clientID: currentID)
        } else {
            try BoxApplicationSecret.configure(clientID: client.stringValue, secret: secret.stringValue)
        }
    }

    func present(on window: NSWindow, changed: @escaping () -> Void) {
        alert.beginSheetModal(for: window) { [self] response in
            do {
                try apply(response) { BoxAccountStore.shared.connecting || !BoxAccountStore.shared.accounts.isEmpty }
                changed()
            } catch {
                let failure = NSAlert()
                failure.messageText = "Couldn’t update the Box registration"
                failure.informativeText =
                    "Check the client ID and secret, finish any pending sign-in and allow Keychain access. To remove the registration, disconnect any Box accounts first."
                failure.beginSheetModal(for: window)
            }
        }
    }
}
