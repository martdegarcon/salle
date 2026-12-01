#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"

if [[ $(uname -m) != arm64 || $(uname -s) != Darwin ]]; then
    print -u2 "Apple Silicon macOS is required."
    exit 1
fi
command -v cmake >/dev/null || { print -u2 "Install CMake 3.18 or newer first."; exit 1; }

build="$PWD/build"
assets="${REPLICA_ASSET_DIR:-$build/assets}"
app="$build/Реплика.app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources/Licenses} "$build/vendor" "$build/module-cache"
python3 scripts/assets.py "$assets"
tar -xzf "$assets/whisper-source.tar.gz" -C "$build/vendor"
tar -xzf "$assets/llama-locked.tar.gz" -C "$build/vendor"

metal=OFF
if [[ "${REPLICA_CPU_ONLY:-0}" != 1 ]] && xcrun --find metal >/dev/null 2>&1; then
    metal=ON
fi

for engine in whisper llama; do
    if [[ $engine == whisper ]]; then
        source="$build/vendor/whisper.cpp-1.9.5"
        executable=transcribe
    else
        source="$build/vendor/llama.cpp-cd959bae99ff4bed22bef2604f45241c09bbb8c8"
        executable=coach
    fi
    cmake -S scripts -B "$build/$engine" -DENGINE="$engine" -DVENDOR_SOURCE="$source" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DGGML_METAL="$metal"
    cmake --build "$build/$engine" --target "$executable" --parallel "${REPLICA_BUILD_JOBS:-4}"
    /usr/bin/install -m 755 "$build/$engine/helpers/$executable" "$app/Contents/Helpers/$executable"
    /bin/cp "$source/LICENSE" "$app/Contents/Resources/Licenses/$engine.txt"
    /usr/bin/codesign --force --sign - "$app/Contents/Helpers/$executable"
done

xcrun swiftc -O -module-cache-path "$build/module-cache" -target arm64-apple-macosx26.0 \
    Sources/*.swift Tests/*.swift -o "$app/Contents/MacOS/CallCue"
cp Sources/Info.plist "$app/Contents/Info.plist"
cp Tests/Fixtures/*.f32 "$app/Contents/Resources/"
cp ThirdParty/*-LICENSE.txt "$app/Contents/Resources/Licenses/"
for model in ggml-small-q5_1.bin qwen2.5-1.5b-instruct-q4_k_m.gguf; do
    if ! cp -c "$assets/$model" "$app/Contents/Resources/$model" 2>/dev/null; then
        cp "$assets/$model" "$app/Contents/Resources/$model"
    fi
done
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
