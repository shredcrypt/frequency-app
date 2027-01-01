import Foundation
import XCTest
@testable import FrequencyTests

final class TunnelPolicyTests: XCTestCase {
    /// Opened on every address these tests share, in this order.
    private func used(_ order: Int, daysAgo: Double = 0) -> [AddressUse] {
        let at = Date().addingTimeInterval(Double(order) - 1000 - daysAgo * 86400)
        return ["203.0.113.166", "198.51.100.10", "203.0.113.5"].map { AddressUse(ip: $0, first: at, last: at) }
    }

    func testDefaultsAndLegacyMigration() {
        XCTAssertEqual(TunnelPolicy.defaultVPNMode(forSite: "instagram"), .dedicated)
        XCTAssertEqual(TunnelPolicy.defaultVPNMode(forSite: "fansly"), .system)

        // Existing Fansly profile with requireVPN=true, no saved vpnMode -> .system
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "fansly", requireVPN: true, savedMode: nil), .system)
        // Existing Instagram profile with requireVPN=true, no saved vpnMode -> .dedicated
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "instagram", requireVPN: true, savedMode: nil), .dedicated)
        // Fansly downloads don't go through the page, so it never gets a tunnel of its own.
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "fansly", requireVPN: true, savedMode: .dedicated), .system)
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "fansly", requireVPN: false, savedMode: .dedicated), .off)
        XCTAssertFalse(TunnelPolicy.mayUseOwnTunnel(site: "fansly"))
        // Profile with requireVPN=false -> .off regardless of savedMode
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "instagram", requireVPN: false, savedMode: .dedicated), .off)
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "instagram", requireVPN: true, savedMode: .system), .system)
    }

    func testWeChatOnlyKnowsTheMacsOwnConnection() {
        XCTAssertEqual(TunnelPolicy.defaultVPNMode(forSite: "wechat"), .off)
        XCTAssertFalse(TunnelPolicy.mayUseOwnTunnel(site: "wechat"))
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "wechat", requireVPN: false, savedMode: .off), .off)
        XCTAssertEqual(TunnelPolicy.migratedVPNMode(site: "wechat", requireVPN: true, savedMode: .dedicated), .system)
        // "Only with a VPN", turned on from no VPN at all.
        XCTAssertEqual(TunnelPolicy.requiredVPNMode(forSite: "wechat"), .system)
        XCTAssertEqual(TunnelPolicy.requiredVPNMode(forSite: "fansly"), .system)
        XCTAssertEqual(TunnelPolicy.requiredVPNMode(forSite: "instagram"), .dedicated)
    }

    func testAssignedAndSharedEndpointOwners() {
        let p1 = UUID(), p2 = UUID(), p3 = UUID()
        let t1 = SavedTunnel(id: "t1", name: "DE-1", endpoint: "203.0.113.166:51820", state: .connected, exitIP: "1.1.1.1")
        let t2 = SavedTunnel(id: "t2", name: "SG-2", endpoint: "203.0.113.166:51820", state: .stopped)
        let t3 = SavedTunnel(id: "t3", name: "US-1", endpoint: "203.0.113.66:51820", state: .stopped)
        let refs = [
            TunnelProfileRef(id: p1, name: "ig_one", mode: .dedicated, tunnelID: "t1"),
            TunnelProfileRef(id: p2, name: "ig_two", mode: .system, tunnelID: "t1"), // ignored because not dedicated
            TunnelProfileRef(id: p3, name: "ig_three", mode: .dedicated, tunnelID: nil),
        ]

        XCTAssertEqual(TunnelPolicy.assignedOwner(of: "t1", excluding: p3, profiles: refs), "ig_one")
        XCTAssertNil(TunnelPolicy.assignedOwner(of: "t1", excluding: p1, profiles: refs))
        XCTAssertNil(TunnelPolicy.assignedOwner(of: "t3", excluding: p3, profiles: refs))

        XCTAssertEqual(TunnelPolicy.sharedEndpointOwner(for: t2, excluding: p3, tunnels: [t1, t2, t3], profiles: refs), "ig_one")
        XCTAssertNil(TunnelPolicy.sharedEndpointOwner(for: t3, excluding: p3, tunnels: [t1, t2, t3], profiles: refs))
    }

    func testAccessStateMatrixAndDuplicateIPGuard() {
        let p1 = UUID(), p2 = UUID()
        let macIP = MacPublicIPStatus.known("203.0.113.27")
        let connectedA = SavedTunnel(id: "a", name: "US-1", endpoint: "203.0.113.66:51820", state: .connected, exitIP: "203.0.113.66", country: "US")
        let connectedSameIP = SavedTunnel(id: "b", name: "US-2", endpoint: "203.0.113.67:51820", state: .connected, exitIP: "203.0.113.66", country: "US")
        let connectedDistinct = SavedTunnel(id: "c", name: "UK-1", endpoint: "203.0.113.65:51820", state: .connected, exitIP: "203.0.113.65", country: "GB")
        let stoppedT = SavedTunnel(id: "d", name: "JP-1", endpoint: "203.0.113.155:51820", state: .stopped)
        let connectingT = SavedTunnel(id: "e", name: "NL-1", endpoint: "203.0.113.110:51820", state: .connecting)
        let reconnectingT = SavedTunnel(id: "r", name: "CH-1", endpoint: "203.0.113.10:51820", state: .reconnecting)
        let errorT = SavedTunnel(id: "f", name: "AU-1", endpoint: "203.0.113.210:51820", state: .error, error: "Handshake timed out")
        let all = [connectedA, connectedSameIP, connectedDistinct, stoppedT, connectingT, reconnectingT, errorT]
        let others = [TunnelProfileRef(id: p1, name: "Account 1", mode: .dedicated, tunnelID: "a",
                                       uses: [AddressUse(ip: "203.0.113.66", first: Date(), last: Date())])]

        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .off, tunnelID: nil, tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .ready)
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .system, tunnelID: nil, tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .needsSystemVPN)
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .system, tunnelID: nil, tunnels: all, otherProfiles: others, systemVPNUp: true, macIPStatus: macIP), .ready)
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: nil, tunnels: all, otherProfiles: others, systemVPNUp: true, macIPStatus: macIP), .needsTunnelSelection)

        // While initial tunnel list is still loading from core, don't flash missing warning.
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "a", tunnels: [], tunnelsLoaded: false, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .connecting(name: "VPN"))
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "gone", tunnels: all, tunnelsLoaded: true, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .tunnelMissing)

        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "d", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .stopped(name: "JP-1"))
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "e", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .connecting(name: "NL-1"))
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "r", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .reconnecting(name: "CH-1"))
        XCTAssertEqual(TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "f", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP), .tunnelError(name: "AU-1", message: "Handshake timed out", canRetry: true))

        // Without a confirmed Mac address nothing opens, and the tunnel isn't blamed for it.
        func state(_ mac: MacPublicIPStatus, open: Bool) -> TunnelAccessState {
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "c", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: mac, pageOpen: open)
        }
        for open in [false, true] {
            XCTAssertEqual(state(.checking, open: open), .confirmingAddress(name: "UK-1", failed: false))
            XCTAssertEqual(state(.unavailable, open: open), .confirmingAddress(name: "UK-1", failed: true))
        }

        // Duplicate exit IP blocks the later profile unless the pair is explicitly overridden.
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "b", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP),
            .duplicateIP(name: "US-2", ip: "203.0.113.66", otherAccount: "Account 1", otherID: p1)
        )
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "b", tunnels: all, otherProfiles: others, systemVPNUp: false, overriddenPeers: [p1], macIPStatus: macIP),
            .ready
        )
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "c", tunnels: all, otherProfiles: others, systemVPNUp: false, macIPStatus: macIP),
            .ready
        )
    }

    func testFirstHolderPriorityAndSymmetricPairOverride() {
        let p1 = UUID(), p2 = UUID(), p3 = UUID()
        let macIP = MacPublicIPStatus.known("203.0.113.27")
        let t1 = SavedTunnel(id: "t1", name: "DE-1", endpoint: "203.0.113.166:51820", state: .connected, exitIP: "203.0.113.166", country: "SG")
        let t2 = SavedTunnel(id: "t2", name: "SG-2", endpoint: "203.0.113.166:51820", state: .connected, exitIP: "203.0.113.166", country: "SG")
        let t3 = SavedTunnel(id: "t3", name: "SG-3", endpoint: "203.0.113.167:51820", state: .connected, exitIP: "203.0.113.166", country: "SG")
        let all = [t1, t2, t3]
        let refs = [
            TunnelProfileRef(id: p1, name: "account.one", mode: .dedicated, tunnelID: "t1", uses: used(1)),
            TunnelProfileRef(id: p2, name: "account.two", mode: .dedicated, tunnelID: "t2", uses: used(2)),
            TunnelProfileRef(id: p3, name: "account.three", mode: .dedicated, tunnelID: "t3", uses: used(3)),
        ]

        // First holder stays undisturbed (.ready); later account is blocked.
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: all, otherProfiles: refs, systemVPNUp: false, macIPStatus: macIP),
            .ready
        )
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "t2", tunnels: all, otherProfiles: refs, systemVPNUp: false, macIPStatus: macIP),
            .duplicateIP(name: "SG-2", ip: "203.0.113.166", otherAccount: "account.one", otherID: p1)
        )

        // Pair override allows {p1, p2} symmetrically without opening p3.
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "t2", tunnels: all, otherProfiles: refs, systemVPNUp: false, overriddenPeers: [p1], macIPStatus: macIP),
            .ready
        )
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: all, otherProfiles: refs, systemVPNUp: false, overriddenPeers: [p2], macIPStatus: macIP),
            .ready
        )
        // Even if p1 reconnects after p2 , the pair override keeps p1 ready.
        let flippedTwo = [
            TunnelProfileRef(id: p1, name: "account.one", mode: .dedicated, tunnelID: "t1", uses: used(4)),
            TunnelProfileRef(id: p2, name: "account.two", mode: .dedicated, tunnelID: "t2", uses: used(2)),
        ]
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: all, otherProfiles: flippedTwo, systemVPNUp: false, overriddenPeers: [p2], macIPStatus: macIP),
            .ready
        )
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p3, mode: .dedicated, tunnelID: "t3", tunnels: all, otherProfiles: refs, systemVPNUp: false, macIPStatus: macIP),
            .duplicateIP(name: "SG-3", ip: "203.0.113.166", otherAccount: "account.one", otherID: p1)
        )
    }

    func testMacBaselineIPCollisionDetectsRenamedTunnels() {
        let p1 = UUID(), pFansly = UUID()
        let renamedTunnel = SavedTunnel(id: "t1", name: "DE-7 (2)", endpoint: "203.0.113.27:51820", state: .connected, exitIP: "203.0.113.27", country: "SG")

        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: [renamedTunnel], otherProfiles: [], systemVPNUp: true, macIPStatus: .known("203.0.113.27")),
            .duplicateIP(name: "DE-7 (2)", ip: "203.0.113.27", otherAccount: "your Mac's VPN", otherID: nil)
        )
        let withSystemProfile = [TunnelProfileRef(id: pFansly, name: "Fansly 1", mode: .system, tunnelID: nil)]
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: [renamedTunnel], otherProfiles: withSystemProfile, systemVPNUp: true, macIPStatus: .known("203.0.113.27")),
            .duplicateIP(name: "DE-7 (2)", ip: "203.0.113.27", otherAccount: "Fansly 1 (Mac's VPN)", otherID: nil)
        )
        // Even with peer overrides present, a Mac-IP collision cannot be bypassed.
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: [renamedTunnel], otherProfiles: withSystemProfile, systemVPNUp: true, overriddenPeers: [pFansly], macIPStatus: .known("203.0.113.27")),
            .duplicateIP(name: "DE-7 (2)", ip: "203.0.113.27", otherAccount: "Fansly 1 (Mac's VPN)", otherID: nil)
        )
    }

    func testHardeningErrorFailsClosed() {
        let p1 = UUID()
        let connected = SavedTunnel(id: "t1", name: "US-1", endpoint: "203.0.113.66:51820", state: .connected, exitIP: "203.0.113.71", country: "US")
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: [connected], otherProfiles: [], systemVPNUp: false, macIPStatus: .known("203.0.113.27"), hardeningError: "WebRTC protection missing"),
            .tunnelError(name: "US-1", message: "WebRTC protection missing", canRetry: false)
        )
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .system, tunnelID: nil, tunnels: [], otherProfiles: [], systemVPNUp: true, macIPStatus: .known("203.0.113.27"), hardeningError: "WebRTC protection missing"),
            .ready
        )
    }

    func testIPScopedOverrideExpiresWhenIPChanges() {
        XCTAssertTrue(TunnelPolicy.isAllowedOverride(allowedIP: "198.51.100.10", currentIP: "198.51.100.10"))
        XCTAssertFalse(TunnelPolicy.isAllowedOverride(allowedIP: "198.51.100.10", currentIP: "203.0.113.5"))
        XCTAssertFalse(TunnelPolicy.isAllowedOverride(allowedIP: nil, currentIP: "198.51.100.10"))
        XCTAssertFalse(TunnelPolicy.isAllowedOverride(allowedIP: "", currentIP: ""))

        let p1 = UUID(), p2 = UUID()
        let oldIP = "198.51.100.10"
        let newIP = "203.0.113.5"
        let macIP = MacPublicIPStatus.known("203.0.113.27")
        let t1Old = SavedTunnel(id: "t1", name: "DE-1", endpoint: "203.0.113.166:51820", state: .connected, exitIP: oldIP, country: "SG")
        let t2Old = SavedTunnel(id: "t2", name: "SG-2", endpoint: "203.0.113.166:51820", state: .connected, exitIP: oldIP, country: "SG")
        let t1New = SavedTunnel(id: "t1", name: "DE-1", endpoint: "203.0.113.166:51820", state: .connected, exitIP: newIP, country: "SG")
        let t2New = SavedTunnel(id: "t2", name: "SG-2", endpoint: "203.0.113.166:51820", state: .connected, exitIP: newIP, country: "SG")
        let refs = [
            TunnelProfileRef(id: p1, name: "account.one", mode: .dedicated, tunnelID: "t1", uses: used(1)),
            TunnelProfileRef(id: p2, name: "account.two", mode: .dedicated, tunnelID: "t2", uses: used(2)),
        ]

        let allowedOld = TunnelPolicy.isAllowedOverride(allowedIP: oldIP, currentIP: t2Old.exitIP)
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "t2", tunnels: [t1Old, t2Old], otherProfiles: refs, systemVPNUp: false, overriddenPeers: allowedOld ? [p1] : [], macIPStatus: macIP),
            .ready
        )

        let validAfterChange = TunnelPolicy.isAllowedOverride(allowedIP: oldIP, currentIP: t2New.exitIP)
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p2, mode: .dedicated, tunnelID: "t2", tunnels: [t1New, t2New], otherProfiles: refs, systemVPNUp: false, overriddenPeers: validAfterChange ? [p1] : [], macIPStatus: macIP),
            .duplicateIP(name: "SG-2", ip: newIP, otherAccount: "account.one", otherID: p1)
        )

        // Mac-IP collisions stay blocked with no override escape hatch.
        XCTAssertEqual(
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: [t1New], otherProfiles: [], systemVPNUp: true, overriddenPeers: [p2], macIPStatus: .known(newIP)),
            .duplicateIP(name: "DE-1", ip: newIP, otherAccount: "your Mac's VPN", otherID: nil)
        )
    }

    func testOpenPageStaysWhileMacAddressIsLookedUpAgain() {
        let p1 = UUID()
        let tunnel = SavedTunnel(id: "t1", name: "UK-1", state: .connected, exitIP: "203.0.113.76", country: "GB")
        func state(_ mac: MacPublicIPStatus, open: Bool, run: TunnelRunState = .connected) -> TunnelAccessState {
            var t = tunnel
            t.state = run
            return TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1", tunnels: [t], otherProfiles: [],
                                            systemVPNUp: true, macIPStatus: mac, pageOpen: open)
        }
        // Wi-Fi changes, then the lookups fail, then one answers.
        var mac = MacPublicIPStatus.known("203.0.113.27").afterNetworkChange
        XCTAssertEqual(mac, .rechecking(last: "203.0.113.27", failed: false))
        XCTAssertEqual(state(mac, open: true), .ready)
        XCTAssertEqual(state(mac, open: false), .confirmingAddress(name: "UK-1", failed: false))
        mac = mac.afterFailedLookup
        XCTAssertEqual(state(mac, open: true), .ready)
        XCTAssertEqual(state(mac, open: false), .confirmingAddress(name: "UK-1", failed: true))
        XCTAssertEqual(mac.afterNetworkChange, .rechecking(last: "203.0.113.27", failed: false))
        XCTAssertEqual(state(.known("203.0.113.27"), open: false), .ready)

        // A clash closes even an open page, also while the address is being looked up again.
        let clash = TunnelAccessState.duplicateIP(name: "UK-1", ip: "203.0.113.76", otherAccount: "your Mac's VPN", otherID: nil)
        XCTAssertEqual(state(.known("203.0.113.76"), open: true), clash)
        XCTAssertEqual(state(.rechecking(last: "203.0.113.76", failed: true), open: true), clash)

        // The tunnel's own state always comes first: an address answer can't make a dropped tunnel look fine.
        XCTAssertEqual(state(.known("203.0.113.27"), open: true, run: .reconnecting), .reconnecting(name: "UK-1"))
        XCTAssertEqual(state(.known("203.0.113.27"), open: true, run: .stopped), .stopped(name: "UK-1"))

        // A failed lookup never throws away a confirmed address; without one it says so.
        XCTAssertEqual(MacPublicIPStatus.known("1.2.3.4").afterFailedLookup, .known("1.2.3.4"))
        XCTAssertEqual(MacPublicIPStatus.checking.afterFailedLookup, .unavailable)
        XCTAssertEqual(MacPublicIPStatus.unavailable.afterNetworkChange, .checking)
    }

    func testAnAddressStaysTakenWhenItsAccountIsAsleep() {
        let a = UUID(), b = UUID(), ip = "203.0.113.166", day: TimeInterval = 86400, now = Date()
        let mine = SavedTunnel(id: "tb", name: "SG-2", state: .connected, exitIP: ip)
        func state(of id: UUID, aUses: [AddressUse], bUses: [AddressUse] = [], aTunnel: TunnelRunState, allowed: Set<UUID> = []) -> TunnelAccessState {
            let other = SavedTunnel(id: "ta", name: "DE-1", state: aTunnel, exitIP: aTunnel == .connected ? ip : "")
            let refs = [TunnelProfileRef(id: a, name: "one", mode: .dedicated, tunnelID: "ta", uses: aUses),
                        TunnelProfileRef(id: b, name: "two", mode: .dedicated, tunnelID: "tb", uses: bUses)]
            return TunnelPolicy.accessState(profileID: id, mode: .dedicated, tunnelID: id == a ? "ta" : "tb", tunnels: [other, mine],
                                            otherProfiles: refs, systemVPNUp: false, overriddenPeers: allowed, now: now, macIPStatus: .known("203.0.113.27"))
        }
        let wasThere = [AddressUse(ip: ip, first: now - 3 * day, last: now - 2 * day)]
        let taken = TunnelAccessState.duplicateIP(name: "SG-2", ip: ip, otherAccount: "one", otherID: a)
        for run in [TunnelRunState.connected, .reconnecting, .connecting, .stopped, .error] {
            XCTAssertEqual(state(of: b, aUses: wasThere, aTunnel: run), taken, run.rawValue)
        }
        XCTAssertEqual(state(of: b, aUses: wasThere, aTunnel: .stopped, allowed: [a]), .ready)
        // Opened there on purpose later: the first account still keeps its address.
        let later = [AddressUse(ip: ip, first: now - day, last: now)]
        XCTAssertEqual(state(of: a, aUses: wasThere, bUses: later, aTunnel: .connected), .ready)
        XCTAssertEqual(state(of: b, aUses: wasThere, bUses: later, aTunnel: .connected), taken)
        // A tunnel that only connected, with no page opened, takes nothing. After 30 days an address is free again.
        XCTAssertEqual(state(of: b, aUses: [], aTunnel: .connected), .ready)
        XCTAssertEqual(state(of: b, aUses: [AddressUse(ip: ip, first: now - 60 * day, last: now - 31 * day)], aTunnel: .stopped), .ready)

        var uses = AddressUse.noting("1.1.1.1", in: [], now: now - 40 * day)
        uses = AddressUse.noting(ip, in: uses, now: now - day)
        uses = AddressUse.noting(ip, in: uses, now: now)
        XCTAssertEqual(uses, [AddressUse(ip: ip, first: now - day, last: now)])
    }

    func testARemovedAccountsAddressStaysTakenFor30Days() {
        let gone = UUID(), new = UUID(), ip = "203.0.113.166", day: TimeInterval = 86400, now = Date()
        let uses = [AddressUse(ip: ip, first: now - 3 * day, last: now - 2 * day), AddressUse(ip: "1.1.1.1", first: now - 50 * day, last: now - 40 * day)]
        let list = RemovedAccount.remembering(RemovedAccount(id: gone, name: "account.uk", uses: uses), in: [], now: now)
        XCTAssertEqual(list, [RemovedAccount(id: gone, name: "account.uk", uses: [uses[0]])])
        func state(_ allowed: Set<UUID> = [], now: Date) -> TunnelAccessState {
            TunnelPolicy.accessState(profileID: new, mode: .dedicated, tunnelID: "t", tunnels: [SavedTunnel(id: "t", name: "SG-2", state: .connected, exitIP: ip)],
                                     otherProfiles: [TunnelProfileRef(id: new, name: "new", mode: .dedicated, tunnelID: "t")] + list.map(\.ref),
                                     systemVPNUp: false, overriddenPeers: allowed, now: now, macIPStatus: .known("203.0.113.27"))
        }
        XCTAssertEqual(state(now: now), .duplicateIP(name: "SG-2", ip: ip, otherAccount: "account.uk (removed)", otherID: gone))
        XCTAssertEqual(state([gone], now: now), .ready)
        XCTAssertEqual(state(now: now + 29 * day), .ready)
        // Its tunnel itself is free again, an account that never opened anything leaves nothing, and old entries go.
        XCTAssertNil(TunnelPolicy.assignedOwner(of: "t", excluding: new, profiles: list.map(\.ref)))
        XCTAssertEqual(RemovedAccount.remembering(RemovedAccount(id: new, name: "x", uses: []), in: list, now: now), list)
        XCTAssertEqual(RemovedAccount.remembering(nil, in: list, now: now + 29 * day), [])
    }

    func testOnlyAComparableApprovedAddressOpens() {
        let p1 = UUID()
        func state(_ ip: String, held: Bool = false, open: Bool) -> TunnelAccessState {
            TunnelPolicy.accessState(profileID: p1, mode: .dedicated, tunnelID: "t1",
                                     tunnels: [SavedTunnel(id: "t1", name: "UK-1", state: .connected, exitIP: ip, held: held)],
                                     otherProfiles: [], systemVPNUp: true, macIPStatus: .known("203.0.113.27"), pageOpen: open)
        }
        // An address that can't be compared with the Mac's is never taken for a different one.
        for ip in ["", "2001:db8::1", "unknown"] {
            for open in [false, true] {
                guard case .tunnelError(_, _, true) = state(ip, open: open) else { return XCTFail("\(ip) open=\(open)") }
            }
        }
        // A new address: the open page waits, and the comparison itself decides whether it may be let through.
        XCTAssertEqual(state("198.51.100.80", held: true, open: true), .reconnecting(name: "UK-1"))
        XCTAssertEqual(state("198.51.100.80", held: true, open: false), .ready)
        guard case .duplicateIP = state("203.0.113.27", held: true, open: true) else { return XCTFail("a clash comes first") }
        let raw = Data(#"{"id":"t1","name":"UK-1","state":"connected","exit_ip":"1.2.3.4","held":true}"#.utf8)
        XCTAssertEqual(try? JSONDecoder().decode(SavedTunnel.self, from: raw).held, true)
    }

    func testAddressRepliesAndOriginalFiles() {
        XCTAssertEqual(TunnelPolicy.ipv4(inReply: "fl=1\nip=203.0.113.27\nloc=SG\n"), "203.0.113.27")
        XCTAssertEqual(TunnelPolicy.ipv4(inReply: "203.0.113.27\n"), "203.0.113.27")
        for bad in ["", "ip=2606:4700::1111", "<html>sign in to this Wi-Fi</html>", "1.2.3", "1.2.3.999", "1.2.3.4\n5.6.7.8"] {
            XCTAssertEqual(TunnelPolicy.ipv4(inReply: bad), "", bad)
        }
        XCTAssertTrue(TunnelPolicy.mayTrashOriginal(path: "/Users/a/Downloads/WireGuard/UK.conf", inICloud: false))
        XCTAssertFalse(TunnelPolicy.mayTrashOriginal(path: "/Users/a/Desktop/UK.conf", inICloud: true))
        XCTAssertFalse(TunnelPolicy.mayTrashOriginal(path: "/Users/a/Library/Mobile Documents/com~apple~CloudDocs/UK.conf", inICloud: false))
        for code in [NSURLErrorTimedOut, NSURLErrorSecureConnectionFailed, NSURLErrorCannotConnectToHost] {
            let said = TunnelPolicy.loadFailure(site: "Instagram", tunnel: "UK-1", code: code)
            XCTAssertTrue(said.contains("Instagram") && said.contains("UK-1") && !said.contains("\(code)"), said)
        }
    }

    func testScutilParseAndConfExtraction() {
        let sample = """
        Available network connection services in the current set (*=enabled):
        * (Disconnected)   11111111-AAAA-4AAA-8AAA-111111111111 VPN (com.wireguard.macos) "US-1" [VPN:com.wireguard.macos]
        * (Connected)      22222222-BBBB-4BBB-8BBB-222222222222 VPN (com.wireguard.macos) "DE-7" [VPN:com.wireguard.macos]
        * (Connecting)     33333333-CCCC-4CCC-8CCC-333333333333 VPN (com.wireguard.macos) "DE-1" [VPN:com.wireguard.macos]
        """
        XCTAssertEqual(TunnelPolicy.parseConnectedSystemVPNs(scutilOutput: sample), Set(["DE-7"]))

        let dir = URL(fileURLWithPath: "/tmp/WireGuard")
        let f1 = URL(fileURLWithPath: "/tmp/WireGuard/US-1.conf")
        let f2 = URL(fileURLWithPath: "/tmp/WireGuard/UK-1.conf")
        let f3 = URL(fileURLWithPath: "/tmp/WireGuard/README.txt")
        let extracted = TunnelPolicy.extractConfFiles(
            from: [dir, f1],
            isDirectory: { $0.path == dir.path },
            listDir: { _ in [f3, f2, f1] }
        )
        XCTAssertEqual(extracted.map(\.lastPathComponent), ["UK-1.conf", "US-1.conf"])
        XCTAssertEqual(TunnelPolicy.tunnelDisplayName(from: f1), "US-1")
        XCTAssertEqual(TunnelPolicy.defaultImportDirectory(home: "/Users/test", exists: { $0 == "/Users/test/Downloads/WireGuard" }), "/Users/test/Downloads/WireGuard")
        XCTAssertEqual(TunnelPolicy.defaultImportDirectory(home: "/Users/test", exists: { _ in false }), "/Users/test/Downloads")
    }
}
