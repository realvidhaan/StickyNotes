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
# `grep` finding nothing to highlight is not a build failure, so the pipeline is run with
# `errexit` off and xcodebuild's own status pulled out of PIPESTATUS immediately — putting
# `|| true` on the pipeline itself would run `true` as the next pipeline, which overwrites
# PIPESTATUS with its own before this could ever read it.
set +e
xcodebuild \
    -project "$REPO/StickyNotes.xcodeproj" \
    -scheme StickyNotes \
    -configuration Release \
    -derivedDataPath "$DERIVED" \
    build \
    | grep -E "error:|warning:|BUILD"
BUILD_STATUS="${PIPESTATUS[0]}"
set -e
if [ "$BUILD_STATUS" -ne 0 ]; then
    echo "Build failed" >&2
    exit 1
fi

BUILT="$DERIVED/Build/Products/Release/StickyNotes.app"
if [ ! -d "$BUILT" ]; then
    echo "Build failed: $BUILT not found" >&2
    exit 1
fi

echo "==> Installing to $APP"
# Staged next to the real thing and verified before it ever touches $APP — cp or codesign
# failing partway through must never leave the previously-working install removed with
# nothing (or something unverified) in its place.
STAGED="$APP.new"
BACKUP="$APP.previous"
rm -rf "$STAGED" "$BACKUP"
cp -R "$BUILT" "$STAGED"

echo "==> Verifying signature"
codesign --verify --deep --strict "$STAGED"

# The previous app moves aside rather than being deleted outright, so a `mv` that fails
# midway (a full disk, a permissions problem) leaves something restorable in $BACKUP
# instead of an empty /Applications/StickyNotes.app.
if [ -d "$APP" ]; then
    mv "$APP" "$BACKUP"
fi
if ! mv "$STAGED" "$APP"; then
    echo "Install failed; restoring previous app" >&2
    if [ -d "$BACKUP" ]; then
        mv "$BACKUP" "$APP"
    fi
    exit 1
fi
rm -rf "$BACKUP"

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
#
# The dump's own failure is checked on its own, separately from the parse below — otherwise
# a blanket `|| true` at the end would just as happily swallow `lsregister -dump` itself
# failing as it does the merely-empty case, and a dump that broke silently would look
# identical to one that legitimately found nothing to prune.
if ! DUMP="$("$LSREGISTER" -dump 2>/dev/null)"; then
    echo "    warning: lsregister -dump failed; skipping stale-registration cleanup" >&2
    DUMP=""
fi
if [ -n "$DUMP" ]; then
    # On a first install nothing matches `identifier: ...` yet, and grep's own exit-1 for
    # "no match" is what this `|| true` is guarding — real failures further up already
    # exited via the dump check above, so nothing else is being hidden here.
    echo "$DUMP" \
        | grep -B40 "identifier: *com.vidhaan.stickynotes" \
        | grep -oE "^path: +/[^(]*" | sed 's/^path: *//; s/ *$//' | sort -u \
        | while read -r stale; do
            if [ -n "$stale" ] && [ ! -d "$stale" ]; then
                echo "    dropping $stale"
                "$LSREGISTER" -u "$stale" 2>/dev/null || true
            fi
        done || true
fi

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
