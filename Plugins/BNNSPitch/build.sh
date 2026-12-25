#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build/BNNSPitch
clang -dynamiclib -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -fvisibility=hidden \
    -I Sources -framework Accelerate -framework CoreML -framework Foundation \
    Plugins/BNNSPitch/BNNSPitch.m Sources/SpliceKitBNNS.m -o build/BNNSPitch/BNNSPitch.dylib
codesign --force --sign - build/BNNSPitch/BNNSPitch.dylib
cp Plugins/BNNSPitch/plugin.json build/BNNSPitch/
