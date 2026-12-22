import AppKit
import AgentBrowserCore
import NativeChromium

@MainActor
public final class ChromiumEngine {
    public static let shared = ChromiumEngine()
    lazy var passwords = ChromiumPasswords(engine: self)
    public var onCreated: ((ChromiumTab) -> Void)?
    public var onChanged: ((ChromiumTab) -> Void)?
    public var onClosed: ((UUID) -> Void)?
    public var onShow: ((UUID) -> Void)?
    public var onAttentionChanged: ((UUID) -> Void)?
    public var onDownload: ((URL) -> Void)?
    public var ownerSession: ((UUID) -> UUID?)?
    public private(set) var tabs: [UUID: ChromiumTab] = [:]
    var onState: [UUID: () -> Void] = [:]
    var loading: [UUID: (Bool, Bool, Bool)] = [:]
    var errors: [UUID: String] = [:]
    private(set) var blockedNavigations: [UUID: String] = [:]
    private(set) var pendingReviews = Set<UUID>()
    var dialogs: [UUID: [String: Any]] = [:]
    private var surfaces: [UUID: ChromiumSurface] = [:]
    private var created = Set<UUID>()
    func hasLiveBrowser(_ id: UUID) -> Bool { created.contains(id) }
    private var nativePopups = Set<UUID>()
    private var nativePending = Set<UUID>()
    private var popupSelection: [UUID: UUID] = [:]
    private var popupGestures: [UUID: TimeInterval] = [:]
    var automating = Set<UUID>()
    private var timeouts: [Int: Task<Void, Never>] = [:]
    private var creation: [UUID: Task<Void, Error>] = [:]
    private var startup: Task<Void, Error>?
    private var ready: CheckedContinuation<Void, Error>?
    private var nextCommand = 0
    private var commandMethods: [Int: String] = [:]
    private var commands: [Int: (UUID, CheckedContinuation<[String: Any], Error>)] = [:]
    private var stopping = false
    private let parking: NSView = {
        let view = NSView(frame: NSRect(x: -10_000, y: 0, width: 1024, height: 700))
        view.setAccessibilityHidden(true)
        return view
    }()

    /// Keep every native CEF view in the same NSWindow, including background
    /// pages. Reparenting through a second window invalidates Chromium's AX tree.
    public func attach(to host: NSView) {
        guard parking.superview !== host else { return }
        host.addSubview(parking)
    }

    init() {}
    nonisolated public static var available: Bool { mc_compiled() != 0 }
    nonisolated public static func application() -> NSApplication {
        precondition(Thread.isMainThread)
        return Unmanaged<NSApplication>.fromOpaque(mc_application()!).takeUnretainedValue()
    }

    public func restore(_ saved: [ChromiumTab]) {
        for var tab in saved where tabs[tab.id] == nil {
            if (try? BrowserTools.validateURL(tab.url)) == nil { tab.url = "about:blank" }
            tabs[tab.id] = tab
        }
    }
    public func ownedTabs(_ owner: UUID) -> [ChromiumTab] {
        tabs.values.filter { $0.ownerID == owner }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
    public func create(owner: UUID, session: UUID, url: String = "about:blank") throws -> ChromiumTab {
        try BrowserTools.validateURL(url)
        let tab = ChromiumTab(sessionID: session, ownerID: owner, url: url)
        tabs[tab.id] = tab
        onCreated?(tab)
        return tab
    }
    public func view(for tab: ChromiumTab) -> ChromiumPageView {
        restore([tab])
        return ChromiumPageView(engine: self, pageID: tab.id)
    }

    func existingSurface(_ id: UUID) -> ChromiumSurface? { surfaces[id] }

    public func needsAttention(_ id: UUID) -> Bool {
        blockedNavigations[id] != nil || pendingReviews.contains(id)
    }

    func setNavigationApproval(_ url: String?, for id: UUID) {
        let previous = needsAttention(id)
        blockedNavigations[id] = url
        if previous != needsAttention(id) { onAttentionChanged?(id) }
        onState[id]?()
    }

    func setReviewPending(_ pending: Bool, for id: UUID) {
        let previous = needsAttention(id)
        if pending { pendingReviews.insert(id) }
        else { pendingReviews.remove(id) }
        if previous != needsAttention(id) { onAttentionChanged?(id) }
        onState[id]?()
    }

    func notePopupGesture(_ id: UUID) {
        guard let tab = tabs[id], !automating.contains(tab.ownerID) else { return }
        popupGestures[id] = ProcessInfo.processInfo.systemUptime
    }

    func clearPopupGestures(for owner: UUID) {
        for id in tabs.keys where tabs[id]?.ownerID == owner { popupGestures.removeValue(forKey: id) }
    }

    func hasKeyboardFocus(_ id: UUID) -> Bool {
        guard let surface = surfaces[id], surface.isPresented, !surface.isHiddenOrHasHiddenAncestor,
              let window = surface.window, window.isKeyWindow, let responder = window.firstResponder as? NSView else { return false }
        return responder === surface || responder.isDescendant(of: surface)
    }

    func surface(_ id: UUID) -> ChromiumSurface {
        if let existing = surfaces[id] { return existing }
        let surface = ChromiumSurface(id: id)
        surfaces[id] = surface
        park(surface)
        return surface
    }
    func park(_ surface: ChromiumSurface) {
        surface.isPresented = false
        surface.frame = NSRect(x: 0, y: 0, width: 1024, height: 700)
        parking.addSubview(surface)
    }

    private func start() async throws {
        guard !stopping else { throw BrowserFailure("Mimpli is closing.") }
        guard parking.window != nil else { throw BrowserFailure("Ouvrez l’espace de travail avant de naviguer.") }
        if let startup { try await startup.value; return }
        let task = Task { @MainActor in
            let location = try await ChromiumRuntime.prepare()
            try Task.checkCancellation()
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let profile = support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.agentdouble.termish.dev")
                .appendingPathComponent("AgentBrowser/EmbeddedChrome")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try await withCheckedThrowingContinuation { continuation in
                ready = continuation
                let error = mc_start(location.framework.path, location.helper.path, profile.path,
                                     chromiumEvent, chromiumPopup, Unmanaged.passUnretained(self).toOpaque())
                if let error {
                    ready = nil
                    continuation.resume(throwing: BrowserFailure(String(cString: error)))
                }
            }
        }
        startup = task
        do { try await task.value }
        catch { startup = nil; throw error }
    }

    public func open(_ id: UUID) async throws {
        guard tabs[id] != nil else { throw BrowserFailure("This Chrome tab is closed.") }
        if created.contains(id) { return }
        if let task = creation[id] { try await task.value; return }
        let task = Task { @MainActor in
            try await start()
            guard let tab = tabs[id], !stopping else { throw BrowserFailure("This Chrome tab is closed.") }
            let host = surface(id)
            if !nativePopups.contains(id) {
                nativePending.insert(id)
                guard mc_create(id.uuidString, Unmanaged.passUnretained(host).toOpaque(), tab.url) != 0 else {
                    nativePending.remove(id)
                    throw BrowserFailure("Chrome n’a pas pu créer cette page. Fermez l’onglet et réessayez.")
                }
            }
            // CEF reports creation asynchronously; no polling or recurring refresh timer.
            _ = try await command(id, "Browser.getVersion", allowPending: true)
        }
        creation[id] = task
        do { try await task.value; creation[id] = nil }
        catch {
            creation[id] = nil
            if tabs[id] != nil && !stopping { errors[id] = error.localizedDescription; onState[id]?() }
            throw error
        }
    }

    public func close(_ id: UUID) {
        creation[id]?.cancel(); creation[id] = nil
        tabs.removeValue(forKey: id)
        onState.removeValue(forKey: id)
        loading.removeValue(forKey: id); errors.removeValue(forKey: id); dialogs.removeValue(forKey: id)
        blockedNavigations.removeValue(forKey: id)
        pendingReviews.remove(id)
        popupSelection.removeValue(forKey: id); popupGestures.removeValue(forKey: id)
        if created.contains(id) { mc_close(id.uuidString) }
        else if !nativePending.contains(id) && !nativePopups.contains(id) { surfaces.removeValue(forKey: id)?.removeFromSuperview() }
        onClosed?(id)
        failCommands(for: id, error: BrowserFailure("This Chrome tab is closed."))
    }
    func navigate(_ id: UUID, to url: String) async throws {
        try BrowserTools.validateURL(url)
        guard var tab = tabs[id] else { throw BrowserFailure("This Chrome tab is closed.") }
        tab.url = url; tabs[id] = tab; errors.removeValue(forKey: id)
        setNavigationApproval(nil, for: id); onChanged?(tab)
        try await open(id)
        guard tabs[id] != nil else { return }
        mc_navigate(id.uuidString, url)
    }
    public func closeSession(_ session: UUID) {
        for tab in Array(tabs.values) where tab.sessionID == session { close(tab.id) }
    }
    public func closeOwned(by owner: UUID) {
        for tab in Array(tabs.values) where tab.ownerID == owner { close(tab.id) }
    }
    public func show(_ owner: UUID) {
        if let tab = ownedTabs(owner).first { onShow?(tab.id) }
    }

    public func command(_ id: UUID, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        try await open(id)
        return try await command(id, method, params, allowPending: false)
    }
    private var pendingCreationCommands: [UUID: () -> Void] = [:]
    private func command(_ id: UUID, _ method: String, _ params: [String: Any] = [:], allowPending: Bool) async throws -> [String: Any] {
        if dialogs[id] != nil && method.hasPrefix("Input.") { return [:] }
        nextCommand += 1
        let number = nextCommand
        let data = try JSONSerialization.data(withJSONObject: ["id": number, "method": method, "params": params])
        let json = String(decoding: data, as: UTF8.self)
        return try await withCheckedThrowingContinuation { continuation in
            commands[number] = (id, continuation)
            commandMethods[number] = method
            let send = { [weak self] in
                guard let self, commands[number] != nil else { return }
                if mc_devtools(id.uuidString, json) == 0 {
                    commandMethods.removeValue(forKey: number)
                    timeouts.removeValue(forKey: number)?.cancel()
                    commands.removeValue(forKey: number)?.1.resume(throwing: BrowserFailure("Chrome page is unavailable."))
                }
            }
            if allowPending && !created.contains(id) { pendingCreationCommands[id] = send }
            else { send() }
            if commands[number] != nil {
                timeouts[number] = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                    self?.commandMethods.removeValue(forKey: number)
                    self?.timeouts.removeValue(forKey: number)
                    self?.commands.removeValue(forKey: number)?.1.resume(throwing: BrowserFailure("Chrome did not respond to \(method)."))
                }
            }
        }
    }

    private func failCommands(for id: UUID, error: Error) {
        pendingCreationCommands.removeValue(forKey: id)
        let ids = commands.filter { $0.value.0 == id }.map(\.key)
        for number in ids {
            commandMethods.removeValue(forKey: number)
            timeouts.removeValue(forKey: number)?.cancel()
            commands.removeValue(forKey: number)?.1.resume(throwing: error)
        }
    }
    public func resolveDialog(_ id: UUID, accept: Bool, text: String = "") {
        mc_dialog(id.uuidString, accept ? 1 : 0, text)
        dialogs.removeValue(forKey: id)
        onState[id]?()
    }

    func receive(page: String, event: String, json: String) {
        guard !stopping else { return }
        if event == "ready" { ready?.resume(); ready = nil; return }
        guard let id = UUID(uuidString: page) else { return }
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        if event == "devtools" {
            if object["id"] == nil { passwords.event(id, object); return }
            guard let number = object["id"] as? Int, let command = commands.removeValue(forKey: number), command.0 == id else { return }
            commandMethods.removeValue(forKey: number)
            timeouts.removeValue(forKey: number)?.cancel()
            if let error = object["error"] as? [String: Any] { command.1.resume(throwing: BrowserFailure(error["message"] as? String ?? "Chrome command failed.")) }
            else { command.1.resume(returning: object["result"] as? [String: Any] ?? [:]) }
            return
        }
        switch event {
        case "created":
            created.insert(id)
            nativePopups.remove(id); nativePending.remove(id)
            pendingCreationCommands.removeValue(forKey: id)?()
            if tabs[id] == nil { mc_close(page) }
            else if let opener = popupSelection.removeValue(forKey: id), hasKeyboardFocus(opener),
                    let tab = tabs[id], !automating.contains(tab.ownerID) { onShow?(id) }
        case "closed":
            passwords.closed(id)
            nativePopups.remove(id); nativePending.remove(id)
            popupSelection.removeValue(forKey: id); popupGestures.removeValue(forKey: id)
            onState.removeValue(forKey: id)
            loading.removeValue(forKey: id); errors.removeValue(forKey: id); dialogs.removeValue(forKey: id)
            blockedNavigations.removeValue(forKey: id)
            pendingReviews.remove(id)
            created.remove(id)
            surfaces.removeValue(forKey: id)?.removeFromSuperview()
            failCommands(for: id, error: BrowserFailure("Chrome page was closed."))
            if tabs.removeValue(forKey: id) != nil { onClosed?(id) }
        case "address", "title":
            guard var tab = tabs[id] else { return }
            let previous = tab
            if let url = object["url"] as? String { tab.url = url; errors.removeValue(forKey: id) }
            if let title = object["title"] as? String { tab.title = title.isEmpty || title == "about:blank" ? "Chrome" : String(title.prefix(160)) }
            tabs[id] = tab
            if object["url"] is String, blockedNavigations[id] != nil { setNavigationApproval(nil, for: id) }
            if previous != tab { onChanged?(tab) }
        case "loading":
            if object["loading"] as? Bool == false { Task { await passwords.installCapture(id) } }
            if object["loading"] as? Bool == true {
                errors.removeValue(forKey: id)
                if blockedNavigations[id] != nil { setNavigationApproval(nil, for: id) }
            }
            loading[id] = (object["loading"] as? Bool ?? false, object["back"] as? Bool ?? false, object["forward"] as? Bool ?? false)
        case "navigation_blocked":
            guard let url = object["url"] as? String, (try? BrowserTools.validateURL(url)) != nil,
                  ChromiumPasswords.origin(url) != nil else { return }
            setNavigationApproval(url, for: id)
            return
        case "error": errors[id] = object["message"] as? String
        case "dialog":
            dialogs[id] = object
            // Chromium waits for the dialog before acknowledging page input.
            // Let the agent receive the dialog and answer it with its next call.
            let input = commands.filter { $0.value.0 == id && commandMethods[$0.key]?.hasPrefix("Input.") == true }.map(\.key)
            for number in input {
                commandMethods.removeValue(forKey: number)
                timeouts.removeValue(forKey: number)?.cancel()
                commands.removeValue(forKey: number)?.1.resume(returning: [:])
            }
        case "dialog_closed": dialogs.removeValue(forKey: id)
        case "download": if let path = object["path"] as? String { onDownload?(URL(fileURLWithPath: path)) }
        default: break
        }
        onState[id]?()
    }

    func popup(opener: UUID, url: String) -> ChromiumTab? {
        guard let parent = tabs[opener], !stopping else { return nil }
        let tab = ChromiumTab(sessionID: parent.sessionID, ownerID: parent.ownerID, url: url)
        tabs[tab.id] = tab
        passwords.inheritProtection(from: opener, to: tab.id)
        nativePopups.insert(tab.id)
        if let gesture = popupGestures.removeValue(forKey: opener),
           ProcessInfo.processInfo.systemUptime - gesture < 1, hasKeyboardFocus(opener),
           !automating.contains(parent.ownerID) {
            popupSelection[tab.id] = opener
        }
        _ = surface(tab.id)
        onCreated?(tab)
        return tab
    }

    public func shutdown() {
        stopping = true
        startup?.cancel()
        ready?.resume(throwing: BrowserFailure("Mimpli is closing.")); ready = nil
        for task in creation.values { task.cancel() }
        creation.removeAll()
        for (id, _) in Array(commands.values) { failCommands(for: id, error: BrowserFailure("Mimpli is closing.")) }
        mc_shutdown()
        surfaces.removeAll()
        parking.removeFromSuperview()
    }
}

final class ChromiumSurface: NSView {
    let pageID: UUID
    var isPresented = false
    init(id: UUID) { pageID = id; super.init(frame: NSRect(x: 0, y: 0, width: 1024, height: 700)); wantsLayer = true }
    required init?(coder: NSCoder) { nil }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        mc_resize(pageID.uuidString, Int32(max(1, newSize.width)), Int32(max(1, newSize.height)))
    }
}

private func chromiumEvent(_ context: UnsafeMutableRawPointer?, _ page: UnsafePointer<CChar>?, _ event: UnsafePointer<CChar>?, _ json: UnsafePointer<CChar>?) {
    guard let context, let page, let event, let json else { return }
    MainActor.assumeIsolated {
        Unmanaged<ChromiumEngine>.fromOpaque(context).takeUnretainedValue()
            .receive(page: String(cString: page), event: String(cString: event), json: String(cString: json))
    }
}
private func chromiumPopup(_ context: UnsafeMutableRawPointer?, _ opener: UnsafePointer<CChar>?, _ url: UnsafePointer<CChar>?, _ output: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> UnsafeMutableRawPointer? {
    guard let context, let opener, let url, let output, let id = UUID(uuidString: String(cString: opener)) else { return nil }
    let address: UInt = MainActor.assumeIsolated {
        let engine = Unmanaged<ChromiumEngine>.fromOpaque(context).takeUnretainedValue()
        guard let tab = engine.popup(opener: id, url: String(cString: url)), capacity >= 37 else { return 0 }
        tab.id.uuidString.withCString { source in output.update(from: source, count: 37) }
        return UInt(bitPattern: Unmanaged.passUnretained(engine.surface(tab.id)).toOpaque())
    }
    return UnsafeMutableRawPointer(bitPattern: address)
}
