# Releasing Veneer

A release is a universal, signed and notarized `Veneer-<version>.dmg` attached to a GitHub release.

## One-time setup

You need a paid Apple Developer account.

1. **Developer ID certificate.** In Xcode → Settings → Accounts → Manage Certificates, add a **Developer ID Application** certificate. Check it's in your keychain:

   ```bash
   security find-identity -v -p codesigning | grep "Developer ID Application"
   ```

2. **Notarization credentials.** Create an app-specific password at [account.apple.com](https://account.apple.com) (Sign-In and Security → App-Specific Passwords), then store it in the keychain under a profile name:

   ```bash
   xcrun notarytool store-credentials veneer --apple-id <your Apple ID> --team-id <TEAMID>
   ```

   It prompts for the app-specific password. Nothing secret goes in the repo.

3. **Bundle identifier.** It's `io.github.itsonlyjames.veneer`, set in `build.sh`. Don't change it: settings live under it, so a new id resets everyone's settings.

## Cutting a release

1. Bump `VERSION` in `build.sh` and add a section to `CHANGELOG.md`.
2. Build, sign, notarize and staple:

   ```bash
   SIGN_ID="Developer ID Application: <Name> (<TEAMID>)" NOTARY_PROFILE=veneer ./build.sh release
   ```

   This writes `dist/Veneer-<version>.dmg` and `dist/Veneer-<version>.dmg.sha256`, and ends with `spctl` printing `accepted` and `source=Notarized Developer ID`.
3. Test the DMG on a Mac (or user account) that has never run Veneer: open it, drag to Applications, launch. There should be no Gatekeeper warning.
4. Commit, tag and publish:

   ```bash
   git commit -am "Veneer <version>" && git tag v<version> && git push --follow-tags
   ```

   ```bash
   gh release create v<version> dist/Veneer-<version>.dmg dist/Veneer-<version>.dmg.sha256 --title "Veneer <version>" --notes-file <notes.md>
   ```

The README's download link points at `releases/latest`, so it picks up the new DMG on its own.

## Without a Developer ID

`./build.sh release` with no `SIGN_ID` makes an ad-hoc signed DMG. It works, but users have to approve it in System Settings → Privacy & Security → Open Anyway, so only use it for testing.

## Refreshing the screenshots

The contact sheet in the README is rendered offline, not captured:

```bash
swiftc -O tools/render_test.swift Sources/Looks.swift -o /tmp/render_test && /tmp/render_test .
```

It writes two images: `docs/coats.jpg`, the eight coats in the README (pick them in `highlightKeys`), and `docs/coats-all.jpg`, every coat grouped by category. Each tile has a loupe showing real screen pixels, so don't resize them.

## Regenerating the icon

```bash
swiftc -O tools/icon/main.swift -o /tmp/icon && /tmp/icon /tmp/Veneer.iconset && iconutil -c icns /tmp/Veneer.iconset -o Resources/Veneer.icns
```
