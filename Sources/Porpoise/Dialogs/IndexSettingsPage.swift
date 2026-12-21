import AppKit
import PorpoiseServices

enum IndexSettingsPage {
    static func build(
        _ f: FormBuilder, index: SearchIndex = .shared,
        chooseContent: @escaping (@escaping ([URL]) -> Void) -> Void = chooseContentFolders
    ) {
        f.observe(SearchIndex.changed)
        func change(_ edit: (inout IndexConfiguration) -> Void) {
            var config = index.configuration; edit(&config); index.configure(config)
        }
        f.section("Instant search")
        f.check("Enable persistent filename index", index.configuration.enabled) { value in change { $0.enabled = value } }
        f.check("Automatically index local filenames", index.configuration.automaticLocalVolumes) { value in
            change { $0.automaticLocalVolumes = value }
        }
        f.note(
            "Automatic indexing covers accessible home and application folders and authorized internal and removable drives. "
                + "If access is uncertain, choose Allow Indexing and select a folder or the whole drive. "
                + "This remembers only that location for filename search. If macOS cannot restore access, select it again. "
                + "Network shares require an explicit folder selection. The index can list placeholder names without downloading their contents."
        )
        f.note(
            "Turn off automatic indexing to use only your selections. Turn off the filename index to stop all indexing. "
                + "Search walks the folder directly when protected folders or separate mounts leave gaps in coverage. Direct search also works with indexing off."
        )
        f.status("Index:", { (index.status.updated != nil, index.statusText) }, button: { "Rebuild" }) { refresh in
            index.configure(index.configuration, rebuild: true); refresh()
        }
        func chooseLocation(_ title: String, prompt: String, manual: Bool) {
            f.button(title) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = manual
                panel.prompt = prompt
                panel.begin { response in
                    guard response == .OK else { return }
                    let local = panel.urls.filter { manual && !$0.path.hasPrefix("/Volumes/") }
                    if !local.isEmpty {
                        change { $0.addFolders(local, to: \.roots) }
                        f.refresh()
                    }
                    for url in panel.urls where !local.contains(url) {
                        index.allowIndexing(url, manual: manual) { success in
                            if !success {
                                let alert = NSAlert()
                                alert.messageText = "Couldn’t verify access to \(url.lastPathComponent)."
                                alert.informativeText =
                                    "Indexing requires a readable local folder on an identifiable drive. For network shares, use Add Folder or Volume."
                                alert.runModal()
                            }
                            f.refresh()
                        }
                    }
                }
            }
        }
        f.value("Inactive selections") {
            let reasons = index.status.inactiveSelections
            return reasons.isEmpty ? "None" : reasons.joined(separator: "\n")
        }
        f.value("Whole drives needing access") {
            let paths = index.status.awaitingPermission
            return paths.isEmpty ? "None" : paths.joined(separator: "\n")
        }
        chooseLocation("Allow Indexing…", prompt: "Allow Indexing", manual: false)
        f.value("Allowed for filenames") { index.configuration.allowedFolders.joined(separator: "\n") }
        f.popup(
            "", items: { ["Remove permission…"] + index.configuration.allowedFolders }, 0,
            enabled: { !index.configuration.allowedFolders.isEmpty }
        ) { item in
            guard item > 0 else { return }
            change { $0.removePermission(at: item - 1) }
            f.refresh()
        }
        func folders(_ title: String, _ key: WritableKeyPath<IndexConfiguration, [String]>, prompt: String) {
            f.value(prompt == "Index" ? "Selected folders" : "Excluded folders") {
                index.configuration[keyPath: key].joined(separator: "\n")
            }
            f.popup(
                "", items: { ["Remove folder…"] + index.configuration[keyPath: key] }, 0,
                enabled: { !index.configuration[keyPath: key].isEmpty }
            ) { item in
                guard item > 0 else { return }
                change { config in
                    config.removeFolder(at: item - 1, from: key)
                }
                f.refresh()
            }
            let inactive = prompt == "Index" ? index.configuration.inactiveRoots : index.configuration.inactiveExclusions
            if !inactive.isEmpty {
                f.value(prompt == "Index" ? "Inactive folders" : "Inactive exclusions") { inactive.joined(separator: "\n") }
                f.note("These saved paths are invalid and have no effect. Add an absolute path to use them.")
            }
            f.button(prompt == "Index" ? "Add by Path…" : "Exclude by Path…") {
                let alert = NSAlert()
                alert.messageText = prompt == "Index" ? "Add a folder path" : "Exclude a folder path"
                alert.informativeText = "Enter one absolute path, even if the drive is disconnected. Semicolons are part of the name."
                if prompt == "Index" {
                    alert.informativeText += " Removable drives may require Allow Indexing when connected."
                } else {
                    alert.informativeText += " This path stays excluded even if a different drive uses the same name."
                }
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                alert.addButton(withTitle: prompt)
                alert.addButton(withTitle: "Cancel")
                while alert.runModal() == .alertFirstButtonReturn {
                    var config = index.configuration
                    if config.addPath(field.stringValue, to: key) {
                        index.configure(config)
                        f.refresh()
                        break
                    }
                    alert.informativeText = "Enter a full path starting with / or ~/ and avoid . or .. components."
                }
            }
            if prompt == "Index" {
                chooseLocation(title, prompt: prompt, manual: true)
                return
            }
            f.button(title) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = true
                panel.prompt = prompt
                panel.begin { response in
                    guard response == .OK else { return }
                    change { config in
                        config.addFolders(panel.urls, to: key)
                    }
                    f.refresh()
                }
            }
        }
        folders("Add Folder or Volume…", \.roots, prompt: "Index")
        f.note("Exclusions apply to each folder and everything inside it, including on reconnected drives.")
        folders("Exclude Folder or Volume…", \.exclusions, prompt: "Exclude")
        f.check("Exclude .git objects", index.configuration.excludeGitObjects) { value in change { $0.excludeGitObjects = value } }
        f.check("Exclude node_modules", index.configuration.excludeNodeModules) { value in change { $0.excludeNodeModules = value } }
        f.check(
            "Exclude build output (" + IndexConfiguration.buildFolderNames.joined(separator: ", ") + ")", index.configuration.excludeBuildOutput
        ) { value in change { $0.excludeBuildOutput = value } }
        f.check(
            "Exclude system and app data (" + IndexConfiguration.systemFolders.joined(separator: ", ") + ")", index.configuration.excludeSystemFolders
        ) { value in change { $0.excludeSystemFolders = value } }
        f.note("Apps and builds keep rewriting these folders; following them costs the index time and battery all day.")
        f.section("Content indexing")
        f.note(
            "Adding a content folder stores text candidates and their paths without enabling filename search indexing. Filename permissions and selections never add folders here. Files are verified at search time. Larger files and supported documents are searched directly. Removing a folder discards its index unless another selected folder covers it."
        )
        f.value("Content folders") { index.configuration.contentRoots.joined(separator: "\n") }
        f.popup(
            "", items: { ["Remove content folder…"] + index.configuration.contentRoots }, 0,
            enabled: { !index.configuration.contentRoots.isEmpty }
        ) { item in
            guard item > 0 else { return }
            change { $0.removeFolder(at: item - 1, from: \.contentRoots) }
            f.refresh()
        }
        f.button("Add Content Folder…") {
            chooseContent { urls in
                for url in urls {
                    index.allowContentIndexing(url) { success in
                        if !success {
                            let alert = NSAlert()
                            alert.messageText = "Couldn’t verify access to \(url.lastPathComponent)."
                            alert.informativeText = "Choose a readable folder on an identifiable local drive."
                            alert.runModal()
                        }
                        f.refresh()
                    }
                }
            }
        }
        f.section("Filename query syntax")
        f.note(
            "Terms are combined with AND. Use quotes for phrases: \"annual report\" ext:pdf. Operators: ext:pdf;txt, path:Documents, size:>10mb, dm:today, dm:>=2026-01-01, folder:, file:, regex:^report. Matching ignores case and accents."
        )
    }

    private static func chooseContentFolders(_ completion: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.prompt = "Index Contents"
        panel.begin { response in
            if response == .OK { completion(panel.urls) }
        }
    }
}
