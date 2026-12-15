#!/usr/bin/env bash
# Produces a release ZIP and SHA-256 checksum in dist/.
#
#   scripts/release.sh [--signing adhoc|development|developer-id] [--notarize] [--skip-tests] [--force]
#
# <version> is MARKETING_VERSION from the Xcode project (MAJOR.MINOR.PATCH, e.g. 1.0.0);
# the matching git tag is v<version>. The script does not create tags.
#
# Signing (default: adhoc, or $SIDETONE_SIGNING):
#   adhoc         Ad hoc signature. Needs no Apple Developer membership, certificate,
#                 team or provisioning profile. Hardened runtime and sandbox stay on.
#                 Unnotarized: Gatekeeper blocks the first open of a downloaded copy
#                 until the user allows it in System Settings (see README).
#                 Artifact: Sidetone-<version>-macOS-arm64-unnotarized.zip
#   development   The project's automatic Apple Development signing (personal
#                 certificate, get-task-allow). This Mac only; never distribute.
#                 Artifact: Sidetone-<version>-macOS-arm64-development.zip
#   developer-id  Optional, for a future paid membership: archive and export with a
#                 "Developer ID Application" certificate of the project team.
#                 Artifact: Sidetone-<version>-macOS-arm64.zip once notarized and stapled,
#                 otherwise Sidetone-<version>-macOS-arm64-developer-id-unnotarized.zip
#
# --notarize (developer-id only) submits the app to Apple's notary service with
# `xcrun notarytool submit --keychain-profile "$NOTARY_PROFILE" --wait`, staples the
# ticket and re-verifies. Create the profile once with `xcrun notarytool store-credentials`.
# Nothing is published: the script only writes to build/ and dist/.
source "$(dirname "$0")/common.sh"

signing="${SIDETONE_SIGNING:-adhoc}"
notarize=0
skip_tests=0
force=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --signing) signing="$2"; shift ;;
        --notarize) notarize=1 ;;
        --skip-tests) skip_tests=1 ;;
        --force) force=1 ;;
        -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
        *) die "unknown option $1" ;;
    esac
    shift
done
case "$signing" in development|adhoc|developer-id) ;; *) die "unknown signing mode $signing" ;; esac
[[ $notarize == 0 || $signing == developer-id ]] || die "--notarize requires --signing developer-id"
if [[ $notarize == 1 ]]; then
    [[ -n "${NOTARY_PROFILE:-}" ]] || die "Set NOTARY_PROFILE to a notarytool keychain profile"
fi
require_tool xcodebuild
require_tool ditto
require_tool shasum

load_project_settings Release
version="$MARKETING_VERSION"
log "Sidetone $version ($CURRENT_PROJECT_VERSION), $PRODUCT_BUNDLE_IDENTIFIER, signing: $signing"

case "$signing" in
    development) suffix="-development" ;;
    adhoc) suffix="-unnotarized" ;;
    developer-id) suffix=$([[ $notarize == 1 ]] && echo "" || echo "-developer-id-unnotarized") ;;
esac
artifact="$DIST_DIR/$APP_NAME-$version-macOS-arm64$suffix.zip"
if [[ -e "$artifact" && $force == 0 ]]; then
    die "$artifact already exists. Bump the version or pass --force to replace it."
fi

if [[ $skip_tests == 0 ]]; then
    "$ROOT/scripts/test.sh"
fi

work="$BUILD_ROOT/release"
rm -rf "$work"
mkdir -p "$work"

if [[ $signing == developer-id ]]; then
    [[ -n "${DEVELOPMENT_TEAM:-}" ]] || die "The project has no DEVELOPMENT_TEAM"
    security find-identity -v -p codesigning | grep -q "Developer ID Application" ||
        die "No Developer ID Application identity in the keychain"
    archive="$work/$APP_NAME.xcarchive"
    log "Archiving"
    xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
        -archivePath "$archive" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -quiet archive >&2
    options="$work/ExportOptions.plist"
    cat > "$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$DEVELOPMENT_TEAM</string>
</dict>
</plist>
PLIST
    log "Exporting with Developer ID"
    xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" \
        -exportPath "$work/export" -quiet >&2
    app="$work/export/$APP_NAME.app"
else
    flags=(--derived-data "$work/DerivedData")
    [[ $signing == adhoc ]] && flags+=(--adhoc)
    app="$("$ROOT/scripts/build.sh" "${flags[@]}")"
fi
[[ -d "$app" ]] || die "No app at $app"

if [[ $notarize == 1 ]]; then
    submission="$work/$APP_NAME-notarize.zip"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$submission"
    log "Submitting to the notary service (profile $NOTARY_PROFILE)"
    xcrun notarytool submit "$submission" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
fi

verify_flags=()
[[ $signing == adhoc ]] && verify_flags+=(--adhoc)
[[ $signing == developer-id && $notarize == 1 ]] && verify_flags+=(--distribution)
"$ROOT/scripts/verify.sh" ${verify_flags[@]+"${verify_flags[@]}"} "$app"

mkdir -p "$DIST_DIR"
rm -f "$artifact" "$artifact.sha256"
log "Packaging $(basename "$artifact")"
# ditto keeps extended attributes, resource forks and the stapled ticket.
ditto -c -k --sequesterRsrc --keepParent "$app" "$artifact"
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$artifact")" > "$(basename "$artifact").sha256")

# Check that the archive round-trips with an intact signature.
check="$work/unzipped"
rm -rf "$check"
mkdir -p "$check"
ditto -x -k "$artifact" "$check"
codesign --verify --deep --strict "$check/$APP_NAME.app" || die "Signature broken after packaging"

log "Wrote $artifact"
cat "$artifact.sha256"
case "$signing" in
    adhoc) warn "Ad hoc signed and not notarized. Distribute only with the unnotarized label and the" \
                "Gatekeeper instructions in README.md." ;;
    development) warn "Development-signed with a personal certificate. For this Mac only; do not distribute." ;;
    developer-id) [[ $notarize == 1 ]] || warn "Developer ID signed but not notarized." ;;
esac
