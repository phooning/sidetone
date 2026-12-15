#!/usr/bin/env bash
# Runs the deterministic unit tests (no audio hardware, no microphone permission).
#
#   scripts/test.sh              unit tests only; hardware tests are reported as skipped
#   scripts/test.sh --hardware   also run the read-only device-catalog checks
#
# For --hardware, optionally set SIDETONE_TEST_INPUT_UID and SIDETONE_TEST_OUTPUT_UID
# (the UIDs are listed by the catalog test) to require a specific route.
source "$(dirname "$0")/common.sh"

hardware=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --hardware) hardware=1 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) die "unknown option $1" ;;
    esac
    shift
done

require_tool swift
cd "$ROOT"
log "Unit tests"
swift test --scratch-path "$BUILD_ROOT/spm" --skip SidetoneHardwareTests

if [[ $hardware == 1 ]]; then
    log "Hardware tests (read-only device catalog)"
    SIDETONE_HARDWARE_TESTS=1 swift test --scratch-path "$BUILD_ROOT/spm" --filter SidetoneHardwareTests
else
    log "Hardware tests not run (pass --hardware)"
fi
