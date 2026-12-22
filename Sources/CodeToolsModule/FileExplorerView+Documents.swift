import AppUI
import RemoteSSH
import AppKit

extension FileExplorerView {
    public func open(_ path: String, pinned: Bool, activate: Bool = true, opened: ((ExplorerDocument) -> Void)? = nil) {
        if let document = documents.first(where: { $0.path == path }) {
            if pinned { document.preview = false }
            if activate { select(document); if pinned { editor.focus() } }
            updateTabs(); publishState(); opened?(document); return
        }
        let token = UUID()
        if activate { request = token; message.stringValue = "Ouverture…" }
        perform({ [filesystem, recovery] () -> ExplorerDocument in
            if let draft = try recovery.load(path) {
                let document = ExplorerDocument(path: path, file: ExplorerFile(data: draft.original), preview: false)
                let edited = ExplorerDocument(path: path, file: ExplorerFile(data: draft.edited), preview: false)
                document.text = edited.text
                return document
            }
            return ExplorerDocument(path: path, file: try filesystem.read(path), preview: !pinned)
        }) { [weak self] document in
            guard let self else { return }
            if activate, request != token { return }
            // A second click can arrive before the first read completes.
            if let existing = documents.first(where: { $0.path == path }) { if activate { select(existing) }; opened?(existing); return }
            if document.preview, let index = documents.firstIndex(where: { $0.preview && !$0.dirty && $0 !== self.sideDocument }) { documents.remove(at: index) }
            documents.append(document)
            if activate { select(document); if pinned { editor.focus() } }
            else { updateTabs(); publishState() }
            message.stringValue = ""
            opened?(document)
        }
    }
    public func select(_ document: ExplorerDocument) {
        selected = document; editor.show(document); updateTabs(); selectInTree(document.path); publishState()
    }
    public func selectInTree(_ path: String) {
        for row in 0..<outline.numberOfRows where (outline.item(atRow: row) as? ExplorerNode)?.entry.path == path {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); return
        }
    }
    public func updateTabs() {
        for view in tabs.arrangedSubviews { tabs.removeArrangedSubview(view); view.removeFromSuperview() }
        for document in documents { tabs.addArrangedSubview(makeTab(document)) }
        guard window != nil else { return }
        layoutSubtreeIfNeeded()
        if let selected, let index = documents.firstIndex(where: { $0 === selected }), index < tabs.arrangedSubviews.count {
            let view = tabs.arrangedSubviews[index]; view.scrollToVisible(view.bounds)
        }
    }
    public func updateEditedTab(_ document: ExplorerDocument) {
        let currentTabs = tabs.arrangedSubviews
        guard let index = documents.firstIndex(where: { $0 === document }),
              currentTabs.indices.contains(index), let tab = currentTabs[index] as? ExplorerFileTab,
              tab.preview != document.preview || tab.dirty != document.dirty else { return }
        tabs.removeArrangedSubview(tab)
        tab.removeFromSuperview()
        tabs.insertArrangedSubview(makeTab(document), at: index)
    }
    private func makeTab(_ document: ExplorerDocument) -> ExplorerFileTab {
        let tab = ExplorerFileTab(document: document, selected: selected === document)
        tab.onSelect = { [weak self] in self?.select(document) }
        tab.onPin = { [weak self] in document.preview = false; self?.updateTabs(); self?.publishState() }
        tab.onClose = { [weak self] in self?.close(document) }
        return tab
    }
    public func save(_ document: ExplorerDocument?, completion: (() -> Void)? = nil) {
        guard let document else { return }
        guard document.dirty else { completion?(); return }
        guard saving.insert(document.id).inserted else { return }
        let data = document.encoded; let expected = ExplorerFile.fingerprint(document.original); let path = document.path
        perform({ [filesystem] in try filesystem.write(path, data: data, expected: expected) },
                failed: { [weak self] _ in self?.saving.remove(document.id) }) { [weak self] _ in
            guard let self else { return }
            saving.remove(document.id)
            document.markSaved(data); persistDraft(document); updateTabs(); publishState(); completion?()
        }
    }
    public func close(_ document: ExplorerDocument) {
        if document.dirty {
            let alert = NSAlert(); alert.messageText = "Enregistrer les modifications de « \(URL(fileURLWithPath: document.path).lastPathComponent) » ?"
            alert.informativeText = "Vos modifications seront perdues si vous ne les enregistrez pas."
            alert.addButton(withTitle: "Enregistrer"); alert.addCancelButton(); alert.addButton(withTitle: "Ne pas enregistrer").keyEquivalent = "d"
            present(alert) { [weak self] result in
                if result == .alertFirstButtonReturn { self?.save(document) { if !document.dirty { self?.remove(document) } } }
                else if result == .alertThirdButtonReturn { self?.remove(document) }
            }
        } else { remove(document) }
    }
    public func remove(_ document: ExplorerDocument) {
        guard let index = documents.firstIndex(where: { $0 === document }) else { return }
        draftWork.removeValue(forKey: document.id)?.cancel()
        do { try recovery.remove(document.path) } catch { show(error); return }
        documents.remove(at: index)
        if sideDocument === document { closeSide() }
        if selected === document {
            selected = documents.isEmpty ? nil : documents[min(index, documents.count - 1)]
            editor.show(selected)
        }
        updateTabs(); publishState()
    }
    public func splitEditor() {
        guard let selected else { return }; selected.preview = false
        sideDocument = selected
        if secondary.superview == nil {
            editors.addArrangedSubview(secondary)
            layoutSubtreeIfNeeded(); editors.adjustSubviews()
            editors.setPosition(editors.bounds.width / 2, ofDividerAt: 0)
        }
        secondary.show(selected); secondary.focus(); updateTabs(); publishState()
    }
    public func closeSide() { sideDocument = nil; secondary.show(nil); secondary.removeFromSuperview(); editors.adjustSubviews() }
    public func persistDraft(_ document: ExplorerDocument) {
        draftWork.removeValue(forKey: document.id)?.cancel()
        do { try recovery.save(document) } catch { show(error) }
    }
    public func scheduleDraft(_ document: ExplorerDocument) {
        draftWork[document.id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistDraft(document) }
        draftWork[document.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
    public func checkpoint() { documents.forEach { persistDraft($0) }; publishState() }
    public func publishState() {
        state.paths = documents.filter { !$0.preview || $0.dirty }.map(\.path)
        state.selectedPath = selected?.path; state.expandedPaths = expandedPaths.sorted()
        onState?(state)
    }
    public func perform<T>(_ work: @escaping () throws -> T, failed: ((Error) -> Void)? = nil, done: @escaping (T) -> Void) {
        queue.async { [weak self] in
            let result = Result(catching: work)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch result { case .success(let value): done(value); case .failure(let error): failed?(error); show(error) }
            }
        }
    }
    public func show(_ error: Error) { message.stringValue = error.localizedDescription; message.toolTip = error.localizedDescription }
    public func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window { alert.beginSheetModal(for: window, completionHandler: completion) }
        else { completion(alert.runModal()) }
    }

}
