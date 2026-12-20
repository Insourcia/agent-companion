import Foundation

/// Registers a web view tool in iTerm2's toolbelt (`RegisterToolRequest`). iTerm2 stores the registration in its
/// own preferences (`NoSyncDynamicTools`) and restores it at every launch, so this runs once, not on every start.
public enum ITermToolbelt {
    public static let identifier = "app.agentcompanion.toolbelt"

    /// Cookie, then registration: what `agco toolbelt install` and the Settings button do.
    public static func install(url: String, reveal: Bool = true) throws {
        try register(name: "Agent Companion", url: url, reveal: reveal, cookieAndKey: try ITermAPI.requestCookie())
    }

    /// Sends the registration and waits for iTerm2's answer.
    public static func register(name: String, url: String, reveal: Bool, cookieAndKey: String,
                                socketPath: String = ITermAPI.socketPath, timeout: TimeInterval = 10) throws {
        let c = try ITermAPIConnection(cookieAndKey: cookieAndKey, socketPath: socketPath, timeout: timeout)
        defer { c.close() }
        try c.send(requestMessage(name: name, url: url, reveal: reveal))
        if let status = registerStatus(try c.next()), status != 0 {
            throw ITermAPI.Failure(L(format: "iTerm2 refused the toolbelt tool (status %lld)", Int64(status)))
        }
    }

    /// `ClientOriginatedMessage { id = 1; register_tool_request (104) { name 1, identifier 2, tool_type 3, URL 4, reveal 5 } }`.
    static func requestMessage(name: String, url: String, reveal: Bool) -> [UInt8] {
        let body = ITermAPI.field(1, string: name) + ITermAPI.field(2, string: identifier) + ITermAPI.field(3, varint: 1)
            + ITermAPI.field(4, string: url) + ITermAPI.field(5, varint: reveal ? 1 : 0)
        return ITermAPI.request(id: 1, field: 104, body)
    }

    /// Status of `ServerOriginatedMessage.register_tool_response` (field 104, its field 1); nil when absent
    /// (OK is the default value and is not encoded). An `error` (field 2) counts as status -1.
    static func registerStatus(_ msg: [UInt8]) -> Int? {
        for (num, value) in ITermAPI.fields(msg) {
            if num == 2 { return -1 }
            if num == 104, case .bytes(let b) = value {
                for (n, v) in ITermAPI.fields(b) where n == 1 { if case .varint(let s) = v { return Int(s) } }
                return 0
            }
        }
        return nil
    }
}
