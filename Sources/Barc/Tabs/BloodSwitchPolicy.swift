import Foundation

/// Keep recognised login callbacks in the browser that started them.
/// Only used when crossing engines, never for ordinary in-engine navigation.
enum BloodSwitchPolicy {
    static func canOpenInOtherEngine(_ url: URL) -> Bool {
        guard BloodURLPolicy.validate(url).isAllowed,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let sensitive = Set(["access_token", "id_token", "refresh_token", "token", "code",
                             "samlresponse", "samlrequest", "relaystate", "oauth_token",
                             "oauth_verifier", "client_secret", "assertion", "ticket", "session_id"])
        var fragment = URLComponents()
        fragment.query = parts.fragment?.split(separator: "?").last.map(String.init)
        let items = (parts.queryItems ?? []) + (fragment.queryItems ?? [])
        if items.contains(where: { sensitive.contains($0.name.lowercased()) }) { return false }
        let paths = Set(["callback", "oauth", "oauth2", "authorize", "saml", "sso"])
        return !url.pathComponents.contains { paths.contains($0.lowercased()) }
    }

    // X serves its signed-out landing screen at the root, even for /home redirects.
    static func isXLandingPage(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased(),
              ["x.com", "www.x.com", "twitter.com", "www.twitter.com"].contains(host) else { return false }
        return url.path.isEmpty || url.path == "/"
    }

    static func isSignInPage(_ url: URL) -> Bool {
        if isXLandingPage(url) { return true }
        let paths = Set(["login", "log-in", "signin", "sign-in", "signup", "sign-up", "auth"])
        return url.pathComponents.contains { paths.contains($0.lowercased()) }
    }
}
