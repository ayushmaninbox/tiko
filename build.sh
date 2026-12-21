#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
fetch() {
    local name="$1" archive="$2" expected="$3" url="$4"
    if [[ ! -f "$archive" ]]; then
        curl -fL --retry 3 "$url" -o "$archive.part"
        mv "$archive.part" "$archive"
    fi
    echo "$expected  $archive" | shasum -a 256 -c -
    if [[ ! -f .build/$name/.ready ]]; then
        mkdir -p ".build/$name"
        tar -xf "$archive" -C ".build/$name" --strip-components 1
        touch ".build/$name/.ready"
    fi
}
fetch runtime .build/runtime-tts.bz2 c90764fa60b1a9df34e67e2770a41d1f55e7e412c0f8a38cf43415b5ab8e028e 'https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-shared.tar.bz2'
fetch wake .build/wake.bz2 f170013b4716e41b62b9bfd809687c207cef798ef9bc6534d524e17af9b6561a 'https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01.tar.bz2'
fetch kokoro .build/kokoro-full.bz2 60703707bc05ccd48d60e1eb723f38b07d6e474795a0b6a588d7220400e0f7a4 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_0.tar.bz2'

app=.build/Tiko.app/Contents
rm -rf .build/Tiko.app
mkdir -p "$app"/{Resources/wake,Resources/voice,Frameworks,MacOS}
cp Info.plist "$app"
cp Resources/*.txt "$app/Resources/"
cp .build/runtime/lib/{libonnxruntime,libsherpa-onnx-c-api}.dylib "$app/Frameworks/"
cp .build/kokoro/{model.onnx,voices.bin,tokens.txt,lexicon-us-en.txt} "$app/Resources/voice/"
cp Resources/tiko-lexicon.txt "$app/Resources/voice/"
for group in wake; do
    cp ".build/$group/tokens.txt" "$app/Resources/$group/"
    for part in encoder decoder joiner; do
        candidates=(.build/"$group"/"$part"-*.int8.onnx)
        if [[ ! -e "${candidates[0]}" ]]; then candidates=(.build/"$group"/"$part"-*.onnx); fi
        cp "${candidates[0]}" "$app/Resources/$group/$part.onnx"
    done
done
swiftc -target arm64-apple-macos26 Sources/Character.swift Tools/Icon.swift -o .build/icon
.build/icon
iconutil -c icns .build/Tiko.iconset -o "$app/Resources/Tiko.icns"
swiftc -O -whole-module-optimization -target arm64-apple-macos26 \
    -import-objc-header .build/runtime/include/sherpa-onnx/c-api/c-api.h \
    Sources/*.swift -L .build/runtime/lib -lsherpa-onnx-c-api \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o "$app/MacOS/Tiko"
# Sign with a stable local identity when present, so macOS keeps permissions across rebuilds.
sign="${TIKO_SIGN:-Tiko Local Signing}"
security find-identity -p codesigning | grep -q "\"$sign\"" || sign=-
for file in "$app"/Frameworks/*; do
    codesign --force --sign "$sign" "$file"
done
codesign --force --sign "$sign" .build/Tiko.app
codesign --verify --deep --strict .build/Tiko.app
echo "Built .build/Tiko.app"
