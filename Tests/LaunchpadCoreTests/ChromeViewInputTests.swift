import XCTest
@testable import LaunchpadCore

final class ChromeViewInputTests: XCTestCase {
    func params(_ m: [String: Any]) -> [String: Any] { m["params"] as? [String: Any] ?? [:] }

    func testAPointInThePictureMapsToThePage() {
        // A 700x500 picture of a 1400x1000 page: every point doubles.
        let p = ChromeViewInput.pagePoint(viewPoint: (350, 250), imageSize: (700, 500), pageSize: (1400, 1000))
        XCTAssertEqual(p?.x, 700); XCTAssertEqual(p?.y, 500)
        let edge = ChromeViewInput.pagePoint(viewPoint: (9999, -5), imageSize: (700, 500), pageSize: (1400, 1000))
        XCTAssertEqual(edge?.x, 1399, "clamped into the page"); XCTAssertEqual(edge?.y, 0)
        XCTAssertNil(ChromeViewInput.pagePoint(viewPoint: (1, 1), imageSize: (0, 500), pageSize: (1400, 1000)))
    }

    func testThePictureIsFittedAndCentred() {
        let r = ChromeViewInput.fittedRect(image: (1400, 1000), container: (700, 700))!
        XCTAssertEqual(r.width, 700); XCTAssertEqual(r.height, 500)
        XCTAssertEqual(r.x, 0); XCTAssertEqual(r.y, 100, "centred vertically")
        let wide = ChromeViewInput.fittedRect(image: (1000, 500), container: (2000, 500))!
        XCTAssertEqual(wide.width, 1000); XCTAssertEqual(wide.x, 500)
        XCTAssertNil(ChromeViewInput.fittedRect(image: (0, 0), container: (10, 10)))
    }

    func testMouseAndWheelEvents() {
        let down = ChromeViewInput.mouse(type: "mousePressed", x: 10, y: 20, button: .left, clickCount: 2, buttons: 1, modifiers: [.shift, .meta])
        XCTAssertEqual(down["method"] as? String, "Input.dispatchMouseEvent")
        XCTAssertEqual(params(down)["button"] as? String, "left"); XCTAssertEqual(params(down)["clickCount"] as? Int, 2)
        XCTAssertEqual(params(down)["modifiers"] as? Int, 12, "shift 8 + meta 4")
        let wheel = ChromeViewInput.wheel(x: 5, y: 6, deltaX: 0, deltaY: 120)
        XCTAssertEqual(params(wheel)["type"] as? String, "mouseWheel"); XCTAssertEqual(params(wheel)["deltaY"] as? Double, 120)
    }

    func testTypingACharacterSendsKeyDownWithTextThenKeyUp() {
        let events = ChromeViewInput.keyEvents(keyCode: 0, characters: "a")
        XCTAssertEqual(events.map { params($0)["type"] as? String }, ["keyDown", "keyUp"])
        XCTAssertEqual(params(events[0])["text"] as? String, "a")
        XCTAssertEqual(params(events[0])["code"] as? String, "KeyA")
        XCTAssertEqual(params(events[0])["windowsVirtualKeyCode"] as? Int, 65)
        XCTAssertNil(params(events[1])["text"], "key up carries no text")
        let shifted = ChromeViewInput.keyEvents(keyCode: 0, characters: "A", modifiers: [.shift])
        XCTAssertEqual(params(shifted[0])["text"] as? String, "A"); XCTAssertEqual(params(shifted[0])["modifiers"] as? Int, 8)
        let digit = ChromeViewInput.keyEvents(keyCode: 18, characters: "1")
        XCTAssertEqual(params(digit[0])["code"] as? String, "Digit1")
    }

    func testNamedKeysUseTheirOwnNames() {
        let enter = ChromeViewInput.keyEvents(keyCode: 36, characters: "\r")
        XCTAssertEqual(params(enter[0])["key"] as? String, "Enter"); XCTAssertEqual(params(enter[0])["text"] as? String, "\r")
        XCTAssertEqual(params(enter[0])["windowsVirtualKeyCode"] as? Int, 13)
        let back = ChromeViewInput.keyEvents(keyCode: 51, characters: "\u{7f}")
        XCTAssertEqual(params(back[0])["key"] as? String, "Backspace"); XCTAssertNil(params(back[0])["text"])
        for (code, name) in [(123, "ArrowLeft"), (124, "ArrowRight"), (125, "ArrowDown"), (126, "ArrowUp"), (48, "Tab"), (53, "Escape")] {
            XCTAssertEqual(params(ChromeViewInput.keyEvents(keyCode: UInt16(code), characters: "")[0])["key"] as? String, name)
        }
    }

    func testCommandShortcutsSendNoText() {
        let events = ChromeViewInput.keyEvents(keyCode: 0, characters: "a", modifiers: [.meta])
        XCTAssertNil(params(events[0])["text"], "Cmd+A must select all, not type an a")
        XCTAssertEqual(params(events[0])["modifiers"] as? Int, 4)
        XCTAssertEqual(params(events[0])["commands"] as? [String], ["selectAll"], "a Mac's Chrome runs shortcuts from commands")
        for (key, command) in [("c", "copy"), ("x", "cut"), ("v", "paste"), ("z", "undo")] {
            XCTAssertEqual(params(ChromeViewInput.keyEvents(keyCode: 0, characters: key, modifiers: [.meta])[0])["commands"] as? [String], [command])
        }
        XCTAssertEqual(params(ChromeViewInput.keyEvents(keyCode: 6, characters: "z", modifiers: [.meta, .shift])[0])["commands"] as? [String], ["redo"])
        XCTAssertNil(params(ChromeViewInput.keyEvents(keyCode: 0, characters: "q", modifiers: [.meta])[0])["commands"])
        XCTAssertNil(params(ChromeViewInput.keyEvents(keyCode: 0, characters: "a")[0])["commands"], "plain typing has none")
        XCTAssertTrue(ChromeViewInput.keyEvents(keyCode: 0, characters: "").isEmpty)
    }

    func testScreencastMessagesAndFrames() {
        let start = ChromeViewInput.startScreencast(maxWidth: 800, maxHeight: 600, quality: 50)
        XCTAssertEqual(start["method"] as? String, "Page.startScreencast"); XCTAssertEqual(params(start)["format"] as? String, "jpeg")
        XCTAssertEqual(params(ChromeViewInput.ack(frameSession: 7))["sessionId"] as? Int, 7)
        let event: [String: Any] = ["data": Data([0xFF, 0xD8]).base64EncodedString(), "sessionId": 3,
                                    "metadata": ["deviceWidth": 1280, "deviceHeight": 720.5, "offsetTop": 0]]
        let frame = ChromeViewInput.frame(from: event)
        XCTAssertEqual(frame?.jpeg, Data([0xFF, 0xD8])); XCTAssertEqual(frame?.ackId, 3)
        XCTAssertEqual(frame?.pageWidth, 1280); XCTAssertEqual(frame?.pageHeight, 720.5)
        XCTAssertNil(ChromeViewInput.frame(from: ["data": "!!", "sessionId": 1, "metadata": [:]]))
        XCTAssertNil(ChromeViewInput.frame(from: ["data": "AA==", "sessionId": 1, "metadata": ["deviceWidth": 0, "deviceHeight": 0]]))
    }

    func testPagesComeFromTheJSONListWithoutExtrasOrDevTools() {
        let json = """
        [{"id":"A","type":"page","title":"One","url":"https://a.example"},{"id":"B","type":"service_worker","url":"https://a.example/sw.js"},
         {"id":"C","type":"page","title":"DevTools","url":"devtools://devtools/bundled/x.html"},{"id":"D","type":"page","title":"","url":"about:blank"},
         {"id":"E","type":"page","title":"Ext","url":"chrome-extension://abc/page.html"}]
        """
        XCTAssertEqual(ChromeViewInput.pages(fromJSONList: Data(json.utf8)).map(\.id), ["A", "D"])
        XCTAssertTrue(ChromeViewInput.pages(fromJSONList: Data("nope".utf8)).isEmpty)
    }
}
