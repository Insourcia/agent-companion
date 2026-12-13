@testable import agco
import ArgumentParser
import Testing

/// Commands and options renamed to English keep their French spelling as an alias: a script, a room facilitator
/// prompt or a habit written for an earlier version keeps working.
@Suite struct FrenchAliasesTests {
    func parse<T: ParsableCommand>(_ args: [String], as _: T.Type) throws -> T {
        let c = try AgtCommand.parseAsRoot(args)
        return try #require(c as? T, "\(args) → \(type(of: c))")
    }

    @Test func sendCommands() throws {
        for args in [["envoi", "reprendre", "abc", "--profil", "~/.claude", "--dossier", "/x", "--cloner", "--ouvrir", "--equipe", "acme"],
                     ["send", "resume", "abc", "--profile", "~/.claude", "--folder", "/x", "--clone", "--open", "--team", "acme"]] {
            let c = try parse(args, as: SendResumeCommand.self)
            #expect(c.id == "abc" && c.profile == "~/.claude" && c.folder == "/x" && c.clone && c.open && c.team.team == "acme")
        }
        for args in [["envoi", "session", "s1", "--a", "bob", "--masquer-douteux", "--oui"],
                     ["send", "session", "s1", "--to", "bob", "--mask-doubtful", "--yes"]] {
            let c = try parse(args, as: SendSessionCommand.self)
            #expect(c.session == "s1" && c.to == "bob" && c.maskDoubtful && c.yes)
        }
        _ = try parse(["envoi", "pousser", "s1"], as: SendPushCommand.self)
        _ = try parse(["envoi", "ouvrir", "abc"], as: SendShowCommand.self)
        _ = try parse(["send", "show", "abc"], as: SendShowCommand.self)
        _ = try parse(["envoi", "recevoir", "abc"], as: SendReceiveCommand.self)
        _ = try parse(["send", "receive", "abc"], as: SendReceiveCommand.self)
    }

    @Test func roomCommands() throws {
        for args in [["salle", "ouvrir", "s1", "--sujet", "Schéma", "--collegue", "bob", "--equipe", "acme", "--tours", "2",
                      "--sans-budget", "--dossier", "/x", "--apercu", "--reveiller"],
                     ["room", "open", "s1", "--subject", "Schéma", "--colleague", "bob", "--team", "acme", "--rounds", "2",
                      "--no-budget", "--folder", "/x", "--preview", "--wake"]] {
            let c = try parse(args, as: RoomOpenCommand.self)
            #expect(c.subject == "Schéma" && c.colleague == ["bob"] && c.team == "acme" && c.rounds == 2 && c.noBudget
                    && c.folder == "/x" && c.preview && c.wake)
        }
        _ = try parse(["salle", "liste"], as: RoomListCommand.self)
        _ = try parse(["salle", "arreter", "r1"], as: RoomStopCommand.self)
        _ = try parse(["salle", "fil", "r1"], as: RoomThreadCommand.self)
        _ = try parse(["room", "thread", "r1"], as: RoomThreadCommand.self)
        #expect(try parse(["salle", "accepter", "i1", "--session", "s1", "--plafond", "3"], as: RoomAcceptCommand.self).cap == 3)
        #expect(try parse(["room", "accept", "i1", "--session", "s1", "--cap", "3"], as: RoomAcceptCommand.self).cap == 3)
        _ = try parse(["salle", "decliner", "i1"], as: RoomDeclineCommand.self)
        #expect(try parse(["salle", "poster", "r1", "s1", "bonjour", "--auteur", "nina"], as: RoomPostCommand.self).author == "nina")
        #expect(try parse(["room", "post", "r1", "s1", "bonjour", "--author", "nina"], as: RoomPostCommand.self).author == "nina")
        for args in [["demander", "@bob", "Ton avis ?", "--salle", "r1"], ["ask", "@bob", "Ton avis ?", "--room", "r1"]] {
            let c = try parse(args, as: AskCommand.self)
            #expect(c.session == "@bob" && c.question == "Ton avis ?" && c.room == "r1")
        }
    }

    @Test func kitCommands() throws {
        _ = try parse(["kit", "etat", "--equipe", "acme"], as: KitStatusCommand.self)
        _ = try parse(["kit", "status", "--team", "acme"], as: KitStatusCommand.self)
        _ = try parse(["kit", "publier", "/x"], as: KitPublishCommand.self)
        _ = try parse(["kit", "proposer", "/x"], as: KitProposeCommand.self)
        _ = try parse(["kit", "accepter", "p1"], as: KitAcceptCommand.self)
        _ = try parse(["kit", "refuser", "p1"], as: KitRefuseCommand.self)
        _ = try parse(["kit", "reject", "p1"], as: KitRefuseCommand.self)
        #expect(try parse(["kit", "exporter", "/x", "--proposition", "p1"], as: KitExportCommand.self).proposal == "p1")
        #expect(try parse(["kit", "export", "/x", "--proposal", "p1"], as: KitExportCommand.self).proposal == "p1")
        for args in [["kit", "installer", "--tout", "--reglages", "--profil", "/p"], ["kit", "install", "--all", "--settings", "--profile", "/p"]] {
            let c = try parse(args, as: KitInstallCommand.self)
            #expect(c.all && c.settings && c.profile == ["/p"])
        }
        _ = try parse(["kit", "retirer"], as: KitRemoveCommand.self)
        _ = try parse(["kit", "uninstall"], as: KitRemoveCommand.self)
    }

    @Test func busTeamAndOtherCommands() throws {
        #expect(try parse(["bus", "basculer", "--retour"], as: BusSwitchCommand.self).revert)
        #expect(try parse(["bus", "switch", "--revert"], as: BusSwitchCommand.self).revert)
        _ = try parse(["bus", "brouillon", "t1", "--bus", "b"], as: BusDraftCommand.self)
        _ = try parse(["bus", "draft", "t1", "--bus", "b"], as: BusDraftCommand.self)
        #expect(try parse(["bus", "auto", "s1", "off", "--plafond", "2"], as: BusAutoCommand.self).cap == 2)
        for args in [["team", "espace", "--creer", "--nom", "Acme", "--depot", "gitlab.com/acme"],
                     ["team", "space", "--create", "--name", "Acme", "--repo", "gitlab.com/acme"]] {
            let c = try parse(args, as: TeamSpaceCommand.self)
            #expect(c.create && c.name == "Acme" && c.repo == ["gitlab.com/acme"])
        }
        #expect(try parse(["team", "espace", "--modifier"], as: TeamSpaceCommand.self).edit)
        #expect(try parse(["team", "espace", "--verifier"], as: TeamSpaceCommand.self).verify)
        #expect(try parse(["team", "seau", "--creer"], as: TeamBucketCommand.self).create)
        #expect(try parse(["team", "bucket", "--create"], as: TeamBucketCommand.self).create)
        for args in [["hibernate", "--reactivite", "forte", "--sans-pression"], ["hibernate", "--sensitivity", "forte", "--no-pressure"]] {
            let c = try parse(args, as: HibernateCommand.self)
            #expect(c.sensitivity == "forte" && c.noPressure)
        }
    }

    /// The MCP relay is written into users' MCP declarations: the earlier name must keep running them.
    @Test func mcpRelayKeepsItsEarlierName() throws {
        for sub in ["mcp-relais", "mcp-relay"] {
            let c = try parse([sub, "tavily", "--", "npx", "-y", "tavily-mcp"], as: MCPRelayCommand.self)
            #expect(c.name == "tavily" && c.command == ["npx", "-y", "tavily-mcp"])
        }
    }
}

@Suite struct MoveBulkTests {
    @Test func durations() {
        #expect(MoveCommand.hours("90m") == 1.5 && MoveCommand.hours("24h") == 24 && MoveCommand.hours("2d") == 48 && MoveCommand.hours("6") == 6)
        #expect(MoveCommand.hours("x") == nil && MoveCommand.hours("0h") == nil && MoveCommand.hours("") == nil)
    }

    @Test func bulkOptionsParse() throws {
        let c = try #require(try AgtCommand.parseAsRoot(["move", "--from", "perso", "--to", "work", "--since", "6h", "--dry-run"]) as? MoveCommand)
        #expect(c.from == "perso" && c.to == "work" && c.since == "6h" && c.dryRun && c.ref.session == nil)
        _ = try AgtCommand.parseAsRoot(["hook", "install", "--profile", "x", "--write"])
    }
}
