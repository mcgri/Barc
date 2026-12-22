import AuthenticationServices
import Testing
@testable import Barc

@Suite("PasskeyManager")
@MainActor
struct PasskeyManagerTests {
    @Test("Reports missingEntitlement when process lacks browser passkey entitlement")
    func missingEntitlementReported() async {
        let manager = PasskeyManager(entitlementChecker: { false })
        #expect(!manager.isEntitled)
        #expect(manager.currentStatus() == .missingEntitlement)
        let requested = await manager.requestAuthorization()
        #expect(requested == .missingEntitlement)
    }

    @Test("Maps AuthenticationServices authorization states cleanly")
    func authorizationStateMapping() {
        #expect(PasskeyManager.mapAuthorizationState(.authorized) == .authorized)
        #expect(PasskeyManager.mapAuthorizationState(.notDetermined) == .notDetermined)
        #expect(PasskeyManager.mapAuthorizationState(.denied) == .denied)
    }

    @Test("Status copy is non-empty for every state")
    func statusCopyPopulated() {
        let states: [PasskeyManager.Status] = [.authorized, .notDetermined, .denied, .missingEntitlement]
        for state in states {
            #expect(!state.summary.isEmpty)
            #expect(!state.detailNote.isEmpty)
        }
    }
}
