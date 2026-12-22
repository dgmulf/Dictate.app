import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

enum Accessibility {
    static func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    static func element(_ app: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = value(app, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func secure(_ item: AXUIElement) -> Bool {
        value(item, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    @MainActor
    static func currentTarget() -> (pid: pid_t, field: AXUIElement?)? {
        // Nonactivating panels like Raycast search can own keyboard focus
        // while the previous application is still frontmost.
        let system = AXUIElementCreateSystemWide()
        return target(field: element(system, kAXFocusedUIElementAttribute),
                      frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    static func target(field: AXUIElement?, frontmost: pid_t?) -> (pid: pid_t, field: AXUIElement?)? {
        if let field {
            var pid: pid_t = 0
            guard AXUIElementGetPid(field, &pid) == .success, pid > 0 else { return nil }
            return (pid, field)
        }
        guard let pid = frontmost else { return nil }
        return (pid, focused(pid))
    }

    static func focused(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        return element(app, kAXFocusedUIElementAttribute)
    }

    // AX offsets count UTF-16 units. Read a bounded range before the insertion
    // point, then limit the result by Swift characters, not code units.
    enum CursorContext {
        case disabled, noField, unavailable, atStart
        case captured(String), sent(String)
    }

    static func cursorContext(_ field: AXUIElement) -> CursorContext {
        AXUIElementSetMessagingTimeout(field, 0.05)
        guard !secure(field),
              let range = value(field, kAXSelectedTextRangeAttribute),
              CFGetTypeID(range) == AXValueGetTypeID() else { return .unavailable }
        var selection = CFRange()
        guard AXValueGetValue(range as! AXValue, .cfRange, &selection),
              selection.location >= 0 else { return .unavailable }
        guard selection.location > 0 else { return .atStart }
        let length = min(selection.location, 100)
        var slice = CFRange(location: selection.location - length, length: length)
        var result: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &slice),
              AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                        parameter, &result) == .success,
              let text = result as? String, !text.isEmpty, text.utf16.count <= length else { return .unavailable }
        return .captured(String(text.suffix(50)))
    }

    static func selectedText(_ pid: pid_t) -> String? {
        guard let field = focused(pid) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.05)
        guard !secure(field) else { return nil }
        // Never fall back to the field value or clipboard in another app.
        return value(field, kAXSelectedTextAttribute) as? String
    }

    static func strings(in element: AXUIElement) -> [String] {
        var parts = [String]()
        var keys = [kAXTitleAttribute, kAXDescriptionAttribute]
        if let range = value(element, kAXVisibleCharacterRangeAttribute),
           CFGetTypeID(range) == AXValueGetTypeID() {
            var slice = CFRange()
            if AXValueGetValue(range as! AXValue, .cfRange, &slice), slice.length > 0 {
                slice.length = min(slice.length, 8000)
                var result: CFTypeRef?
                if let parameter = AXValueCreate(.cfRange, &slice),
                   AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                            parameter, &result) == .success,
                   let visible = result as? String { parts.append(visible) }
            }
        } else {
            keys.append(kAXValueAttribute)
        }
        for key in keys {
            if let string = value(element, key) as? String, !string.isEmpty, string.utf16.count <= 4000 {
                parts.append(string)
            }
        }
        return parts
    }
}

struct WindowContext {
    let pid: pid_t
    let window: AXUIElement?
    let title: String?
    let frame: CGRect?
    let fallbackID: CGWindowID?

    init(pid: pid_t, ocr: Bool) {
        self.pid = pid
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let window = Accessibility.element(app, kAXFocusedWindowAttribute) else {
            self.window = nil
            title = nil
            frame = nil
            // Some renderers do not expose an AX window. Only use the frontmost
            // layer-zero window of the original process, never a desktop crop.
            fallbackID = ocr ? Self.frontWindow(pid: pid) : nil
            return
        }
        fallbackID = nil
        self.window = window
        title = Accessibility.value(window, kAXTitleAttribute) as? String
        var origin = CGPoint.zero
        var size = CGSize.zero
        if let pos = Accessibility.value(window, kAXPositionAttribute),
           let dim = Accessibility.value(window, kAXSizeAttribute),
           CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(dim) == AXValueGetTypeID(),
           AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
           AXValueGetValue(dim as! AXValue, .cgSize, &size) {
            frame = CGRect(origin: origin, size: size)
        } else {
            frame = nil
        }
    }

    private static func frontWindow(pid: pid_t) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String: Any]]
        return windows?.first {
            $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0
        }?[kCGWindowNumber as String] as? CGWindowID
    }

    func readText() -> String {
        guard let window else { return "" }
        var strings = [title ?? ""]
        var queue = [window]
        var index = 0
        let until = Date().addingTimeInterval(0.65)
        while index < queue.count, index < 200, Date() < until, !Task.isCancelled {
            let node = queue[index]
            index += 1
            AXUIElementSetMessagingTimeout(node, 0.08)
            guard !Accessibility.secure(node) else { continue }
            strings += Accessibility.strings(in: node)
            var children: CFArray?
            if queue.count < 300,
               AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, 60, &children) == .success,
               let nodes = children as? [AXUIElement] {
                queue.append(contentsOf: nodes)
            }
        }
        return strings.joined(separator: "\n")
    }

    func recognize() async throws -> String? {
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let candidates = content.windows.filter { window in
            guard window.owningApplication?.processID == pid, window.windowLayer == 0 else { return false }
            if let fallbackID { return window.windowID == fallbackID }
            if let frame {
                let rect = window.frame
                return abs(frame.minX - rect.minX) < 3 && abs(frame.minY - rect.minY) < 3 &&
                       abs(frame.width - rect.width) < 3 && abs(frame.height - rect.height) < 3
            }
            return title?.isEmpty == false && window.title == title
        }
        let exact = candidates.filter { $0.title == title }
        guard let match = candidates.count == 1 ? candidates.first : (exact.count == 1 ? exact.first : nil),
              !Task.isCancelled, match.frame.width > 0, match.frame.height > 0 else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: match)
        let config = SCStreamConfiguration()
        let scale = min(2, 3000 / max(match.frame.width, match.frame.height))
        config.width = max(1, Int(match.frame.width * scale))
        config.height = max(1, Int(match.frame.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        captureLog.notice("OCR screenshot requested")
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        captureLog.notice("OCR screenshot received")
        try Task.checkCancellation()
        return try Self.recognizeText(image)
    }

    static func recognizeText(_ image: CGImage) throws -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    static func selectionTerms(in pids: [pid_t], excluding target: pid_t,
                               read: (pid_t) -> String? = Accessibility.selectedText) -> Keyterms {
        let deadline = ContinuousClock.now + .milliseconds(600)
        var selections = [String]()
        for pid in pids where pid > 0 && pid != target && pid != getpid() {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            if let text = read(pid), !text.isEmpty {
                selections.append(String(text.prefix(8000)))
            }
        }
        var terms = Keyterms()
        if !selections.isEmpty && !Task.isCancelled {
            terms.add(selections.joined(separator: "\n"))
        }
        return terms
    }

    static func extract(pid: pid_t, ocr: Bool, includeSelections: Bool,
                        deliver: @escaping @MainActor (Keyterms?, String?) -> Void) async {
        let target = WindowContext(pid: pid, ocr: ocr)
        guard !Task.isCancelled else { return }
        if let title = target.title, !title.isEmpty {
            var initial = Keyterms()
            initial.add(title)
            await deliver(initial, nil)
        }
        await withTaskGroup(of: Void.self) { group in
            if includeSelections {
                group.addTask {
                    let pids = await MainActor.run {
                        NSWorkspace.shared.runningApplications
                            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
                            .map(\.processIdentifier)
                    }
                    let terms = selectionTerms(in: pids, excluding: pid)
                    if !Task.isCancelled { await deliver(terms, nil) }
                }
            }
            group.addTask {
                var terms = Keyterms()
                terms.add(target.readText())
                if !Task.isCancelled { await deliver(terms, nil) }
            }
            if ocr {
                group.addTask {
                    if let words = try? await OCRGate.shared.run({ try await target.recognize() }) {
                        var terms = Keyterms()
                        terms.add(words)
                        if !Task.isCancelled { await deliver(terms, nil) }
                    } else if !Task.isCancelled {
                        await deliver(nil, "Couldn’t read the focused window with OCR.")
                    }
                }
            }
        }
    }
}
