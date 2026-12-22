# Enabling Apple iCloud Passkeys (Touch ID) in Barc

macOS restricts `ASAuthorizationController` passkey requests for arbitrary websites behind Apple's managed browser entitlement:

```xml
<key>com.apple.developer.web-browser.public-key-credential</key>
<true/>
```

Without this entitlement, ad-hoc builds of Barc cannot read or write passkeys stored in Apple Passwords / iCloud Keychain (sites like AWS report *"It looks like you canceled the passkey authentication process"*).

## 1. Request the Managed Entitlement from Apple

Submitted once by the **Account Holder** of your Apple Developer Program team:

1. In [Apple Developer → Identifiers](https://developer.apple.com/account/resources/identifiers/list), register an **App ID** for `io.github.mcgri.Barc` (explicit Bundle ID).
2. Open Apple's documentation for [`com.apple.developer.web-browser.public-key-credential`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.web-browser.public-key-credential) and submit the **macOS Browsers Passkeys** request form linked on that page.
3. Once approved, edit the `io.github.mcgri.Barc` App ID in the Apple Developer Portal, enable the **Web Browser Public Key Credential** managed capability under *Additional Capabilities*, and generate a provisioning profile:
   - **macOS App Development** profile — for local builds signed with your `Apple Development` certificate.
   - **Developer ID** profile — for notarized public builds signed with a `Developer ID Application` certificate.
4. Download the `.provisionprofile` file (into `~/Downloads/` or `Resources/Barc.provisionprofile` — gitignored).

## 2. Build, Sign, and Install Barc with Passkeys

Run the helper script:

```bash
./Tools/sign-with-passkeys.sh --install
```

It automatically:
- Finds the newest valid `.provisionprofile` for `io.github.mcgri.Barc` and confirms `com.apple.developer.web-browser.public-key-credential = true`.
- Matches the signing certificate in your Keychain (`Apple Development` or `Developer ID Application`).
- Embeds `Contents/embedded.provisionprofile` and signs Barc + all custom WebKit frameworks, dylibs, and XPC services strictly inside-out (adding `com.apple.security.cs.allow-dyld-environment-variables` when Hardened Runtime is enabled so custom WebKit stays active).
- Verifies `codesign --verify --strict --deep`, installs into `/Applications/Barc.app`, and launches Barc.

## 3. Authorize Apple Passwords in Barc

Open **Barc → Settings → Passwords → Passkeys** and click **Authorize Apple Passkeys…** (or let macOS prompt on your first passkey sign-in). After granting permission once, Touch ID and iCloud Keychain passkeys work directly on AWS, GitHub, Google, and other WebAuthn sites.
