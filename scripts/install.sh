#!/bin/bash
#
# Builds Sticky Notes and installs it to /Applications.
#
# Running from Xcode's DerivedData is not good enough for notifications. An ad-hoc
# signature ("Sign to Run Locally") pins the app's designated requirement to the *hash of
# that exact binary*, so every rebuild looks like a different application to every macOS
# subsystem that keys off code identity — including the one that decides whether an app
# may post to Notification Center. Signing with a self-signed certificate instead gives a
# leaf-hash requirement that is stable across rebuilds, and a fixed /Applications path
# gives LaunchServices one record to resolve instead of a new DerivedData path each time.
#
# Only ever run the copy this installs. Two copies of one bundle id leaves LaunchServices
# with two records and the Notifications settings pane pointed at the wrong one.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="/Applications/StickyNotes.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

echo "==> Quitting any running copy"
osascript -e 'quit app id "com.vidhaan.stickynotes"' 2>/dev/null || true
pkill -x StickyNotes 2>/dev/null || true
sleep 1

echo "==> Building Release"
DERIVED="$(mktemp -d)"
trap 'rm -rf "$DERIVED"' EXIT
xcodebuild \
    -project "$REPO/StickyNotes.xcodeproj" \
    -scheme StickyNotes \
    -configuration Release \
    -derivedDataPath "$DERIVED" \
    build \
    | grep -E "error:|warning:|BUILD" || true
# `grep` finding nothing to highlight is not a build failure — xcodebuild's own exit
# status, captured via PIPESTATUS before the grep pipeline can overwrite it, is what
# actually decides whether to stop here.
if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    echo "Build failed" >&2
    exit 1
fi

BUILT="$DERIVED/Build/Products/Release/StickyNotes.app"
if [ ! -d "$BUILT" ]; then
    echo "Build failed: $BUILT not found" >&2
    exit 1
fi

echo "==> Installing to $APP"
rm -rf "$APP"
cp -R "$BUILT" "$APP"

echo "==> Verifying signature"
codesign --verify --deep --strict "$APP"

# Xcode's own copy is a second record for the same bundle id — a real source of "I granted
# the permission but the app still can't notify".
rm -rf ~/Library/Developer/Xcode/DerivedData/StickyNotes-*/Build/Products/*/StickyNotes.app

# Every xcodebuild runs a RegisterWithLaunchServices phase, so the copy just built in a
# throwaway directory is now registered under this bundle id too. Deleting the directory does
# not remove the record, and the leftovers are not harmless: a notification's icon is resolved
# through LaunchServices by bundle id, so a record pointing at a bundle that no longer exists
# is enough to make banners show the generic application icon instead of this app's. Hand it
# back before the directory goes away.
"$LSREGISTER" -u "$BUILT" 2>/dev/null || true

echo "==> Pruning stale registrations"
# Belt and braces: anything else registered under this bundle id that isn't on disk any more,
# from an earlier build or an older install location.
"$LSREGISTER" -dump 2>/dev/null \
    | grep -B40 "identifier: *com.vidhaan.stickynotes" \
    | grep -oE "^path: +/[^(]*" | sed 's/^path: *//; s/ *$//' | sort -u \
    | while read -r stale; do
        if [ -n "$stale" ] && [ ! -d "$stale" ]; then
            echo "    dropping $stale"
            "$LSREGISTER" -u "$stale" 2>/dev/null || true
        fi
    done || true
# On a first install nothing is registered yet, so the first `grep` above finds no match
# and exits 1 — with `pipefail`, that failure belongs to the whole pipeline, including
# `done`, and `set -e` would stop the script right there without it. A `true` on its own
# line afterward is too late to matter: `set -e` already acted on the failing pipeline
# before reaching it.

echo "==> Registering with LaunchServices"
"$LSREGISTER" -f "$APP"

# Notification Center caches the icon it resolved for a bundle. Once the registration is
# clean it has to be told to look again, or a banner keeps drawing whatever it cached while
# the records were ambiguous. It relaunches on its own.
killall NotificationCenter 2>/dev/null || true

echo "==> Signature"
codesign -dvvv "$APP" 2>&1 | grep -E "Identifier=|Authority=|Signature=|TeamIdentifier=" || true

echo "==> Launching"
open "$APP"

echo
echo "Done. Check System Settings -> Notifications for 'Sticky Notes'."
echo "Or run: defaults read com.apple.ncprefs | grep -c stickynotes"
