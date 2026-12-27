import AppKit
import XCTest
@testable import Dictate

final class LocalTests: XCTestCase {
    func testDictionarySurvivesContextUpdates() {
        var terms = Keyterms(dictionary: "  Raycast \n\nNew York\nraycast\nC++")
        let personal = ["Raycast", "New York", "C++"]
        XCTAssertEqual(terms.list, personal)
        var context = Keyterms()
        context.add("RAYCAST SwiftUI")
        terms.merge(context)
        XCTAssertEqual(terms.list, ["SwiftUI"] + personal)
        terms.add("AppKit")
        XCTAssertEqual(Array(terms.list.suffix(3)), personal)
    }

    func testDictionaryReservesCountAndBytes() {
        let names = (0..<51).map { "Project\($0)" }
        var terms = Keyterms(dictionary: names.joined(separator: "\n"))
        terms.add("SwiftUI")
        XCTAssertEqual(terms.list, Array(names.prefix(50)))
        XCTAssertEqual(terms.skipped, 1)

        let large = (10..<51).map { String(repeating: "界", count: 8) + String($0) }
        var limited = Keyterms(dictionary: large.joined(separator: "\n"))
        limited.add("LongContextName")
        XCTAssertEqual(limited.list, Array(large.prefix(38)))
        XCTAssertEqual(limited.skipped, 3)
    }

    func testFocusedPanelOverridesFrontmostApp() throws {
        let panel = AXUIElementCreateApplication(getpid())
        let target = try XCTUnwrap(Accessibility.target(field: panel, frontmost: getpid() + 1))
        XCTAssertEqual(target.pid, getpid())
        XCTAssertEqual(target.field, panel)
    }

    func testMicrophoneChunksAreLossless() {
        var buffer = PCMBuffer()
        var packets = [Data]()
        let bytes = Data((0..<13000).map { UInt8(truncatingIfNeeded: $0) })
        for index in stride(from: 0, to: bytes.count, by: 680) {
            buffer.append(bytes.subdata(in: index..<min(bytes.count, index + 680))) { packets.append($0) }
        }
        XCTAssertEqual(packets.count, 5)
        XCTAssertTrue(packets.allSatisfy { $0.count == 2560 })
        let tail = buffer.flush()
        XCTAssertEqual(tail.count, 200)
        XCTAssertEqual(packets.reduce(Data(), +) + tail, bytes)
        XCTAssertTrue(buffer.flush().isEmpty)
    }

    func testTurnSpacing() {
        XCTAssertEqual(PasteQueue.formatted("One", continuing: false), "One")
        XCTAssertEqual(PasteQueue.formatted("Two", continuing: true), " Two")
        XCTAssertEqual(PasteQueue.formatted(", actually", continuing: true), ", actually")
        XCTAssertEqual(PasteQueue.formatted("你好", continuing: true), "你好")
    }

    func testBackgroundSelections() {
        let target = getpid() + 1
        var queried = [pid_t]()
        let terms = WindowContext.selectionTerms(in: [getpid(), target, target+1, target+2, target+3],
                                                 excluding: target) { pid in
            queried.append(pid)
            if pid == target+1 { return nil }
            return pid == target+2 ? "API_KEY=HiddenValue" : "SwiftKit"
        }
        XCTAssertEqual(queried, [target+1, target+2, target+3])
        XCTAssertEqual(terms.list, ["SwiftKit"])
    }

    func testCumulativeWindowTerms() {
        var ax = Keyterms()
        ax.add("Project\nElevenLabs\nWebSocket\nAPI_KEY=UltraSensitive\nsk-NotForUpload\nSave")
        var image = Keyterms()
        image.add("OpenAI\nElevenLabs\nFooBar_Kit\nNASA")
        ax.merge(image)
        let result = ax.list
        for term in ["OpenAI", "WebSocket", "ElevenLabs", "FooBar_Kit", "NASA"] {
            XCTAssertTrue(result.contains(term), term)
        }
        XCTAssertEqual(result.filter { $0.lowercased() == "elevenlabs" }.count, 1)
        XCTAssertFalse(result.contains(where: { $0.contains("Sensitive") || $0.contains("Upload") }))
        XCTAssertFalse(result.contains("Save"))
    }

    func testTermLimits() {
        var terms = Keyterms()
        terms.add((0..<120).map { "CustomLongIdentifierNumber\($0)" }.joined(separator: "\n"))
        XCTAssertFalse(terms.list.isEmpty)
        XCTAssertLessThanOrEqual(terms.list.count, 50)
        XCTAssertLessThanOrEqual(terms.list.joined().utf8.count, 1000)
    }

    func testDefaultShortcut() {
        XCTAssertEqual(Shortcut(rawValue: 0), .option)
        XCTAssertEqual(Set(Shortcut.allCases.map(\.modifiers)).count, Shortcut.allCases.count)
    }

    @MainActor
    func testOCRFromSyntheticWindow() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800,
            pixelsHigh: 160, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 800, height: 160).fill()
        ("OpenAI WebSocket" as NSString).draw(at: NSPoint(x: 40, y: 40),
            withAttributes: [.font: NSFont.systemFont(ofSize: 64), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = try XCTUnwrap(bitmap.cgImage)
        let words = try XCTUnwrap(WindowContext.recognizeText(image))
        var terms = Keyterms()
        terms.add(words)
        XCTAssertTrue(terms.list.contains("WebSocket"), words)
    }
}
