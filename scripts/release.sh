#!/bin/bash
# Makes a Framecast release: sets the version, builds the app, packages Framecast.dmg and
# (only with --publish) tags the commit and uploads a GitHub release that the app's
# "Check for Updates" will find.
#
#   scripts/release.sh 0.2.0                 build build/Framecast-0.2.0.dmg only (safe dry run)
#   scripts/release.sh 0.2.0 --publish       also commit the version, tag v0.2.0, push, create the release
#
# Optional, for a notarized build (no "Open Anyway" step for users, and macOS keeps their
# screen/camera/mic permissions across updates):
#   FRAMECAST_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
#   FRAMECAST_NOTARY_PROFILE=framecast      # made once with: xcrun notarytool store-credentials framecast
# Release notes: put them in release-notes/<version>.md, or the GitHub release generates them.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-}"
PUBLISH=false
[ "${2:-}" = "--publish" ] && PUBLISH=true
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Usage: scripts/release.sh <major.minor.patch> [--publish]"; exit 1
fi
TAG="v$VERSION"
PLIST=Resources/Info.plist
CURRENT=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")

if $PUBLISH; then
    [ -z "$(git status --porcelain)" ] || { echo "Commit or stash your changes first."; exit 1; }
    git rev-parse "$TAG" >/dev/null 2>&1 && { echo "Tag $TAG already exists."; exit 1; }
    command -v gh >/dev/null || { echo "Install the GitHub CLI (brew install gh) and run 'gh auth login'."; exit 1; }
fi
python3 - "$VERSION" "$CURRENT" <<'PY'
import sys
new, cur = ([int(x) for x in v.split(".")] for v in sys.argv[1:3])
if new <= cur:
    sys.exit(f"Version {sys.argv[1]} must be higher than the current {sys.argv[2]}, or the app won't offer it as an update.")
PY

# 1. Version: the short string people see, and a build number that always goes up.
PLIST_BACKUP=$(mktemp -t framecast-plist)
cp "$PLIST" "$PLIST_BACKUP"
# Put the version back if anything stops the script before the release commit.
trap '[ -f "$PLIST_BACKUP" ] && cp "$PLIST_BACKUP" "$PLIST" && rm -f "$PLIST_BACKUP"' EXIT
BUILD=$(( $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST") + 1 ))
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$PLIST"
echo "Version $CURRENT -> $VERSION (build $BUILD)"

# 2. Build and sign.
./build.sh
APP=build/Framecast.app
# macOS remembers screen / camera / mic permissions by the app's signing identity. A build
# with a throwaway (ad-hoc) signature makes every user's Mac ask for them all over again,
# so only publish builds signed with the stable local certificate or a Developer ID.
AUTHORITY=$(codesign -dv --verbose=2 "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)
if [ -n "${FRAMECAST_SIGN_IDENTITY:-}" ] && [[ "$FRAMECAST_SIGN_IDENTITY" == Developer\ ID* ]]; then :
elif [ "$AUTHORITY" != "Framecast Local Signing" ]; then
    echo "Refusing to release: the app is signed by '${AUTHORITY:-ad-hoc}', not 'Framecast Local Signing'."
    echo "Releases must all use the same certificate or users lose their permissions on update."
    echo "Build on the Mac that has the certificate, or import it (Keychain Access > File > Import)."
    exit 1
fi
if [ -n "${FRAMECAST_SIGN_IDENTITY:-}" ] && [[ "$FRAMECAST_SIGN_IDENTITY" == Developer\ ID* ]]; then
    codesign --force --options runtime --timestamp --entitlements Resources/Framecast.entitlements \
        --sign "$FRAMECAST_SIGN_IDENTITY" \
        --identifier local.framecast.app "$APP"
fi

# 3. Disk image with an Applications shortcut to drag onto.
DMG="build/Framecast-$VERSION.dmg"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "Framecast $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

# 4. Notarize when a profile is set up.
if [ -n "${FRAMECAST_NOTARY_PROFILE:-}" ]; then
    codesign --sign "$FRAMECAST_SIGN_IDENTITY" --timestamp "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$FRAMECAST_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
fi
cp "$DMG" build/Framecast.dmg     # the README's download badge links to this name
echo "Built $DMG"

if ! $PUBLISH; then
    cp "$PLIST_BACKUP" "$PLIST"; rm -f "$PLIST_BACKUP"
    echo "Dry run: nothing was committed, tagged or uploaded, and Info.plist is back as it was."
    echo "(build/Framecast.app is the $VERSION test build; run ./build.sh to get a normal one.)"
    echo "Re-run with --publish to release."
    exit 0
fi

# 5. Commit the version, tag, push, and publish the release (the update check reads it).
rm -f "$PLIST_BACKUP"
git add "$PLIST"
git commit -m "Release $VERSION"
git tag -a "$TAG" -m "Framecast $VERSION"
git push origin HEAD "$TAG"
NOTES=(--generate-notes)
[ -f "release-notes/$VERSION.md" ] && NOTES=(--notes-file "release-notes/$VERSION.md")
gh release create "$TAG" "build/Framecast.dmg" --title "Framecast $VERSION" "${NOTES[@]}"
echo "Published $TAG: $(gh release view "$TAG" --json url -q .url)"
