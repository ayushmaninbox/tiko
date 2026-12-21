#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=.build/Check.app/Contents
mkdir -p "$app/MacOS"
cp -R .build/Tiko.app/Contents/{Resources,Frameworks} "$app/"
swiftc -D TIKO_TEST -target arm64-apple-macos26 -import-objc-header .build/runtime/include/sherpa-onnx/c-api/c-api.h \
    Sources/{Brain,Persona,Voice,Phonemizer,Sketch,Routines,Media,Spotify,Apps,Memory,Life,Speech,Companion,Desktop,Character,Interface}.swift Tests/Check.swift \
    -L .build/runtime/lib -lsherpa-onnx-c-api -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o "$app/MacOS/Check"
say -v Samantha -o .build/wake.aiff 'Hey Tee ko, open Safari'
say -v Daniel -o .build/time.aiff 'Hey Tiko, what time is it'
say -v Samantha -o .build/negative.aiff 'This is a conversation about taking care of a cat. Open Safari.'
say -v Samantha -o .build/solo.aiff 'Tiko, scroll down'
"$app/MacOS/Check" "$@" .build/{wake,time,negative,solo}.aiff
