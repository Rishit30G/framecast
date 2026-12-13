# Releasing a new version of Framecast

Users get updates from **GitHub Releases**. Since 0.2.0, the app checks
`github.com/Rishit30G/framecast/releases/latest` once a day. When the release's tag
(e.g. `v0.2.0`) is higher than the installed version, the app shows
"Framecast 0.2.0 is available" with a **Download** button that fetches `Framecast.dmg`
from that release. The website's download button points to the same file.

So shipping an update means **publishing a GitHub release with a higher version number and a
`Framecast.dmg` attached**. `scripts/release.sh` does all of it.

> Users on **0.1.0** don't have the update check yet, so they won't be told about 0.2.0.
> Let them know once (social post, README, website banner). From 0.2.0 on, the app tells them itself.

## Every release

1. Merge the changes into `main` and pull:
   ```bash
   git switch main && git pull
   ```
2. Optional: write the release notes in `release-notes/<version>.md`. The app shows the
   first part of them in the update alert. Without the file, GitHub generates notes from the commits.
3. Dry run. This builds `build/Framecast-<version>.dmg`, commits nothing, and resets the version:
   ```bash
   scripts/release.sh 0.2.0
   ```
   Open the DMG, drag the app somewhere, and check it works.
4. Publish. This sets the version in `Resources/Info.plist`, commits it, tags `v0.2.0`,
   pushes, and creates the GitHub release with `Framecast.dmg`:
   ```bash
   scripts/release.sh 0.2.0 --publish
   ```
   This needs the GitHub CLI (`brew install gh`, then `gh auth login`).

The version must use the form `major.minor.patch`, and it must be higher than the last one. The
script refuses anything else, because the app only offers versions that are higher than its own.
Use a patch bump (0.2.1) for fixes and a minor bump (0.3.0) for new features.

## Keep the signing certificate safe

Since 0.2.0, releases are signed with the **Framecast Local Signing** certificate in your
keychain. macOS remembers screen, camera and microphone permissions by that certificate, so
updates keep them. Builds with a different signature make every user grant permissions again.
(This happened once going from 0.1.0, which had a throwaway signature, to 0.2.0.)

- `scripts/release.sh` refuses to publish a build that isn't signed with it.
- **Back it up:** in Keychain Access, find "Framecast Local Signing" under My Certificates,
  right-click › Export, and save the .p12 with a password somewhere safe. On a new Mac,
  double-click the .p12 to import it before releasing.

## Recommended next step: notarize, then add automatic updates

Today the app is signed ad hoc (no Apple certificate). Two things follow from that:

- On first launch, macOS makes people click **Open Anyway** in Privacy & Security.
- macOS links screen, camera and microphone permissions to the app's signature. An ad-hoc
  signature changes with every build, so after an update people may be asked for those
  permissions again.

Both go away with an **Apple Developer ID** (Apple Developer Program, US$99/year):

1. Join the program and create a **Developer ID Application** certificate in Xcode
   (Settings › Accounts › Manage Certificates).
2. Store notarization credentials once:
   ```bash
   xcrun notarytool store-credentials framecast --apple-id you@example.com --team-id TEAMID
   ```
3. Release with:
   ```bash
   FRAMECAST_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
   FRAMECAST_NOTARY_PROFILE=framecast \
   scripts/release.sh 0.3.0 --publish
   ```
   The script signs with the hardened runtime (with the camera and microphone entitlements in
   `Resources/Framecast.entitlements`), notarizes the DMG, and staples the ticket.
   **This path hasn't been run yet** because it needs a Developer ID. Try it once with a dry run and
   check that recording, the camera and the microphone still work in the notarized app.
4. When releases are notarized, you can add [Sparkle](https://sparkle-project.org). It gives
   one-click "Install and Relaunch" updates in place of the current "Download" link.
   Sparkle needs a signed `appcast.xml` feed, which can be hosted on GitHub Pages or the
   website, and its own EdDSA signing key.

## What users do to update

Download the new `Framecast.dmg` (the in-app alert links straight to it), open it, and drag
Framecast into Applications, replacing the old copy. Recordings live in
`~/Movies/Framecast` and settings live in the app's preferences, so they stay where they are.
