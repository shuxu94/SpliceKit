# BNNS pitch adapter for SpliceKit

This native plugin targets arm64 Final Cut Pro Trial 11.1 build 440108 on macOS 15 or later when Accelerate lacks BNNSGraphGetSize. It requires the SpliceKit patcher's weak import fix for startup.

The real-time pitch tracker normally selects Core ML when legacy BNNS is unavailable. This plugin intercepts RTPT's predictionFromFeatures:options:error: method and uses the bundled RTPTM graph for 1024 float samples and 360 output scores. It checks a 440 Hz tone before installation. Incompatible buffers, a busy graph context, or a failed execution use the original Core ML method. Scores can differ from the Core ML model. No changes are made to beat tracking, streaming DSP models, or other apps' Accelerate calls.

Run `bash Plugins/BNNSPitch/test.sh` from the repo root to build and test against the patched Trial in ~/Applications/SpliceKit. The test uses an isolated process and loads the framework from that copy.

With FCP closed, copy the build/BNNSPitch directory into ~/Library/Application Support/SpliceKit/plugins/. SpliceKit loads the plugin at launch. To disable it, move that directory outside plugins and restart FCP. The installed method holds the plugin in memory until exit.

Read prediction and fallback counts with

```sh
python3 Scripts/splicekit_client.py system.callMethod '{"className":"SKBNNSPitchBridge","selector":"status","classMethod":true}'
```

Use the selector `checkPrediction` to run a 440 Hz test through the generated RTPT wrapper. This adds one synthetic prediction to the count and leaves the timeline alone.
