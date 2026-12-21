import AppKit
import PorpoiseCore
import PorpoiseFileSystem
import PorpoiseServices

extension MainWindowController {
    // MARK: Edit

    /// While typing (rename, location, search, filter), ⌘Z belongs to the text: file operations are undone from the views.
    @objc func undoFileOperation(_ sender: Any?) {
        if let text = typingUndoManager { text.undo(); return }
        FileOperationsController.shared.undo(window: window)
        view.reload()
    }

    @objc func redoFileOperation(_ sender: Any?) {
        if let text = typingUndoManager { text.redo(); return }
        FileOperationsController.shared.redo(window: window)
        view.reload()
    }

    /// The text field being edited, if any (the terminal handles its own keys).
    var typingUndoManager: UndoManager? {
        guard let text = window?.firstResponder as? NSTextView else { return nil }
        return text.undoManager
    }

    @objc func cut(_ sender: Any?) {
        guard hasSelection else { enterSelectionMode(prompt: "Select the files and folders that should be cut."); return }
        FileOperationsController.shared.copy(selectedURLs, cut: true)
    }

    @objc func copy(_ sender: Any?) {
        let urls = selectedURLs
        guard !urls.isEmpty else { enterSelectionMode(prompt: "Select the files and folders that should be copied."); return }
        FileOperationsController.shared.copy(urls, cut: false)
        // Cloud items have ids in their URLs: the name comes from the listing.
        let name = view.model.selectedItems.first?.name ?? urls[0].lastPathComponent
        view.statusBar.showMessage(urls.count == 1 ? "Copied “\(name)”." : "Copied \(urls.count) items.")
    }

    /// Paths of local items; full URLs (sftp://…, recent:/…) for everything else.
    @objc func copyLocation(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(LocationNaming.clipboardText(for: actionTargets), forType: .string)
        view.statusBar.showMessage("Copied the location to the clipboard.")
    }

    @objc func paste(_ sender: Any?) {
        var target = view.url
        let sel = view.model.selectedItems
        if (sender as? NSMenuItem)?.representedObject as? String == Self.pasteIntoFolder, sel.count == 1, sel[0].isBrowsableFolder {
            target = sel[0].url
        }
        let c = view
        if let why = CloudAccounts.shared.denial(.addItems, folder: target) { cloudDenied(why, in: c); return }
        FileOperationsController.shared.paste(into: target, window: window) { results in
            c.model.selection = Set(results)
            if let f = results.first { c.pendingSelect = f }
            c.reload()
        }
    }

    @objc func showFilterBar(_ sender: Any?) {
        guard !view.showsAirDrop else { return }
        if !view.filterBar.isHidden && window?.firstResponder === view.filterBar.field.currentEditor() {
            view.filterBarClosed(view.filterBar)
        } else {
            view.showFilterBar()
        }
    }

    @objc func showSearch(_ sender: Any?) {
        guard !view.showsAirDrop else { return }
        if !view.searchBar.isHidden && sender is FlatButton { view.searchBarClosed(view.searchBar) } else { view.showSearch() }
        syncToActiveView()
    }

    @objc override func selectAll(_ sender: Any?) {
        view.model.selection = Set(view.model.rows.map(\.item.url))
        view.list.needsDisplay = true
    }

    @objc func invertSelection(_ sender: Any?) {
        let all = Set(view.model.rows.map(\.item.url))
        view.model.selection = all.subtracting(view.model.selection)
        view.list.needsDisplay = true
    }

    @objc func toggleSelectionMode(_ sender: Any?) {
        view.selectionMode.toggle()
        window?.makeFirstResponder(view.list)
    }

    /// Actions triggered with nothing selected enter selection mode with a prompt (Dolphin 23.08+).
    func enterSelectionMode(prompt: String) {
        view.selectionMode = true
        view.selectionTop.prompt = prompt
        window?.makeFirstResponder(view.list)
    }

    @objc func copyToOtherView(_ sender: Any?) {
        guard let other = tab.inactive, !other.showsAirDrop, !view.showsAirDrop else { return }
        guard hasSelection else { enterSelectionMode(prompt: "Select the files and folders that should be copied to the other view."); return }
        FileOperationsController.shared.run(.copy, selectedURLs, to: other.url, window: window)
    }

    @objc func moveToOtherView(_ sender: Any?) {
        guard let other = tab.inactive, !other.showsAirDrop, !view.showsAirDrop else { return }
        guard hasSelection else { enterSelectionMode(prompt: "Select the files and folders that should be moved to the other view."); return }
        FileOperationsController.shared.run(.move, selectedURLs, to: other.url, window: window)
    }
}

extension MainWindowController {
    var folderHandoff: FolderHandoff {
        FolderHandoff(
            current: { [weak self] in
                guard let self, self.tabs.indices.contains(self.current), self.window?.isVisible == true,
                    !self.view.showsAirDrop, !self.view.model.isSearching
                else { return nil }
                return (self.view, self.view.model.location)
            },
            volume: { url in
                await Task.detached { () -> String? in
                    guard !MountTable.isNetwork(url.path), FileOperationsController.allowsShareRead(url),
                        let values = try? URL(fileURLWithPath: url.path, isDirectory: true)
                            .resourceValues(forKeys: [.volumeIsLocalKey, .volumeUUIDStringKey]),
                        values.volumeIsLocal == true
                    else { return nil }
                    return values.volumeUUIDString
                }.value
            },
            confirm: { folder in
                let alert = NSAlert()
                alert.messageText = "Copy this folder path?"
                alert.informativeText =
                    folder.path
                    + "\nPaste in Go to Folder (⇧⌘G) or drag the folder into a compatible Open or Save dialog. Navigate and confirm there."
                alert.addButton(withTitle: "Copy Path")
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            },
            copyPath: { path in
                NSPasteboard.general.clearContents()
                return NSPasteboard.general.setString(path, forType: .string)
            },
            cachedEligible: { [weak self] url in
                guard let model = self?.view.model, model.location == url else { return false }
                // MountTable uses the kernel's cached MNT_NOWAIT list only.
                return !model.isLoading && !model.locationVanished && !model.blockedByPrivacy
                    && model.loadError == nil && !MountTable.isNetwork(url.path)
            })
    }

    static func copyFolderForOpenSave(using handoff: FolderHandoff) async -> Bool { await handoff.copy() }

    @objc func copyFolderForOpenSave(_ sender: Any?) {
        Task { _ = await Self.copyFolderForOpenSave(using: folderHandoff) }
    }
}
