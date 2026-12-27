import AVFoundation
import Carbon.HIToolbox
import SwiftUI

@main
@MainActor
final class DictateApp: NSObject, NSApplicationDelegate, ObservableObject, NSMenuDelegate {
    static func main() {
        let application = NSApplication.shared
        let delegate = DictateApp()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }

    enum State: String {
        case idle = "Ready"
        case starting = "Connecting…"
        case listening = "Listening"
        case finishing = "Finishing…"
    }

    @Published private(set) var state = State.idle { didSet { updateIcon() } }
    @Published private(set) var info = "" { didSet { updateIcon() } }
    @Published private(set) var termCount = 0
    @Published private(set) var segmentCount = 0
    @Published private(set) var shortcutOK = false
    @Published var shortcut = Shortcut(rawValue: UserDefaults.standard.integer(forKey: "shortcut")) ?? .option {
        didSet {
            UserDefaults.standard.set(shortcut.rawValue, forKey: "shortcut")
            shortcutOK = hotKey.register(shortcut)
            updateIcon()
        }
    }

    private lazy var hotKey = HotKey { [weak self] in self?.toggle() }
    private lazy var paste = PasteQueue { [weak self] in self?.info = $0 }
    private var status: NSStatusItem!
    private var settings: NSWindow?
    private var monitor: NSPanel?
    @Published private(set) var accepted = [String]()
    @Published private(set) var proposed = [String]()
    @Published private(set) var lateTerms = false
    @Published private(set) var cursorContext: Accessibility.CursorContext?
    private let lowpassFilter = LowpassFilter()
    private var mic: Microphone?
    private var scribe: Scribe?
    private var context: Task<Void, Never>?
    private var terms = Keyterms()
    private var current = UUID()
    private var timer: Timer?
    private var started = Date()

    func configureLowpassFilter(_ enabled: Bool) {
        if enabled, #available(macOS 14.2, *) {
            lowpassFilter.prepare()
        } else {
            lowpassFilter.discard()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "lowpassFilter") == nil,
           let previous = defaults.object(forKey: "muffle") as? Bool {
            defaults.set(previous, forKey: "lowpassFilter")
        }
        defaults.register(defaults: [
            "lowpassFilter": true, "noVerbatim": true, "useContext": true, "useOCR": true
        ])
        configureLowpassFilter(defaults.bool(forKey: "lowpassFilter"))
        // A menu-bar app has no default Edit menu to route keyboard shortcuts.
        let menu = NSMenu()
        let edit = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Dictate", action: nil, keyEquivalent: "").submenu = NSMenu(title: "Dictate")
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.menu = NSMenu()
        status.menu?.delegate = self
        hotKey.cancel = { [weak self] in self?.cancelTurn() }
        shortcutOK = hotKey.register(shortcut)
        updateIcon()
        if !UserDefaults.standard.bool(forKey: "opened") || !shortcutOK || !AXIsProcessTrusted() ||
            AVCaptureDevice.authorizationStatus(for: .audio) != .authorized || (try? APIKeyStore.shared.read()) == nil {
            showSettings()
            UserDefaults.standard.set(true, forKey: "opened")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    private func updateIcon() {
        guard let button = status?.button else { return }
        let active = state != .idle
        let warning = !info.isEmpty || !shortcutOK
        let icon = active ? (state == .finishing ? "ellipsis.circle" : "record.circle.fill") :
            (warning ? "exclamationmark.triangle" : "waveform")
        let symbol = NSImage(systemSymbolName: icon, accessibilityDescription: "Dictate: " + state.rawValue)
        symbol?.isTemplate = true
        button.image = symbol
        let seconds = Int(Date().timeIntervalSince(started))
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.title = active ? String(format: " %d:%02d", seconds / 60, seconds % 60) : ""
        button.toolTip = "Dictate · \(state.rawValue) · \(shortcut.label)" + (info.isEmpty ? "" : "\n" + info)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func item(_ label: String, _ action: Selector? = nil, _ key: String = "") {
            let row = menu.addItem(withTitle: label, action: action, keyEquivalent: key)
            row.target = self
        }
        item("Dictate  ·  " + state.rawValue)
        if !info.isEmpty { item(info) }
        if !shortcutOK { item("Shortcut unavailable. Choose another in Settings.") }
        if state != .idle || segmentCount > 0 { item("\(segmentCount) segments  ·  \(termCount) keyterms") }
        menu.addItem(.separator())
        if state != .finishing {
            item((state == .idle ? "Start Dictation" : "Stop Dictation") + "    " + shortcut.label, #selector(toggle))
        }
        if state != .idle { item("Cancel Dictation    Esc", #selector(cancelTurn)) }
        item("Keyterm Monitor…", #selector(showMonitor))
        item("Settings…", #selector(showSettings), ",")
        menu.addItem(.separator())
        item("Quit Dictate", #selector(quit), "q")
    }

    @objc private func cancelTurn() {
        lowpassFilter.stop()
        scribe?.cancel()
    }

    @objc private func showMonitor() {
        if monitor == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 410),
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                backing: .buffered, defer: false)
            panel.title = "Keyterm Monitor"
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: TermMonitor(app: self))
            panel.center()
            monitor = panel
        }
        monitor?.orderFrontRegardless()
    }

    func applicationWillTerminate(_ notification: Notification) {
        lowpassFilter.shutdown()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc func showSettings() {
        if settings == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(app: self)))
            window.title = "Dictate"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.center()
            settings = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    @objc private func toggle() {
        switch state {
        case .starting, .listening:
            state = .finishing
            lowpassFilter.stop()
            context?.cancel()
            mic?.stop()
        case .finishing: captureLog.notice("Toggle ignored during teardown")
        case .idle: start()
        }
    }

    private func start() {
        // Overlap playback startup with Keychain and Accessibility round trips.
        // Only commit the session ID after validation so rejected starts ignore late warnings.
        let id = UUID()
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "lowpassFilter"), #available(macOS 14.2, *) {
            lowpassFilter.start { [weak self] message in
                guard let self, self.current == id, self.state != .finishing else { return }
                self.info = message
            }
        }

        guard AXIsProcessTrusted(), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let key = try? APIKeyStore.shared.read() else {
            lowpassFilter.stop()
            info = "Finish setup before dictating."
            showSettings()
            return
        }
        guard let (pid, field) = Accessibility.currentTarget(),
              pid != getpid(), !IsSecureEventInputEnabled(),
              field.map({ !Accessibility.secure($0) }) ?? true else {
            lowpassFilter.stop()
            info = "Focus a non-secure text field first."
            NSSound.beep()
            return
        }

        current = id
        captureLog.notice("Dictation starting")
        started = Date()
        info = ""
        state = .starting
        accepted = []
        terms = Keyterms(dictionary: defaults.string(forKey: "userKeyterms") ?? "")
        proposed = terms.list
        lateTerms = false
        if !hotKey.watchEscape(true) { info = "Escape unavailable. Cancel from the menu." }
        termCount = 0
        segmentCount = 0
        paste.resetSpacing()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateIcon() }
        }

        let automatic = defaults.bool(forKey: "automaticTurns")
        let useContext = defaults.bool(forKey: "useContext")
        let noVerbatim = defaults.bool(forKey: "noVerbatim")
        let client = Scribe(key: key, automatic: automatic, noVerbatim: noVerbatim) { [weak self] event in
            guard let self, self.current == id else { return }
            switch event {
            case .connected:
                if self.state == .starting { self.state = .listening }
            case .segment(let text):
                self.segmentCount += 1
                self.paste.paste(text)
            case .terms(let count): self.termCount = count
            case .warning(let message): self.info = message
            case .ended(let error): self.end(error)
            }
        }
        client.onAccepted = { [weak self] list, late in
            guard let self, self.current == id else { return }
            self.accepted = list
            self.lateTerms = late
        }
        scribe = client
        let recorder = Microphone(automatic: automatic) { [weak self] event in
            guard let self, self.current == id else { return }
            switch event {
            case .chunk(let pcm): self.scribe?.audio(pcm)
            case .tail(let tail): self.scribe?.finish(tail: tail)
            case .failed(let error): self.scribe?.close(error)
            }
        }
        mic = recorder
        recorder.start(deviceID: UserDefaults.standard.string(forKey: "microphone") ?? "")
        let capture: Accessibility.CursorContext = useContext
            ? (field.map(Accessibility.cursorContext) ?? .noField) : .disabled
        cursorContext = capture
        var previousText: String?
        if case .captured(let text) = capture { previousText = text }
        client.onPreviousTextSent = { [weak self] text in
            guard let self, self.current == id else { return }
            self.cursorContext = .sent(text)
        }
        client.start(waitForTerms: useContext && !automatic, previousText: previousText)
        if !proposed.isEmpty { client.update(proposed) }

        guard useContext else { return }
        let ocr = defaults.bool(forKey: "useOCR") && CGPreflightScreenCaptureAccess()
        let selections = defaults.bool(forKey: "useBackgroundSelections")
        context = Task { [weak self] in
            await WindowContext.extract(pid: pid, ocr: ocr, includeSelections: selections) { [weak self] addition, warning in
                guard let self, self.current == id, self.state != .finishing else { return }
                if let warning { self.info = warning }
                guard let addition else { return }
                self.terms.merge(addition)
                let updated = self.terms.list
                if self.proposed != updated {
                    self.proposed = updated
                    self.scribe?.update(updated)
                }
            }
            if self?.current == id { self?.scribe?.releaseAudio() }
        }
    }

    private func end(_ error: String?) {
        state = .finishing
        captureLog.notice("Dictation ending")
        lowpassFilter.stop()
        current = UUID()
        _ = hotKey.watchEscape(false)
        timer?.invalidate()
        timer = nil
        context?.cancel()
        context = nil
        terms = Keyterms()
        scribe = nil
        // The final transcript can arrive before capture.stopRunning returns.
        // Keep the hotkey gated until the recorder's queue has drained.
        if let mic {
            mic.stop { [weak self] in
                self?.mic = nil
                self?.state = .idle
                captureLog.notice("Dictation ready")
            }
        } else {
            state = .idle
        }
        if let error {
            info = error
            NSSound.beep()
        }
    }
}
