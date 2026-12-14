# Signing and notarizing MSR releases

Releases are ad-hoc signed unless the secrets below are set. An ad-hoc build runs fine on the Mac that built it, but Gatekeeper warns everyone else ("cannot be opened because the developer cannot be verified"). Developer ID signing plus notarization removes that warning.

Nothing in the code needs to change: `.github/workflows/release.yml` and `scripts/package_app.sh` already sign, notarize and staple when the secrets exist. What is missing is an Apple Developer account and its credentials.

## What you need (once)

1. **Apple Developer Program membership** (paid, per year) for the Apple ID that will sign the app.
2. **A "Developer ID Application" certificate.** In Xcode: Settings → Accounts → Manage Certificates → + → Developer ID Application. Or create it at developer.apple.com → Certificates.
3. **Export it as a `.p12`** from Keychain Access (select the certificate together with its private key → Export), with a password.
4. **An app-specific password** for notarization: appleid.apple.com → Sign-In and Security → App-Specific Passwords.
5. **Your Team ID** (developer.apple.com → Membership).

## Repository secrets

Add these under GitHub → Settings → Secrets and variables → Actions:

| Secret | Value |
|---|---|
| `APPLE_CERTIFICATE_BASE64` | `base64 -i DeveloperID.p12 \| pbcopy` |
| `APPLE_CERTIFICATE_PASSWORD` | The password chosen when exporting the `.p12` |
| `APPLE_KEYCHAIN_PASSWORD` | Any random string; it protects the temporary CI keychain |
| `APPLE_SIGNING_IDENTITY` | The full identity name, e.g. `Developer ID Application: Your Name (TEAMID)` |
| `APPLE_ID` | The Apple ID e-mail used for notarization |
| `APPLE_TEAM_ID` | The ten-character Team ID |
| `APPLE_APP_PASSWORD` | The app-specific password |

With these in place the next `v*` tag produces a signed, notarized and stapled DMG. Without `APPLE_ID` the build is signed but not notarized; without the certificate it stays ad-hoc.

## Signing on this Mac

```bash
security find-identity -v -p codesigning          # copy the Developer ID Application identity
xcrun notarytool store-credentials msr-local --apple-id you@example.com --team-id TEAMID --password app-specific-password
APPLE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" APPLE_NOTARY_PROFILE=msr-local ./scripts/package_app.sh
```

## Checking the result

```bash
spctl --assess --type execute --verbose=4 "dist/MSR Meeting Recorder.app"     # expect: accepted, source=Notarized Developer ID
spctl --assess --type open --context context:primary-signature --verbose=4 dist/MSR-Meeting-Recorder-*.dmg
xcrun stapler validate dist/MSR-Meeting-Recorder-*.dmg
codesign -dv --verbose=4 "dist/MSR Meeting Recorder.app" 2>&1 | grep -E "Authority|TeamIdentifier|Runtime"
```

Run these on the first signed build before publishing it; the packaging script verifies the code signature and staples the notarization ticket, but it does not run the Gatekeeper assessment for you.

## After the first signed release

- macOS treats a Developer ID build as a different app from the ad-hoc one for privacy permissions: Microphone and Screen Recording have to be granted again once.
- Keychain items saved by the ad-hoc build prompt once for access from the signed build; choose "Always Allow".
- The Homebrew cask (`dist/msr.rb`) needs no change.
