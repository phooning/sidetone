#!/usr/bin/env bash
# Builds Sidetone.app for arm64.
#
#   scripts/build.sh [--debug] [--adhoc] [--derived-data <dir>]
#
# Default: Release configuration, signed with the project's automatic signing
# (the Apple Development identity of the project team, this Mac only). --adhoc
# signs ad hoc and needs no Apple account, certificate or provisioning profile;
# scripts/release.sh uses it for the unnotarized distribution build.
# Prints the path of the built app on stdout.
source "$(dirname "$0")/common.sh"

configuration=Release
adhoc=0
derived="$BUILD_ROOT/DerivedData"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) configuration=Debug ;;
        --adhoc) adhoc=1 ;;
        --derived-data) derived="$2"; shift ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "unknown option $1" ;;
    esac
    shift
done

require_tool xcodebuild
signing=()
if [[ $adhoc == 1 ]]; then
    # No certificate, team or provisioning profile; no debugger entitlement.
    signing=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
fi

log "Building $SCHEME ($configuration, arm64) into $derived"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$configuration" \
    -destination 'generic/platform=macOS' -derivedDataPath "$derived" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO ${signing[@]+"${signing[@]}"} -quiet build >&2

app="$derived/Build/Products/$configuration/$APP_NAME.app"
[[ -d "$app" ]] || die "Expected $app after the build"

if [[ $adhoc == 1 ]]; then
    # Xcode adds the debugger entitlement (get-task-allow) to every non-distribution
    # signature. Re-sign ad hoc with the app's own entitlements minus that key.
    entitlements="$derived/adhoc-entitlements.plist"
    codesign -d --entitlements - --xml "$app" 2>/dev/null > "$entitlements"
    /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.get-task-allow' "$entitlements" >/dev/null 2>&1 || true
    codesign --force --sign - --options runtime --entitlements "$entitlements" "$app" >&2
fi
echo "$app"
