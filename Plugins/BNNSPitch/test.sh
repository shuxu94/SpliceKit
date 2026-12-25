#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
bash Plugins/BNNSPitch/build.sh
frameworks="$HOME/Applications/SpliceKit/Final Cut Pro Trial.app/Contents/Frameworks"
edel="$frameworks/EDEL.framework/Versions/A/Frameworks"
clang++ -std=c++17 -arch arm64 -fobjc-arc -I Sources -framework Foundation -framework CoreML \
    -Wl,-rpath,"$edel" -Wl,-rpath,"$frameworks" Plugins/BNNSPitch/test.mm -o build/test-pitch
build/test-pitch "$edel/MAMachineLearning.framework/Versions/A/MAMachineLearning" \
    "$PWD/build/BNNSPitch/BNNSPitch.dylib"
