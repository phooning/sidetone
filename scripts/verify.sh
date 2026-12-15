#!/usr/bin/env bash
# Verifies a built Sidetone.app: identity metadata, icon, architecture, entitlements
# and code signature.
#
#   scripts/verify.sh [--adhoc | --distribution] [path/to/Sidetone.app]
#
# --adhoc requires a credential-free ad hoc signature: no certificate authority, no
# team identifier, no embedded provisioning profile and no get-task-allow.
# Without a flag, development and ad hoc signatures pass with a note.
# With --distribution, the app must carry a Developer ID Application signature
# without get-task-allow, pass Gatekeeper assessment and have a stapled ticket.
source "$(dirname "$0")/common.sh"

distribution=0
adhoc=0
app=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --distribution) distribution=1 ;;
        --adhoc) adhoc=1 ;;
        -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) app="$1" ;;
    esac
    shift
done
app="${app:-$BUILD_ROOT/DerivedData/Build/Products/Release/$APP_NAME.app}"
[[ -d "$app" ]] || die "No app at $app. Run scripts/build.sh first."

load_project_settings Release
plist="$app/Contents/Info.plist"
failures=0
pass() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; failures=$((failures + 1)); }
note() { printf '  note  %s\n' "$*"; }
key() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
expect() { # key expected
    local actual; actual="$(key "$1")"
    if [[ "$actual" == "$2" ]]; then pass "$1 = $actual"; else fail "$1 = '$actual', expected '$2'"; fi
}

echo "Verifying $app"
echo "Metadata"
expect CFBundleName "$APP_NAME"
expect CFBundleDisplayName "$APP_NAME"
expect CFBundleExecutable "$APP_NAME"
expect CFBundleIdentifier "$PRODUCT_BUNDLE_IDENTIFIER"
expect CFBundleShortVersionString "$MARKETING_VERSION"
expect CFBundleVersion "$CURRENT_PROJECT_VERSION"
expect CFBundlePackageType APPL
expect LSApplicationCategoryType public.app-category.utilities
expect NSHumanReadableCopyright "© 2026 Asynthetic LLC"
expect LSMinimumSystemVersion "$MACOSX_DEPLOYMENT_TARGET"
[[ -n "$(key NSMicrophoneUsageDescription)" ]] && pass "NSMicrophoneUsageDescription present" ||
    fail "NSMicrophoneUsageDescription missing"
if /usr/libexec/PlistBuddy -c Print "$plist" | grep -q '^ *UI'; then
    fail "iOS-only UI* keys present in Info.plist"
else
    pass "no iOS-only Info.plist keys"
fi
[[ "$(basename "$app")" == "$APP_NAME.app" ]] && pass "bundle name $APP_NAME.app" || fail "bundle is $(basename "$app")"

echo "Icon"
expect CFBundleIconName AppIcon
[[ -f "$app/Contents/Resources/Assets.car" ]] && pass "Assets.car present" || fail "Assets.car missing"
[[ -f "$app/Contents/Resources/AppIcon.icns" ]] && pass "AppIcon.icns present" || fail "AppIcon.icns missing"

echo "Architecture"
executable="$app/Contents/MacOS/$APP_NAME"
archs="$(lipo -archs "$executable" 2>/dev/null || true)"
[[ " $archs " == *" arm64 "* ]] && pass "architectures: $archs" || fail "arm64 slice missing (found: $archs)"
if strings -a "$executable" | grep -q '/Users/'; then
    fail "executable contains a /Users/ path from the build machine"
else
    pass "no /Users/ paths in the executable"
fi

echo "Code signature"
if codesign --verify --deep --strict --verbose=2 "$app" 2>/dev/null; then
    pass "codesign --verify --deep --strict"
else
    fail "codesign verification failed"
fi
details="$(codesign -dvvv "$app" 2>&1 || true)"
authority="$(printf '%s\n' "$details" | sed -n 's/^Authority=//p' | head -1)"
signature="$(printf '%s\n' "$details" | sed -n 's/^Signature=//p' | head -1)"
printf '%s\n' "$details" | grep -q 'flags=.*runtime' && pass "hardened runtime enabled" || fail "hardened runtime missing"
entitlements="$(codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert xml1 -o - - 2>/dev/null || true)"
has_entitlement() { printf '%s' "$entitlements" | grep -q "<key>$1</key>"; }
has_entitlement com.apple.security.app-sandbox && pass "App Sandbox entitlement" || fail "App Sandbox entitlement missing"
has_entitlement com.apple.security.device.audio-input && pass "audio-input entitlement" || fail "audio-input entitlement missing"

kind="unsigned"
if [[ "$signature" == "adhoc" ]]; then kind="ad hoc"
elif [[ "$authority" == Developer\ ID\ Application* ]]; then kind="Developer ID"
elif [[ -n "$authority" ]]; then kind="development ($authority)"
fi
note "signature: $kind"

team="$(printf '%s\n' "$details" | sed -n 's/^TeamIdentifier=//p' | head -1)"
if [[ $adhoc == 1 ]]; then
    echo "Ad hoc distribution"
    [[ "$kind" == "ad hoc" ]] && pass "ad hoc signature" || fail "expected an ad hoc signature ($kind)"
    [[ -z "$authority" ]] && pass "no certificate authority" || fail "signed by $authority"
    [[ -z "$team" || "$team" == "not set" ]] && pass "no team identifier" || fail "team identifier $team"
    [[ ! -e "$app/Contents/embedded.provisionprofile" ]] && pass "no provisioning profile" ||
        fail "embedded.provisionprofile present"
    has_entitlement com.apple.security.get-task-allow && fail "get-task-allow present" || pass "no get-task-allow"
fi

if [[ $distribution == 1 ]]; then
    echo "Distribution"
    [[ "$kind" == "Developer ID" ]] && pass "Developer ID Application signature" ||
        fail "not signed with Developer ID Application ($kind)"
    has_entitlement com.apple.security.get-task-allow && fail "get-task-allow present" || pass "no get-task-allow"
    spctl --assess --type execute --verbose=2 "$app" 2>&1 | sed 's/^/        /'
    spctl --assess --type execute "$app" 2>/dev/null && pass "Gatekeeper accepts the app" ||
        fail "Gatekeeper rejects the app"
    xcrun stapler validate "$app" >/dev/null 2>&1 && pass "notarization ticket stapled" ||
        fail "no stapled notarization ticket"
else
    [[ "$kind" == "Developer ID" || $adhoc == 1 ]] ||
        note "$kind signature: for this Mac only; use --adhoc or --distribution checks for shared builds"
    [[ $adhoc == 1 ]] || ! has_entitlement com.apple.security.get-task-allow ||
        note "get-task-allow present (expected for development signing)"
fi

if [[ $failures -gt 0 ]]; then
    die "$failures check(s) failed"
fi
echo "All checks passed."
