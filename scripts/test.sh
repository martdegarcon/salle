#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"

build="$PWD/build"
app="$build/Реплика.app"
case "${1:-unit}" in
    unit)
        mkdir -p "$build/module-cache"
        xcrun swiftc -profile-generate -profile-coverage-mapping \
            -module-cache-path "$build/module-cache" -target arm64-apple-macosx26.0 \
            Sources/*.swift Tests/*.swift -o "$build/salle-tests"
        LLVM_PROFILE_FILE="$build/salle.profraw" "$build/salle-tests" --unit-test
        xcrun llvm-profdata merge -sparse "$build/salle.profraw" -o "$build/salle.profdata"
        xcrun llvm-cov report "$build/salle-tests" -instr-profile="$build/salle.profdata" \
            Sources/AudioCapture.swift Sources/LocalModels.swift Sources/Pipeline.swift Sources/SalesPlaybook.swift
        ;;
    integration)
        "$app/Contents/MacOS/CallCue" --self-test
        ;;
    ui)
        "$app/Contents/MacOS/CallCue" --ui-probe
        ;;
    live)
        "$app/Contents/MacOS/CallCue" --audio-probe
        ;;
    *)
        print -u2 "Usage: scripts/test.sh [unit|integration|ui|live]"
        exit 2
        ;;
esac
