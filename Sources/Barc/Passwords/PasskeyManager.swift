// Modified for Barc: native macOS iCloud Passkeys entitlement and authorization support.
import AppKit
import AuthenticationServices
import Foundation
import Security

/// Inspects and manages Apple iCloud Passkeys access for Barc on macOS.
///
/// WebKit routes `navigator.credentials` WebAuthn ceremonies to macOS
/// `AuthenticationServices` (`ASAuthorizationController`). On macOS, a third-party
/// browser can only use Apple Passwords / iCloud Keychain passkeys for arbitrary
/// websites when signed with Apple's managed entitlement
/// `com.apple.developer.web-browser.public-key-credential` and authorized by the user.
@MainActor
final class PasskeyManager {
    nonisolated static let entitlementKey = "com.apple.developer.web-browser.public-key-credential"
    static let shared = PasskeyManager()

    enum Status: Equatable {
        /// Signed with the browser passkey entitlement and authorized by macOS.
        case authorized
        /// Signed with the entitlement, awaiting first-time user permission.
        case notDetermined
        /// Signed with the entitlement, but access was denied in System Settings.
        case denied
        /// Ad-hoc or non-entitled build (missing Apple's managed browser entitlement).
        case missingEntitlement

        var summary: String {
            switch self {
            case .authorized:
                return "Active — iCloud Keychain & Touch ID passkeys are enabled."
            case .notDetermined:
                return "Ready to enable — click Authorize to allow Apple Passwords passkeys."
            case .denied:
                return "Blocked in macOS — allow Barc in System Settings to use passkeys."
            case .missingEntitlement:
                return "Not entitled in this build — requires an Apple-approved provisioning profile."
            }
        }

        var detailNote: String {
            switch self {
            case .authorized:
                return "Websites that ask for a passkey or Touch ID (such as AWS, GitHub, and Google) use macOS Apple Passwords directly."
            case .notDetermined:
                return "This build includes Apple\u{2019}s browser passkey entitlement. Grant macOS permission once to sign in with Touch ID and iCloud Keychain passkeys."
            case .denied:
                return "macOS denied passkey access for Barc. Re-enable Barc in System Settings → Passwords / Privacy & Security, then reopen Settings."
            case .missingEntitlement:
                return "macOS restricts iCloud Keychain passkeys for third-party browsers behind Apple\u{2019}s managed com.apple.developer.web-browser.public-key-credential entitlement. Sign Barc with an approved provisioning profile (Tools/sign-with-passkeys.sh) to enable Touch ID passkeys."
            }
        }
    }

    private let entitlementChecker: () -> Bool
    private let credentialManager: ASAuthorizationWebBrowserPublicKeyCredentialManager

    init(
        entitlementChecker: @escaping () -> Bool = PasskeyManager.processHasBrowserPasskeyEntitlement,
        credentialManager: ASAuthorizationWebBrowserPublicKeyCredentialManager = ASAuthorizationWebBrowserPublicKeyCredentialManager()
    ) {
        self.entitlementChecker = entitlementChecker
        self.credentialManager = credentialManager
    }

    /// Returns true if the running binary is signed with
    /// `com.apple.developer.web-browser.public-key-credential = true`.
    nonisolated static func processHasBrowserPasskeyEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        guard let raw = SecTaskCopyValueForEntitlement(task, entitlementKey as CFString, nil) else {
            return false
        }
        return (raw as? Bool) == true
    }

    var isEntitled: Bool {
        entitlementChecker()
    }

    func currentStatus() -> Status {
        guard isEntitled else { return .missingEntitlement }
        return Self.mapAuthorizationState(credentialManager.authorizationStateForPlatformCredentials)
    }

    /// Prompts macOS for Apple Passwords / Passkey access when entitled.
    func requestAuthorization() async -> Status {
        guard isEntitled else { return .missingEntitlement }
        let state = await withCheckedContinuation { continuation in
            credentialManager.requestAuthorizationForPublicKeyCredentials { newState in
                continuation.resume(returning: newState)
            }
        }
        return Self.mapAuthorizationState(state)
    }

    func openSystemPasskeySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Passwords-Settings.extension") {
            if NSWorkspace.shared.open(url) { return }
        }
        if let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
            NSWorkspace.shared.open(fallback)
        }
    }

    static func mapAuthorizationState(
        _ state: ASAuthorizationWebBrowserPublicKeyCredentialManager.AuthorizationState
    ) -> Status {
        switch state {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        @unknown default:
            return .notDetermined
        }
    }
}
