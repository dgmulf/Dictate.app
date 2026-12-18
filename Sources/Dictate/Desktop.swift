import AppKit
import Carbon.HIToolbox

enum Shortcut: Int, CaseIterable {
    case option, controlOption, shiftOption, commandShift

    var label: String {
        switch self {
        case .option: return "⌥ Space"
        case .controlOption: return "⌃ ⌥ Space"
        case .shiftOption: return "⇧ ⌥ Space"
        case .commandShift: return "⇧ ⌘ Space"
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .option: return UInt32(optionKey)
        case .controlOption: return UInt32(controlKey | optionKey)
        case .shiftOption: return UInt32(shiftKey | optionKey)
        case .commandShift: return UInt32(shiftKey | cmdKey)
        }
    }
}

final class HotKey {
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var held = false
    private var escape: EventHotKeyRef?
    var cancel: (() -> Void)?

    func watchEscape(_ enable: Bool) -> Bool {
        if let escape { UnregisterEventHotKey(escape) }
        escape = nil
        guard enable else { return true }
        let id = EventHotKeyID(signature: 0x44494354, id: 2)
        return RegisterEventHotKey(UInt32(kVK_Escape), 0, id, GetApplicationEventTarget(), 0, &escape) == noErr
    }
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, pointer in
            guard let event, let pointer else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<HotKey>.fromOpaque(pointer).takeUnretainedValue()
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                nil, &key) == noErr, key.signature == 0x44494354 else { return OSStatus(eventNotHandledErr) }
            if key.id == 2 {
                if GetEventKind(event) == UInt32(kEventHotKeyPressed) { owner.cancel?() }
                return noErr
            }
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                owner.held = false
            } else if !owner.held {
                owner.held = true
                owner.action()
            }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func register(_ shortcut: Shortcut) -> Bool {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
        held = false
        let id = EventHotKeyID(signature: 0x44494354, id: 1)
        return handler != nil && RegisterEventHotKey(UInt32(kVK_Space), shortcut.modifiers,
            id, GetApplicationEventTarget(), 0, &reference) == noErr
    }

    deinit {
        if let escape { UnregisterEventHotKey(escape) }
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}

@MainActor
final class PasteQueue {
    private struct Paste {
        let text: String
        let pid: pid_t
        let field: AXUIElement?
    }

    private var items = [Paste]()
    private var busy = false
    private var lastField: AXUIElement?
    private var lastPID: pid_t?
    private let failure: (String) -> Void

    init(failure: @escaping (String) -> Void) { self.failure = failure }

    func resetSpacing() {
        lastField = nil
        lastPID = nil
    }

    func paste(_ text: String) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != getpid(), !IsSecureEventInputEnabled() else {
            return failure("Paste skipped: focus a non-secure text field.")
        }
        items.append(Paste(text: text, pid: pid, field: Accessibility.focused(pid)))
        next()
    }

    private func next() {
        guard !busy, !items.isEmpty else { return }
        let item = items.removeFirst()
        let focused = Accessibility.focused(item.pid)
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == item.pid,
              item.field == focused, focused.map({ !Accessibility.secure($0) }) ?? true,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            failure("Paste skipped. Check focus and Accessibility access.")
            return next()
        }

        let same = lastPID == item.pid && lastField == item.field
        let content = Self.formatted(item.text, continuing: same)
        let board = NSPasteboard.general
        let original = (board.pasteboardItems ?? []).map { source in
            let copy = NSPasteboardItem()
            for type in source.types {
                if let data = source.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        busy = true
        board.clearContents()
        let payload = NSPasteboardItem()
        payload.setString(content, forType: .string)
        payload.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        let wrote = board.writeObjects([payload])
        let version = board.changeCount
        if wrote {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(item.pid)
            up.postToPid(item.pid)
            lastField = item.field
            lastPID = item.pid
        } else {
            failure("Could not write the pasteboard.")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
            // Never overwrite something the user copied after our paste.
            if board.changeCount == version {
                board.clearContents()
                if !original.isEmpty { board.writeObjects(original) }
            }
            busy = false
            next()
        }
    }

    nonisolated static func formatted(_ text: String, continuing: Bool) -> String {
        guard continuing, let first = text.first, !",.!?:;)]}，。？、！".contains(first),
              !first.isWhitespace, first.unicodeScalars.first?.properties.isIdeographic != true else { return text }
        return " " + text
    }
}
