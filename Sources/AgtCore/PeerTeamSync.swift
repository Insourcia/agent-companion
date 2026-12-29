import CryptoKit
import Foundation

// How members of a peer-to-peer team keep the same registry without a server.
//
// Every Mac pushes its copy (`PeerTeamSync`) to every member: on contact, and whenever it changes. The receiver
// checks the whole chain from the creation it pinned, then keeps whichever copy the fork rule designates. The copy
// also carries the epoch keys, each sealed for one device: after a removal the admin seals the new key for every
// remaining device, and any member relays those envelopes to the others. A removed device gets none.
//
// Several admins can write the registry at the same time. Two entries signed on the same head make a fork; every
// Mac resolves it the same way (`PeerTeam.forkChoice`, documented in docs/threat-model.md), and the author of the
// losing entries signs again, on top of the winning chain, those that still apply (`PeerTeam.rebase`).

/// A member's copy of the team, as it travels between Macs (wire names in English).
public struct PeerTeamSync: Codable, Sendable, Equatable {
    public var v = 1
    public var team: String
    public var name: String
    public var created: Int64
    public var entries: [RegistryRecord]
    /// Device → epoch → that epoch's key sealed for that device. Only the device itself can open it.
    public var envelopes: [String: [String: String]]
    /// Device → Mac name, for display only.
    public var macs: [String: String]

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(self)
    }
}

/// A conflict between admins, kept for display until an admin dismisses it.
public struct PeerConflict: Codable, Sendable, Equatable {
    public var at: Int64
    public var text: String

    public init(at: Int64, text: String) { self.at = at; self.text = text }
}

/// Outcome of the fork rule between this Mac's chain and an incoming one.
public enum PeerForkChoice: Equatable, Sendable {
    /// Same chain.
    case same
    /// The incoming chain extends this Mac's: adopt it.
    case incomingExtends
    /// This Mac's chain extends the incoming one: keep it (the other Mac will adopt it on contact).
    case localExtends
    /// Concurrent entries after `common` shared ones. `incomingWins` says which side the rule picks, `why` how.
    case fork(common: Int, incomingWins: Bool, why: String)
}

/// What a merge did, for the daemon (save, push again, notify).
public struct PeerMergeOutcome: Sendable, Equatable {
    public var choice: PeerForkChoice
    /// The local team changed (registry, envelopes or names): save it and push it again.
    public var changed = false
    /// This Mac is no longer an active member of the registry kept.
    public var removedMe = false
    /// New conflicts to show to admins.
    public var conflicts: [String] = []
    /// Entries this Mac signed again after losing a fork.
    public var rebased = 0
}

extension PeerTeam {

    /// This Mac's copy, to push to members. Envelopes: this Mac's own, and those it holds for others.
    public static func sync(_ team: PeerLocalTeam, identity: PeerIdentity) throws -> PeerTeamSync {
        let st = try state(team)
        var env: [String: [String: String]] = [:]
        for (dev, m) in team.to_deliver where st.devices[dev]?.active == true { env[dev] = m }
        if !team.envelopes.isEmpty { env[identity.device] = team.envelopes }
        let macs = team.macs.filter { st.devices[$0.key]?.active == true }
        return PeerTeamSync(team: team.id, name: team.name, created: team.created, entries: team.entries, envelopes: env, macs: macs)
    }

    // MARK: Fork rule

    /// Devices removed by `final` among those active in `base`.
    static func removed(from base: TeamState, in final: TeamState) -> Set<String> {
        Set(base.devices.filter { $0.value.active && final.devices[$0.key]?.active == false }.map(\.key))
    }

    /// The rule every Mac applies to two valid chains of the same team, from the same creation:
    ///
    /// 1. one chain contains the other: the longer one;
    /// 2. otherwise, after the shared entries, a branch signed (even in part) by a device that the other branch
    ///    removes loses: a removed admin cannot cancel their removal by writing on an older head;
    /// 3. if both branches are in that case (two admins removing each other), the branch whose first divergent entry
    ///    was signed by the senior admin wins: the one whose account became admin first in the shared chain. Neither a
    ///    date nor a hash decides here, since the author of a branch could choose them;
    /// 4. otherwise the branch that reaches the higher epoch: a removal or a rotation beats an addition or a role
    ///    change, so that when in doubt the team closes rather than opens;
    /// 5. otherwise the branch whose first divergent entry has the lower SHA-256 hash.
    public static func forkChoice(local: [RegistryRecord], incoming: [RegistryRecord], team: String, anchor: String) throws -> PeerForkChoice {
        let a = try TeamState.replay(local, team: team, anchor: anchor)
        let b = try TeamState.replay(incoming, team: team, anchor: anchor)
        var k = 0
        while k < a.digests.count, k < b.digests.count, a.digests[k] == b.digests[k] { k += 1 }
        if k == a.digests.count && k == b.digests.count { return .same }
        if k == a.digests.count { return .incomingExtends }
        if k == b.digests.count { return .localExtends }
        let (base, ranks) = try seniority(Array(local.prefix(k)), team: team, anchor: anchor)
        let authorsA = Set(local[k...].map(\.device)), authorsB = Set(incoming[k...].map(\.device))
        let taintedA = !authorsA.isDisjoint(with: removed(from: base, in: b))
        let taintedB = !authorsB.isDisjoint(with: removed(from: base, in: a))
        if taintedA != taintedB {
            return .fork(common: k, incomingWins: taintedA, why: L("a branch was signed by a device the other one removes"))
        }
        if taintedA {
            func rank(_ device: String) -> Int { base.devices[device].flatMap { ranks[$0.device.account] } ?? .max }
            let ra = rank(local[k].device), rb = rank(incoming[k].device)
            if ra != rb { return .fork(common: k, incomingWins: rb < ra, why: L("two admins removed each other: the senior admin's branch")) }
        }
        if a.epoch != b.epoch {
            return .fork(common: k, incomingWins: b.epoch > a.epoch, why: L("higher epoch"))
        }
        return .fork(common: k, incomingWins: b.digests[k] < a.digests[k], why: L("lower hash of the first divergent entry"))
    }

    /// State after `records`, and for each admin account the number of the entry that made it admin (0: creation).
    static func seniority(_ records: [RegistryRecord], team: String, anchor: String) throws -> (TeamState, [String: Int]) {
        var st = TeamState(team: team)
        var ranks: [String: Int] = [:]
        for (i, r) in records.enumerated() {
            try st.apply(r)
            for acc in st.admins where ranks[acc] == nil { ranks[acc] = i }
            ranks = ranks.filter { st.admins.contains($0.key) }
        }
        if st.genesis != anchor { throw SpaceCryptoError.registry(L("the creation does not match the one known to this Mac")) }
        return (st, ranks)
    }

    // MARK: Merge

    /// Merges a member's copy into this Mac's. The incoming chain is checked in full from the pinned creation, and
    /// refused if it does not replay. Envelopes: this Mac's own are kept once they open to the key the registry
    /// commits to, the others are kept to relay them.
    public static func merge(_ team: inout PeerLocalTeam, sync raw: Data, identity: PeerIdentity, keys: DeviceKeys,
                             now: Int64 = nowMs()) throws -> PeerMergeOutcome {
        guard let s = try? JSONDecoder().decode(PeerTeamSync.self, from: raw), s.v == 1 else {
            throw SpaceCryptoError.format(L("unreadable team copy"))
        }
        guard s.team == team.id else { throw SpaceCryptoError.registry(L("copy of another team")) }
        let choice = try forkChoice(local: team.entries, incoming: s.entries, team: team.id, anchor: team.anchor)
        var out = PeerMergeOutcome(choice: choice)
        var next = team
        switch choice {
        case .same, .localExtends:
            break
        case .incomingExtends:
            next.entries = s.entries
        case let .fork(common, incomingWins, why):
            if incomingWins {
                let mine = team.entries[common...].filter { $0.device == identity.device }
                var lost = next.lost ?? []
                for r in mine where !lost.contains(where: { $0.fingerprint == r.fingerprint }) { lost.append(r) }
                next.lost = lost
                next.entries = s.entries
                let text = L(format: "Two admins changed the registry at the same time: the other Mac's changes were kept (%@).", why)
                out.conflicts.append(text)
                next.conflicts = (next.conflicts ?? []) + [PeerConflict(at: now, text: text)]
            }
        }
        let st = try state(next)
        // Names of Macs: what this Mac knew, completed by the copy.
        for (dev, mac) in s.macs where next.macs[dev] == nil && st.devices[dev] != nil {
            next.macs[dev] = SpaceCode.normalizedName(mac) ?? dev
        }
        // Envelopes.
        for (dev, byEpoch) in s.envelopes {
            for (e, blob) in byEpoch {
                guard let epoch = Int(e), epoch >= 1, epoch <= st.epoch, blob.utf8.count <= 4096 else { continue }
                if dev == identity.device {
                    guard next.envelopes[e] == nil,
                          let k = try? EpochKey.open(blob, team: team.id, epoch: epoch, recipientID: dev, with: keys),
                          TeamKeyring.committed(k, in: st) else { continue }
                    next.envelopes[e] = blob
                } else if st.devices[dev]?.active == true, next.to_deliver[dev]?[e] == nil {
                    next.to_deliver[dev, default: [:]][e] = blob
                }
            }
        }
        next.to_deliver = next.to_deliver.filter { st.devices[$0.key]?.active == true }
        out.removedMe = st.devices[identity.device]?.active != true
        if !out.removedMe, !(next.lost ?? []).isEmpty {
            let r = rebase(&next, identity: identity, keys: keys, now: now)
            out.rebased = r.rebased
            out.conflicts += r.dropped
        }
        out.changed = next != team
        team = next
        return out
    }

    // MARK: Rebase

    /// Signs again, on top of the current chain, the entries this Mac lost in a fork, if they still apply. Those
    /// that no longer apply are dropped and reported as conflicts.
    public static func rebase(_ team: inout PeerLocalTeam, identity: PeerIdentity, keys: DeviceKeys,
                              now: Int64 = nowMs()) -> (rebased: Int, dropped: [String]) {
        let lost = team.lost ?? []
        team.lost = nil
        var rebased = 0
        var dropped: [String] = []
        func drop(_ text: String) {
            dropped.append(text)
            team.conflicts = (team.conflicts ?? []) + [PeerConflict(at: now, text: text)]
        }
        for r in lost {
            guard let raw = Data(base64Encoded: r.entry), let b = try? JSONDecoder().decode(RegistryBody.self, from: raw) else { continue }
            do {
                let st = try state(team)
                // A member who is not an admin only ever adds their own Macs.
                let ownOnly = b.type == .addition && (b.devices ?? []).allSatisfy { $0.account == identity.account }
                guard let me = st.devices[identity.device]?.device, st.isAdmin(device: identity.device) || ownOnly else {
                    drop(L("A change this Mac made to the registry was lost: it is no longer an admin."))
                    continue
                }
                let ring = try keyring(team, state: st, identity: identity, keys: keys)
                let w = RegistryWriter(team: team.id, me: me, keys: keys)
                var next = team
                switch b.type {
                case .addition:
                    let devs = (b.devices ?? []).filter { st.devices[$0.id] == nil }
                    let gone = devs.filter { d in st.devices.values.contains { $0.device.account == d.account && !$0.active } }
                    guard !devs.isEmpty, gone.isEmpty else {
                        if !gone.isEmpty { drop(L("An arrival was not kept: the other admin removed that person in the meantime.")) }
                        continue
                    }
                    var names: [String: String] = [:]
                    for (acc, n) in b.names ?? [:] { names[acc] = SpaceCode.name(fromRegistry: n) }
                    let x = try w.add(devs, names: names, state: st, current: try ring.key(st.epoch))
                    next.entries.append(x.entry.record(device: identity.device))
                    for (dev, env) in x.envelopes { next.to_deliver[dev, default: [:]][String(st.epoch)] = env }
                case .removal:
                    let ids = (b.removed ?? []).filter { st.devices[$0]?.active == true }
                    let accounts = (b.removed_accounts ?? []).filter { st.activeAccounts.contains($0) }
                    guard !ids.isEmpty || !accounts.isEmpty else { continue }
                    let x = try w.remove(devices: ids, accounts: accounts, state: st, current: try ring.key(st.epoch))
                    next.entries.append(x.entry.record(device: identity.device))
                    store(x.envelopes, epoch: x.key.epoch, in: &next, me: identity.device)
                case .role:
                    guard let role = b.role, st.activeAccounts.contains(role.account), st.admins.contains(role.account) != role.admin else { continue }
                    next.entries.append(try w.setRole(account: role.account, admin: role.admin, state: st).record(device: identity.device))
                case .epoch:
                    let x = try w.rotation(state: st, current: try ring.key(st.epoch))
                    next.entries.append(x.entry.record(device: identity.device))
                    store(x.envelopes, epoch: x.key.epoch, in: &next, me: identity.device)
                case .creation, .recovery:
                    continue
                }
                let after = try state(next)
                next.to_deliver = next.to_deliver.filter { after.devices[$0.key]?.active == true }
                team = next
                rebased += 1
            } catch {
                drop(L(format: "A change this Mac made to the registry could not be applied again: %@", "\(error)"))
            }
        }
        return (rebased, dropped)
    }

    /// Envelopes of a new epoch: this Mac's own goes with its keys, the others are kept to hand over.
    static func store(_ envelopes: [String: String], epoch: Int, in team: inout PeerLocalTeam, me: String) {
        for (dev, env) in envelopes {
            if dev == me { team.envelopes[String(epoch)] = env } else { team.to_deliver[dev, default: [:]][String(epoch)] = env }
        }
    }

    // MARK: Admins

    /// Makes a person an admin, or takes the role back. Reserved to admins; the registry refuses to leave the team
    /// without one.
    public static func setRole(_ team: inout PeerLocalTeam, account: String, admin: Bool, identity: PeerIdentity, keys: DeviceKeys) throws {
        let st = try state(team)
        guard let me = st.devices[identity.device]?.device, st.isAdmin(device: identity.device) else {
            throw SpaceCryptoError.registry(L("only an admin can change who is an admin"))
        }
        guard st.activeAccounts.contains(account) else { throw SpaceCryptoError.registry(L("unknown person, or already removed")) }
        guard st.admins.contains(account) != admin else { return }
        guard admin || !st.admins.intersection(st.activeAccounts).subtracting([account]).isEmpty else {
            throw SpaceCryptoError.registry(L("the team would have no admin left"))
        }
        var next = team
        next.entries.append(try RegistryWriter(team: team.id, me: me, keys: keys).setRole(account: account, admin: admin, state: st)
            .record(device: identity.device))
        _ = try state(next)
        team = next
    }
}
