# Shared settings for the Sidetone scripts. Source this file; do not run it.
# The Xcode project is the single source of truth for name, version, build number,
# bundle identifier and team. These helpers read them from xcodebuild.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT/sidetone.xcodeproj"
SCHEME="Sidetone"
APP_NAME="Sidetone"
BUILD_ROOT="$ROOT/build"
DIST_DIR="$ROOT/dist"

log() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

require_tool() {
    command -v "$1" >/dev/null 2>&1 || die "$1 is required but was not found"
}

# Prints KEY=VALUE lines for the Release configuration's identity settings.
project_settings() {
    local configuration="${1:-Release}"
    xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$configuration" \
        -showBuildSettings 2>/dev/null |
        awk -F ' = ' '/^ *(MARKETING_VERSION|CURRENT_PROJECT_VERSION|PRODUCT_BUNDLE_IDENTIFIER|PRODUCT_NAME|DEVELOPMENT_TEAM|MACOSX_DEPLOYMENT_TARGET) = / {
            gsub(/^ +/, "", $1); print $1 "=" $2 }'
}

# Sets MARKETING_VERSION, CURRENT_PROJECT_VERSION, PRODUCT_BUNDLE_IDENTIFIER,
# PRODUCT_NAME, DEVELOPMENT_TEAM and MACOSX_DEPLOYMENT_TARGET in the caller.
load_project_settings() {
    local line
    while IFS= read -r line; do
        case "$line" in
            MARKETING_VERSION=*|CURRENT_PROJECT_VERSION=*|PRODUCT_BUNDLE_IDENTIFIER=*|PRODUCT_NAME=*|\
            DEVELOPMENT_TEAM=*|MACOSX_DEPLOYMENT_TARGET=*) eval "${line%%=*}=\"\${line#*=}\"" ;;
        esac
    done < <(project_settings "${1:-Release}")
    [[ -n "${MARKETING_VERSION:-}" && -n "${CURRENT_PROJECT_VERSION:-}" ]] ||
        die "Couldn't read the version from $PROJECT"
    # Versions are MAJOR.MINOR.PATCH (git tag vMAJOR.MINOR.PATCH); the build number is an integer.
    [[ "$MARKETING_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        die "MARKETING_VERSION '$MARKETING_VERSION' must be MAJOR.MINOR.PATCH, e.g. 1.0.0"
    [[ "$CURRENT_PROJECT_VERSION" =~ ^[0-9]+$ ]] ||
        die "CURRENT_PROJECT_VERSION '$CURRENT_PROJECT_VERSION' must be an integer"
}
