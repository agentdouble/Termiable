import AppKit
import NativeChromium
import NativePasswords
import SwiftUI

@MainActor
public final class ChromiumPageView: NSView {
    public let pageID: UUID
    private let engine: ChromiumEngine
    private let address = NSTextField()
    private let back = NSButton()
    private let forward = NSButton()
    private let reload = NSButton()
    private let downloads = NSButton()
    private let passwords = NSButton()
    private var passwordPopover: NSPopover?
    private var humanMonitor: Any?
    private let content = NSView()
    private let overlay = ChromiumNoticeView()
    private let progress = NSProgressIndicator()
    private let message = NSTextField(wrappingLabelWithString: "Préparation de Chrome…")
    private let retry = NSButton(title: "Réessayer", target: nil, action: nil)
    private let continueNavigation = NSButton(title: "Ouvrir ce site", target: nil, action: nil)
    private let reviewAction = NSButton(title: "Voir la demande", target: nil, action: nil)
    private var opening: Task<Void, Never>?
    private var ready = false
    private var dialog: NSAlert?
    private var surface: ChromiumSurface { engine.surface(pageID) }

    init(engine: ChromiumEngine, pageID: UUID) {
        self.engine = engine; self.pageID = pageID
        super.init(frame: NSRect(x: 0, y: 0, width: 1024, height: 740))
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        setAccessibilityElement(false)
        setAccessibilityLabel("Chrome")
        for (button, symbol, label, action) in [
            (back, "chevron.left", "Précédent", #selector(goBack)),
            (forward, "chevron.right", "Suivant", #selector(goForward)),
            (reload, "arrow.clockwise", "Recharger", #selector(reloadPage)),
            (downloads, "arrow.down.circle", "Téléchargements", #selector(openDownloads)),
            (passwords, "key.fill", "Password for Agents", #selector(openPasswords))
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.isBordered = false; button.target = self; button.action = action
            button.toolTip = label; button.setAccessibilityLabel(label)
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
        address.placeholderString = "Rechercher ou saisir une adresse"
        address.setAccessibilityLabel("Adresse")
        address.font = NSFont.systemFont(ofSize: 12)
        address.target = self; address.action = #selector(navigate)
        address.cell?.isScrollable = true
        address.cell?.usesSingleLineMode = true
        let toolbar = NSStackView(views: [back, forward, reload, address, passwords, downloads])
        toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        progress.style = .spinning; progress.controlSize = .small
        progress.startAnimation(nil)
        message.alignment = .center
        message.font = .systemFont(ofSize: 13)
        message.maximumNumberOfLines = 4
        retry.target = self; retry.action = #selector(retryOpening)
        retry.isHidden = true
        continueNavigation.target = self; continueNavigation.action = #selector(continueToSite)
        continueNavigation.isHidden = true
        reviewAction.target = self; reviewAction.action = #selector(openPasswords)
        reviewAction.isHidden = true
        overlay.orientation = .vertical; overlay.spacing = 12
        overlay.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        overlay.addArrangedSubview(progress); overlay.addArrangedSubview(message); overlay.addArrangedSubview(retry); overlay.addArrangedSubview(continueNavigation)
        overlay.addArrangedSubview(reviewAction)
        for view in [toolbar, content, overlay] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor), toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: topAnchor), toolbar.heightAnchor.constraint(equalToConstant: 38),
            content.topAnchor.constraint(equalTo: toolbar.bottomAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            overlay.centerXAnchor.constraint(equalTo: content.centerXAnchor), overlay.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            overlay.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            overlay.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            overlay.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
        ])
        engine.onState[pageID] = { [weak self] in self?.refresh() }
        engine.passwords.prompts[pageID] = { [weak self] in self?.openPasswords() }
        humanMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.window?.isKeyWindow == true,
                      event.type == .leftMouseDown || (event.type == .keyDown && event.keyCode == 36) else { return }
                let inside = event.type == .leftMouseDown
                    ? self.content.bounds.contains(self.content.convert(event.locationInWindow, from: nil))
                    : (self.window?.firstResponder as? NSView)?.isDescendant(of: self.content) == true
                if inside && !self.isHiddenOrHasHiddenAncestor {
                    self.engine.notePopupGesture(self.pageID)
                    self.engine.passwords.gesture(self.pageID)
                }
            }
            return event
        }
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    deinit { opening?.cancel(); if let humanMonitor { NSEvent.removeMonitor(humanMonitor) } }

    public func focus() {
        if presentDialogIfNeeded() { return }
        if engine.tabs[pageID]?.url == "about:blank" { window?.makeFirstResponder(address); address.selectText(nil) }
        else { mc_focus(pageID.uuidString) }
    }
    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            if event.charactersIgnoringModifiers == "l" {
                window?.makeFirstResponder(address); address.selectText(nil); return true
            }
            if event.charactersIgnoringModifiers == "r" { reloadPage(); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            if let surface = engine.existingSurface(pageID), surface.superview === content { engine.park(surface) }
            if let dialog { self.dialog = nil; window?.endSheet(dialog.window) }
        }
        super.viewWillMove(toWindow: newWindow)
    }
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, engine.tabs[pageID] != nil else { return }
        mount()
        if !ready { beginOpening() }
    }
    override public func layout() {
        super.layout()
        if let surface = engine.existingSurface(pageID), surface.superview === content { surface.frame = content.bounds }
    }
    private func mount() {
        surface.isPresented = true
        surface.frame = content.bounds
        surface.autoresizingMask = [.width, .height]
        content.addSubview(surface)
    }
    private func beginOpening() {
        guard opening == nil else { return }
        message.stringValue = "Préparation de Chrome…"
        overlay.isHidden = false; retry.isHidden = true; progress.isHidden = false
        progress.startAnimation(nil)
        opening = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await engine.open(pageID); ready = true
            }
            catch { engine.errors[pageID] = error.localizedDescription }
            opening = nil
            refresh()
        }
    }
    private func refresh() {
        guard let tab = engine.tabs[pageID] else { return }
        if window?.firstResponder !== address.currentEditor() { address.stringValue = tab.url == "about:blank" ? "" : tab.url }
        let state = engine.loading[pageID] ?? (false, false, false)
        back.isEnabled = ready && state.1; forward.isEnabled = ready && state.2
        reload.isEnabled = ready
        let reloadLabel = state.0 ? "Arrêter" : "Recharger"
        reload.image = NSImage(systemSymbolName: state.0 ? "xmark" : "arrow.clockwise", accessibilityDescription: reloadLabel)
        reload.toolTip = reloadLabel; reload.setAccessibilityLabel(reloadLabel)
        continueNavigation.isHidden = true
        reviewAction.isHidden = true
        if let destination = engine.blockedNavigations[pageID], let origin = ChromiumPasswords.origin(destination) {
            message.stringValue = "Continuer vers \(origin) ?"
            overlay.isHidden = false; retry.isHidden = true; continueNavigation.isHidden = false
            progress.stopAnimation(nil); progress.isHidden = true
        } else if engine.pendingReviews.contains(pageID) {
            message.stringValue = "Action de l’agent à valider"
            overlay.isHidden = false; retry.isHidden = true; reviewAction.isHidden = false
            progress.stopAnimation(nil); progress.isHidden = true
        } else if let error = engine.errors[pageID] {
            message.stringValue = error; overlay.isHidden = false
            retry.isHidden = false; progress.stopAnimation(nil); progress.isHidden = true
        } else if ready { overlay.isHidden = true; progress.stopAnimation(nil) }
        if engine.dialogs[pageID] == nil, let dialog {
            self.dialog = nil
            window?.endSheet(dialog.window)
        }
        if engine.hasKeyboardFocus(pageID), !engine.automating.contains(tab.ownerID) { _ = presentDialogIfNeeded() }
    }
    private func presentDialogIfNeeded() -> Bool {
        guard let data = engine.dialogs[pageID], dialog == nil, let window, window.isKeyWindow,
              window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return false }
        let alert = NSAlert()
        alert.messageText = data["message"] as? String ?? "Message du site"
        alert.informativeText = data["origin"] as? String ?? ""
        alert.addButton(withTitle: "OK")
        let type = data["type"] as? Int ?? 0
        if type != 0 { alert.addButton(withTitle: "Annuler").keyEquivalent = "\u{1b}" }
        let input = NSTextField(string: data["initial"] as? String ?? "")
        if type == 2 { input.frame = NSRect(x: 0, y: 0, width: 300, height: 24); alert.accessoryView = input }
        dialog = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            guard let self, let alert, dialog === alert else { return }
            dialog = nil
            engine.resolveDialog(pageID, accept: response == .alertFirstButtonReturn, text: input.stringValue)
        }
        return true
    }
    @objc private func openPasswords() {
        guard window?.isVisible == true, !isHiddenOrHasHiddenAncestor else { return }
        if passwordPopover?.isShown == true { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PasswordPanel(model: engine.passwords.panel, origin: engine.tabs[pageID].flatMap { ChromiumPasswords.origin($0.url) }))
        passwordPopover = popover
        popover.show(relativeTo: passwords.bounds, of: passwords, preferredEdge: .minY)
    }
    @objc private func navigate() {
        do {
            let url = try ChromiumNavigation.url(for: address.stringValue)
            engine.errors.removeValue(forKey: pageID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do { await engine.passwords.humanNavigation(pageID); try await engine.navigate(pageID, to: url); focus() }
                catch { engine.errors[pageID] = error.localizedDescription; refresh() }
            }
        } catch { engine.errors[pageID] = error.localizedDescription; refresh() }
    }
    @objc private func continueToSite() {
        guard let destination = engine.blockedNavigations[pageID] else { return }
        Task { @MainActor [weak self] in
            guard let self, engine.blockedNavigations[pageID] == destination else { return }
            await engine.passwords.humanNavigation(pageID)
            do { try await engine.navigate(pageID, to: destination); focus() }
            catch { engine.errors[pageID] = error.localizedDescription; refresh() }
        }
    }
    @objc private func goBack() { Task { await engine.passwords.humanNavigation(pageID); mc_back(pageID.uuidString) } }
    @objc private func goForward() { Task { await engine.passwords.humanNavigation(pageID); mc_forward(pageID.uuidString) } }
    @objc private func reloadPage() {
        engine.errors.removeValue(forKey: pageID)
        if engine.loading[pageID]?.0 == true { mc_stop(pageID.uuidString) }
        else { mc_reload(pageID.uuidString) }
    }
    @objc private func openDownloads() { NSWorkspace.shared.open(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]) }
    @objc private func retryOpening() { engine.errors.removeValue(forKey: pageID); if ready { reloadPage() } else { beginOpening() } }
}
