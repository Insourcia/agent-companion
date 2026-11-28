@testable import AgtCore
import Foundation

/// Space team simulated in memory: registry and envelopes as the accounts server returns them, and one channel per
/// member whose loading rereads that registry (a removal is seen on the next reread), names included. Nina creates
/// the team and adds Victor and Bob.
final class SpaceFixture: @unchecked Sendable {
    static let team = "e_essai"

    struct Member: Sendable {
        let account: String
        let email: String
        let keys: DeviceKeys
        let dev: RegistryDevice
    }

    private let lock = NSLock()
    private var records: [RegistryRecord] = []
    private var envelopes: [String: [Int: String]] = [:]
    let nina: Member, victor: Member, bob: Member

    static func member(_ name: String) throws -> Member {
        let k = try DeviceKeys.generate(preferEnclave: false)
        return Member(account: "c_\(name)", email: "\(name)@exemple.fr", keys: k, dev: try k.registryDevice(id: "a_\(name)", account: "c_\(name)"))
    }

    init() throws {
        nina = try Self.member("nina"); victor = try Self.member("victor"); bob = try Self.member("bob")
        let created = try writer(nina).creation(email: nina.email)
        post(created.entry, by: nina); put(1, created.envelopes)
        let added = try writer(nina).add([victor.dev, bob.dev], emails: [victor.account: victor.email, bob.account: bob.email],
                                           state: try state(), current: created.key)
        post(added.entry, by: nina); put(1, added.envelopes)
    }

    func writer(_ m: Member) -> RegistryWriter { RegistryWriter(team: Self.team, me: m.dev, keys: m.keys) }

    func post(_ e: SignedEntry, by m: Member) {
        lock.withLock { records.append(e.record(device: m.dev.id)) }
    }

    func put(_ epoch: Int, _ env: [String: String]) {
        lock.withLock { for (d, b) in env { envelopes[d, default: [:]][epoch] = b } }
    }

    func state() throws -> TeamState { try TeamState.replay(lock.withLock { records }, team: Self.team) }

    func keyring(_ m: Member, _ st: TeamState) throws -> TeamKeyring {
        try TeamKeyring(state: st, envelopes: lock.withLock { envelopes[m.dev.id] ?? [:] }, recipientID: m.dev.id, recipient: m.keys)
    }

    /// Bob leaves the team: a new epoch he cannot read, and his name goes away with his last device.
    func removeBob() throws {
        let st = try state()
        let r = try writer(nina).remove(accounts: [bob.account], state: st, current: try keyring(nina, st).key(st.epoch))
        post(r.entry, by: nina); put(r.key.epoch, r.envelopes)
    }

    /// New member added by Nina in the current epoch: they receive that epoch's key, which unrolls the
    /// previous ones.
    func addMember(_ name: String) throws -> Member {
        let m = try Self.member(name)
        let st = try state()
        let r = try writer(nina).add([m.dev], emails: [m.account: m.email], state: st, current: try keyring(nina, st).key(st.epoch))
        post(r.entry, by: nina); put(st.epoch, r.envelopes)
        return m
    }

    func channel(_ m: Member) -> SpaceChannel {
        SpaceChannel(team: Self.team, account: m.account, device: m.dev.id, keys: m.keys) { [self] in
            let st = try state()
            return (st, try keyring(m, st), st.handles)
        }
    }
}
