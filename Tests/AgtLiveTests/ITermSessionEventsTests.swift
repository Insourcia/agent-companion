import AgtCore
@testable import AgtLive
import Testing

/// Messages of iTerm2's API for layout changes (`proto/api.proto`).
@Suite struct ITermSessionEventsTests {
    typealias A = ITermAPI

    @Test func subscriptionRequest() {
        // id 5, notification_request (103) { subscribe: true, notification_type: NOTIFY_ON_LAYOUT_CHANGE }
        #expect(ITermSessionEvents.subscribe(id: 5, type: 8) == [0x08, 0x05, 0xBA, 0x06, 0x04, 0x10, 0x01, 0x18, 0x08])
    }

    static func summary(_ id: String) -> [UInt8] { A.field(1, string: id) + A.field(4, string: "title") }

    @Test func sessionsOfEveryTabSplitMinimizedAndFloatingPane() throws {
        // Tab 1: a vertical split, one side itself split. Tab 2: one session, one minimized, one floating pane.
        let inner = A.field(1, varint: 0) + A.field(2, bytes: A.field(1, bytes: Self.summary("B"))) + A.field(2, bytes: A.field(1, bytes: Self.summary("C")))
        let root1 = A.field(1, varint: 1) + A.field(2, bytes: A.field(1, bytes: Self.summary("A"))) + A.field(2, bytes: A.field(2, bytes: inner))
        let tab1 = A.field(2, string: "t1") + A.field(3, bytes: root1)
        let root2 = A.field(2, bytes: A.field(1, bytes: Self.summary("D")))
        let tab2 = A.field(2, string: "t2") + A.field(3, bytes: root2) + A.field(6, bytes: Self.summary("E"))
            + A.field(12, bytes: A.field(1, bytes: Self.summary("F")))
        let window = A.field(1, bytes: tab1) + A.field(1, bytes: tab2) + A.field(2, string: "w1")
        let list = A.field(1, bytes: window) + A.field(2, bytes: Self.summary("BURIED"))
        let msg = A.field(1000, bytes: A.field(8, bytes: A.field(1, bytes: list)))
        #expect(try #require(ITermSessionEvents.layout(msg)) == ["A", "B", "C", "D", "E", "F"])
    }

    @Test func otherMessagesAreNotLayouts() {
        #expect(ITermSessionEvents.layout(A.request(id: 1, field: 103, [])) == nil)
        // terminate_session_notification (7)
        #expect(ITermSessionEvents.layout(A.field(1000, bytes: A.field(7, bytes: A.field(1, string: "X")))) == nil)
    }

    @Test func activateRequest() {
        let msg = ITermSessionEvents.activate(id: 7, sessionID: "S1")
        #expect(A.fields(msg).first.map { $0.0 } == 1)
        let body = A.bytes(msg, 114) ?? []
        #expect(A.bytes(body, 3) == Array("S1".utf8))
        let flags = A.fields(body).compactMap { n, v -> Int? in if case .varint(1) = v { return n } else { return nil } }
        #expect(flags == [4, 5, 6])
        #expect(A.bytes(body, 7) == A.field(2, varint: 1))
    }

    @Test func activateResponseStatus() {
        // id 7, activate_response {} (status absent: OK)
        #expect(ITermSessionEvents.activateResponse(A.field(1, varint: 7) + A.field(114, bytes: [])).map { [$0.0, Int64($0.1)] } == [7, 0])
        // id 8, activate_response { status: BAD_IDENTIFIER }
        #expect(ITermSessionEvents.activateResponse(A.field(1, varint: 8) + A.field(114, bytes: A.field(1, varint: 1))).map { [$0.0, Int64($0.1)] } == [8, 1])
        // A layout notification is not an activate response.
        #expect(ITermSessionEvents.activateResponse(A.field(1000, bytes: A.field(8, bytes: []))) == nil)
    }

    @Test func focusedSessionIsTheActivePaneOfTheCurrentWindow() throws {
        func leaf(_ id: String) -> [UInt8] { A.field(2, bytes: A.field(1, bytes: A.field(1, string: id))) }
        func tab(_ id: String, _ sessions: [String]) -> [UInt8] {
            A.field(1, bytes: A.field(2, string: id) + A.field(3, bytes: sessions.flatMap(leaf)))
        }
        let list = A.field(1, bytes: tab("t1", ["A"]) + tab("t2", ["B", "C"]) + A.field(2, string: "w1"))
            + A.field(1, bytes: tab("t3", ["D"]) + A.field(2, string: "w2"))
        let windows = try #require(ITermSessionEvents.windowList(A.request(id: 3, field: 106, list)))
        func focus(window: String, status: UInt64) throws -> ITermSessionEvents.Focus {
            let items: [[UInt8]] = [A.field(2, bytes: A.field(1, varint: status) + A.field(2, string: window)),
                                    A.field(3, string: "t2"), A.field(3, string: "t3"),
                                    A.field(4, string: "A"), A.field(4, string: "C"), A.field(4, string: "D")]
            return try #require(ITermSessionEvents.focusState(A.request(id: 4, field: 117, items.flatMap { A.field(1, bytes: $0) })))
        }
        #expect(ITermSessionEvents.focusedSession(windows: windows, focus: try focus(window: "w1", status: 0)) == "C")
        #expect(ITermSessionEvents.focusedSession(windows: windows, focus: try focus(window: "w2", status: 1)) == "D")
        // No current window among several: nothing is highlighted rather than a guess.
        #expect(ITermSessionEvents.focusedSession(windows: windows, focus: try focus(window: "w1", status: 2)) == nil)
        #expect(ITermSessionEvents.isFocusChange(A.field(1000, bytes: A.field(9, bytes: A.field(3, string: "t1")))))
        #expect(!ITermSessionEvents.isFocusChange(A.field(1000, bytes: A.field(8, bytes: []))))
    }

    @Test func focusSaysWhetherITermIsInFront() throws {
        func state(_ items: [[UInt8]]) throws -> ITermSessionEvents.Focus {
            try #require(ITermSessionEvents.focusState(A.request(id: 4, field: 117, items.flatMap { A.field(1, bytes: $0) })))
        }
        #expect(try state([A.field(1, varint: 1), A.field(3, string: "t1")]).active)
        #expect(try !state([A.field(1, varint: 0), A.field(3, string: "t1")]).active)
        #expect(try !state([A.field(3, string: "t1")]).active)
    }

    @Test func themeComesFromTheProfileOfTheSession() throws {
        func answer(_ p: [(String, String)]) -> [UInt8] {
            A.request(id: 5, field: 110, p.flatMap { A.field(3, bytes: A.field(1, string: $0.0) + A.field(2, string: $0.1)) })
        }
        func color(_ v: Double, _ space: String) -> String {
            #"{"Red Component":\#(v),"Green Component":\#(v),"Blue Component":\#(v),"Color Space":"\#(space)"}"#
        }
        let all = [("Background Color", color(0.5, "sRGB")), ("Background Color (Light)", color(1, "sRGB")),
                   ("Background Color (Dark)", color(0.17, "P3"))]
        let both = try #require(ITermSessionEvents.theme(answer(all + [("Use Separate Colors for Light and Dark Mode", "true")])))
        #expect(both.light.css == "color(srgb 1.0000 1.0000 1.0000)" && !both.light.isDark)
        #expect(both.dark.css == "color(display-p3 0.1700 0.1700 0.1700)" && both.dark.isDark)
        let single = try #require(ITermSessionEvents.theme(answer(all + [("Use Separate Colors for Light and Dark Mode", "false")])))
        #expect(single.light == single.dark && single.light.red == 0.5)
        #expect(ITermSessionEvents.theme(answer([])) == nil)
        #expect(ITermSessionEvents.theme(A.request(id: 4, field: 117, [])) == nil)
    }
}
