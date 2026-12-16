import AppKit
import HUDKit
import ScratchKit

/// Scratch's side of the MacHUD contract: serves the control socket at
/// `~/Library/Application Support/MacHUD/sockets/scratch.sock` through HUDKit's router.
/// See docs/CONTRACT.md for the verbs.
@MainActor
final class ControlHost: HUDPanelHost {
    static let panelID = "pad"
    static let actions = ["append", "new", "open", "list", "get", "clear", "paste-inbox", "drop", "show", "hide", "toggle"]
    static let verbs = ["show", "hide", "toggle", "frame", "mode", "append", "new", "open", "list", "get", "clear", "paste-inbox", "drop"]

    /// Used when running outside a bundle (e.g. `swift run`); mirrors Sources/Scratch/Resources/machud.json.
    static let builtinManifest = HUDManifest(id: "xyz.machud.scratch", name: "Scratch", socket: "scratch", panels: [
        HUDManifest.Panel(id: panelID, title: "Scratch", symbol: "note.text",
                          defaultSize: HUDSize(PanelController.fullSize), compactSize: HUDSize(PanelController.compactSize),
                          capabilities: ["acceptsFileDrop", "acceptsTextDrop"],
                          verbs: verbs, settingsSchema: "settings.json", kind: .hover, order: 1),
    ], commands: [
        HUDCommand(id: "toggle", title: "Show Scratch", help: "Show or hide the Scratch pad panel.",
                   panel: panelID, hotkey: HUDHotKey(key: "n", modifiers: ["control", "option"]),
                   keywords: ["notes", "pad", "scratchpad"]),
        HUDCommand(id: "paste-inbox", title: "Paste Clipboard to Scratch Inbox",
                   help: "Append the current clipboard text or file paths to the Inbox pad.",
                   action: "paste-inbox", hotkey: HUDHotKey(key: "v", modifiers: ["control", "option", "shift"]),
                   keywords: ["clipboard", "inbox", "paste"]),
        HUDCommand(id: "new", title: "New Scratch Pad", help: "Create a new scratch pad and open it.",
                   action: "new", args: ["show": "1", "focus": "1"],
                   input: HUDCommand.Input(arg: "title", placeholder: "Pad title (optional)"),
                   keywords: ["note", "pad", "create"]),
        HUDCommand(id: "append", title: "Append to Scratch Inbox", help: "Append a note to the timestamped Inbox pad.",
                   action: "append", args: ["show": "1"],
                   input: HUDCommand.Input(arg: "text", placeholder: "Text to append"),
                   keywords: ["inbox", "note", "jot", "log"]),
        HUDCommand(id: "clear", title: "Clear Current Scratch Pad",
                   help: "Empty the selected scratch pad's body (undoable).",
                   action: "clear", confirm: true, keywords: ["empty", "erase", "pad"]),
    ], search: HUDSearchSpec(title: "Scratch pads"))

    let manifest: HUDManifest
    let server: HUDSocketServer
    private(set) var router: HUDControlRouter!
    private let model: AppModel
    private let panel: PanelController
    private var lastPublished: String?
    private var routerWillPublish = false
    private var pendingPublish: DispatchWorkItem?
    /// Pad edits arrive per keystroke; state events for them are coalesced over this interval.
    static let publishDelay: TimeInterval = 0.4

    init(model: AppModel, panel: PanelController) {
        self.model = model
        self.panel = panel
        manifest = HUDManifest.main ?? Self.builtinManifest
        server = HUDSocketServer(path: HUDSocket.path(for: ScratchEnvironment.socketName(default: manifest.socket)),
                                 label: "scratch.socket")
        router = HUDControlRouter(host: self, server: server, manifest: manifest)
        router.searchHandler = { [weak self] query, reply in
            reply(self?.searchResults(for: query) ?? [])
        }
    }

    func start() {
        router.install()
        if !server.start() { NSLog("Scratch: control socket failed to start at %@", server.path) }
        panel.onStateChange = { [weak self] in self?.publishIfChanged() }
        model.onPadsChange = { [weak self] in self?.schedulePublish() }
        model.onSelectionChange = { [weak self] in self?.schedulePublish() }
    }

    func stop() { server.stop() }

    /// Debounced `state` push for pad changes (typing, appends, pins, deletes).
    func schedulePublish() {
        pendingPublish?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.publishIfChanged() }
        pendingPublish = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.publishDelay, execute: task)
    }

    /// Pushes `state` to subscribers when anything they can see changed.
    func publishIfChanged() {
        pendingPublish?.cancel()
        pendingPublish = nil
        let signature = panelStates.map { "\($0.visible)|\($0.mode)|\($0.badge ?? "")|\($0.status ?? "")" }.joined()
        guard signature != lastPublished else { return }
        lastPublished = signature
        if !routerWillPublish { router.publishState() }
    }

    private func routed(_ body: () throws -> Void) rethrows {
        routerWillPublish = true
        defer { routerWillPublish = false }
        try body()
        publishIfChanged()
    }

    // MARK: - HUDPanelHost

    var panelDescriptors: [HUDManifest.Panel] { manifest.panels }

    var panelStates: [HUDPanelState] {
        [HUDPanelState(id: Self.panelID, visible: panel.isShown, mode: panel.mode,
                       badge: String(model.store.count), status: model.selectedPad?.title)]
    }

    private func check(_ id: String) throws {
        guard id == Self.panelID else { throw HUDControlError.noSuchPanel(id) }
    }

    /// MacHUD shows a hover panel while the pointer is over its dock button, so a socket show
    /// never takes focus: the editor is ready and the panel becomes key when clicked.
    func showPanel(_ id: String) throws { try check(id); routed { panel.show(takeFocus: false) } }
    func togglePanel(_ id: String) throws { try check(id); routed { panel.toggle(takeFocus: false) } }
    func hidePanel(_ id: String) throws { try check(id); routed { panel.hide() } }

    /// MacHUD's dock: `from=`/`anchor=` place the pad next to its button (or at the frame
    /// `panel frame` gave), `reason=hover` fades it in within 0.08 s without taking focus,
    /// `reason=click|summon` make it key so typing lands in the pad (the app is not activated).
    func showPanel(_ id: String, options: [String: String]) throws {
        try check(id)
        routed { panel.show(HUDPanelTransition(options)) }
    }

    /// `to=<edge>` slides toward the dock while fading out in 0.1 s; a show that arrives
    /// before it finishes (moving between hover buttons) wins.
    func hidePanel(_ id: String, options: [String: String]) throws {
        try check(id)
        routed { panel.hide(HUDPanelTransition(options)) }
    }

    func togglePanel(_ id: String, options: [String: String]) throws {
        try check(id)
        routed { panel.toggle(HUDPanelTransition(options)) }
    }

    func setPanelFrame(_ id: String, frame: CGRect) throws {
        try check(id)
        guard frame.width >= 100, frame.height >= 30 else { throw HUDControlError.invalid("frame too small") }
        routed { panel.setFrame(frame) }
    }

    func setPanelMode(_ id: String, mode: HUDPanelMode) throws {
        try setPanelMode(id, mode: mode, options: HUDPanelModeOptions())
    }

    /// `parked` honours the edge/peek MacHUD passes (HUDKit 0.2) and remembers them.
    func setPanelMode(_ id: String, mode: HUDPanelMode, options: HUDPanelModeOptions) throws {
        try check(id)
        routed { panel.setMode(mode, options: options) }
    }

    // MARK: Settings

    /// Resources/settings.json from the bundle; tests set it from the source file. The router
    /// checks `settings set` values against it before `updateSettings`.
    var schema: HUDSettingsSchema? = HUDSettingsSchema.main
    var settingsSchema: HUDSettingsSchema? { schema }

    func settings() -> [String: Any] { model.settings.json }

    func updateSettings(_ values: [String: String]) throws {
        do {
            try model.updateSettings(values)
        } catch let error as ScratchSettings.SettingsError {
            throw HUDControlError.invalid(error.description)
        }
    }

    // MARK: Actions

    static func summary(_ pad: Pad) -> [String: Any] {
        ["id": pad.id, "title": pad.title, "pinned": pad.pinned, "inbox": pad.isInbox,
         "created": ISO8601DateFormatter().string(from: pad.createdAt),
         "updated": ISO8601DateFormatter().string(from: pad.updatedAt),
         "chars": pad.body.count]
    }

    private static func flag(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["1", "true", "yes", "on"].contains(value.lowercased())
    }

    func performAction(_ name: String, args: [String: String], done: @escaping ([String: Any]) -> Void) {
        do {
            switch name {
            case "show", "hide", "toggle":
                switch name {
                case "show": panel.show(takeFocus: false)
                case "hide": panel.hide()
                default: panel.toggle(takeFocus: false)
                }
                done(["ok": true, "visible": panel.isShown])
            case "append":
                guard let text = args["text"], !text.isEmpty else { throw HUDControlError.invalid("text= required") }
                let pad: Pad
                if let id = args["id"], !id.isEmpty {
                    guard let appended = model.append(text, to: id) else { throw HUDControlError.invalid("no pad \(id)") }
                    pad = appended
                } else {
                    pad = model.appendToInbox(text)
                }
                if Self.flag(args["show"]) { model.select(pad.id); panel.showBriefly() }
                done(["ok": true, "pad": Self.summary(pad)])
            case "new":
                let text = args["text"] ?? ""
                let title = args["title"].flatMap { $0.isEmpty ? nil : $0 }
                let pad = model.newPad(body: text, title: title, select: true)
                if Self.flag(args["show"]) { panel.show(takeFocus: Self.flag(args["focus"])) }
                done(["ok": true, "pad": Self.summary(pad)])
            case "open":
                guard let id = args["id"], !id.isEmpty else { throw HUDControlError.invalid("id= required") }
                guard model.store.pad(id) != nil else { throw HUDControlError.invalid("no pad \(id)") }
                model.select(id)
                if panel.mode == .parked { panel.setMode(.full) }
                panel.show(takeFocus: Self.flag(args["focus"]))
                done(["ok": true, "pad": Self.summary(model.store.pad(id)!)])
            case "paste-inbox":
                guard let pad = pasteClipboardToInbox() else {
                    throw HUDControlError.invalid("nothing to paste: the clipboard has no text")
                }
                done(["ok": true, "pad": Self.summary(pad)])
            case "clear":
                let id = args["id"].flatMap { $0.isEmpty ? nil : $0 } ?? model.selectedID ?? ""
                guard let pad = model.clear(id) else { throw HUDControlError.invalid(id.isEmpty ? "id= required" : "no pad \(id)") }
                done(["ok": true, "pad": Self.summary(pad)])
            case "list":
                let pads = (args["query"].map { model.store.search($0) } ?? model.store.sorted)
                done(["ok": true, "count": pads.count, "pads": pads.map(Self.summary)])
            case HUDDrop.action:
                // Files dropped on MacHUD's dock button: the same as dropping them on the panel.
                let urls = HUDDrop.urls(from: args)
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                guard !urls.isEmpty else { throw HUDControlError.invalid("paths= needs at least one existing file") }
                let pads = model.importFiles(urls)
                done(["ok": true, "count": pads.count, "pads": pads.map(Self.summary)])
            case "get":
                let id = args["id"] ?? model.selectedID ?? ""
                guard let pad = model.store.pad(id) else { throw HUDControlError.invalid(id.isEmpty ? "id= required" : "no pad \(id)") }
                var result = Self.summary(pad)
                result["body"] = pad.body
                done(["ok": true, "pad": result])
            default:
                throw HUDControlError.invalid("unknown action \(name) (\(Self.actions.joined(separator: ", ")))")
            }
        } catch {
            done(["ok": false, "error": "\(error)"])
        }
    }

    // MARK: - Clipboard & Search

    /// Reads clipboard text (or file paths) and appends it to the Inbox pad, showing a brief
    /// glimpse when `inboxShowsPanel` is enabled. Reads the pasteboard only; never writes it.
    @discardableResult
    func pasteClipboardToInbox(from pasteboard: NSPasteboard = .general) -> Pad? {
        var text = pasteboard.string(forType: .string)
        if text?.isEmpty ?? true,
           let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            text = urls.map(\.path).joined(separator: "\n")
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            model.show("Nothing to paste: the clipboard has no text", error: true)
            if model.settings.inboxShowsPanel { panel.showBriefly() }
            return nil
        }
        let pad = model.appendToInbox(text)
        model.select(pad.id)
        model.show("Added to Inbox (\(TextStats(text).summary))")
        if model.settings.inboxShowsPanel { panel.showBriefly() }
        return pad
    }

    /// Answers MacHUD's `search` verb with matching pads (HUDKit contract 0.6).
    func searchResults(for query: HUDSearchQuery) -> [HUDSearchResult] {
        let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pads = model.store.search(trimmed)
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        return pads.prefix(query.limit).enumerated().map { index, pad in
            let subtitle: String?
            let score: Double?
            if trimmed.isEmpty {
                subtitle = Self.previewLine(of: pad)
                score = nil
            } else {
                subtitle = PadStore.snippet(pad.body, query: trimmed, width: 80) ?? Self.previewLine(of: pad)
                let base: Double
                if pad.title.compare(trimmed, options: options) == .orderedSame {
                    base = 1.0
                } else if pad.title.range(of: trimmed, options: options.union(.anchored)) != nil {
                    base = 0.92
                } else if terms.allSatisfy({ pad.title.range(of: $0, options: options) != nil }) {
                    base = 0.85
                } else {
                    base = 0.65
                }
                score = max(0, min(1, base - min(0.05, Double(index) * 0.005)))
            }
            return HUDSearchResult(
                id: "pad-\(pad.id)",
                title: pad.title,
                subtitle: subtitle,
                kind: "pad",
                symbol: "note.text",
                action: "open",
                args: ["id": pad.id, "focus": "1"],
                score: score
            )
        }
    }

    private static func previewLine(of pad: Pad) -> String? {
        let lines = pad.body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let candidate: String?
        if pad.titleOverride == nil, lines.count > 1 {
            candidate = lines[1]
        } else if pad.titleOverride != nil {
            candidate = lines[0]
        } else {
            candidate = nil
        }
        guard let line = candidate else { return nil }
        return line.count > 80 ? String(line.prefix(79)) + "…" : line
    }

    func quit() { NSApp.terminate(nil) }
}
