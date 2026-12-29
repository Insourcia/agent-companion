import AgtCore
import ArgumentParser
import Foundation

/// `agco ask`: asks a session a question (open, asleep or old) without waking it up or writing to its
/// transcript (same as "Ask this session…" in the app).
struct AskCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ask",
        abstract: L("Asks a session a question without waking it up or changing it (no tools, answer from its context)."), aliases: ["demander"])
    @Argument(help: ArgumentHelp(L("Session (ID or prefix), or @colleague for a colleague's session invited into a room."))) var session: String
    @Argument(help: "Question.") var question: String
    @Option(name: .long, help: ArgumentHelp(L("Cap for the question in dollars at API prices. Default: $2, or 1.25 × the estimate for a large session."))) var budget: Double?
    @Flag(name: .long, help: ArgumentHelp(L("Show the cost estimate without asking anything."))) var estimation = false
    @Option(name: [.customLong("room"), .customLong("salle")], help: ArgumentHelp(L("Room of the @colleague session (default: the one this session facilitates)."), valueName: "room")) var room: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        if session.hasPrefix("@") { askColleague(); return }
        let e = daemonCall("sessions.ask.estimate", ["id": .string(session)])
        if estimation {
            if opts.json { printJSON(e); return }
            print(Self.estimateLine(e))
            return
        }
        var p: [String: JSONValue] = ["id": .string(session), "question": .string(question)]
        if let budget { p["max_usd"] = .double(budget) }
        let r = daemonCallLong("sessions.ask", .object(p))
        if opts.json { printJSON(r); return }
        print(r["answer"]?.stringValue ?? "")
        let cost = r["cost_usd"]?.doubleValue.map { L(format: "$%.2f at API prices", $0) } ?? L("unknown cost")
        print("\n— \(cost), \(Int(r["seconds"]?.doubleValue ?? 0)) s")
    }

    /// A teammate's session invited into a room: the question goes through the space, the answer comes back from their Mac.
    func askColleague() {
        var p: [String: JSONValue] = ["to": .string(String(session.dropFirst())), "question": .string(question)]
        if let room { p["room"] = .string(room) } else if let id = currentSessionID(openReadOnly()) { p["animator"] = .string(id) }
        let r = daemonCallLong("rooms.ask.remote", .object(p))
        if opts.json { printJSON(r); return }
        print(r["answer"]?.stringValue ?? "")
    }

    static func estimateLine(_ e: JSONValue) -> String {
        let k = (e["context_tokens"]?.intValue ?? 0) / 1000
        let usd = e["estimate_usd"]?.doubleValue.map { L(format: "$%.2f", $0) } ?? "?"
        let warm = e["warm"]?.boolValue == true
        let cost = warm ? L("copy still cached: a few cents")
            : L(format: "first question: at most %@ at API prices, the next ones within the hour much less", usd)
        return L(format: "context: %lld k tokens (%@) · %@", k, e["model"]?.stringValue ?? L("unknown model"), cost)
    }
}
