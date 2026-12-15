#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .cache/clang .cache/swiftpm
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
export SWIFTPM_CUSTOM_CACHE_PATH="$PWD/.cache/swiftpm"
for version in 15.4 26.5; do
    sdk="/Library/Developer/CommandLineTools/SDKs/MacOSX$version.sdk"
    if [[ -d "$sdk" ]]; then export SDKROOT="$sdk"; break; fi
done
SCRATCH="$(mktemp -d /private/tmp/drivegauge-copy-tests.XXXXXXXX)"
trap 'rm -rf "$SCRATCH"' EXIT
swift build --disable-sandbox --scratch-path "$SCRATCH" --product DriveGaugeCopyWorker
swift build --disable-sandbox --scratch-path "$SCRATCH" --product NetworkBenchmarkSelfTests
BIN_PATH="$(swift build --disable-sandbox --scratch-path "$SCRATCH" --show-bin-path)"
for test in CopyEngineSmoke CopyStatsSmoke CopySchedulerSmoke; do
    swiftc -parse-as-library -I Sources/CSQLite Sources/CopyCore/*.swift "Tests/$test/main.swift" -o "$SCRATCH/$test"
    "$SCRATCH/$test"
done

FLAGS=(-parse-as-library -I Sources/CSQLite -I "$BIN_PATH" "$BIN_PATH/CopyCore.o")
swiftc "${FLAGS[@]}" Tests/CopyWorkerSmoke/main.swift -o "$SCRATCH/CopyWorkerSmoke"
"$SCRATCH/CopyWorkerSmoke" "$BIN_PATH/DriveGaugeCopyWorker" "$SCRATCH"
swiftc "${FLAGS[@]}" Sources/DriveGauge/CopyReportDetails.swift Sources/DriveGauge/CopyExport.swift \
    Tests/CopyExportSmoke/main.swift -o "$SCRATCH/CopyExportSmoke"
"$SCRATCH/CopyExportSmoke"
swiftc "${FLAGS[@]}" "$BIN_PATH/NetworkBenchmarkProtocol.o" "$BIN_PATH/BenchmarkPersistence.o" \
    Sources/DriveGauge/{BenchmarkEngine,LocalTransfer,VolumeInfo,BenchmarkStore,SpeedFormatting,Speedometer}.swift \
    Sources/DriveGauge/Copy*.swift Tests/CopyDashboardSmoke/main.swift -o "$BIN_PATH/CopyDashboardSmoke"
DRIVEGAUGE_COPY_TEST_DB="$SCRATCH/CopyUI.sqlite" "$BIN_PATH/CopyDashboardSmoke"
