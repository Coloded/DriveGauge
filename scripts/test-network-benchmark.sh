#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .cache/clang .cache/swiftpm
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
export SWIFTPM_CUSTOM_CACHE_PATH="$PWD/.cache/swiftpm"
if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk" ]]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk"
elif [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
fi

SCRATCH="$(mktemp -d /private/tmp/drivegauge-tests.XXXXXXXX)"
trap 'rm -rf "$SCRATCH"' EXIT
swift build --disable-sandbox --scratch-path "$SCRATCH" --product DriveGaugeNetworkWorker
swift build --disable-sandbox --scratch-path "$SCRATCH" --product NetworkBenchmarkSelfTests
"$SCRATCH/debug/NetworkBenchmarkSelfTests"

BIN_PATH="$(swift build --disable-sandbox --scratch-path "$SCRATCH" --show-bin-path)"
LOCAL_SOURCES=(
    -I "$BIN_PATH" "$BIN_PATH/NetworkBenchmarkProtocol.o"
    Sources/DriveGauge/BenchmarkEngine.swift
    Sources/DriveGauge/LocalTransfer.swift
    Sources/DriveGauge/VolumeInfo.swift
)
swiftc -parse-as-library -D DEBUG "${LOCAL_SOURCES[@]}" \
    Sources/DriveGauge/NetworkBenchmarkEngine.swift \
    Tests/NetworkBenchmarkEngineTests/main.swift \
    -o "$SCRATCH/NetworkBenchmarkEngineIntegrationTests"
"$SCRATCH/NetworkBenchmarkEngineIntegrationTests" "$SCRATCH/debug/DriveGaugeNetworkWorker"

swiftc -parse-as-library "${LOCAL_SOURCES[@]}" \
    Tests/LocalBenchmarkSmoke/main.swift \
    -o "$SCRATCH/LocalBenchmarkSmoke"
"$SCRATCH/LocalBenchmarkSmoke"

swiftc -parse-as-library "${LOCAL_SOURCES[@]}" -I Sources/CSQLite \
    Sources/DriveGauge/BenchmarkStore.swift Sources/DriveGauge/SpeedFormatting.swift \
    Tests/HistorySmoke/main.swift "$BIN_PATH/BenchmarkPersistence.o" -o "$SCRATCH/HistorySmoke"
"$SCRATCH/HistorySmoke"

clang -c -I Sources/DriveSMART/include Sources/DriveSMART/DriveSMART.c -o "$SCRATCH/DriveSMART.o"
swiftc -parse-as-library -I Tests/SMARTSmoke Sources/DriveGauge/SMARTInfo.swift \
    Tests/SMARTSmoke/main.swift "$SCRATCH/DriveSMART.o" -framework IOKit -framework CoreFoundation \
    -o "$SCRATCH/SMARTSmoke"
"$SCRATCH/SMARTSmoke"
