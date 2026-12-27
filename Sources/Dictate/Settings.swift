import AVFoundation
import SwiftUI

struct SettingsView: View {
    @ObservedObject var app: DictateApp
    @AppStorage("lowpassFilter") private var lowpassFilter = true
    @AppStorage("microphone") private var microphone = ""
    @AppStorage("useContext") private var context = true
    @AppStorage("userKeyterms") private var userKeyterms = ""
    @AppStorage("useOCR") private var ocr = true
    @AppStorage("useBackgroundSelections") private var selections = false
    @AppStorage("automaticTurns") private var automatic = false
    @AppStorage("noVerbatim") private var noVerbatim = true
    @State private var devices = [AVCaptureDevice]()
    @State private var micAccess = false
    @State private var axAccess = false
    @State private var screenAccess = false
    @State private var audioCaptureAccess = false
    @State private var hasKey = false
    @State private var draft = ""
    @State private var keyError: String?
    @State private var confirmRemoval = false
    @State private var screenRequested = false

    private func refresh() {
        micAccess = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        axAccess = AXIsProcessTrusted()
        screenAccess = CGPreflightScreenCaptureAccess()
        if #available(macOS 14.2, *) {
            audioCaptureAccess = lowpassFilter && Self.hasAudioCaptureAccess()
        }
        do {
            hasKey = try APIKeyStore.shared.read() != nil
            keyError = nil
        } catch { keyError = error.localizedDescription }
        devices = Microphone.devices()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "waveform")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Dictate").font(.title.bold())
                    Text("ElevenLabs  ·  Scribe v3 Live").foregroundStyle(.secondary)
                }
                Spacer()
                Label(app.state.rawValue, systemImage: "circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(app.state == .idle ? Color.secondary : Color.red)
            }.padding(.horizontal, 22).padding(.top, 18)
            Form {
                apiKeySection
                Section {
                    Picker("Input device", selection: $microphone) {
                        Text("System default").tag("")
                        ForEach(devices, id: \.uniqueID) { device in
                            Text(device.localizedName).tag(device.uniqueID)
                        }
                        if !microphone.isEmpty && !devices.contains(where: { $0.uniqueID == microphone }) {
                            Text("Disconnected").tag(microphone)
                        }
                    }
                    Picker("Dictation shortcut", selection: $app.shortcut) {
                        ForEach(Shortcut.allCases, id: \.rawValue) { Text($0.label).tag($0) }
                    }
                    if #available(macOS 14.2, *) {
                        Toggle("Lowpass filter", isOn: $lowpassFilter)
                            .onChange(of: lowpassFilter) { _, enabled in app.configureLowpassFilter(enabled) }
                        if lowpassFilter {
                            Text("Filters playback during dictation while keeping the bass audible. If filtering is unavailable, Dictate lowers the volume when possible.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Paste each turn automatically", isOn: $automatic)
                    Toggle("Remove filler words and false starts", isOn: $noVerbatim)
                    if !app.shortcutOK {
                        Text("Shortcut unavailable. Change it here or release it in the other app.")
                            .foregroundStyle(.orange)
                    }
                } footer: {
                    Text("Focus a text field. Press \(app.shortcut.label) to start and again to finish. Esc discards unpasted speech.")
                }.disabled(app.state != .idle)

                Section {
                    Toggle("Use window keyterms and text before the cursor", isOn: $context)
                    Toggle("Include selected text in other apps", isOn: $selections).disabled(!context)
                    Toggle("Also recognize text with on-device OCR", isOn: $ocr).disabled(!context)
                } header: {
                    Text("Window context")
                } footer: {
                    Text("ElevenLabs receives audio. Window context adds up to 50 characters before the cursor and keyterms from the starting window and optional selections. Screenshots stay on this Mac. Keyterms cost extra.")
                }.disabled(app.state != .idle)

                Section {
                    TextEditor(text: $userKeyterms)
                        .autocorrectionDisabled()
                        .frame(height: 110)
                        .accessibilityLabel("Keyterm dictionary")
                } header: {
                    Text("Keyterm dictionary")
                } footer: {
                    let skipped = Keyterms(dictionary: userKeyterms).skipped
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Enter one word or phrase per line. Dictate sends these to ElevenLabs every session, even with window context off. Dictionary entries take priority over window terms.")
                        if skipped > 0 {
                            Text("Skipped \(skipped) entries. Limit: 36 characters per entry, 50 entries and 1,000 UTF-8 bytes total.")
                                .foregroundStyle(.orange)
                        }
                    }
                }.disabled(app.state != .idle)

                Section {
                    permission("Microphone", granted: micAccess) {
                        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                            Task { @MainActor in
                                _ = await AVCaptureDevice.requestAccess(for: .audio)
                                refresh()
                                app.showSettings()
                            }
                        } else { privacy("Microphone") }
                    }
                    permission("Accessibility · Paste", granted: axAccess) {
                        // Register Dictate on first use. macOS may suppress the
                        // prompt on later requests, so always open the pane too.
                        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                        if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) {
                            privacy("Accessibility")
                        }
                        refresh()
                    }
                    if lowpassFilter, #available(macOS 14.2, *) {
                        permission("System Audio Recording · Lowpass filter", granted: audioCaptureAccess) {
                            privacy("ScreenCapture")
                        }
                    }
                    if context && ocr {
                        permission("Screen Recording · OCR", granted: screenAccess) {
                            if screenRequested { privacy("ScreenCapture") }
                            else {
                                screenRequested = true
                                _ = CGRequestScreenCaptureAccess()
                                refresh()
                            }
                        }
                    }
                } header: {
                    Text("Setup")
                } footer: {
                    Text("After changing permissions, quit and reopen Dictate if needed.")
                }
                if !app.info.isEmpty {
                    Text(app.info).foregroundStyle(.orange).textSelection(.enabled)
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Button("Refresh") { refresh() }
                Spacer()
                Text("\(app.segmentCount) segments  ·  \(app.termCount) keyterms").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { NSApp.keyWindow?.close() }
                    .keyboardShortcut(.defaultAction).disabled(!draft.isEmpty)
            }.padding(16)
        }
        .frame(width: 470, height: 720)
        .onAppear { refresh() }
        .onChange(of: lowpassFilter) { _, enabled in
            audioCaptureAccess = enabled && Self.hasAudioCaptureAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.title == "Dictate" { draft = "" }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refresh() }
    }

    private var apiKeySection: some View {
        Section {
            HStack {
                Text("ElevenLabs API key")
                Spacer()
                if hasKey {
                    Label("Saved in Keychain", systemImage: "lock.fill").foregroundStyle(.secondary)
                    Button("Remove", role: .destructive) { confirmRemoval = true }
                        .controlSize(.small)
                }
            }
            HStack {
                SecureField(hasKey ? "Enter a replacement key" : "Paste your API key", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !draft.isEmpty { saveKey() } }
                if !draft.isEmpty {
                    Button("Cancel") { draft = ""; keyError = nil }
                }
                Button(hasKey ? "Replace" : "Save") { saveKey() }
                    .disabled(draft.isEmpty)
            }.buttonStyle(.bordered)
            if let keyError { Text(keyError).foregroundStyle(.orange) }
        }
        .disabled(app.state != .idle)
        .alert("Remove the API key from Keychain?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) {
                do {
                    try APIKeyStore.shared.remove()
                    draft = ""
                    refresh()
                } catch { keyError = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func saveKey() {
        do {
            try APIKeyStore.shared.save(draft)
            draft = ""
            refresh()
        } catch { keyError = error.localizedDescription }
    }

    private var check: some View {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Ready")
    }

    private func permission(_ label: String, granted: Bool, action: @escaping () -> Void) -> some View {
        LabeledContent(label) {
            if granted { check } else {
                Button("Allow…", action: action).buttonStyle(.bordered).controlSize(.small)
            }
        }
    }

    // Core Audio taps have a separate grant from OCR. Resolve the private
    // read-only preflight dynamically so Settings still works if it disappears.
    private static func hasAudioCaptureAccess() -> Bool {
        guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY) else {
            return false
        }
        defer { dlclose(tcc) }
        guard let symbol = dlsym(tcc, "TCCAccessPreflight"),
              let service = dlsym(tcc, "kTCCServiceAudioCapture") else { return false }
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
        let preflight = unsafeBitCast(symbol, to: Preflight.self)
        return preflight(service.load(as: CFString.self), nil) == 0
    }

    private func privacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}
