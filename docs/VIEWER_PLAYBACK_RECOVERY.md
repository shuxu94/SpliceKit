# Missing viewer display link

## Reproduced failure

On Final Cut Pro Trial 11.1 (440108), the playhead and audio advanced while
successive cropped viewer captures were identical. The visible
`FFDestVideoDisplay` had an initialized `_displayLink` structure and reported
itself running, but its `CVDisplayLinkRef` was NULL. This persisted after
unlocking the Mac following a launch while locked.

Inspection of this FCP build showed that `FFDestDisplayLinkInfo::initialize`
does not check `CVDisplayLinkCreateWithActiveCGDisplays`' result before marking
initialization complete. `start` similarly sets its running flag without
checking `CVDisplayLinkStart`. Its screen-change path restarts the existing
link; it does not create a missing one.

## Recovery and safety boundaries

`SpliceKitViewerRecovery.m` checks visible viewer destinations after native
start, activation, screen changes, wake and unlock. It creates a replacement
only for an initialized destination with a missing link. Healthy and idle
native links are untouched.

The recovery validates the private structure prefix, instance bounds and
method signatures. It permits FCP's normal KVO wrapper only when the wrapper
adds no storage. Unknown layouts fail closed. A configured replacement is
published under FCP's own synchronization lock after native stop, with a
second check for competing work. The native owner retains responsibility for
stopping callbacks and releasing the link. The callback forwards the same two
CoreVideo timestamps to FCP's existing drawing method.

Creation/configuration failure leaves the original state unchanged. Start
failure clears the stale running flag through native stop and retries only
the newly created link. Retries are coalesced and bounded; recovery cannot
renew its own retry budget. No project data, player, decoder, timeline edit or
transcript logic is changed.

## Regression checks

Run `python3 -m unittest discover -s tests -p test_viewer_recovery.py -v` for
the production Objective-C implementation with simulated native ownership and
fault-injected CoreVideo operations. Cases cover working/idle links, missing
links, KVO, unknown layouts/signatures, unavailable displays, initialization
and configuration failures, start retry, competing installation/stop, callback
timestamp forwarding, thread restrictions and repeated recovery.

For a real moving clip, run:

```sh
python3 tools/verify_playback.py --start 10 --output /tmp/viewer-check
```

Repeat with the transcript panel open and closed. The check requires advancing
playback and changing cropped viewer frames; audio/playhead progress alone
cannot pass. It stops playback and restores the original position afterward.
An intentionally static shot is unsuitable for this motion check.

This workaround addresses the reproduced missing-link failure, not every
possible decoder, GPU or media-related playback problem. Unsupported FCP
layouts remain unchanged until separately investigated.
