#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
scratch="$(mktemp -d /private/tmp/drivegauge-copy-exfat.XXXXXXXX)"
volume="$scratch/volume"
cleanup() {
    if [[ -d "$volume" ]]; then
        hdiutil detach "$volume" || { echo "Could not detach $volume; leaving $scratch intact" >&2; exit 1; }
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT

export CLANG_MODULE_CACHE_PATH="$scratch/clang"
for version in 15.4 26.5; do
    sdk="/Library/Developer/CommandLineTools/SDKs/MacOSX$version.sdk"
    if [[ -d "$sdk" ]]; then export SDKROOT="$sdk"; break; fi
done
swiftc -parse-as-library -I Sources/CSQLite Sources/CopyCore/*.swift \
    Tests/CopyExFATSmoke/main.swift -o "$scratch/CopyExFATSmoke"

# Only the disposable image below is ever formatted. No device or user path is accepted.
hdiutil create -size 160m -fs ExFAT -volname DGSmoke "$scratch/test.dmg"
hdiutil attach -nobrowse -mountpoint "$volume" "$scratch/test.dmg"
"$scratch/CopyExFATSmoke" "$scratch"
