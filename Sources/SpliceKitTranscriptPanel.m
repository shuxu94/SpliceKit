//
//  SpliceKitTranscriptPanel.m
//  Text-based video editing — think Premiere Pro's text panel but inside FCP.
//
//  This creates a floating panel that transcribes all clips on the timeline,
//  then lets you edit the video by editing the text. Delete a word and the
//  corresponding video segment gets blade'd and removed. Drag words to reorder
//  clips. Click a word to jump the playhead there.
//
//  Supports multiple transcription engines:
//  - Parakeet v3: NVIDIA's TDT 0.6B model via FluidAudio, 25 languages, runs on-device
//  - Parakeet v2: English-optimized variant
//  - Apple Speech: SFSpeechRecognizer, slower but handles some edge cases better
//  - FCP Native: FCP's built-in AASpeechAnalyzer
//
//  The panel also detects silences between words and shows them as [...] markers.
//  You can batch-delete all silences to tighten up the edit.
//

#import "SpliceKitTranscriptPanel.h"
#import "SpliceKitCaptionPanel.h"
#import "SpliceKitTranscriptDiagnostics.h"
#import "SpliceKit.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

extern NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params);

// x86_64 ABI requires objc_msgSend_stret for struct returns > 16 bytes.
// ARM64 returns all structs through objc_msgSend (no _stret variant exists).
#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

// FCP doesn't link against Speech.framework, so we load it at runtime.
// This avoids a hard dependency — if the framework isn't available (unlikely
// on macOS, but still), we just fall back to other engines.
static Class SFSpeechRecognizerClass = nil;
static Class SFSpeechURLRecognitionRequestClass = nil;

// Conservative defaults for destructive text-based editing.  ASR word
// boundaries are estimates, so bulk deletion must leave a small handle around
// speech and should not treat normal conversational pauses as dead air.
static const double kSpliceKitDefaultSilenceThreshold = 0.8;
// A destructive speech edit must optimize for recall at phoneme boundaries.
// Silero and energy gates both tend to open late and close early, especially
// around quiet consonants. Protect at least 30 ms and at least one video
// frame on each side of every agreed voice region before deriving cuts.
static const double kSpliceKitMinimumVoiceEdgeProtectionSeconds = 0.030;
static const double kSpliceKitMinimumVoiceEdgeProtectionFrames = 1.0;

static double SpliceKitTranscript_secondsFromFCPXMLTime(NSString *value) {
    if (![value isKindOfClass:[NSString class]] || value.length == 0) return 0.0;
    NSString *raw = [value hasSuffix:@"s"] ? [value substringToIndex:value.length - 1] : value;
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count == 2) {
        double denominator = [parts[1] doubleValue];
        return denominator != 0.0 ? [parts[0] doubleValue] / denominator : 0.0;
    }
    return raw.doubleValue;
}

// In synchronized clips FCP does not necessarily put enabled="0" on the
// camera asset-clip. Instead it can disable the top/storyline audio through a
// sibling sync-source declaration. Treat a source as inactive only when FCP
// explicitly lists role state and every listed role is disabled or inactive. If
// any role is enabled and active (or has no explicit state), keep the source so we never
// remove speech from a partially enabled multirole source.
static BOOL SpliceKitTranscript_syncSourceAudioIsExplicitlyInactive(
    NSXMLElement *syncClip, NSString *requestedSourceID) {
    BOOL foundRoleState = NO;
    BOOL foundEnabledActiveRole = NO;
    for (NSXMLElement *syncSource in [syncClip elementsForName:@"sync-source"]) {
        NSString *sourceID = [[syncSource attributeForName:@"sourceID"] stringValue];
        if (![sourceID isEqualToString:requestedSourceID]) continue;
        for (NSXMLElement *roleSource in [syncSource elementsForName:@"audio-role-source"]) {
            foundRoleState = YES;
            NSString *active = [[roleSource attributeForName:@"active"] stringValue];
            NSString *enabled = [[roleSource attributeForName:@"enabled"] stringValue];
            // Both attributes default to 1 in the FCPXML DTD. Missing state is
            // therefore enabled/active; either explicit zero disables the role.
            if (![active isEqualToString:@"0"] && ![enabled isEqualToString:@"0"]) {
                foundEnabledActiveRole = YES;
            }
        }
    }
    return foundRoleState && !foundEnabledActiveRole;
}

// Resolve an asset-clip's position in a synchronized clip's local timeline.
// FCP can serialize synchronized media in either of these equivalent shapes:
//
//   sync-clip > asset-clip > asset-clip[lane]
//   sync-clip > spine > gap > asset-clip[lane]
//
// `offset` is expressed in the parent's local timeline and `start` is that
// parent's local origin. Walking to the sync-clip therefore generalizes the old
// topOffset + nestedOffset - topStart calculation to both shapes (and to
// additional valid story-container nesting).
static BOOL SpliceKitTranscript_syncReferencePlacement(
    NSXMLElement *syncClip,
    NSXMLElement *reference,
    double *placementOut,
    BOOL *connectedOut,
    NSString **errorOut) {
    if (!syncClip || !reference) {
        if (errorOut) *errorOut = @"Synchronized clip has no readable audio reference";
        return NO;
    }

    double sourcePlacementStart = 0.0;
    BOOL connected = NO;
    NSXMLElement *node = reference;
    while (node && node != syncClip) {
        NSXMLNode *parentNode = node.parent;
        if (![parentNode isKindOfClass:[NSXMLElement class]]) {
            if (errorOut) *errorOut = @"Synchronized audio reference is outside the synchronized clip";
            return NO;
        }
        NSXMLElement *parent = (NSXMLElement *)parentNode;

        // A spine is a timeline container, not a scheduled story item. Its
        // children are already positioned in the spine's parent time domain.
        if ([node.name isEqualToString:@"spine"]) {
            node = parent;
            continue;
        }

        double nodeOffset = SpliceKitTranscript_secondsFromFCPXMLTime(
            [[node attributeForName:@"offset"] stringValue]);
        if (parent == syncClip || [parent.name isEqualToString:@"spine"]) {
            sourcePlacementStart += nodeOffset;
        } else {
            NSString *parentStartValue = [[parent attributeForName:@"start"] stringValue];
            double parentStart = parentStartValue.length > 0
                ? SpliceKitTranscript_secondsFromFCPXMLTime(parentStartValue) : 0.0;
            sourcePlacementStart += nodeOffset - parentStart;
            // An asset nested below a primary story item is anchored/connected,
            // even when older FCPXML omits an explicit lane attribute.
            connected = YES;
        }

        NSString *lane = [[node attributeForName:@"lane"] stringValue];
        if (lane.length > 0 && lane.integerValue != 0) connected = YES;
        node = parent;
    }

    if (node != syncClip || !isfinite(sourcePlacementStart)) {
        if (errorOut) *errorOut = @"Unable to map synchronized audio into the clip timeline";
        return NO;
    }
    if (placementOut) *placementOut = sourcePlacementStart;
    if (connectedOut) *connectedOut = connected;
    return YES;
}

static NSArray<NSDictionary *> *SpliceKitTranscript_mergeTimeRanges(
    NSArray<NSDictionary *> *ranges, double gap) {
    NSArray *sorted = [ranges sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"start"] compare:b[@"start"]];
    }];
    NSMutableArray<NSMutableDictionary *> *merged = [NSMutableArray array];
    for (NSDictionary *range in sorted) {
        double start = [range[@"start"] doubleValue];
        double end = [range[@"end"] doubleValue];
        if (end <= start) continue;
        NSMutableDictionary *previous = merged.lastObject;
        if (previous && start <= [previous[@"end"] doubleValue] + gap) {
            previous[@"end"] = @(MAX(end, [previous[@"end"] doubleValue]));
        } else {
            [merged addObject:[@{@"start": @(start), @"end": @(end)} mutableCopy]];
        }
    }
    return merged;
}

static NSArray<NSDictionary *> *SpliceKitTranscript_intersectTimeRanges(
    NSArray<NSDictionary *> *left, NSArray<NSDictionary *> *right) {
    NSArray *a = SpliceKitTranscript_mergeTimeRanges(left, 0.0);
    NSArray *b = SpliceKitTranscript_mergeTimeRanges(right, 0.0);
    NSMutableArray *result = [NSMutableArray array];
    NSUInteger i = 0, j = 0;
    while (i < a.count && j < b.count) {
        double start = MAX([a[i][@"start"] doubleValue], [b[j][@"start"] doubleValue]);
        double end = MIN([a[i][@"end"] doubleValue], [b[j][@"end"] doubleValue]);
        if (end > start) [result addObject:@{@"start": @(start), @"end": @(end)}];
        if ([a[i][@"end"] doubleValue] <= [b[j][@"end"] doubleValue]) i++;
        else j++;
    }
    return result;
}

static NSArray<NSDictionary *> *SpliceKitTranscript_complementTimeRanges(
    NSArray<NSDictionary *> *ranges, double start, double end) {
    NSMutableArray *result = [NSMutableArray array];
    double cursor = start;
    for (NSDictionary *range in SpliceKitTranscript_mergeTimeRanges(ranges, 0.0)) {
        double rangeStart = MAX(start, [range[@"start"] doubleValue]);
        double rangeEnd = MIN(end, [range[@"end"] doubleValue]);
        if (rangeEnd <= rangeStart) continue;
        if (rangeStart > cursor) {
            [result addObject:@{@"start": @(cursor), @"end": @(rangeStart)}];
        }
        cursor = MAX(cursor, rangeEnd);
    }
    if (cursor < end) [result addObject:@{@"start": @(cursor), @"end": @(end)}];
    return result;
}

// NSTask pipes are easy to race at EOF: readabilityHandler may still be
// executing when waitUntilExit returns, and readDataToEndOfFile can then
// deadlock or lose the final bytes. Capture child output in regular files and
// read them only after the task has exited. This also bounds the lifetime of
// every file descriptor and callback on launch failures.
static NSDictionary *SpliceKitTranscript_runTaskWithFileOutput(
    NSTask *task, NSString **errorOut) {
    NSString *token = [NSUUID UUID].UUIDString;
    NSString *directory = NSTemporaryDirectory();
    NSString *stdoutPath = [directory stringByAppendingPathComponent:
        [NSString stringWithFormat:@"splicekit-task-%@.out", token]];
    NSString *stderrPath = [directory stringByAppendingPathComponent:
        [NSString stringWithFormat:@"splicekit-task-%@.err", token]];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createFileAtPath:stdoutPath contents:nil attributes:nil];
    [fm createFileAtPath:stderrPath contents:nil attributes:nil];
    NSFileHandle *stdoutHandle = [NSFileHandle fileHandleForWritingAtPath:stdoutPath];
    NSFileHandle *stderrHandle = [NSFileHandle fileHandleForWritingAtPath:stderrPath];
    if (!stdoutHandle || !stderrHandle) {
        if (stdoutHandle) [stdoutHandle closeFile];
        if (stderrHandle) [stderrHandle closeFile];
        [fm removeItemAtPath:stdoutPath error:nil];
        [fm removeItemAtPath:stderrPath error:nil];
        if (errorOut) *errorOut = @"Unable to create child-process output files";
        return nil;
    }
    task.standardOutput = stdoutHandle;
    task.standardError = stderrHandle;
    BOOL launched = NO;
    @try {
        [task launch];
        launched = YES;
        [task waitUntilExit];
    } @catch (NSException *exception) {
        if (errorOut) *errorOut = exception.reason ?: @"Unable to launch child process";
    }
    if (launched && task.isRunning) {
        @try { [task terminate]; [task waitUntilExit]; } @catch (__unused NSException *e) {}
    }
    @try { [stdoutHandle closeFile]; } @catch (__unused NSException *e) {}
    @try { [stderrHandle closeFile]; } @catch (__unused NSException *e) {}
    NSData *stdoutData = [NSData dataWithContentsOfFile:stdoutPath] ?: [NSData data];
    NSData *stderrData = [NSData dataWithContentsOfFile:stderrPath] ?: [NSData data];
    [fm removeItemAtPath:stdoutPath error:nil];
    [fm removeItemAtPath:stderrPath error:nil];
    if (!launched) return nil;
    int status = -1;
    @try { status = task.terminationStatus; } @catch (__unused NSException *e) {}
    return @{ @"status": @(status), @"stdout": stdoutData, @"stderr": stderrData };
}

// Container audio can end slightly before the video endpoint (for example an
// AAC packet boundary). Accept at most 50 ms, independent of source length,
// and return only the duration actually decoded; the tail is never evidence.
static double SpliceKitTranscript_vadCoverageDuration(double analyzedSeconds, double expectedDuration) {
    if (!isfinite(analyzedSeconds) || !isfinite(expectedDuration) ||
        analyzedSeconds <= 0.0 || expectedDuration <= 0.0 ||
        expectedDuration - analyzedSeconds > 0.05 + 1e-9) return 0.0;
    return MIN(analyzedSeconds, expectedDuration);
}

// A successful process exit is not enough: truncated or incompatible output
// must not turn missing speech records into an all-silent source.
static NSDictionary *SpliceKitTranscript_parseVADOutput(NSString *output) {
    NSString *number = @"([0-9]+(?:\\.[0-9]+)?)";
    NSRegularExpression *summaryRE = [NSRegularExpression regularExpressionWithPattern:
        [@"^VAD_SUMMARY count=([0-9]+) audio_seconds=" stringByAppendingFormat:@"%@$", number]
        options:0 error:nil];
    NSRegularExpression *coreSummaryRE = [NSRegularExpression regularExpressionWithPattern:
        @"^VAD_CORE_SUMMARY count=([0-9]+)$" options:0 error:nil];
    NSRegularExpression *rangeRE = [NSRegularExpression regularExpressionWithPattern:
        [NSString stringWithFormat:@"^VAD_(SEGMENT|CORE) index=([0-9]+) start=%@ end=%@$", number, number]
        options:0 error:nil];
    NSNumber *segmentCount = nil, *coreCount = nil;
    double duration = 0.0;
    NSMutableArray *speech = [NSMutableArray array], *core = [NSMutableArray array];
    for (NSString *rawLine in [output componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSRange all = NSMakeRange(0, line.length);
        if ([line hasPrefix:@"VAD_SUMMARY"]) {
            NSTextCheckingResult *match = [summaryRE firstMatchInString:line options:0 range:all];
            if (!match || segmentCount) return nil;
            segmentCount = @([[line substringWithRange:[match rangeAtIndex:1]] integerValue]);
            duration = [[line substringWithRange:[match rangeAtIndex:2]] doubleValue];
        } else if ([line hasPrefix:@"VAD_CORE_SUMMARY"]) {
            NSTextCheckingResult *match = [coreSummaryRE firstMatchInString:line options:0 range:all];
            if (!match || coreCount) return nil;
            coreCount = @([[line substringWithRange:[match rangeAtIndex:1]] integerValue]);
        } else if ([line hasPrefix:@"VAD_SEGMENT"] || [line hasPrefix:@"VAD_CORE"]) {
            NSTextCheckingResult *match = [rangeRE firstMatchInString:line options:0 range:all];
            if (!match) return nil;
            NSMutableArray *ranges = [[line substringWithRange:[match rangeAtIndex:1]] isEqualToString:@"CORE"] ? core : speech;
            NSUInteger index = [[line substringWithRange:[match rangeAtIndex:2]] integerValue];
            double start = [[line substringWithRange:[match rangeAtIndex:3]] doubleValue];
            double end = [[line substringWithRange:[match rangeAtIndex:4]] doubleValue];
            if (index != ranges.count + 1 || !isfinite(start) || !isfinite(end) || end <= start ||
                (ranges.count > 0 && start < [ranges.lastObject[@"end"] doubleValue])) return nil;
            [ranges addObject:@{@"start": @(start), @"end": @(end)}];
        }
    }
    if (!segmentCount || !coreCount || !isfinite(duration) || duration <= 0.0 ||
        segmentCount.unsignedIntegerValue != speech.count || coreCount.unsignedIntegerValue != core.count)
        return nil;
    for (NSArray *ranges in @[speech, core]) {
        if (ranges.count && [ranges.lastObject[@"end"] doubleValue] > duration + 1e-6) return nil;
    }
    return @{@"duration": @(duration), @"speech": speech, @"core": core};
}

// A removable interval must be confirmed by both independent observations:
// FFmpeg must classify it as quiet and VAD must classify it as non-speech.
// The complement of an intersection is unsafe because a disagreement would
// silently become a delete. Empty VAD output is accepted only when FFmpeg
// independently confirms the source is quiet; absence of speech alone never
// authorizes a delete.
static NSDictionary *SpliceKitTranscript_planSilenceEvidence(
    NSArray<NSDictionary *> *energySilences,
    NSArray<NSDictionary *> *speechRanges,
    double duration,
    double minimumEvidence) {
    if (duration <= 0.0) {
        return @{@"confirmed": @[], @"uncertain": @[], @"coverage": @0.0,
                 @"error": @"Invalid source duration"};
    }
    NSArray *quiet = SpliceKitTranscript_mergeTimeRanges(energySilences ?: @[], 0.0);
    NSArray *speech = SpliceKitTranscript_mergeTimeRanges(speechRanges ?: @[], 0.0);
    NSArray *nonSpeech = SpliceKitTranscript_complementTimeRanges(speech, 0.0, duration);
    // A successful VAD run with no speech is valid evidence for an all-silent
    // source. It is still gated by FFmpeg quiet ranges; absence of speech by
    // itself never authorizes deletion.
    NSArray *confirmed = speech.count == 0 ? quiet :
        SpliceKitTranscript_intersectTimeRanges(quiet, nonSpeech);
    NSArray *quietSpeech = SpliceKitTranscript_intersectTimeRanges(quiet, speech);
    NSArray *active = SpliceKitTranscript_complementTimeRanges(quiet, 0.0, duration);
    NSArray *activeNonSpeech = SpliceKitTranscript_intersectTimeRanges(active, nonSpeech);
    NSMutableArray *uncertain = [quietSpeech mutableCopy];
    [uncertain addObjectsFromArray:activeNonSpeech];
    NSMutableArray *eligible = [NSMutableArray array];
    for (NSDictionary *range in confirmed) {
        if ([range[@"end"] doubleValue] - [range[@"start"] doubleValue] >= minimumEvidence) {
            [eligible addObject:range];
        }
    }
    NSMutableArray *observations = [quiet mutableCopy];
    [observations addObjectsFromArray:speech];
    NSArray *observed = SpliceKitTranscript_mergeTimeRanges(observations, 0.0);
    double observedDuration = 0.0;
    for (NSDictionary *range in observed) observedDuration += [range[@"end"] doubleValue] - [range[@"start"] doubleValue];
    return @{@"confirmed": eligible,
             @"uncertain": SpliceKitTranscript_mergeTimeRanges(uncertain, 0.0),
             @"coverage": @(MIN(1.0, observedDuration / duration))};
}

// Silero can merge room tone and two distant pauses into one broad speech
// segment. A sustained, deeply quiet interval is independent corroboration
// for that disagreement. Only the measured deep-quiet portions are evidence:
// a quiet majority must never authorize deleting a quieter word at either edge
// or a short utterance inside the ordinary quiet interval.
static NSArray<NSDictionary *> *SpliceKitTranscript_deepQuietEvidence(
    NSArray<NSDictionary *> *energySilences,
    NSArray<NSDictionary *> *deepSilences,
    double minimumPauseDuration) {
    NSArray *energy = SpliceKitTranscript_mergeTimeRanges(energySilences ?: @[], 0.0);
    NSArray *deep = SpliceKitTranscript_mergeTimeRanges(deepSilences ?: @[], 0.0);
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *range in energy) {
        double start = [range[@"start"] doubleValue], end = [range[@"end"] doubleValue];
        double duration = end - start;
        if (duration < minimumPauseDuration) continue;
        double deepDuration = 0.0, longestAnchor = 0.0;
        for (NSDictionary *deepRange in deep) {
            double overlapStart = MAX(start, [deepRange[@"start"] doubleValue]);
            double overlapEnd = MIN(end, [deepRange[@"end"] doubleValue]);
            if (overlapEnd > overlapStart) {
                deepDuration += overlapEnd - overlapStart;
                longestAnchor = MAX(longestAnchor, overlapEnd - overlapStart);
            }
        }
        if (deepDuration >= duration * 0.50 && longestAnchor >= MIN(0.15, minimumPauseDuration))
            [result addObjectsFromArray:SpliceKitTranscript_intersectTimeRanges(@[range], deep)];
    }
    return result;
}

// A 256 ms model observation can contain both a word edge and a long pause.
// Its quiet majority cannot disprove speech in the rest of that observation.
// Strong speech is an unconditional veto, including short utterances that the
// duration-filtered VAD segments may omit.
static NSArray<NSDictionary *> *SpliceKitTranscript_resolveDeepQuiet(
    NSArray<NSDictionary *> *quiet, NSArray<NSDictionary *> *deep,
    NSArray<NSDictionary *> *clearSpeech, double duration, double minimumPause) {
    NSArray *confirmed = SpliceKitTranscript_deepQuietEvidence(quiet, deep, minimumPause);
    return SpliceKitTranscript_intersectTimeRanges(confirmed,
        SpliceKitTranscript_complementTimeRanges(clearSpeech, 0.0, duration));
}

static NSArray<NSDictionary *> *SpliceKitTranscript_combineSilencePlacements(
    NSDictionary<NSString *, NSSet<NSString *> *> *placementsByItem,
    NSDictionary<NSString *, NSDictionary *> *coverageByPlacement,
    NSDictionary<NSString *, NSArray<NSDictionary *> *> *confirmedByPlacement) {
        NSMutableArray *mappedConfirmedSilence = [NSMutableArray array];
        for (NSString *itemKey in placementsByItem) {
            NSArray *placements = [placementsByItem[itemKey] allObjects];
            if (placements.count == 0) continue;
            NSMutableSet<NSNumber *> *bounds = [NSMutableSet set];
            for (NSString *placement in placements) {
                NSDictionary *coverage = coverageByPlacement[placement];
                [bounds addObject:coverage[@"start"]]; [bounds addObject:coverage[@"end"]];
                for (NSDictionary *range in confirmedByPlacement[placement]) {
                    [bounds addObject:range[@"start"]]; [bounds addObject:range[@"end"]];
                }
            }
            NSArray<NSNumber *> *sortedBounds = [[bounds allObjects] sortedArrayUsingSelector:@selector(compare:)];
            for (NSUInteger b = 0; b + 1 < sortedBounds.count; b++) {
                double start = sortedBounds[b].doubleValue, end = sortedBounds[b + 1].doubleValue;
                if (end <= start) continue;
                double midpoint = (start + end) * 0.5;
                BOOL hasActive = NO, allAgree = YES;
                for (NSString *placement in placements) {
                    NSDictionary *coverage = coverageByPlacement[placement];
                    if (midpoint < [coverage[@"start"] doubleValue] || midpoint >= [coverage[@"end"] doubleValue]) continue;
                    hasActive = YES;
                    NSArray *mask = confirmedByPlacement[placement] ?: @[];
                    BOOL covered = NO;
                    for (NSDictionary *range in mask) {
                        if ([range[@"start"] doubleValue] <= start + 1e-7 && [range[@"end"] doubleValue] >= end - 1e-7) { covered = YES; break; }
                    }
                    if (!covered) { allAgree = NO; break; }
                }
                if (hasActive && allAgree) [mappedConfirmedSilence addObject:@{ @"start": @(start), @"end": @(end) }];
            }
        }
    return SpliceKitTranscript_mergeTimeRanges(mappedConfirmedSilence, 0.0);
}

static NSDictionary *SpliceKitTranscript_mapSilenceCut(
    NSDictionary *quiet, double fileStart, double fileEnd, double timelineStart,
    double minimumPauseDuration, double voicePadding, double retainedPauseDuration) {
    double quietStart = [quiet[@"start"] doubleValue];
    double quietEnd = [quiet[@"end"] doubleValue];
    if (quietEnd - quietStart + 1e-9 < minimumPauseDuration) return nil;
    // Protect source-time boundaries BEFORE clipping to a timeline placement.
    // A trim can land inside the protected handle; it must not reset it to zero.
    // Only source time zero proves there is no preceding speech. Keep the right
    // handle even at the analysis endpoint, where following audio is unknown.
    BOOL protectLeft = quietStart > 1e-6;
    BOOL protectRight = YES;
    NSUInteger protectedEdges = protectLeft + protectRight;
    double perEdge = protectedEdges ? MAX(voicePadding, retainedPauseDuration / protectedEdges) : 0.0;
    double start = MAX(fileStart, quietStart + (protectLeft ? perEdge : 0.0));
    double end = MIN(fileEnd, quietEnd - perEdge);
    if (end <= start) return nil;
    return @{@"start": @(timelineStart + start - fileStart),
             @"end": @(timelineStart + end - fileStart)};
}

// Source decoding and FCP playback can differ at edit boundaries. Independently
// confirm the final timeline candidates against the rendered playback mix.
// This can only shrink a plan; it never creates cuts from unanalysed audio.
static NSArray<NSDictionary *> *SpliceKitTranscript_verifyCutsAgainstMix(
    NSArray<NSDictionary *> *candidates, NSArray<NSDictionary *> *mixQuiet,
    NSArray<NSDictionary *> *mixSpeech, double duration, double voicePadding) {
    if (!isfinite(duration) || duration <= 0 || !isfinite(voicePadding) || voicePadding < 0) return @[];
    NSMutableArray *protected = [NSMutableArray array];
    for (NSDictionary *range in mixSpeech) {
        [protected addObject:@{@"start": @(MAX(0.0, [range[@"start"] doubleValue] - voicePadding)),
                               @"end": @(MIN(duration, [range[@"end"] doubleValue] + voicePadding))}];
    }
    NSArray *quiet = SpliceKitTranscript_intersectTimeRanges(mixQuiet,
        SpliceKitTranscript_complementTimeRanges(protected, 0.0, duration));
    return SpliceKitTranscript_intersectTimeRanges(candidates, quiet);
}

static NSString *SpliceKitTranscript_audioPlanFingerprint(NSArray<NSDictionary *> *clipInfos) {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:clipInfos.count];
    for (NSDictionary *clipInfo in clipInfos) {
        NSURL *url = clipInfo[@"mediaURL"];
        [parts addObject:[NSString stringWithFormat:@"%@|%@|%@|%.12f|%.12f|%.12f|%.12f|%.12f|%.12f",
            clipInfo[@"sequenceUID"] ?: @"",
            clipInfo[@"sequenceName"] ?: @"",
            url.path ?: @"",
            [clipInfo[@"timelineStart"] doubleValue],
            [clipInfo[@"duration"] doubleValue],
            [clipInfo[@"audioFileStart"] doubleValue],
            [clipInfo[@"timelineItemStart"] doubleValue],
            [clipInfo[@"timelineItemDuration"] doubleValue],
            [clipInfo[@"sequenceDuration"] doubleValue]]];
    }
    [parts sortUsingSelector:@selector(compare:)];
    return [parts componentsJoinedByString:@"\n"];
}

static void SpliceKitTranscript_loadSpeechFramework(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *speechBundle = [NSBundle bundleWithPath:
            @"/System/Library/Frameworks/Speech.framework"];
        if ([speechBundle load]) {
            SFSpeechRecognizerClass = objc_getClass("SFSpeechRecognizer");
            SFSpeechURLRecognitionRequestClass = objc_getClass("SFSpeechURLRecognitionRequest");
            SpliceKit_log(@"[Transcript] Speech.framework loaded: recognizer=%@, request=%@",
                          SFSpeechRecognizerClass, SFSpeechURLRecognitionRequestClass);
        } else {
            SpliceKit_log(@"[Transcript] ERROR: Failed to load Speech.framework");
        }
    });
}

// macOS 26+ check for speaker diarization support
static BOOL SpliceKitTranscript_isSpeakerDiarizationAvailable(void) {
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    // macOS 26 (Darwin 25.x) added SFSpeechRecognitionRequest.addsSpeakerAttribution
    return v.majorVersion >= 26;
}

#pragma mark - Timecode Formatting

static NSString *SpliceKitTranscript_timecodeFromSeconds(double seconds, double fps) {
    if (fps <= 0) fps = 24;
    if (seconds < 0) seconds = 0;
    int totalFrames = (int)(seconds * fps + 0.5);
    int fpsInt = (int)(fps + 0.5);
    if (fpsInt <= 0) fpsInt = 24;
    int frames = totalFrames % fpsInt;
    int totalSecs = totalFrames / fpsInt;
    int secs = totalSecs % 60;
    int mins = (totalSecs / 60) % 60;
    int hours = totalSecs / 3600;
    return [NSString stringWithFormat:@"%02d:%02d:%02d:%02d", hours, mins, secs, frames];
}

#pragma mark - SpliceKitTranscriptWord

@implementation SpliceKitTranscriptWord

- (instancetype)init {
    self = [super init];
    if (self) {
        _speaker = @"Unknown";
    }
    return self;
}

- (double)endTime {
    // Duration remains the single stored range width so existing callers that
    // move startTime while preserving duration keep their semantics.
    return _startTime + _duration;
}

- (void)setEndTime:(double)endTime {
    // The old synthesized setter populated an unused _endTime ivar while the
    // getter derived start+duration. Treat endTime writes as range repairs by
    // updating the authoritative duration instead.
    if (isfinite(endTime) && isfinite(_startTime)) {
        _duration = endTime - _startTime;
    }
}

- (NSString *)description {
    return [NSString stringWithFormat:@"Word[%lu]: \"%@\" %.2f-%.2f (conf:%.0f%% speaker:%@)",
            (unsigned long)_wordIndex, _text, _startTime, self.endTime, _confidence * 100, _speaker];
}

@end

#pragma mark - SpliceKitTranscriptSilence

@implementation SpliceKitTranscriptSilence

- (NSString *)description {
    return [NSString stringWithFormat:@"Silence: %.2f-%.2f (%.2fs) after word %lu%@%@",
            _startTime, _endTime, _duration, (unsigned long)_afterWordIndex,
            _inferred ? @" [inferred]" : @"",
            _audioDetected ? (_confirmed ? @" [audio confirmed]" : @" [audio review]") : @""];
}

@end

static BOOL SpliceKitTranscriptSilenceIsConfirmed(SpliceKitTranscriptSilence *silence) {
    return silence && silence.audioDetected && silence.selectedForRemoval &&
        silence.confirmed && silence.evidence.length > 0;
}

static NSDictionary *SpliceKitTranscript_wordToDictionary(SpliceKitTranscriptWord *word) {
    if (!word) return @{};
    return @{
        @"index": @(word.wordIndex),
        @"text": word.text ?: @"",
        @"startTime": @(word.startTime),
        @"duration": @(word.duration),
        @"endTime": @(word.endTime),
        @"confidence": @(word.confidence),
        @"timingEstimated": @(word.timingEstimated),
        @"timingOverlaps": @(word.timingOverlaps),
        @"rawStartTime": @(word.rawStartTime),
        @"rawEndTime": @(word.rawEndTime),
        @"timingSource": word.timingSource ?: @"",
        @"timingQuality": word.timingQuality ?: @"",
        @"timingModel": word.timingModel ?: @"",
        @"confidenceSource": word.confidenceSource ?: @"",
        @"chunkID": word.chunkID ?: @"",
        @"displayAsSegment": @(word.displayAsSegment),
        @"speaker": word.speaker ?: @"Unknown",
        @"clipHandle": word.clipHandle ?: @"",
        @"clipTimelineStart": @(word.clipTimelineStart),
        @"sourceMediaOffset": @(word.sourceMediaOffset),
        @"sourceMediaTime": @(word.sourceMediaTime),
        @"sourceMediaPath": word.sourceMediaPath ?: @"",
    };
}

static SpliceKitTranscriptWord *SpliceKitTranscript_wordFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
    word.text = dict[@"text"] ?: @"";
    word.startTime = [dict[@"startTime"] doubleValue];
    word.duration = [dict[@"duration"] doubleValue];
    word.endTime = [dict[@"endTime"] doubleValue];
    if (word.endTime <= word.startTime) word.endTime = word.startTime + word.duration;
    word.confidence = [dict[@"confidence"] doubleValue];
    word.timingEstimated = [dict[@"timingEstimated"] boolValue];
    word.timingOverlaps = [dict[@"timingOverlaps"] boolValue];
    word.rawStartTime = dict[@"rawStartTime"] ? [dict[@"rawStartTime"] doubleValue] : word.startTime;
    word.rawEndTime = dict[@"rawEndTime"] ? [dict[@"rawEndTime"] doubleValue] : word.endTime;
    word.timingSource = dict[@"timingSource"];
    word.timingQuality = dict[@"timingQuality"];
    word.timingModel = dict[@"timingModel"];
    word.confidenceSource = dict[@"confidenceSource"];
    word.chunkID = dict[@"chunkID"];
    word.displayAsSegment = [dict[@"displayAsSegment"] boolValue];
    word.wordIndex = [dict[@"index"] unsignedIntegerValue];
    NSString *spk = dict[@"speaker"] ?: @"Unknown";
    if (spk.length <= 3 && [spk hasPrefix:@"S"]) {
        spk = [NSString stringWithFormat:@"Speaker %@", [spk substringFromIndex:1]];
    }
    word.speaker = spk;
    word.clipHandle = dict[@"clipHandle"];
    word.clipTimelineStart = [dict[@"clipTimelineStart"] doubleValue];
    word.sourceMediaOffset = [dict[@"sourceMediaOffset"] doubleValue];
    word.sourceMediaTime = [dict[@"sourceMediaTime"] doubleValue];
    word.sourceMediaPath = dict[@"sourceMediaPath"];
    return word;
}

static NSDictionary *SpliceKitTranscript_silenceToDictionary(SpliceKitTranscriptSilence *silence) {
    if (!silence) return @{};
    return @{
        @"startTime": @(silence.startTime),
        @"endTime": @(silence.endTime),
        @"duration": @(silence.duration),
        @"afterWordIndex": @(silence.afterWordIndex),
        @"inferred": @(silence.inferred),
        @"audioDetected": @(silence.audioDetected),
        @"confidence": @(silence.confidence),
        @"evidence": silence.evidence ?: @"",
        @"confirmed": @(silence.confirmed),
        @"selectedForRemoval": @(silence.selectedForRemoval),
    };
}

static SpliceKitTranscriptSilence *SpliceKitTranscript_silenceFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
    silence.startTime = [dict[@"startTime"] doubleValue];
    silence.endTime = [dict[@"endTime"] doubleValue];
    silence.duration = [dict[@"duration"] doubleValue];
    silence.afterWordIndex = [dict[@"afterWordIndex"] unsignedIntegerValue];
    silence.inferred = [dict[@"inferred"] boolValue];
    silence.audioDetected = [dict[@"audioDetected"] boolValue];
    silence.confidence = [dict[@"confidence"] doubleValue];
    silence.evidence = dict[@"evidence"];
    silence.confirmed = [dict[@"confirmed"] boolValue];
    silence.selectedForRemoval = dict[@"selectedForRemoval"]
        ? [dict[@"selectedForRemoval"] boolValue] : !silence.inferred;
    return silence;
}

#pragma mark - Forward Declarations

@interface SpliceKitTranscriptPanel (TextViewCallbacks)
- (void)handleClickAtCharIndex:(NSUInteger)charIdx;
- (void)handleDeleteKeyInTextView;
- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx;
- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx;
- (NSRange)selectedWordRange;
- (void)focusSearchField;
@end

static NSPasteboardType const SpliceKitTranscriptWordDragType = @"com.splicekit.transcript.words";

// We attach custom attributes to spans of text in the NSTextView so we can
// figure out what the user clicked on or selected. Each word, silence marker,
// and speaker label gets tagged with its index into our data model.
static NSString *const FCPAttrItemType = @"FCPItemType";
static NSString *const FCPAttrWordIndex = @"FCPWordIndex";
static NSString *const FCPAttrSilenceIndex = @"FCPSilenceIndex";
static NSString *const FCPAttrSpeakerName = @"FCPSpeakerName";
static NSString *const FCPAttrSegmentStartIndex = @"FCPSegmentStartIndex";
static NSString *const FCPAttrSegmentEndIndex = @"FCPSegmentEndIndex";

#pragma mark - Custom Text View for Transcript
//
// We subclass NSTextView to intercept mouse and keyboard events.
// Clicks jump the playhead. Drags reorder clips. Delete key removes
// video segments. Spacebar and J/K/L get forwarded to FCP for transport control.
//

@interface SpliceKitTranscriptTextView : NSTextView <NSDraggingSource>
@property (nonatomic, weak) SpliceKitTranscriptPanel *transcriptPanel;
@property (nonatomic) BOOL isDragging;
@property (nonatomic) NSPoint dragOrigin;
@end

@implementation SpliceKitTranscriptTextView

- (void)awakeFromNib {
    [super awakeFromNib];
    [self registerForDraggedTypes:@[SpliceKitTranscriptWordDragType]];
}

- (void)setupDragTypes {
    [self registerForDraggedTypes:@[SpliceKitTranscriptWordDragType]];
}

- (void)mouseDown:(NSEvent *)event {
    self.dragOrigin = [self convertPoint:event.locationInWindow fromView:nil];
    self.isDragging = NO;

    // If clicking inside an existing selection, prepare for potential drag
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];
    NSRange sel = self.selectedRange;
    if (sel.length > 0 && charIdx >= sel.location && charIdx < NSMaxRange(sel)) {
        return;
    }

    // Normal click — let NSTextView handle selection, then jump playhead
    [super mouseDown:event];
    charIdx = [self characterIndexForInsertionAtPoint:point];
    [self.transcriptPanel handleClickAtCharIndex:charIdx];
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat dx = point.x - self.dragOrigin.x;
    CGFloat dy = point.y - self.dragOrigin.y;

    // Check drag threshold (5px)
    if (!self.isDragging && (dx*dx + dy*dy) > 25) {
        NSRange sel = self.selectedRange;
        if (sel.length > 0) {
            self.isDragging = YES;
            [self startDragFromSelection:event];
            return;
        }
    }

    if (!self.isDragging) {
        [super mouseDragged:event];
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (!self.isDragging) {
        NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
        NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];
        NSRange sel = self.selectedRange;
        if (sel.length > 0 && charIdx >= sel.location && charIdx < NSMaxRange(sel)) {
            [self.transcriptPanel handleClickAtCharIndex:charIdx];
        }
    }
    self.isDragging = NO;
    [super mouseUp:event];
}

- (void)startDragFromSelection:(NSEvent *)event {
    NSRange sel = self.selectedRange;
    if (sel.length == 0) return;

    NSRange wordRange = [self.transcriptPanel selectedWordRange];
    if (wordRange.length == 0) return;

    NSString *data = [NSString stringWithFormat:@"%lu,%lu",
        (unsigned long)wordRange.location, (unsigned long)wordRange.length];
    NSPasteboardItem *pbItem = [[NSPasteboardItem alloc] init];
    [pbItem setString:data forType:SpliceKitTranscriptWordDragType];

    NSString *dragText = [[self.textStorage string] substringWithRange:sel];

    NSDraggingItem *dragItem = [[NSDraggingItem alloc] initWithPasteboardWriter:pbItem];

    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:16],
        NSForegroundColorAttributeName: [NSColor labelColor],
        NSBackgroundColorAttributeName: [NSColor colorWithCalibratedRed:0.2 green:0.5 blue:1.0 alpha:0.3],
    };
    NSAttributedString *dragAttr = [[NSAttributedString alloc] initWithString:dragText attributes:attrs];
    NSSize textSize = [dragAttr size];
    textSize.width = MIN(textSize.width, 300);
    textSize.height = MAX(textSize.height, 20);
    NSImage *dragImage = [[NSImage alloc] initWithSize:textSize];
    [dragImage lockFocus];
    [dragAttr drawInRect:NSMakeRect(0, 0, textSize.width, textSize.height)];
    [dragImage unlockFocus];

    NSPoint dragPoint = [self convertPoint:event.locationInWindow fromView:nil];
    [dragItem setDraggingFrame:NSMakeRect(dragPoint.x, dragPoint.y - textSize.height,
                                           textSize.width, textSize.height)
                      contents:dragImage];

    [self beginDraggingSessionWithItems:@[dragItem] event:event source:self];
}

// NSDraggingSource
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return NSDragOperationMove;
}

- (void)draggingSession:(NSDraggingSession *)session
           endedAtPoint:(NSPoint)screenPoint
              operation:(NSDragOperation)operation {
    self.isDragging = NO;
}

// NSDraggingDestination
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    if ([pb availableTypeFromArray:@[SpliceKitTranscriptWordDragType]]) {
        return NSDragOperationMove;
    }
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    if ([pb availableTypeFromArray:@[SpliceKitTranscriptWordDragType]]) {
        NSPoint point = [self convertPoint:[sender draggingLocation] fromView:nil];
        NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];
        [self setSelectedRange:NSMakeRange(charIdx, 0)];
        return NSDragOperationMove;
    }
    return NSDragOperationNone;
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    return YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    NSString *data = [pb stringForType:SpliceKitTranscriptWordDragType];
    if (!data) return NO;

    NSArray *parts = [data componentsSeparatedByString:@","];
    if (parts.count != 2) return NO;

    NSUInteger srcStart = [parts[0] integerValue];
    NSUInteger srcCount = [parts[1] integerValue];

    NSPoint point = [self convertPoint:[sender draggingLocation] fromView:nil];
    NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];

    [self.transcriptPanel handleDropOfWordStart:srcStart count:srcCount atCharIndex:charIdx];
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    // Backspace / forward-delete → word deletion
    if (event.keyCode == 51 || event.keyCode == 117) {
        [self.transcriptPanel handleDeleteKeyInTextView];
        return;
    }

    // Spacebar and transport keys (J/K/L) → forward to FCP via responder chain
    NSString *chars = event.charactersIgnoringModifiers;
    if ([chars isEqualToString:@" "] ||
        [chars isEqualToString:@"j"] || [chars isEqualToString:@"k"] || [chars isEqualToString:@"l"]) {
        if ([chars isEqualToString:@" "]) {
            [[NSApp mainWindow] makeKeyWindow];
            ((BOOL (*)(id, SEL, SEL, id, id))objc_msgSend)(
                [NSApp class] == nil ? nil : NSApp,
                @selector(sendAction:to:from:),
                NSSelectorFromString(@"playPause:"), nil, nil);
        } else {
            [[NSApp mainWindow] makeKeyWindow];
            [NSApp sendEvent:event];
        }
        return;
    }

    // Arrow keys → let NSTextView handle for cursor/selection
    if (event.keyCode >= 123 && event.keyCode <= 126) {
        [super keyDown:event];
        return;
    }

    // Cmd+A (select all), Cmd+Z (undo), Cmd+F (find) → pass through
    if (event.modifierFlags & NSEventModifierFlagCommand) {
        // Cmd+F → focus search field
        if ([chars isEqualToString:@"f"]) {
            [self.transcriptPanel focusSearchField];
            return;
        }
        [super keyDown:event];
        return;
    }

    // Block all other typing
    NSBeep();
}

@end

#pragma mark - SpliceKitTranscriptPanel Private
//
// Same CMTime struct trick as in SpliceKitServer.m — we define our own copy
// so we can read struct return values from objc_msgSend without linking CoreMedia.
//

typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } SpliceKitTranscript_CMTime;
typedef struct { SpliceKitTranscript_CMTime start; SpliceKitTranscript_CMTime duration; } SpliceKitTranscript_CMTimeRange;

static double CMTimeToSeconds(SpliceKitTranscript_CMTime t) {
    return (t.timescale > 0) ? (double)t.value / t.timescale : 0;
}

@interface SpliceKitTranscriptPanel () <NSTextViewDelegate, NSWindowDelegate, NSSearchFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) SpliceKitTranscriptTextView *textView;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSButton *refreshButton;
@property (nonatomic, strong) NSTimer *playheadTimer;

// Search & Filter UI
@property (nonatomic, strong) NSSearchField *searchField;
@property (nonatomic, strong) NSPopUpButton *filterPopup;
@property (nonatomic, strong) NSButton *deleteResultsButton;
@property (nonatomic, strong) NSButton *detectSilencesButton;
@property (nonatomic, strong) NSButton *deleteSilencesButton;
@property (nonatomic, strong) NSPopUpButton *silencePresetPopup;
@property (nonatomic, strong) NSTextField *resultCountLabel;
@property (nonatomic, strong) NSButton *prevResultButton;
@property (nonatomic, strong) NSButton *nextResultButton;

// Data
@property (nonatomic, readwrite) SpliceKitTranscriptStatus status;
@property (nonatomic, readwrite, strong) NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property (nonatomic, readwrite, strong) NSMutableArray<SpliceKitTranscriptSilence *> *mutableSilences;
@property (nonatomic, readwrite, copy) NSString *fullText;
@property (nonatomic, readwrite, copy) NSString *errorMessage;

// Transcription tracking
@property (nonatomic, strong) NSMutableArray *pendingTranscriptions;
@property (nonatomic) NSUInteger completedTranscriptions;
@property (nonatomic) NSUInteger totalTranscriptions;
@property (nonatomic) BOOL suppressTextViewCallbacks;

// Search state
@property (nonatomic, strong) NSMutableArray<NSValue *> *searchResultRanges; // NSRange values
@property (nonatomic) NSInteger currentSearchIndex;
@property (nonatomic, copy) NSString *currentSearchQuery;
@property (nonatomic, copy) NSString *currentFilter; // "all", "pauses", "lowConfidence"

// Progress bar
@property (nonatomic, strong) NSProgressIndicator *progressBar;

// Playhead tracking — stores the last highlighted word range to avoid clearing the whole document
@property (nonatomic) NSRange lastPlayheadHighlightRange;

// Options menu
@property (nonatomic, strong) NSPopUpButton *enginePopup;
// parakeetModelVersion is declared in the public header so the transcript.setEngine RPC can set it.

// Speaker diarization (macOS 26+)
@property (nonatomic, strong) NSButton *speakerDetectionCheckbox;
@property (nonatomic) BOOL speakerDetectionEnabled;

// Frame rate for timecodes
@property (nonatomic) double frameRate;
@property (nonatomic) BOOL suppressPersistenceWrites;
@property (nonatomic, copy) NSString *lastRestoredSequenceKey;
@property (nonatomic) double audioSilenceNoiseDB;
@property (nonatomic) double audioVoiceVADThreshold;
@property (nonatomic) double audioVoicePadding;
@property (nonatomic) double audioVoiceMinimumEvidence;
@property (nonatomic) double audioMinimumPauseDuration;
@property (nonatomic) double audioRetainedPauseDuration;
@property (nonatomic, copy) NSString *audioSilenceDetectionSettingsFingerprint;
@property (nonatomic) BOOL audioSilenceDetectionRunning;
@property (nonatomic) BOOL audioSilenceMutationRunning;
@property (nonatomic) NSUInteger audioSilenceUncertaintyCount;
@property (nonatomic, copy) NSArray<NSDictionary *> *audioSilenceUncertaintyEvidence;
@property (nonatomic, strong) NSButton *silenceSettingsButton;
// A detected mask is valid only for the exact sequence and duration that
// produced it.  Without this guard, switching projects while FFmpeg/VAD is
// running can leave destructive ranges from the old timeline in the panel.
@property (nonatomic, weak) id audioSilenceDetectionSequence;
@property (nonatomic, copy) NSString *audioSilenceDetectionTimelineFingerprint;
- (NSString *)audioSilencePlanValidationError;
- (double)durationSecondsForSequence:(id)sequence;
- (void)scheduleAudioSilenceRedetection;
- (void)showSilenceSettings:(id)sender;
- (BOOL)audioSilenceCurrentSequenceMatchesDetection;
@end

@implementation SpliceKitTranscriptPanel

#pragma mark - Singleton

+ (instancetype)sharedPanel {
    static SpliceKitTranscriptPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SpliceKitTranscriptPanel alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _status = SpliceKitTranscriptStatusIdle;
        _mutableWords = [NSMutableArray array];
        _mutableSilences = [NSMutableArray array];
        _pendingTranscriptions = [NSMutableArray array];
        _searchResultRanges = [NSMutableArray array];
        _currentSearchIndex = -1;
        _currentFilter = @"all";
        // Balanced is the safe default: detector disagreement is preserved and
        // only confirmed quiet intervals are offered for deletion.
        _silenceThreshold = 1.0 / 30.0;
        _audioSilenceNoiseDB = -40.0;
        _audioVoiceVADThreshold = 0.20;
        _audioVoicePadding = 0.120;
        _audioVoiceMinimumEvidence = 0.05;
        _audioMinimumPauseDuration = 0.20;
        _audioRetainedPauseDuration = 0.0;
        _audioSilenceUncertaintyCount = 0;
        _audioSilenceUncertaintyEvidence = @[];
        _frameRate = 24.0;
        _engine = SpliceKitTranscriptEngineParakeet; // Default to Parakeet (fastest, most accurate)
        _parakeetModelVersion = @"v3"; // v3 = multilingual, v2 = English-optimized
        _lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationWillTerminateNotification
            object:nil queue:nil usingBlock:^(NSNotification *note) {
                [self stopPlayheadTimer];
                [self.panel orderOut:nil];
            }];
    }
    return self;
}

#pragma mark - Panel UI Setup

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    SpliceKit_log(@"[Transcript] Setting up panel UI");

    // Create floating panel — wider for segment layout
    NSRect frame = NSMakeRect(100, 150, 620, 700);
    NSUInteger styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;

    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:styleMask
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Transcript Editor";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(620, 350);
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;

    // Dark appearance to match FCP
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSView *content = self.panel.contentView;
    content.wantsLayer = YES;

    // ──── Row 1: Search + Filter + Transcribe ────
    NSView *row1 = [[NSView alloc] init];
    row1.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row1];

    // Search field
    self.searchField = [[NSSearchField alloc] init];
    self.searchField.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchField.placeholderString = @"Search transcript...";
    self.searchField.delegate = self;
    self.searchField.sendsSearchStringImmediately = YES;
    self.searchField.sendsWholeSearchString = NO;
    [row1 addSubview:self.searchField];

    // Filter popup
    self.filterPopup = [[NSPopUpButton alloc] init];
    self.filterPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.filterPopup addItemsWithTitles:@[@"All", @"Pauses", @"Low Confidence"]];
    self.filterPopup.target = self;
    self.filterPopup.action = @selector(filterChanged:);
    [self.filterPopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.filterPopup];

    // Engine selector
    self.enginePopup = [[NSPopUpButton alloc] init];
    self.enginePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.enginePopup addItemsWithTitles:@[@"FCP Native", @"Apple Speech", @"Parakeet v3", @"Parakeet v2"]];
    self.enginePopup.target = self;
    self.enginePopup.action = @selector(engineChanged:);
    self.enginePopup.font = [NSFont systemFontOfSize:11];
    self.enginePopup.controlSize = NSControlSizeSmall;
    [self.enginePopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.enginePopup selectItemAtIndex:2]; // Default to Parakeet v3
    [row1 addSubview:self.enginePopup];

    // Speaker detection checkbox
    self.speakerDetectionCheckbox = [NSButton checkboxWithTitle:@"Speakers"
                                                        target:self
                                                        action:@selector(speakerDetectionToggled:)];
    self.speakerDetectionCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    self.speakerDetectionCheckbox.font = [NSFont systemFontOfSize:11];
    self.speakerDetectionCheckbox.controlSize = NSControlSizeSmall;
    [self.speakerDetectionCheckbox setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.speakerDetectionCheckbox];
    // Initial state: disabled when FCP Native is default engine
    [self updateSpeakerCheckboxState];

    // Transcribe button
    self.refreshButton = [NSButton buttonWithTitle:@"Transcribe"
                                            target:self
                                            action:@selector(refreshClicked:)];
    self.refreshButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.refreshButton.bezelStyle = NSBezelStyleRounded;
    [self.refreshButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.refreshButton];

    // ──── Row 2: Silence controls; Row 3: status and search actions ────
    NSView *row2 = [[NSView alloc] init];
    row2.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row2];

    NSView *row3 = [[NSView alloc] init];
    row3.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row3];

    // Delete results button
    self.deleteResultsButton = [NSButton buttonWithTitle:@"Delete"
                                                  target:self
                                                  action:@selector(deleteResultsClicked:)];
    self.deleteResultsButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteResultsButton.bezelStyle = NSBezelStyleRounded;
    self.deleteResultsButton.image = [NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:@"Delete"];
    self.deleteResultsButton.imagePosition = NSImageLeading;
    self.deleteResultsButton.enabled = NO;
    [self.deleteResultsButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row3 addSubview:self.deleteResultsButton];

    // Audio-first silence controls. Detection is independent of transcription:
    // FFmpeg measures the actual source ranges used by the current timeline.
    self.silencePresetPopup = [[NSPopUpButton alloc] init];
    self.silencePresetPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.silencePresetPopup addItemsWithTitles:@[@"Conservative", @"Balanced", @"Aggressive"]];
    [self.silencePresetPopup selectItemWithTitle:@"Balanced"];
    self.silencePresetPopup.target = self;
    self.silencePresetPopup.action = @selector(silencePresetChanged:);
    self.silencePresetPopup.controlSize = NSControlSizeSmall;
    self.silencePresetPopup.toolTip = @"Clear-voice sensitivity and protected speech handles";
    [self.silencePresetPopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.silencePresetPopup];

    self.silenceSettingsButton = [NSButton buttonWithTitle:@"Silence Settings…"
                                                     target:self action:@selector(showSilenceSettings:)];
    self.silenceSettingsButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.silenceSettingsButton.bezelStyle = NSBezelStyleRounded;
    self.silenceSettingsButton.controlSize = NSControlSizeSmall;
    [row2 addSubview:self.silenceSettingsButton];

    self.detectSilencesButton = [NSButton buttonWithTitle:@"Detect Silences"
                                                    target:self
                                                    action:@selector(detectSilencesClicked:)];
    self.detectSilencesButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.detectSilencesButton.bezelStyle = NSBezelStyleRounded;
    self.detectSilencesButton.toolTip = @"Keep Silero/FFmpeg-agreed voice with protected phoneme edges; no transcription required";
    [self.detectSilencesButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.detectSilencesButton];

    self.deleteSilencesButton = [NSButton buttonWithTitle:@"Remove Silences"
                                                   target:self
                                                   action:@selector(deleteSilencesClicked:)];
    self.deleteSilencesButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteSilencesButton.bezelStyle = NSBezelStyleRounded;
    self.deleteSilencesButton.enabled = NO;
    [self.deleteSilencesButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.deleteSilencesButton];

    // Keep every silence action at its readable intrinsic width. Status text
    // gets its own row and is the only element allowed to truncate.
    for (NSControl *control in @[self.silencePresetPopup, self.silenceSettingsButton,
                                self.detectSilencesButton, self.deleteSilencesButton]) {
        control.controlSize = NSControlSizeSmall;
        control.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
        [control setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                         forOrientation:NSLayoutConstraintOrientationHorizontal];
        [control setContentHuggingPriority:NSLayoutPriorityRequired
                           forOrientation:NSLayoutConstraintOrientationHorizontal];
    }

    // Status label + spinner
    self.statusLabel = [NSTextField labelWithString:@"Ready"];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = [NSColor secondaryLabelColor];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row3 addSubview:self.statusLabel];

    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.hidden = YES;
    [row3 addSubview:self.spinner];

    // Result count
    self.resultCountLabel = [NSTextField labelWithString:@""];
    self.resultCountLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.resultCountLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.resultCountLabel.textColor = [NSColor secondaryLabelColor];
    self.resultCountLabel.alignment = NSTextAlignmentRight;
    [self.resultCountLabel setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row3 addSubview:self.resultCountLabel];

    // Prev/Next buttons
    self.prevResultButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.up" accessibilityDescription:@"Previous"]
                                               target:self
                                               action:@selector(prevResultClicked:)];
    self.prevResultButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.prevResultButton.bezelStyle = NSBezelStyleRounded;
    self.prevResultButton.bordered = NO;
    self.prevResultButton.enabled = NO;
    [row3 addSubview:self.prevResultButton];

    self.nextResultButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.down" accessibilityDescription:@"Next"]
                                               target:self
                                               action:@selector(nextResultClicked:)];
    self.nextResultButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.nextResultButton.bezelStyle = NSBezelStyleRounded;
    self.nextResultButton.bordered = NO;
    self.nextResultButton.enabled = NO;
    [row3 addSubview:self.nextResultButton];

    // ──── Progress bar (hidden by default, shown during transcription) ────
    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressBar.style = NSProgressIndicatorStyleBar;
    self.progressBar.controlSize = NSControlSizeSmall;
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0;
    self.progressBar.maxValue = 1.0;
    self.progressBar.doubleValue = 0;
    self.progressBar.hidden = YES;
    [content addSubview:self.progressBar];

    // ──── Scroll view with text view ────
    // Create scroll view with a real initial frame so NSTextView can read contentSize.
    // Auto Layout will override the frame later, but the initial size lets the text view
    // configure its autoresizing geometry correctly.
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 600, 500)];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = NO;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.drawsBackground = YES;
    self.scrollView.backgroundColor = [NSColor colorWithCalibratedWhite:0.15 alpha:1.0];
    [content addSubview:self.scrollView];

    // Text view — created using scrollView.contentSize so the initial frame matches
    // the clip view. lineFragmentPadding provides left/right text padding within the
    // text container; textContainerInset provides top/bottom only.
    NSSize cs = self.scrollView.contentSize;
    self.textView = [[SpliceKitTranscriptTextView alloc] initWithFrame:
        NSMakeRect(0, 0, cs.width, cs.height)];
    self.textView.transcriptPanel = self;
    self.textView.minSize = NSMakeSize(0, cs.height);
    self.textView.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.textView.verticallyResizable = YES;
    self.textView.horizontallyResizable = NO;
    self.textView.autoresizingMask = NSViewWidthSizable;
    self.textView.textContainer.containerSize = NSMakeSize(cs.width, FLT_MAX);
    self.textView.textContainer.widthTracksTextView = YES;
    self.textView.textContainer.lineFragmentPadding = 16;
    self.textView.font = [NSFont systemFontOfSize:15];
    self.textView.textColor = [NSColor labelColor];
    self.textView.backgroundColor = [NSColor colorWithCalibratedWhite:0.15 alpha:1.0];
    self.textView.insertionPointColor = [NSColor whiteColor];
    self.textView.editable = YES;
    self.textView.selectable = YES;
    self.textView.richText = YES;
    self.textView.allowsUndo = NO;
    self.textView.delegate = self;
    self.textView.textContainerInset = NSMakeSize(0, 12);
    self.scrollView.documentView = self.textView;

    [self.textView setupDragTypes];

    // Instructions text
    NSMutableAttributedString *instructions = [[NSMutableAttributedString alloc]
        initWithString:@"Transcript Editor\n\nClick \"Transcribe\" to transcribe audio from your timeline clips.\n\nOnce transcribed:\n  \u2022 Click a word to jump the playhead\n  \u2022 Select words and press Delete to remove those segments\n  \u2022 Drag words to reorder clips\n  \u2022 Use Search to find text or filter Pauses\n  \u2022 Click \"Delete Silences\" to batch-remove pauses\n\nSilences are shown as [\u22ef] markers between words."
        attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:14],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
        }];
    [self.textView.textStorage setAttributedString:instructions];

    // ──── Auto Layout ────

    // Row 1
    [NSLayoutConstraint activateConstraints:@[
        [row1.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [row1.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row1.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row1.heightAnchor constraintEqualToConstant:28],

        [self.searchField.leadingAnchor constraintEqualToAnchor:row1.leadingAnchor],
        [self.searchField.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.filterPopup.leadingAnchor constraintEqualToAnchor:self.searchField.trailingAnchor constant:8],
        [self.filterPopup.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],
        [self.filterPopup.widthAnchor constraintGreaterThanOrEqualToConstant:100],

        [self.enginePopup.leadingAnchor constraintEqualToAnchor:self.filterPopup.trailingAnchor constant:6],
        [self.enginePopup.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.speakerDetectionCheckbox.leadingAnchor constraintEqualToAnchor:self.enginePopup.trailingAnchor constant:6],
        [self.speakerDetectionCheckbox.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.refreshButton.leadingAnchor constraintEqualToAnchor:self.speakerDetectionCheckbox.trailingAnchor constant:6],
        [self.refreshButton.trailingAnchor constraintEqualToAnchor:row1.trailingAnchor],
        [self.refreshButton.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.searchField.trailingAnchor constraintEqualToAnchor:self.filterPopup.leadingAnchor constant:-8],
    ]];

    // Silence controls form a complete chain, including the settings button.
    [NSLayoutConstraint activateConstraints:@[
        [row2.topAnchor constraintEqualToAnchor:row1.bottomAnchor constant:6],
        [row2.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row2.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row2.heightAnchor constraintEqualToConstant:28],
        [self.silencePresetPopup.leadingAnchor constraintEqualToAnchor:row2.leadingAnchor],
        [self.silencePresetPopup.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.silenceSettingsButton.leadingAnchor constraintEqualToAnchor:self.silencePresetPopup.trailingAnchor constant:8],
        [self.silenceSettingsButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.detectSilencesButton.leadingAnchor constraintEqualToAnchor:self.silenceSettingsButton.trailingAnchor constant:8],
        [self.detectSilencesButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.deleteSilencesButton.leadingAnchor constraintEqualToAnchor:self.detectSilencesButton.trailingAnchor constant:8],
        [self.deleteSilencesButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.deleteSilencesButton.trailingAnchor constraintLessThanOrEqualToAnchor:row2.trailingAnchor],

        [row3.topAnchor constraintEqualToAnchor:row2.bottomAnchor constant:4],
        [row3.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row3.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row3.heightAnchor constraintEqualToConstant:24],
        [self.deleteResultsButton.leadingAnchor constraintEqualToAnchor:row3.leadingAnchor],
        [self.deleteResultsButton.centerYAnchor constraintEqualToAnchor:row3.centerYAnchor],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.deleteResultsButton.trailingAnchor constant:8],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:row3.centerYAnchor],
        [self.spinner.leadingAnchor constraintEqualToAnchor:self.statusLabel.trailingAnchor constant:4],
        [self.spinner.centerYAnchor constraintEqualToAnchor:row3.centerYAnchor],
        [self.spinner.widthAnchor constraintEqualToConstant:16],
        [self.spinner.heightAnchor constraintEqualToConstant:16],
        [self.spinner.trailingAnchor constraintLessThanOrEqualToAnchor:self.resultCountLabel.leadingAnchor constant:-8],
        [self.nextResultButton.trailingAnchor constraintEqualToAnchor:row3.trailingAnchor],
        [self.nextResultButton.centerYAnchor constraintEqualToAnchor:row3.centerYAnchor],
        [self.nextResultButton.widthAnchor constraintEqualToConstant:24],
        [self.prevResultButton.trailingAnchor constraintEqualToAnchor:self.nextResultButton.leadingAnchor constant:-2],
        [self.prevResultButton.centerYAnchor constraintEqualToAnchor:row3.centerYAnchor],
        [self.prevResultButton.widthAnchor constraintEqualToConstant:24],
        [self.resultCountLabel.trailingAnchor constraintEqualToAnchor:self.prevResultButton.leadingAnchor constant:-6],
        [self.resultCountLabel.centerYAnchor constraintEqualToAnchor:row3.centerYAnchor],
    ]];

    // Progress bar (full width, thin, between toolbar and scroll view)
    [NSLayoutConstraint activateConstraints:@[
        [self.progressBar.topAnchor constraintEqualToAnchor:row3.bottomAnchor constant:6],
        [self.progressBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [self.progressBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [self.progressBar.heightAnchor constraintEqualToConstant:4],
    ]];

    // Scroll view
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.progressBar.bottomAnchor constant:4],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
    ]];
}

#pragma mark - Panel Visibility

- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self showPanel];
        });
        return;
    }

    [self setupPanelIfNeeded];
    [self restorePersistedStateForCurrentSequenceIfNeeded];
    if (self.mutableSilences.count > 0) {
        [self rebuildTextView];
        NSUInteger confirmed = 0;
        double removable = 0.0;
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (SpliceKitTranscriptSilenceIsConfirmed(silence)) {
                confirmed++;
                removable += silence.duration;
            }
        }
        self.deleteSilencesButton.enabled = confirmed > 0;
        if (confirmed > 0) {
            self.deleteSilencesButton.title = [NSString stringWithFormat:@"Remove %lu (%.0fs)",
                (unsigned long)confirmed, removable];
        }
    }
    [self.panel makeKeyAndOrderFront:nil];
    if (self.status == SpliceKitTranscriptStatusReady && self.mutableWords.count > 0) {
        [self startPlayheadTimer];
    }
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self hidePanel];
        });
        return;
    }

    [self.panel orderOut:nil];
}

- (BOOL)isVisible {
    return self.panel.isVisible;
}

- (void)windowWillClose:(NSNotification *)notification {
    // Don't stop timer — user may reopen and expect sync
}

- (void)focusSearchField {
    [self.panel makeKeyAndOrderFront:nil];
    [self.searchField becomeFirstResponder];
}

- (id)currentSequence {
    __block id sequence = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = [self getActiveTimelineModule];
        if ([timeline respondsToSelector:@selector(sequence)]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        }
    });
    return sequence;
}

- (void)ensurePersistedStateLoaded {
    if (self.status == SpliceKitTranscriptStatusTranscribing) return;

    // Check if the current sequence matches what we have in memory.
    // If the sequence changed (project switch), we need to restore/clear even if words exist.
    id sequence = [self currentSequence];

    // No sequence (empty timeline or no project) — clear stale data
    if (!sequence && (self.mutableWords.count > 0 || self.mutableSilences.count > 0)) {
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.lastRestoredSequenceKey = nil;
        self.audioSilenceDetectionSequence = nil;
        self.audioSilenceDetectionTimelineFingerprint = nil;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"No project open. Open a project and tap Transcribe."];
        }
        return;
    }

    if (sequence) {
        NSDictionary *state = SpliceKit_loadSequenceState(sequence);
        NSString *currentKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
            ? state[@"sequenceIdentity"][@"cacheKey"] : nil;

        // If we have words in memory, check they belong to the current sequence.
        // After restart lastRestoredSequenceKey is nil — always validate in that case.
        if (self.mutableWords.count > 0 || self.mutableSilences.count > 0) {
            BOOL keyMismatch = NO;
            if (self.lastRestoredSequenceKey.length == 0) {
                // After restart: we have words but don't know which sequence they're from.
                // Trigger a restore which will load the correct data for this sequence.
                keyMismatch = YES;
            } else if (currentKey.length > 0 && ![self.lastRestoredSequenceKey isEqualToString:currentKey]) {
                keyMismatch = YES;
            }
            if (keyMismatch) {
                [self restorePersistedStateForCurrentSequenceIfNeeded];
                return;
            }
            return; // Words are loaded and match current sequence
        }
    }

    // No words in memory — try to restore from persistence
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

- (NSDictionary *)transcriptPersistenceSection {
    NSMutableArray *wordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [wordDicts addObject:SpliceKitTranscript_wordToDictionary(word)];
        }
    }

    NSMutableArray *silenceDicts = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        [silenceDicts addObject:SpliceKitTranscript_silenceToDictionary(silence)];
    }

    NSMutableDictionary *section = [@{
        @"status": @"ready",
        @"formatVersion": @3,
        @"frameRate": @(self.frameRate),
        @"silenceThreshold": @(self.silenceThreshold),
        @"speakerDetectionEnabled": @(self.speakerDetectionEnabled),
        @"words": wordDicts,
        @"silences": silenceDicts,
    } mutableCopy];

    NSString *engineName = (self.engine == SpliceKitTranscriptEngineFCPNative) ? @"fcpNative" :
                           (self.engine == SpliceKitTranscriptEngineParakeet) ? @"parakeet" : @"appleSpeech";
    section[@"engine"] = engineName;
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        section[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    }
    if (self.fullText.length > 0) {
        section[@"text"] = self.fullText;
    }
    return section;
}

- (void)persistTranscriptStateForCurrentSequence {
    if (self.suppressPersistenceWrites || self.mutableWords.count == 0) return;

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    state[@"transcript"] = [self transcriptPersistenceSection];

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Transcript] Failed to persist transcript state: %@", error.localizedDescription);
    }
}

- (void)restorePersistedStateForCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self restorePersistedStateForCurrentSequenceIfNeeded];
        });
        return;
    }

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *transcript = [state[@"transcript"] isKindOfClass:[NSDictionary class]] ? state[@"transcript"] : nil;
    NSArray *wordDicts = [transcript[@"words"] isKindOfClass:[NSArray class]] ? transcript[@"words"] : nil;
    NSString *engineName = [transcript[@"engine"] isKindOfClass:[NSString class]] ? transcript[@"engine"] : nil;
    NSInteger formatVersion = [transcript[@"formatVersion"] respondsToSelector:@selector(integerValue)]
        ? [transcript[@"formatVersion"] integerValue] : 0;

    // Check if the sequence changed — if so, clear stale transcript from previous project
    NSString *sequenceKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
        ? state[@"sequenceIdentity"][@"cacheKey"] : nil;
    if (sequenceKey.length > 0 &&
        self.lastRestoredSequenceKey.length > 0 &&
        ![self.lastRestoredSequenceKey isEqualToString:sequenceKey]) {
        // Sequence changed — clear old transcript data
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.lastRestoredSequenceKey = sequenceKey;
        self.audioSilenceDetectionSequence = nil;
        self.audioSilenceDetectionTimelineFingerprint = nil;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Project changed. Tap Refresh to transcribe."];
        }
    }

    if (!transcript || wordDicts.count == 0) return;

    // Older FCP Native transcripts stored source-relative word times, which causes
    // playback highlighting to jump between clips after restoring cached state.
    if ([engineName isEqualToString:@"fcpNative"] && formatVersion < 2) {
        NSMutableDictionary *mutableState = [state mutableCopy] ?: [NSMutableDictionary dictionary];
        [mutableState removeObjectForKey:@"transcript"];
        SpliceKit_saveSequenceState(sequence, mutableState, nil);

        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.errorMessage = nil;
        self.lastRestoredSequenceKey = sequenceKey;

        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Transcript needs refresh after update. Tap Refresh to rebuild."];
        }
        return;
    }

    if (sequenceKey.length > 0 &&
        [self.lastRestoredSequenceKey isEqualToString:sequenceKey] &&
        self.mutableWords.count > 0) {
        return;
    }

    self.audioSilenceDetectionSequence = nil;
    self.audioSilenceDetectionTimelineFingerprint = nil;
    self.suppressPersistenceWrites = YES;
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        for (NSDictionary *wordDict in wordDicts) {
            SpliceKitTranscriptWord *word = SpliceKitTranscript_wordFromDictionary(wordDict);
            if (word) [self.mutableWords addObject:word];
        }
        [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    if (formatVersion >= 3 && transcript[@"silenceThreshold"]) {
        self.silenceThreshold = [transcript[@"silenceThreshold"] doubleValue];
    } else {
        // Migrate the old 300ms default to the safer destructive-edit default.
        self.silenceThreshold = kSpliceKitDefaultSilenceThreshold;
    }

    [self.mutableSilences removeAllObjects];
    // Version 3 records whether a pause came from a real inter-word gap or
    // from a timing heuristic.  Older cached pauses cannot be classified
    // safely, so rebuild them from the persisted words.
    NSArray *silenceDicts = (formatVersion >= 3 && [transcript[@"silences"] isKindOfClass:[NSArray class]])
        ? transcript[@"silences"] : nil;
    for (NSDictionary *silenceDict in silenceDicts) {
        SpliceKitTranscriptSilence *silence = SpliceKitTranscript_silenceFromDictionary(silenceDict);
        if (silence) {
            // The transcript may be cached, but an audio mask is destructive
            // timeline state and must be remeasured after every restore.
            silence.audioDetected = NO;
            silence.selectedForRemoval = NO;
            silence.confidence = -1.0; // unknown until fresh audio analysis
            [self.mutableSilences addObject:silence];
        }
    }
    if (self.mutableSilences.count == 0) {
        [self detectSilences];
    }

    if ([engineName isEqualToString:@"fcpNative"]) {
        self.engine = SpliceKitTranscriptEngineFCPNative;
    } else if ([engineName isEqualToString:@"appleSpeech"]) {
        self.engine = SpliceKitTranscriptEngineAppleSpeech;
    } else {
        self.engine = SpliceKitTranscriptEngineParakeet;
    }
    if ([transcript[@"parakeetModel"] isKindOfClass:[NSString class]]) {
        self.parakeetModelVersion = transcript[@"parakeetModel"];
    }
    if (transcript[@"frameRate"]) self.frameRate = [transcript[@"frameRate"] doubleValue];
    self.speakerDetectionEnabled = [transcript[@"speakerDetectionEnabled"] boolValue];
    self.fullText = [transcript[@"text"] isKindOfClass:[NSString class]] ? transcript[@"text"] : nil;
    self.status = SpliceKitTranscriptStatusReady;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = sequenceKey;

    if (self.panel) {
        [self updateSpeakerCheckboxState];
        if (self.engine == SpliceKitTranscriptEngineAppleSpeech) {
            [self.enginePopup selectItemWithTitle:@"Apple Speech"];
        } else if (self.engine == SpliceKitTranscriptEngineParakeet) {
            NSString *title = [self.parakeetModelVersion isEqualToString:@"v2"] ? @"Parakeet v2" : @"Parakeet v3";
            [self.enginePopup selectItemWithTitle:title];
        } else {
            [self.enginePopup selectItemWithTitle:@"FCP Native"];
        }
        self.speakerDetectionCheckbox.state = self.speakerDetectionEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (restored)",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    }

    self.suppressPersistenceWrites = NO;
}

- (void)clearTranscript {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self clearTranscript]; });
        return;
    }

    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
    }
    [self.mutableSilences removeAllObjects];
    self.fullText = nil;
    self.status = SpliceKitTranscriptStatusIdle;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = nil;

    // Remove persisted transcript for current sequence
    id sequence = [self currentSequence];
    if (sequence) {
        NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
        [state removeObjectForKey:@"transcript"];
        NSError *error = nil;
        SpliceKit_saveSequenceState(sequence, state, &error);
    }

    if (self.panel) {
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = NO;
        [self updateStatusUI:@"Transcript cleared."];
    }

    SpliceKit_log(@"[Transcript] Transcript cleared");
}

#pragma mark - Button Actions

- (void)refreshClicked:(id)sender {
    [self transcribeTimeline];
}

- (void)engineChanged:(id)sender {
    NSString *selected = self.enginePopup.titleOfSelectedItem;
    if ([selected isEqualToString:@"Apple Speech"]) {
        self.engine = SpliceKitTranscriptEngineAppleSpeech;
        SpliceKit_log(@"[Transcript] Engine switched to Apple Speech (SFSpeechRecognizer)");
    } else if ([selected hasPrefix:@"Parakeet"]) {
        self.engine = SpliceKitTranscriptEngineParakeet;
        if ([selected isEqualToString:@"Parakeet v2"]) {
            self.parakeetModelVersion = @"v2";
            SpliceKit_log(@"[Transcript] Engine switched to Parakeet v2 (English-optimized)");
        } else {
            self.parakeetModelVersion = @"v3";
            SpliceKit_log(@"[Transcript] Engine switched to Parakeet v3 (Multilingual)");
        }
    } else {
        self.engine = SpliceKitTranscriptEngineFCPNative;
        SpliceKit_log(@"[Transcript] Engine switched to FCP Native (AASpeechAnalyzer)");
    }
    [self updateSpeakerCheckboxState];
}

- (void)speakerDetectionToggled:(id)sender {
    self.speakerDetectionEnabled = (self.speakerDetectionCheckbox.state == NSControlStateValueOn);
    SpliceKit_log(@"[Transcript] Speaker detection %@", self.speakerDetectionEnabled ? @"enabled" : @"disabled");
}

- (void)updateSpeakerCheckboxState {
    BOOL macOS26 = SpliceKitTranscript_isSpeakerDiarizationAvailable();
    BOOL isAppleSpeech = (self.engine == SpliceKitTranscriptEngineAppleSpeech);
    BOOL isParakeet = (self.engine == SpliceKitTranscriptEngineParakeet);

    if (isParakeet) {
        // Parakeet has built-in diarization via FluidAudio — always available
        self.speakerDetectionCheckbox.enabled = YES;
        self.speakerDetectionCheckbox.state = NSControlStateValueOn;
        self.speakerDetectionEnabled = YES;
        self.speakerDetectionCheckbox.toolTip = @"Detect different speakers (FluidAudio diarization)";
    } else if (isAppleSpeech && macOS26) {
        self.speakerDetectionCheckbox.enabled = YES;
        self.speakerDetectionCheckbox.state = NSControlStateValueOn;
        self.speakerDetectionEnabled = YES;
        self.speakerDetectionCheckbox.toolTip = @"Detect different speakers (macOS 26+)";
    } else if (isAppleSpeech) {
        self.speakerDetectionCheckbox.enabled = NO;
        self.speakerDetectionCheckbox.state = NSControlStateValueOff;
        self.speakerDetectionEnabled = NO;
        self.speakerDetectionCheckbox.toolTip = @"Speaker detection requires macOS 26 or later";
    } else {
        // FCP Native: no diarization
        self.speakerDetectionCheckbox.enabled = NO;
        self.speakerDetectionCheckbox.state = NSControlStateValueOff;
        self.speakerDetectionEnabled = NO;
        self.speakerDetectionCheckbox.toolTip = @"Speaker detection not available with FCP Native engine";
    }
}

- (void)filterChanged:(id)sender {
    NSString *selected = self.filterPopup.titleOfSelectedItem;
    if ([selected isEqualToString:@"Pauses"]) {
        self.currentFilter = @"pauses";
        self.searchField.stringValue = @"";
        self.currentSearchQuery = @"";
    } else if ([selected isEqualToString:@"Low Confidence"]) {
        self.currentFilter = @"lowConfidence";
        self.searchField.stringValue = @"";
        self.currentSearchQuery = @"";
    } else {
        self.currentFilter = @"all";
    }
    [self rebuildTextView];
    [self performSearchHighlighting];
}

- (void)deleteResultsClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;

    // If filter is pauses, delete all silences
    if ([self.currentFilter isEqualToString:@"pauses"]) {
        [self deleteSilencesClicked:sender];
        return;
    }

    // Delete selected search result words
    // Collect word indices from search results (reverse order for safe deletion)
    NSMutableArray<NSNumber *> *wordIndicesToDelete = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (NSValue *rangeVal in self.searchResultRanges) {
            NSRange range = rangeVal.rangeValue;
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                NSRange intersection = NSIntersectionRange(range, word.textRange);
                if (intersection.length > 0) {
                    [wordIndicesToDelete addObject:@(word.wordIndex)];
                }
            }
        }
    }

    if (wordIndicesToDelete.count == 0) return;

    // Sort descending so we delete from end first
    [wordIndicesToDelete sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [b compare:a];
    }];

    [self updateStatusUI:@"Deleting search results..."];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSNumber *idx in wordIndicesToDelete) {
            [self deleteWordsFromIndex:idx.unsignedIntegerValue count:1];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateStatusUI:@"Deleted search results"];
        });
    });
}

- (void)silencePresetChanged:(NSPopUpButton *)sender {
    NSString *preset = sender.selectedItem.title ?: @"Balanced";
    if ([preset isEqualToString:@"Conservative"]) {
        self.audioSilenceNoiseDB = -45.0;
        self.audioVoiceVADThreshold = 0.15;
        self.audioVoicePadding = 0.150;
        self.audioMinimumPauseDuration = 0.60;
        self.audioRetainedPauseDuration = 0.15;
    } else if ([preset isEqualToString:@"Aggressive"]) {
        self.audioSilenceNoiseDB = -35.0;
        self.audioVoiceVADThreshold = 0.25;
        self.audioVoicePadding = 0.030;
        self.audioMinimumPauseDuration = 0.20;
        self.audioRetainedPauseDuration = 0.0;
    } else {
        self.audioSilenceNoiseDB = -40.0;
        self.audioVoiceVADThreshold = 0.20;
        self.audioVoicePadding = 0.120;
        self.audioMinimumPauseDuration = 0.20;
        self.audioRetainedPauseDuration = 0.05;
    }
    self.silenceThreshold = self.audioMinimumPauseDuration;
    self.audioSilenceDetectionSettingsFingerprint = nil;
    self.deleteSilencesButton.enabled = NO;
    [self updateStatusUI:[NSString stringWithFormat:
        @"%@ — %.0f dB + %.2f VAD, %.0f ms voice-edge protection", preset,
        self.audioSilenceNoiseDB, self.audioVoiceVADThreshold,
        self.audioVoicePadding * 1000.0]];
}

- (void)showSilenceSettings:(id)sender {
    if (self.audioSilenceDetectionRunning || self.audioSilenceMutationRunning) {
        [self updateStatusUI:@"Silence settings are unavailable while analysis or removal is running."];
        NSBeep();
        return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Silence Settings";
    alert.informativeText = @"These controls apply to the next independent FFmpeg + Silero analysis.";
    NSStackView *stack = [NSStackView stackViewWithViews:@[]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.spacing = 8.0;
    NSArray *labels = @[@"Minimum pause (seconds)", @"Retained pause (seconds)", @"Voice edge protection (seconds)"];
    NSArray *values = @[@(self.audioMinimumPauseDuration), @(self.audioRetainedPauseDuration), @(self.audioVoicePadding)];
    NSMutableArray<NSTextField *> *fields = [NSMutableArray array];
    for (NSUInteger i = 0; i < labels.count; i++) {
        NSTextField *field = [NSTextField textFieldWithString:[NSString stringWithFormat:@"%.3f", [values[i] doubleValue]]];
        field.placeholderString = labels[i];
        field.alignment = NSTextAlignmentRight;
        field.identifier = labels[i];
        [fields addObject:field];
        NSStackView *row = [NSStackView stackViewWithViews:@[[NSTextField labelWithString:labels[i]], field]];
        row.distribution = NSStackViewDistributionFill;
        [row setCustomSpacing:12.0 afterView:row.arrangedSubviews.firstObject];
        [stack addArrangedSubview:row];
    }
    alert.accessoryView = stack;
    [alert addButtonWithTitle:@"Apply"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    double minimum = fields[0].doubleValue;
    double retained = fields[1].doubleValue;
    double edge = fields[2].doubleValue;
    if (!isfinite(minimum) || !isfinite(retained) || !isfinite(edge) ||
        minimum < 0.05 || minimum > 10.0 || retained < 0.0 || retained > 2.0 ||
        edge < 0.030 || edge > 2.0 || retained >= minimum) {
        [self updateStatusUI:@"Invalid silence settings: use 0.05–10s pause, retained pause below it, and 0.03–2s edge protection."];
        NSBeep();
        return;
    }
    self.audioMinimumPauseDuration = minimum;
    self.audioRetainedPauseDuration = retained;
    self.audioVoicePadding = edge;
    self.silenceThreshold = minimum;
    self.audioSilenceDetectionSettingsFingerprint = nil;
    self.deleteSilencesButton.enabled = NO;
    [self updateStatusUI:[NSString stringWithFormat:@"Silence settings applied — %.2fs minimum, %.2fs retained, %.0fms edge", minimum, retained, edge * 1000.0]];
}

- (void)detectSilencesClicked:(id)sender {
    if (self.audioSilenceDetectionRunning) return;
    [self detectAudioSilencesWithCompletion:nil];
}

- (void)deleteSilencesClicked:(id)sender {
    if (self.audioSilenceDetectionRunning || self.audioSilenceMutationRunning) {
        [self updateStatusUI:@"Silence analysis or removal is already running."];
        NSBeep();
        return;
    }
    NSArray<SpliceKitTranscriptSilence *> *confirmed = [self.mutableSilences filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(SpliceKitTranscriptSilence *silence, NSDictionary *bindings) {
            return SpliceKitTranscriptSilenceIsConfirmed(silence);
        }]];
    if (confirmed.count == 0) {
        [self updateStatusUI:@"Detect timeline audio before removing silences."];
        NSBeep();
        return;
    }

    double removable = 0.0;
    for (SpliceKitTranscriptSilence *silence in confirmed) {
        removable += silence.duration;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Remove %lu confirmed silences?",
                         (unsigned long)confirmed.count];
    alert.informativeText = [NSString stringWithFormat:
        @"About %.1f seconds will be removed. Every detected voice region keeps at least %.0f ms of edge protection; cut boundaries are rounded away from protected speech.",
        removable, self.audioVoicePadding * 1000.0];
    [alert addButtonWithTitle:@"Remove Silences"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        NSDictionary *result = [self deleteSilencesLongerThan:0.0];
        if (result[@"error"]) {
            NSString *message = result[@"error"];
            SpliceKit_log(@"[Transcript] Remove Silences refused: %@", message);
            [self updateStatusUI:message];
            NSBeep();
        }
    }
}

- (void)prevResultClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;
    self.currentSearchIndex--;
    if (self.currentSearchIndex < 0) {
        self.currentSearchIndex = (NSInteger)self.searchResultRanges.count - 1;
    }
    [self scrollToCurrentSearchResult];
}

- (void)nextResultClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;
    self.currentSearchIndex++;
    if (self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) {
        self.currentSearchIndex = 0;
    }
    [self scrollToCurrentSearchResult];
}

#pragma mark - Search

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) {
        self.currentSearchQuery = self.searchField.stringValue;
        // Reset filter to All when typing in search
        if (self.currentSearchQuery.length > 0 && ![self.currentFilter isEqualToString:@"all"]) {
            self.currentFilter = @"all";
            [self.filterPopup selectItemWithTitle:@"All"];
        }
        [self performSearchHighlighting];
    }
}

- (void)performSearchHighlighting {
    [self.searchResultRanges removeAllObjects];
    self.currentSearchIndex = -1;

    NSTextStorage *storage = self.textView.textStorage;
    NSRange fullRange = NSMakeRange(0, storage.length);
    if (fullRange.length == 0) {
        [self updateSearchResultsUI];
        return;
    }

    // Clear previous search highlighting
    self.suppressTextViewCallbacks = YES;
    [storage removeAttribute:NSBackgroundColorAttributeName range:fullRange];

    NSString *query = self.currentSearchQuery;
    BOOL filterPauses = [self.currentFilter isEqualToString:@"pauses"];
    BOOL filterLowConf = [self.currentFilter isEqualToString:@"lowConfidence"];

    if (filterPauses) {
        // Highlight all silence markers
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (silence.textRange.location + silence.textRange.length <= storage.length) {
                [self.searchResultRanges addObject:[NSValue valueWithRange:silence.textRange]];
                [storage addAttribute:NSBackgroundColorAttributeName
                                value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.5]
                                range:silence.textRange];
            }
        }
    } else if (filterLowConf) {
        // Highlight low confidence words
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (word.confidence < 0.5 && word.textRange.location + word.textRange.length <= storage.length) {
                    [self.searchResultRanges addObject:[NSValue valueWithRange:word.textRange]];
                    [storage addAttribute:NSBackgroundColorAttributeName
                                    value:[NSColor colorWithCalibratedRed:0.9 green:0.5 blue:0.2 alpha:0.4]
                                    range:word.textRange];
                }
            }
        }
    } else if (query.length > 0) {
        // Text search
        NSString *text = [storage string];
        NSRange searchRange = NSMakeRange(0, text.length);
        NSStringCompareOptions options = NSCaseInsensitiveSearch;

        while (searchRange.location < text.length) {
            NSRange foundRange = [text rangeOfString:query options:options range:searchRange];
            if (foundRange.location == NSNotFound) break;

            [self.searchResultRanges addObject:[NSValue valueWithRange:foundRange]];
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4]
                            range:foundRange];

            searchRange.location = NSMaxRange(foundRange);
            searchRange.length = text.length - searchRange.location;
        }
    }

    self.suppressTextViewCallbacks = NO;

    if (self.searchResultRanges.count > 0) {
        self.currentSearchIndex = 0;
        [self scrollToCurrentSearchResult];
    }

    [self updateSearchResultsUI];
}

- (void)scrollToCurrentSearchResult {
    if (self.currentSearchIndex < 0 || self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) return;

    NSRange range = self.searchResultRanges[self.currentSearchIndex].rangeValue;

    // Highlight current result more prominently
    NSTextStorage *storage = self.textView.textStorage;
    self.suppressTextViewCallbacks = YES;

    // Reset all to standard highlight color
    for (NSValue *rv in self.searchResultRanges) {
        NSRange r = rv.rangeValue;
        if (r.location + r.length <= storage.length) {
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4]
                            range:r];
        }
    }

    // Highlight current with brighter color
    if (range.location + range.length <= storage.length) {
        [storage addAttribute:NSBackgroundColorAttributeName
                        value:[NSColor colorWithCalibratedRed:1.0 green:0.8 blue:0.2 alpha:0.7]
                        range:range];
    }

    self.suppressTextViewCallbacks = NO;

    // Scroll to visible
    [self.textView scrollRangeToVisible:range];

    [self updateSearchResultsUI];
}

- (void)updateSearchResultsUI {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger total = self.searchResultRanges.count;
        if (total > 0) {
            self.resultCountLabel.stringValue = [NSString stringWithFormat:@"%ld/%lu",
                (long)(self.currentSearchIndex + 1), (unsigned long)total];
            self.prevResultButton.enabled = YES;
            self.nextResultButton.enabled = YES;
            self.deleteResultsButton.enabled = YES;
        } else {
            self.resultCountLabel.stringValue = @"";
            self.prevResultButton.enabled = NO;
            self.nextResultButton.enabled = NO;
            self.deleteResultsButton.enabled = (self.currentSearchQuery.length > 0 ||
                                                ![self.currentFilter isEqualToString:@"all"]);
        }
    });
}

- (NSDictionary *)searchTranscript:(NSString *)query {
    [self ensurePersistedStateLoaded];

    if (!query || query.length == 0) {
        return @{@"error": @"Query cannot be empty"};
    }

    NSMutableArray *results = [NSMutableArray array];

    // Check for special keywords
    if ([[query lowercaseString] isEqualToString:@"pauses"] ||
        [[query lowercaseString] isEqualToString:@"silences"]) {
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [results addObject:@{
                @"type": @"silence",
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex)
            }];
        }
        return @{@"query": query, @"resultCount": @(results.count), @"results": results};
    }

    // Text search through words
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if ([word.text rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [results addObject:@{
                    @"type": @"word",
                    @"index": @(word.wordIndex),
                    @"text": word.text,
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
    }

    // Also update the UI search
    dispatch_async(dispatch_get_main_queue(), ^{
        self.searchField.stringValue = query;
        self.currentSearchQuery = query;
        [self performSearchHighlighting];
    });

    return @{@"query": query, @"resultCount": @(results.count), @"results": results};
}

#pragma mark - Speech Recognition Authorization

- (void)requestSpeechAuthorizationWithCompletion:(void(^)(BOOL authorized))completion {
    if (!SFSpeechRecognizerClass) {
        SpliceKit_log(@"[Transcript] Speech framework not loaded");
        completion(NO);
        return;
    }

    // Check current authorization status
    // SFSpeechRecognizerAuthorizationStatus: 0=notDetermined, 1=denied, 2=restricted, 3=authorized
    SEL statusSel = NSSelectorFromString(@"authorizationStatus");
    NSInteger status = ((NSInteger (*)(Class, SEL))objc_msgSend)(SFSpeechRecognizerClass, statusSel);
    SpliceKit_log(@"[Transcript] Speech authorization status: %ld", (long)status);

    if (status == 3) { // authorized
        completion(YES);
        return;
    }

    if (status == 0) { // notDetermined — request it, which should trigger the system dialog
        SpliceKit_log(@"[Transcript] Requesting speech recognition authorization...");
        SEL reqSel = NSSelectorFromString(@"requestAuthorization:");
        ((void (*)(Class, SEL, id))objc_msgSend)(SFSpeechRecognizerClass, reqSel,
            ^(NSInteger newStatus) {
                SpliceKit_log(@"[Transcript] Authorization callback: %ld", (long)newStatus);
                // Always proceed — FCP's process can't show the permission dialog (no
                // NSSpeechRecognitionUsageDescription), so authorization will typically
                // return denied. On-device recognition often works regardless.
                completion(YES);
            });
        return;
    }

    // denied or restricted — still try, on-device recognition may work without full authorization
    SpliceKit_log(@"[Transcript] Speech auth status %ld, attempting anyway (on-device may work)", (long)status);
    completion(YES);
}

#pragma mark - Transcribe Timeline
//
// Main entry point for transcription. Walks the primary storyline plus any
// anchored (connected) clips, extracts the source media URL, and feeds it to
// the selected engine. All clips are processed in a single batch so the model
// only loads once.
//

- (void)transcribeTimeline {
    SpliceKit_log(@"[Transcript] Starting timeline transcription");

    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Analyzing timeline..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (self.engine == SpliceKitTranscriptEngineFCPNative || self.engine == SpliceKitTranscriptEngineParakeet) {
            // FCP Native and Parakeet don't need Apple speech authorization
            [self performTimelineTranscription];
        } else {
            [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
                if (!authorized) {
                    // Framework not loaded vs. permission denied are different problems
                    Class srClass = objc_getClass("SFSpeechRecognizer");
                    if (!srClass) {
                        [self setErrorState:@"Apple Speech framework not available. "
                                            "Use Parakeet or FCP Native engine instead."];
                    } else {
                        [self setErrorState:@"Apple Speech not authorized. "
                                            "Use Parakeet or FCP Native engine instead."];
                    }
                    return;
                }
                [self performTimelineTranscription];
            }];
        }
    });
}

// Walks the spine (primary storyline) and also pulls in anchoredItems from each
// spine item so connected clips on higher/lower lanes are transcribable.
// Primary storyline timing still advances sequentially, but connected clips use
// absolute positions via effectiveRangeOfObject: so they do not perturb spine time.
- (void)collectClipsFrom:(NSArray *)items
            primaryObject:(id)primaryObject
               atTimeline:(double *)timelinePos
                     into:(NSMutableArray *)clipInfos {
    for (id item in items) {
        NSString *className = NSStringFromClass([item class]);
        double itemTimelineStart = *timelinePos;

        double clipDuration = 0;
        if ([item respondsToSelector:@selector(duration)]) {
            SpliceKitTranscript_CMTime d = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
            clipDuration = CMTimeToSeconds(d);
        }

        BOOL isMedia = [className containsString:@"MediaComponent"];
        BOOL isCollection = [className containsString:@"Collection"] || [className containsString:@"AnchoredClip"];
        BOOL isTransition = [className containsString:@"Transition"];

        if (isMedia && clipDuration > 0) {
            [self addTimelineObject:item
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];

        } else if (isCollection && clipDuration > 0) {
            [self addTimelineObject:item
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];
        }

        for (id anchoredItem in [self anchoredItemsForTimelineItem:item]) {
            [self addTimelineObject:anchoredItem
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];
        }

        if (!isTransition) {
            *timelinePos += clipDuration;
        }
    }
}

- (NSArray *)anchoredItemsForTimelineItem:(id)item {
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    if (![item respondsToSelector:anchoredSel]) return @[];

    id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
    if ([anchoredRaw isKindOfClass:[NSArray class]]) return anchoredRaw;
    if ([anchoredRaw isKindOfClass:[NSSet class]]) return [(NSSet *)anchoredRaw allObjects];
    return @[];
}

- (BOOL)effectiveRangeForTimelineObject:(id)item
                          primaryObject:(id)primaryObject
                                  start:(double *)startOut
                               duration:(double *)durationOut {
    if (startOut) *startOut = 0;
    if (durationOut) *durationOut = 0;
    if (!item || !primaryObject) return NO;

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObject respondsToSelector:erSel]) return NO;

    @try {
        SpliceKitTranscript_CMTimeRange range =
            ((SpliceKitTranscript_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObject, erSel, item);
        double start = CMTimeToSeconds(range.start);
        double duration = CMTimeToSeconds(range.duration);
        if (duration <= 0) return NO;
        if (startOut) *startOut = start;
        if (durationOut) *durationOut = duration;
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (double)anchoredOffsetForTimelineObject:(id)item {
    SEL offsetSel = NSSelectorFromString(@"anchoredOffset");
    if (![item respondsToSelector:offsetSel]) return -1;

    @try {
        SpliceKitTranscript_CMTime offset =
            ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, offsetSel);
        return CMTimeToSeconds(offset);
    } @catch (__unused NSException *e) {
        return -1;
    }
}

- (void)addTimelineObject:(id)item
          defaultTimeline:(double)defaultTimelinePos
             primaryObject:(id)primaryObject
                      into:(NSMutableArray *)clipInfos {
    if (!item) return;

    NSString *className = NSStringFromClass([item class]) ?: @"";
    BOOL isMedia = [className containsString:@"MediaComponent"];
    BOOL isCollection = [className containsString:@"Collection"];
    // FFAnchoredClip is an FFAnchoredMediaRef (has media/clipRef directly) — not a
    // container. Treat it as a media clip, not a collection to dig into.
    BOOL isMediaRef = [className containsString:@"AnchoredClip"] || [className containsString:@"MediaRef"];
    if (!isMedia && !isCollection && !isMediaRef) return;

    double clipDuration = 0;
    if ([item respondsToSelector:@selector(duration)]) {
        SpliceKitTranscript_CMTime d = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
        clipDuration = CMTimeToSeconds(d);
    }
    if (clipDuration <= 0) return;

    double timelineStart = defaultTimelinePos;
    double effectiveDuration = clipDuration;
    if (![self effectiveRangeForTimelineObject:item
                                  primaryObject:primaryObject
                                          start:&timelineStart
                                       duration:&effectiveDuration]) {
        double anchoredOffset = [self anchoredOffsetForTimelineObject:item];
        if (anchoredOffset >= 0) timelineStart = anchoredOffset;
    }

    if (isMedia || isMediaRef) {
        [self addMediaClip:item
              timelineObject:item
                   duration:effectiveDuration
                 atTimeline:timelineStart
                       into:clipInfos];
        return;
    }

    SpliceKit_log(@"[Transcript] Collection: %@ (%.2fs) at %.2fs", className, effectiveDuration, timelineStart);

    id innerMedia = [self findFirstMediaInContainer:item];
    if (!innerMedia) return;

    double collTrimStart = 0;
    SEL crSel = NSSelectorFromString(@"clippedRange");
    if ([item respondsToSelector:crSel]) {
        NSMethodSignature *sig = [item methodSignatureForSelector:crSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:item];
            [inv setSelector:crSel];
            [inv invoke];
            [inv getReturnValue:&range];
            collTrimStart = CMTimeToSeconds(range.start);
            SpliceKit_log(@"[Transcript]   collection clippedRange: start=%.2fs dur=%.2fs",
                          collTrimStart, CMTimeToSeconds(range.duration));
        }
    }

    [self addMediaClip:innerMedia
          timelineObject:item
               duration:effectiveDuration
              trimStart:collTrimStart
             atTimeline:timelineStart
                   into:clipInfos];
}

- (id)findFirstMediaInContainer:(id)container {
    id subItems = nil;
    if ([container respondsToSelector:@selector(containedItems)]) {
        subItems = ((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems));
    }
    if ((!subItems || ![subItems isKindOfClass:[NSArray class]] || [(NSArray *)subItems count] == 0) &&
        [container respondsToSelector:@selector(primaryObject)]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(container, @selector(primaryObject));
        if (primary && [primary respondsToSelector:@selector(containedItems)]) {
            subItems = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
        }
    }
    if (!subItems || ![subItems isKindOfClass:[NSArray class]]) return nil;

    for (id sub in (NSArray *)subItems) {
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls containsString:@"MediaComponent"]) return sub;
        if ([cls containsString:@"Collection"] || [cls containsString:@"AnchoredClip"]) {
            id found = [self findFirstMediaInContainer:sub];
            if (found) return found;
        }
    }
    return nil;
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip timelineObject:clip duration:clipDuration atTimeline:timelinePos into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    // The clip's in-point in source-media timecode space. Use clippedRange.start
    // (the trimmed/visible range), NOT unclippedRange.start (the full-media origin,
    // which is also captured separately as mediaOrigin). Words are filtered to the
    // window [trimStart - mediaOrigin, +duration] of the file, so trimStart must
    // reflect where the visible portion begins. In FCP 11, bladed spine clips arrive
    // as plain FFAnchoredMediaComponents (not collections); reading unclippedRange.start
    // here made trimStart == mediaOrigin, collapsing every clip to source offset 0
    // — so the whole timeline transcribed as the uncut start of the first clip.
    double trimStart = 0;
    SEL clippedSel = NSSelectorFromString(@"clippedRange");
    SEL unclippedSel = NSSelectorFromString(@"unclippedRange");
    SEL rangeSel = [clip respondsToSelector:clippedSel] ? clippedSel
                 : ([clip respondsToSelector:unclippedSel] ? unclippedSel : NULL);
    if (rangeSel) {
        NSMethodSignature *sig = [clip methodSignatureForSelector:rangeSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:clip];
            [inv setSelector:rangeSel];
            [inv invoke];
            [inv getReturnValue:&range];
            trimStart = CMTimeToSeconds(range.start);
        }
    }
    [self addMediaClip:clip
          timelineObject:timelineObject
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration trimStart:(double)trimStart
          atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip
          timelineObject:clip
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration trimStart:(double)trimStart
          atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"timelineStart"] = @(timelinePos);
    info[@"duration"] = @(clipDuration);
    info[@"handle"] = SpliceKit_storeHandle(clip);
    info[@"className"] = NSStringFromClass([clip class]);
    info[@"trimStart"] = @(trimStart);
    if (timelineObject) info[@"timelineObject"] = timelineObject;
    if (clip) info[@"mediaObject"] = clip;

    // Get the media's timecode origin (unclippedRange.start) for coordinate conversion.
    // FCP stores times in the source media's timecode space, but external ASR tools
    // like Parakeet return file-relative timestamps starting from 0.
    //
    // CRITICAL: read the origin from the SAME object whose clippedRange produced
    // trimStart — that is `timelineObject`, not `clip`. For a plain media component
    // the two are identical. But for a synchronized-clip collection, `clip` is the
    // INNER media component (unclippedRange in the source file's embedded time-of-day
    // timecode space, e.g. ~50,348s for DJI footage), while trimStart came from the
    // COLLECTION's clippedRange (zero-based internal timeline, e.g. 25.9s). Mixing the
    // two spaces produces a large negative offset that gets clamped to 0, collapsing
    // every bladed sync-clip piece to source offset 0 — transcribing the uncut start
    // of the file instead of each clip's real range.
    id originObject = timelineObject ?: clip;
    double mediaOrigin = 0;
    SEL ucSel = NSSelectorFromString(@"unclippedRange");
    if ([originObject respondsToSelector:ucSel]) {
        NSMethodSignature *sig = [originObject methodSignatureForSelector:ucSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:originObject];
            [inv setSelector:ucSel];
            [inv invoke];
            [inv getReturnValue:&range];
            mediaOrigin = CMTimeToSeconds(range.start);
        }
    }
    info[@"mediaOrigin"] = @(mediaOrigin);

    if ([clip respondsToSelector:@selector(displayName)]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
        info[@"name"] = name ?: @"Untitled";
    }

    NSURL *mediaURL = [self getMediaURLForClip:clip];
    if (mediaURL) {
        info[@"mediaURL"] = mediaURL;
    }

    SpliceKit_log(@"[Transcript] Clip at %.2fs (dur=%.2fs, trim=%.2fs, mediaOrigin=%.2fs): %@ -> %@",
                  timelinePos, clipDuration, trimStart, mediaOrigin, info[@"name"],
                  mediaURL ? [mediaURL path] : @"(no URL)");

    [clipInfos addObject:info];
}

- (NSArray *)collectClipInfosForSequence:(id)sequence primaryObject:(id)primaryObject errorMessage:(NSString **)errorMessageOut {
    if (errorMessageOut) *errorMessageOut = nil;
    if (!sequence) {
        if (errorMessageOut) *errorMessageOut = @"No sequence in timeline.";
        return nil;
    }
    if (!primaryObject) {
        if (errorMessageOut) *errorMessageOut = @"No primary object in sequence.";
        return nil;
    }

    id items = nil;
    if ([primaryObject respondsToSelector:@selector(containedItems)]) {
        items = ((id (*)(id, SEL))objc_msgSend)(primaryObject, @selector(containedItems));
    }
    if (!items || ![items isKindOfClass:[NSArray class]]) {
        if (errorMessageOut) *errorMessageOut = @"No items on timeline.";
        return nil;
    }

    NSMutableArray *clipInfos = [NSMutableArray array];
    double timelinePos = 0;
    [self collectClipsFrom:(NSArray *)items primaryObject:primaryObject atTimeline:&timelinePos into:clipInfos];
    return [clipInfos copy];
}

- (void)performTimelineTranscription {
    if (self.engine == SpliceKitTranscriptEngineFCPNative) {
        [self performFCPNativeTranscription];
    } else if (self.engine == SpliceKitTranscriptEngineParakeet) {
        [self performParakeetTranscription];
    } else {
        [self performAppleSpeechTranscription];
    }
}

- (id)transcriptAssetCandidateForClipInfo:(NSDictionary *)clipInfo assetsSelector:(SEL)assetsSel {
    id candidate = clipInfo[@"timelineObject"] ?: clipInfo[@"mediaObject"];
    if (![candidate respondsToSelector:assetsSel]) {
        candidate = clipInfo[@"mediaObject"];
    }
    return [candidate respondsToSelector:assetsSel] ? candidate : nil;
}

- (NSString *)mediaPathForTranscriptAsset:(id)asset {
    if (!asset) return nil;

    NSArray<NSString *> *pathsToTry = @[
        @"resolvedURL",
        @"originalMediaURL",
        @"URL",
        @"assetMediaReference.resolvedURL",
        @"media.originalMediaURL",
        @"originalMediaRep.URL",
    ];

    for (NSString *keyPath in pathsToTry) {
        @try {
            id value = [asset valueForKeyPath:keyPath];
            if ([value isKindOfClass:[NSURL class]]) {
                return [(NSURL *)value path];
            }
        } @catch (__unused NSException *e) {
        }
    }

    return nil;
}

#pragma mark - FCP Native Transcription (AASpeechAnalyzer via FFTranscriptionCoordinator)

- (void)performFCPNativeTranscription {
    SpliceKit_log(@"[Transcript] Using FCP Native engine (FFTranscriptionCoordinator)");
    NSDate *diagStartTime = [NSDate date];

    // Gather assets from timeline clips on the main thread.
    // FCP's own startBackgroundTranscriptionForClips: iterates clips and calls
    // [clip assets] (an NSSet of FFAsset) then unions them all together.
    // We replicate that exact pattern here.
    __block NSArray *assetArray = nil;
    __block NSMapTable *clipInfosByAsset = nil;
    __block NSDictionary<NSString *, NSArray<NSDictionary *> *> *clipInfosByPath = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                [self setErrorState:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            NSArray *clipInfos = [self collectClipInfosForSequence:sequence
                                                      primaryObject:primaryObj
                                                       errorMessage:&collectError];
            if (!clipInfos) {
                [self setErrorState:collectError ?: @"No items on timeline."];
                return;
            }
            SpliceKitTranscriptDiag_logClipInfos(clipInfos, @"FCP Native");
            SpliceKitTranscriptDiag_logFCPNativeState(clipInfos);

            // modalTranscriptsForClips expects objects that respond to `assets`
            // (like FFAnchoredObject subclasses). It internally calls [clip assets]
            // to get FFAsset objects. We pass the containedItems directly.
            // Also include the sequence itself as a fallback.
            NSMutableOrderedSet *clipObjects = [NSMutableOrderedSet orderedSet];
            SEL assetsSel = NSSelectorFromString(@"assets");
            clipInfosByAsset = [NSMapTable strongToStrongObjectsMapTable];
            NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *mutableClipInfosByPath = [NSMutableDictionary dictionary];

            // Track which FFAsset objects we've already seen so we don't send
            // the same source file to modalTranscriptsForClips twice (v1 + a1
            // components share the same FFAsset but are different objects).
            NSMutableSet *seenAssets = [NSMutableSet set];

            for (NSDictionary *clipInfo in clipInfos) {
                NSURL *mediaURL = clipInfo[@"mediaURL"];
                if (mediaURL.path.length > 0) {
                    NSMutableArray *clipsForPath = mutableClipInfosByPath[mediaURL.path];
                    if (!clipsForPath) {
                        clipsForPath = [NSMutableArray array];
                        mutableClipInfosByPath[mediaURL.path] = clipsForPath;
                    }
                    [clipsForPath addObject:clipInfo];
                }

                id candidate = [self transcriptAssetCandidateForClipInfo:clipInfo assetsSelector:assetsSel];
                if (candidate) {
                    id itemAssets = ((id (*)(id, SEL))objc_msgSend)(candidate, assetsSel);
                    if ([itemAssets isKindOfClass:[NSSet class]] && [(NSSet *)itemAssets count] > 0) {
                        // Check if we've already seen these assets (v1/a1 dedup)
                        BOOL allSeen = YES;
                        for (id asset in (NSSet *)itemAssets) {
                            if (![seenAssets containsObject:asset]) {
                                allSeen = NO;
                                break;
                            }
                        }
                        if (allSeen) {
                            SpliceKit_log(@"[Transcript] Dedup: skipping %@ (assets already covered)",
                                NSStringFromClass([candidate class]));
                            // Still add to path mapping for word lookup
                            continue;
                        }

                        [clipObjects addObject:candidate];
                        SpliceKit_log(@"[Transcript] Item %@ has %lu assets",
                            NSStringFromClass([candidate class]), (unsigned long)[(NSSet *)itemAssets count]);

                        // Map by FFAsset objects (what we expect as result keys)
                        for (id asset in (NSSet *)itemAssets) {
                            [seenAssets addObject:asset];
                            NSMutableArray *clipsForAsset = [clipInfosByAsset objectForKey:asset];
                            if (!clipsForAsset) {
                                clipsForAsset = [NSMutableArray array];
                                [clipInfosByAsset setObject:clipsForAsset forKey:asset];
                            }
                            [clipsForAsset addObject:clipInfo];
                        }

                        // Also map by candidate object itself — modalTranscriptsForClips
                        // may return the candidate (e.g. FFAnchoredCollection) as the key
                        // rather than the FFAsset, depending on FCP version.
                        NSMutableArray *clipsForCandidate = [clipInfosByAsset objectForKey:candidate];
                        if (!clipsForCandidate) {
                            clipsForCandidate = [NSMutableArray array];
                            [clipInfosByAsset setObject:clipsForCandidate forKey:candidate];
                        }
                        [clipsForCandidate addObject:clipInfo];
                    }
                }
            }

            // If no items had assets, try the sequence itself
            if (clipObjects.count == 0 && [sequence respondsToSelector:assetsSel]) {
                [clipObjects addObject:sequence];
                SpliceKit_log(@"[Transcript] Using sequence as clip source");
            }

            assetArray = [clipObjects array];
            clipInfosByPath = [mutableClipInfosByPath copy];
            SpliceKit_log(@"[Transcript] Collected %lu clip objects for transcription",
                          (unsigned long)assetArray.count);

        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!assetArray || assetArray.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No assets found on timeline. Try Apple Speech engine instead."];
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu assets for FCP native transcription", (unsigned long)assetArray.count);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing %lu asset(s) via FCP engine...",
            (unsigned long)assetArray.count]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
    });

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];

    // Call FFTranscriptionCoordinator.modalTranscriptsForClips:locale:
    // This must run off the main thread (the decompiled code asserts this)
    @try {
        Class coordClass = objc_getClass("FFTranscriptionCoordinator");
        if (!coordClass) {
            [self setErrorState:@"FFTranscriptionCoordinator not found. FCP Native engine unavailable."];
            return;
        }

        // Check if platform supports transcription
        BOOL supported = ((BOOL (*)(id, SEL))objc_msgSend)(coordClass,
            NSSelectorFromString(@"platformSupportsTranscription"));
        if (!supported) {
            [self setErrorState:@"Transcription not supported on this platform. Try Apple Speech engine."];
            return;
        }

        id coordinator = ((id (*)(id, SEL))objc_msgSend)(coordClass,
            NSSelectorFromString(@"sharedCoordinator"));
        if (!coordinator) {
            [self setErrorState:@"Could not get FFTranscriptionCoordinator. Try Apple Speech engine."];
            return;
        }

        // Get the system language or default to en-US
        NSString *locale = [[NSLocale currentLocale] languageCode] ?: @"en";
        NSString *localeID = [[NSLocale currentLocale] localeIdentifier] ?: @"en-US";

        SpliceKit_log(@"[Transcript] Calling modalTranscriptsForClips with %lu assets, locale=%@",
                      (unsigned long)assetArray.count, localeID);

        // modalTranscriptsForClips:locale: — synchronous, must be called off main thread
        // It internally calls [clip assets] on each item, so we pass the assets array
        SEL modalSel = NSSelectorFromString(@"modalTranscriptsForClips:locale:");
        id resultMap = ((id (*)(id, SEL, id, id))objc_msgSend)(coordinator, modalSel, assetArray, localeID);

        if (!resultMap) {
            [self setErrorState:@"FCP transcription returned no results. Try Apple Speech engine."];
            return;
        }

        SpliceKit_log(@"[Transcript] FCP transcription complete, processing results...");

        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateStatusUI:@"Processing transcript..."];
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = 0.5;
        });

        // Extract words from the FFTranscript objects in the result map
        // resultMap is an NSMapTable: FFAsset -> FFTranscript
        NSUInteger totalWords = 0;

        @try {
            // NSMapTable enumeration
            id keyEnumerator = ((id (*)(id, SEL))objc_msgSend)(resultMap,
                NSSelectorFromString(@"keyEnumerator"));

            id asset;
            while ((asset = ((id (*)(id, SEL))objc_msgSend)(keyEnumerator, @selector(nextObject)))) {
                id transcript = ((id (*)(id, SEL, id))objc_msgSend)(resultMap,
                    NSSelectorFromString(@"objectForKey:"), asset);
                if (!transcript) continue;

                NSArray<NSDictionary *> *matchingClipInfos = [clipInfosByAsset objectForKey:asset];

                // FCP may return clip objects (FFAnchoredCollection) as keys, not FFAsset.
                // Try resolving the clip's .assets and matching each one.
                if (matchingClipInfos.count == 0 && [asset respondsToSelector:NSSelectorFromString(@"assets")]) {
                    id innerAssets = ((id (*)(id, SEL))objc_msgSend)(asset, NSSelectorFromString(@"assets"));
                    if ([innerAssets isKindOfClass:[NSSet class]]) {
                        for (id innerAsset in (NSSet *)innerAssets) {
                            matchingClipInfos = [clipInfosByAsset objectForKey:innerAsset];
                            if (matchingClipInfos.count > 0) break;
                        }
                    }
                }

                // Fallback: match by media file path
                if (matchingClipInfos.count == 0) {
                    NSString *assetPath = [self mediaPathForTranscriptAsset:asset];
                    if (assetPath.length > 0) {
                        matchingClipInfos = clipInfosByPath[assetPath];
                    }
                }
                if (matchingClipInfos.count == 0) {
                    SpliceKit_log(@"[Transcript] No clip mapping found for FCP transcript asset %@ — "
                                  "tried direct lookup, .assets lookup, and media path fallback",
                                  NSStringFromClass([asset class]));
                    continue;
                }

                // Get phrases from transcript
                id phrases = ((id (*)(id, SEL))objc_msgSend)(transcript,
                    NSSelectorFromString(@"phrases"));
                if (!phrases || ![phrases isKindOfClass:[NSArray class]]) continue;

                NSMutableArray<NSDictionary *> *assetWords = [NSMutableArray array];

                for (id phrase in (NSArray *)phrases) {
                    // Get words from phrase
                    id phraseWords = ((id (*)(id, SEL))objc_msgSend)(phrase,
                        NSSelectorFromString(@"words"));
                    if (!phraseWords || ![phraseWords isKindOfClass:[NSArray class]]) continue;

                    for (id fcpWord in (NSArray *)phraseWords) {
                        NSString *text = ((id (*)(id, SEL))objc_msgSend)(fcpWord,
                            NSSelectorFromString(@"text"));
                        if (!text || text.length == 0) continue;

                        // Get timeRange (CMTimeRange struct)
                        SEL trSel = NSSelectorFromString(@"timeRange");
                        NSMethodSignature *sig = [fcpWord methodSignatureForSelector:trSel];
                        if (!sig || [sig methodReturnLength] != sizeof(SpliceKitTranscript_CMTimeRange)) continue;

                        SpliceKitTranscript_CMTimeRange timeRange;
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:fcpWord];
                        [inv setSelector:trSel];
                        [inv invoke];
                        [inv getReturnValue:&timeRange];

                        double startTime = CMTimeToSeconds(timeRange.start);
                        double duration = CMTimeToSeconds(timeRange.duration);

                        if (duration <= 0) continue;
                        [assetWords addObject:@{
                            @"text": text,
                            @"startTime": @(startTime),
                            @"duration": @(duration),
                        }];
                    }
                }

                for (NSDictionary *clipInfo in matchingClipInfos) {
                    double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
                    double trimStart = [clipInfo[@"trimStart"] doubleValue];
                    double clipDuration = [clipInfo[@"duration"] doubleValue];
                    NSString *clipHandle = clipInfo[@"handle"];
                    NSURL *mediaURL = clipInfo[@"mediaURL"];
                    NSString *sourcePath = mediaURL.path ?: [self mediaPathForTranscriptAsset:asset];

                    for (NSDictionary *assetWord in assetWords) {
                        double startTime = [assetWord[@"startTime"] doubleValue];
                        double duration = [assetWord[@"duration"] doubleValue];
                        if (startTime < trimStart || startTime >= trimStart + clipDuration) {
                            continue;
                        }

                        double timelineDuration = MIN(duration, (trimStart + clipDuration) - startTime);
                        if (timelineDuration <= 0) continue;

                        SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                        word.text = assetWord[@"text"] ?: @"";
                        word.startTime = timelineStart + (startTime - trimStart);
                        word.duration = timelineDuration;
                        word.confidence = 1.0; // FCP native doesn't provide per-word confidence
                        word.clipHandle = clipHandle;
                        word.clipTimelineStart = timelineStart;
                        word.sourceMediaOffset = trimStart;
                        word.sourceMediaTime = startTime; // FCP native times are source-relative
                        word.sourceMediaPath = sourcePath;
                        word.speaker = @"Unknown";

                        @synchronized (self.mutableWords) {
                            [self.mutableWords addObject:word];
                        }
                        totalWords++;
                    }
                }
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Exception extracting results: %@", e.reason);
        }

        SpliceKit_log(@"[Transcript] Extracted %lu words from FCP native transcription", (unsigned long)totalWords);

        // Finalize on main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (self.mutableWords) {
                [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                    if (a.startTime < b.startTime) return NSOrderedAscending;
                    if (a.startTime > b.startTime) return NSOrderedDescending;
                    return NSOrderedSame;
                }];

                for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                    self.mutableWords[i].wordIndex = i;
                }
            }

            [self detectSilences];
            [self assignSpeakers];

            self.status = SpliceKitTranscriptStatusReady;
            [self rebuildTextView];
            [self startPlayheadTimer];

            self.spinner.hidden = YES;
            [self.spinner stopAnimation:nil];
            self.progressBar.hidden = YES;
            self.refreshButton.enabled = YES;
            self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

            NSUInteger silenceCount = self.mutableSilences.count;
            [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (FCP Native)",
                (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];

            SpliceKit_log(@"[Transcript] FCP Native complete: %lu words, %lu silences",
                          (unsigned long)self.mutableWords.count, (unsigned long)silenceCount);
            SpliceKitTranscriptDiag_logSummary(@"FCP Native",
                -[diagStartTime timeIntervalSinceNow],
                self.mutableWords.count, silenceCount, 0,
                self.errorMessage);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
        });

    } @catch (NSException *e) {
        [self setErrorState:[NSString stringWithFormat:@"FCP Native error: %@. Try Apple Speech engine.", e.reason]];
    }
}

#pragma mark - Apple Speech Transcription (SFSpeechRecognizer fallback)

- (void)performAppleSpeechTranscription {
    SpliceKit_log(@"[Transcript] Using Apple Speech engine (SFSpeechRecognizer)");
    SpliceKitTranscript_loadSpeechFramework();
    NSDate *diagStartTime = [NSDate date];
    SpliceKitTranscriptDiag_logAppleSpeechState();

    __block NSArray *clips = nil;
    __block double totalDuration = 0;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                [self setErrorState:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            clips = [self collectClipInfosForSequence:sequence
                                         primaryObject:primaryObj
                                          errorMessage:&collectError];
            if (!clips) {
                [self setErrorState:collectError ?: @"No items on timeline."];
                return;
            }

            for (NSDictionary *clipInfo in clips) {
                double clipEnd = [clipInfo[@"timelineStart"] doubleValue] + [clipInfo[@"duration"] doubleValue];
                if (clipEnd > totalDuration) totalDuration = clipEnd;
            }

        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!clips || clips.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No media clips found on timeline."];
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu clips, total duration: %.2fs", (unsigned long)clips.count, totalDuration);
    SpliceKitTranscriptDiag_logClipInfos(clips, @"Apple Speech");

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];
    self.completedTranscriptions = 0;
    self.totalTranscriptions = 0;

    NSMutableArray *transcribableClips = [NSMutableArray array];
    for (NSDictionary *clipInfo in clips) {
        if (clipInfo[@"mediaURL"]) {
            [transcribableClips addObject:clipInfo];
        }
    }

    if (transcribableClips.count == 0) {
        [self setErrorState:@"Could not find source media files for any clips. Try providing a file path directly."];
        return;
    }

    self.totalTranscriptions = transcribableClips.count;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing clip 1/%lu...",
            (unsigned long)self.totalTranscriptions]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = NO;
        self.progressBar.doubleValue = 0;
    });

    [self transcribeClipsSequentially:transcribableClips index:0 completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (self.mutableWords) {
                [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                    if (a.startTime < b.startTime) return NSOrderedAscending;
                    if (a.startTime > b.startTime) return NSOrderedDescending;
                    return NSOrderedSame;
                }];

                for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                    self.mutableWords[i].wordIndex = i;
                }
            }

            // Detect silences and assign speakers
            [self detectSilences];
            [self assignSpeakers];

            self.status = SpliceKitTranscriptStatusReady;
            [self rebuildTextView];
            [self startPlayheadTimer];

            self.spinner.hidden = YES;
            [self.spinner stopAnimation:nil];
            self.progressBar.hidden = YES;
            self.refreshButton.enabled = YES;
            self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

            NSUInteger silenceCount = self.mutableSilences.count;
            [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
                (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];

            SpliceKit_log(@"[Transcript] Complete: %lu words, %lu silences",
                          (unsigned long)self.mutableWords.count, (unsigned long)silenceCount);
            SpliceKitTranscriptDiag_logSummary(@"Apple Speech",
                -[diagStartTime timeIntervalSinceNow],
                self.mutableWords.count, silenceCount, transcribableClips.count,
                self.errorMessage);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
        });
    }];
}

- (void)transcribeClipsSequentially:(NSArray *)clips index:(NSUInteger)idx completion:(void(^)(void))completion {
    if (idx >= clips.count) {
        completion();
        return;
    }

    NSDictionary *clipInfo = clips[idx];
    NSURL *mediaURL = clipInfo[@"mediaURL"];
    double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
    double trimStart = [clipInfo[@"trimStart"] doubleValue];
    double mediaOrigin = [clipInfo[@"mediaOrigin"] doubleValue];
    double clipDuration = [clipInfo[@"duration"] doubleValue];
    NSString *clipHandle = clipInfo[@"handle"];

    // Convert trimStart from FCP timecode space to file-relative for Apple Speech
    double fileRelativeTrimStart = trimStart - mediaOrigin;

    [self transcribeAudioFile:mediaURL
                timelineStart:timelineStart
                    trimStart:fileRelativeTrimStart
                 trimDuration:clipDuration
                   clipHandle:clipHandle
                   completion:^(NSArray<SpliceKitTranscriptWord *> *words, NSError *error) {
        if (error) {
            SpliceKit_log(@"[Transcript] Transcription error for %@: %@", mediaURL.lastPathComponent, error);
            // Surface permission errors — FCP's process can't get speech authorization
            // since it has no NSSpeechRecognitionUsageDescription in its Info.plist
            NSString *errDesc = error.localizedDescription ?: @"";
            if ([errDesc containsString:@"permission"] || [errDesc containsString:@"denied"] ||
                [errDesc containsString:@"not authorized"] || error.code == 4 /* kAFAssistantErrorDomain denied */) {
                [self setErrorState:@"Apple Speech denied — FCP can't request speech permission. "
                                    "Use Parakeet or FCP Native engine instead."];
                return;
            }
        } else {
            // Apple Speech returns file-relative timestamps, but sourceMediaTime and
            // sourceMediaOffset must be in FCP's timecode coordinate space for
            // resyncTimestampsFromTimeline to match words back to clips after edits.
            if (mediaOrigin != 0) {
                for (SpliceKitTranscriptWord *word in words) {
                    word.sourceMediaTime += mediaOrigin;
                    word.sourceMediaOffset = trimStart; // original FCP trimStart
                }
            }
            @synchronized (self.mutableWords) {
                [self.mutableWords addObjectsFromArray:words];
            }
            SpliceKit_log(@"[Transcript] Transcribed %lu words from %@",
                          (unsigned long)words.count, mediaURL.lastPathComponent);
        }
        self.completedTranscriptions++;

        dispatch_async(dispatch_get_main_queue(), ^{
            double progress = (double)self.completedTranscriptions / MAX(self.totalTranscriptions, 1);
            self.progressBar.doubleValue = progress;

            if (self.completedTranscriptions < self.totalTranscriptions) {
                [self updateStatusUI:[NSString stringWithFormat:@"Transcribing clip %lu/%lu (%lu words so far)...",
                    (unsigned long)(self.completedTranscriptions + 1),
                    (unsigned long)self.totalTranscriptions,
                    (unsigned long)self.mutableWords.count]];
            } else {
                [self updateStatusUI:[NSString stringWithFormat:@"Processing %lu words...",
                    (unsigned long)self.mutableWords.count]];
            }
        });

        [self transcribeClipsSequentially:clips index:idx + 1 completion:completion];
    }];
}

#pragma mark - Parakeet Transcription (NVIDIA Parakeet TDT via CLI tool)

- (NSString *)parakeetTranscriberPath {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1. Inside the FCP framework bundle (deployed by patcher)
    NSString *buildDir = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"Contents/Frameworks/SpliceKit.framework/Versions/A/Resources"];
    NSString *builtPath = [buildDir stringByAppendingPathComponent:@"parakeet-transcriber"];
    if ([fm fileExistsAtPath:builtPath]) {
        SpliceKit_log(@"[Transcript] Found parakeet-transcriber in framework bundle");
        return builtPath;
    }

    // 2. Standard tool locations (portable — no user-specific paths)
    NSString *home = NSHomeDirectory();
    NSArray *searchPaths = @[
        [home stringByAppendingPathComponent:@"Applications/SpliceKit/tools/parakeet-transcriber"],
        [home stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/tools/parakeet-transcriber"],
        [home stringByAppendingPathComponent:@"Library/Caches/SpliceKit/tools/parakeet-transcriber/.build/release/parakeet-transcriber"],
    ];
    SpliceKit_log(@"[Transcript] Searching for parakeet-transcriber binary...");
    for (NSString *path in searchPaths) {
        BOOL exists = [fm fileExistsAtPath:path];
        SpliceKit_log(@"[Transcript]   %@ %@", exists ? @"FOUND" : @"not found:", path);
        if (exists) return path;
    }

    SpliceKit_log(@"[Transcript] parakeet-transcriber not found in any search path");
    return nil;
}

- (NSString *)findParakeetTranscriberProjectDir {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();
    NSArray *candidates = @[
        [home stringByAppendingPathComponent:@"Library/Caches/SpliceKit/tools/parakeet-transcriber"],
        [home stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/tools/parakeet-transcriber"],
    ];
    SpliceKit_log(@"[Transcript] Searching for Parakeet source project (Package.swift)...");
    for (NSString *path in candidates) {
        BOOL exists = [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"Package.swift"]];
        SpliceKit_log(@"[Transcript]   %@ %@", exists ? @"FOUND" : @"not found:", path);
        if (exists) return path;
    }
    SpliceKit_log(@"[Transcript] No Parakeet source project found — cannot build from source");
    return nil;
}

- (BOOL)buildParakeetTranscriberWithStatus:(void(^)(NSString *status))statusUpdate {
    NSString *projectDir = [self findParakeetTranscriberProjectDir];
    if (!projectDir) {
        SpliceKit_log(@"[Transcript] Parakeet transcriber project not found in any known location");
        return NO;
    }

    statusUpdate(@"Building Parakeet transcriber (first time only)...");
    SpliceKit_log(@"[Transcript] Building Parakeet transcriber...");

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/usr/bin/swift";
    task.arguments = @[@"build", @"-c", @"release"];
    task.currentDirectoryPath = projectDir;

    NSPipe *outputPipe = [NSPipe pipe];
    task.standardOutput = outputPipe;
    task.standardError = outputPipe;

    @try {
        [task launch];
        [task waitUntilExit];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Failed to launch swift build: %@", e.reason);
        return NO;
    }

    NSData *outputData = [outputPipe.fileHandleForReading readDataToEndOfFile];
    NSString *output = [[NSString alloc] initWithData:outputData encoding:NSUTF8StringEncoding];

    if (task.terminationStatus != 0) {
        SpliceKit_log(@"[Transcript] Parakeet build failed (exit code %d)", task.terminationStatus);
        // Log last 500 chars of build output for diagnostics
        NSString *tail = output.length > 500 ? [output substringFromIndex:output.length - 500] : output;
        SpliceKit_log(@"[Transcript] Build output (last 500 chars): %@", tail);

        // Check for specific build failures
        if ([output containsString:@"xcrun: error"] || [output containsString:@"xcode-select"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Xcode Command Line Tools not installed");
        } else if ([output containsString:@"no such module"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Swift package dependency resolution failed — check network");
        } else if ([output containsString:@"No space left"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Disk full during build");
        } else if ([output containsString:@"Cannot find"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Source files may be corrupted — re-run patcher");
        }
        return NO;
    }

    SpliceKit_log(@"[Transcript] Parakeet transcriber built successfully");
    return YES;
}

- (void)performParakeetTranscription {
    SpliceKit_log(@"[Transcript] ────────────────────────────────────────");
    SpliceKit_log(@"[Transcript] Starting Parakeet transcription (FluidAudio on-device)");
    SpliceKit_log(@"[Transcript] Model: Parakeet %@, Speakers: %@",
        self.parakeetModelVersion ?: @"v3",
        self.speakerDetectionEnabled ? @"ON" : @"OFF");

    // Diagnostic: system info and environment
    NSDate *diagStartTime = [NSDate date];
    SpliceKitTranscriptDiag_logSystemInfo();

    // Check / build the CLI tool
    NSString *binaryPath = [self parakeetTranscriberPath];
    if (!binaryPath) {
        SpliceKit_log(@"[Transcript] Pre-built binary not found, attempting to build from source...");
        __block BOOL buildOK = NO;
        buildOK = [self buildParakeetTranscriberWithStatus:^(NSString *status) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateStatusUI:status];
                self.progressBar.indeterminate = YES;
            });
        }];
        if (!buildOK) {
            NSString *xcodeCheck = @"";
            NSTask *xcTask = [[NSTask alloc] init];
            xcTask.launchPath = @"/usr/bin/xcode-select";
            xcTask.arguments = @[@"-p"];
            NSPipe *xcPipe = [NSPipe pipe];
            xcTask.standardOutput = xcPipe;
            xcTask.standardError = xcPipe;
            @try {
                [xcTask launch];
                [xcTask waitUntilExit];
                if (xcTask.terminationStatus != 0) {
                    xcodeCheck = @"\n\nXcode Command Line Tools are NOT installed.\nRun this in Terminal: xcode-select --install";
                }
            } @catch (NSException *e) {}

            NSString *home = NSHomeDirectory();
            NSString *msg = [NSString stringWithFormat:
                @"Parakeet transcriber not found.\n\n"
                @"To fix this, either:\n"
                @"  1. Re-run the SpliceKit patcher app\n"
                @"  2. Or copy the binary manually to:\n"
                @"     %@/Applications/SpliceKit/tools/parakeet-transcriber\n\n"
                @"You can also switch to \"Apple Speech\" engine in the dropdown above.%@",
                home, xcodeCheck];
            [self setErrorState:msg];
            SpliceKit_log(@"[Transcript] ERROR: Parakeet transcriber not found and could not be built.");
            SpliceKit_log(@"[Transcript] FIX: Re-run SpliceKit patcher, or copy binary to ~/Applications/SpliceKit/tools/");
            return;
        }
        binaryPath = [self parakeetTranscriberPath];
        if (!binaryPath) {
            [self setErrorState:@"Parakeet transcriber binary not found after build. Try switching to Apple Speech engine."];
            return;
        }
    }

    SpliceKit_log(@"[Transcript] Using parakeet-transcriber at: %@", binaryPath);
    SpliceKitTranscriptDiag_logBinaryInfo(binaryPath);

    // Verify the binary is executable
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:binaryPath]) {
        SpliceKit_log(@"[Transcript] ERROR: parakeet-transcriber exists but is not executable");
        [self setErrorState:@"Parakeet binary is not executable. Try: chmod +x ~/Applications/SpliceKit/tools/parakeet-transcriber"];
        return;
    }

    // Collect clips from timeline (reuse existing logic)
    __block NSArray *clips = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                [self setErrorState:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { [self setErrorState:@"No sequence in timeline."]; return; }

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            clips = [self collectClipInfosForSequence:sequence
                                         primaryObject:primaryObj
                                          errorMessage:&collectError];
            if (!clips) {
                [self setErrorState:collectError ?: @"No items on timeline."];
                return;
            }
        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!clips || clips.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No media clips found on timeline. Make sure you have a project open with clips."];
            SpliceKit_log(@"[Transcript] No clips found. Is a project/timeline open?");
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu items on timeline", (unsigned long)clips.count);
    SpliceKitTranscriptDiag_logClipInfos(clips, @"Parakeet");

    // Filter to clips with media URLs
    static NSSet<NSString *> *imageExtensions;
    if (!imageExtensions) {
        imageExtensions = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"heic", @"heif",
            @"gif", @"tiff", @"tif", @"bmp", @"webp", nil];
    }
    NSMutableArray *transcribableClips = [NSMutableArray array];
    NSUInteger skippedNoMedia = 0;
    NSUInteger skippedTooShort = 0;
    NSUInteger skippedImage = 0;
    for (NSDictionary *clipInfo in clips) {
        NSURL *mediaURL = clipInfo[@"mediaURL"];
        if (!mediaURL) {
            skippedNoMedia++;
            continue;
        }
        if ([imageExtensions containsObject:mediaURL.pathExtension.lowercaseString]) {
            skippedImage++;
            continue;
        }
        double dur = [clipInfo[@"duration"] doubleValue];
        if (dur < 0.5) {
            skippedTooShort++;
            SpliceKit_log(@"[Transcript] Skipping clip (%.2fs, too short for transcription): %@",
                dur, [mediaURL lastPathComponent]);
            continue;
        }
        [transcribableClips addObject:clipInfo];
    }
    if (skippedImage > 0) {
        SpliceKit_log(@"[Transcript] Skipped %lu still-image clips (no audio track)",
            (unsigned long)skippedImage);
    }

    if (skippedNoMedia > 0) {
        SpliceKit_log(@"[Transcript] Skipped %lu items without source media (gaps, generators, titles)",
            (unsigned long)skippedNoMedia);
    }
    if (skippedTooShort > 0) {
        SpliceKit_log(@"[Transcript] Skipped %lu clips shorter than 0.5s (too short for speech recognition)",
            (unsigned long)skippedTooShort);
    }

    // Deduplicate clip infos that share the same source file and time range.
    // FCP stores video (v1) and audio (a1) as separate FFAnchoredMediaComponent
    // objects — without dedup, the same words get mapped to both, doubling the count.
    {
        NSMutableArray *deduped = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *clipInfo in transcribableClips) {
            NSURL *mediaURL = clipInfo[@"mediaURL"];
            double trimStart = [clipInfo[@"trimStart"] doubleValue];
            double duration = [clipInfo[@"duration"] doubleValue];
            NSString *key = [NSString stringWithFormat:@"%@|%.2f|%.2f", mediaURL.path, trimStart, duration];
            if ([seen containsObject:key]) {
                SpliceKit_log(@"[Transcript] Dedup: skipping duplicate component for %@", mediaURL.lastPathComponent);
                continue;
            }
            [seen addObject:key];
            [deduped addObject:clipInfo];
        }
        if (deduped.count < transcribableClips.count) {
            SpliceKit_log(@"[Transcript] Deduplicated %lu → %lu clip infos (removed audio/video duplicates)",
                (unsigned long)transcribableClips.count, (unsigned long)deduped.count);
        }
        transcribableClips = deduped;
    }

    if (transcribableClips.count == 0) {
        NSString *reason = @"No transcribable clips found on timeline.";
        if (skippedTooShort > 0 && skippedNoMedia == 0) {
            reason = [NSString stringWithFormat:
                @"All %lu clips are too short for transcription (< 0.5 seconds). "
                @"Parakeet needs at least 1 second of audio.", (unsigned long)skippedTooShort];
        } else if (skippedNoMedia > 0) {
            reason = @"No clips with source media files found. The timeline may only contain gaps, generators, or titles.";
        }
        [self setErrorState:reason];
        SpliceKit_log(@"[Transcript] %@", reason);
        return;
    }

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing %lu clips with Parakeet...",
            (unsigned long)transcribableClips.count]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = NO;
        self.progressBar.doubleValue = 0;
    });

    // Build batch manifest — deduplicate so each source file is transcribed only once
    NSString *manifestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_batch.json"];
    NSMutableOrderedSet *uniqueFiles = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *clipInfo in transcribableClips) {
        NSURL *mediaURL = clipInfo[@"mediaURL"];
        [uniqueFiles addObject:mediaURL.path];
    }
    NSMutableArray *manifestEntries = [NSMutableArray array];
    for (NSString *file in uniqueFiles) {
        [manifestEntries addObject:@{@"file": file}];
    }
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:manifestEntries options:0 error:nil];
    [manifestData writeToFile:manifestPath atomically:YES];

    SpliceKit_log(@"[Transcript] Parakeet batch: %lu clips, %lu unique source files",
        (unsigned long)transcribableClips.count, (unsigned long)uniqueFiles.count);
    for (NSString *file in uniqueFiles) {
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:file];
        SpliceKit_log(@"[Transcript]   %@ %@", exists ? @"OK" : @"MISSING!", [file lastPathComponent]);
        if (!exists) {
            SpliceKit_log(@"[Transcript]   Full path: %@", file);
        }
    }

    SpliceKitTranscriptDiag_logBatchManifest(manifestEntries);

    // Build arguments for batch mode
    NSMutableArray *taskArgs = [NSMutableArray arrayWithObjects:@"--batch", manifestPath, @"--progress", nil];
    if (self.speakerDetectionEnabled) {
        [taskArgs addObject:@"--speakers"];
    }
    [taskArgs addObject:@"--model"];
    [taskArgs addObject:self.parakeetModelVersion ?: @"v3"];

    SpliceKitTranscriptDiag_logProcessLaunch(binaryPath, taskArgs);

    // Run the CLI tool with streaming stderr for progress
    NSDate *processStartTime = [NSDate date];
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = binaryPath;
    task.arguments = taskArgs;
    // Don't inject the SpliceKit dylib into the transcriber child: its constructor
    // (Sentry, CloudContent guard, subscription check) just adds noise/overhead and
    // can interfere with the child's networking during model download.
    {
        NSMutableDictionary *childEnv = [[[NSProcessInfo processInfo] environment] mutableCopy];
        [childEnv removeObjectForKey:@"DYLD_INSERT_LIBRARIES"];
        [childEnv removeObjectForKey:@"DYLD_FORCE_FLAT_NAMESPACE"];
        task.environment = childEnv;
    }

    NSPipe *stdoutPipe = [NSPipe pipe];
    NSPipe *stderrPipe = [NSPipe pipe];
    task.standardOutput = stdoutPipe;
    task.standardError = stderrPipe;
    // Read stdout asynchronously to prevent pipe buffer deadlock
    __block NSMutableData *stdoutAccum = [NSMutableData data];
    stdoutPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length > 0) {
            @synchronized (stdoutAccum) {
                [stdoutAccum appendData:data];
            }
        }
    };

    // Read stderr asynchronously for live progress updates
    NSUInteger totalClips = transcribableClips.count;
    stderrPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) return;

        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) return;

        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"PROGRESS:"]) {
                NSArray *parts = [line componentsSeparatedByString:@":"];
                if (parts.count >= 3) {
                    double frac = [parts[1] doubleValue];
                    NSString *msg = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)]
                        componentsJoinedByString:@":"];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        self.progressBar.indeterminate = NO;
                        self.progressBar.doubleValue = frac;
                        [self updateStatusUI:[NSString stringWithFormat:@"Parakeet: %@", msg]];
                    });
                }
            } else if ([line hasPrefix:@"ERROR:"]) {
                NSString *errMsg = [line substringFromIndex:6];
                SpliceKit_log(@"[Transcript] Parakeet: %@", errMsg);
                // Show actionable errors in the UI too
                if ([errMsg containsString:@"Network"] || [errMsg containsString:@"network"] ||
                    [errMsg containsString:@"connect"] || [errMsg containsString:@"internet"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self updateStatusUI:@"Parakeet: Network error — check internet connection"];
                    });
                } else if ([errMsg containsString:@"rate-limited"] || [errMsg containsString:@"rate limit"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self updateStatusUI:@"Parakeet: Download rate-limited — wait a few minutes and retry"];
                    });
                } else if ([errMsg containsString:@"disk"] || [errMsg containsString:@"space"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self updateStatusUI:@"Parakeet: Not enough disk space (~475 MB needed)"];
                    });
                } else if ([errMsg containsString:@"INFO:"]) {
                    // Informational, just log
                } else if ([errMsg containsString:@"TIP:"]) {
                    SpliceKit_log(@"[Transcript] %@", errMsg);
                }
            }
        }
    };

    SpliceKit_log(@"[Transcript] Launching: %@ %@", binaryPath,
        [taskArgs componentsJoinedByString:@" "]);

    @try {
        [task launch];
        SpliceKit_log(@"[Transcript] Parakeet process started (PID %d)", task.processIdentifier);
        [task waitUntilExit];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] ERROR: Failed to launch parakeet-transcriber: %@", e.reason);
        stdoutPipe.fileHandleForReading.readabilityHandler = nil;
        stderrPipe.fileHandleForReading.readabilityHandler = nil;
        NSString *hint = @"";
        if ([e.reason containsString:@"launch path"]) {
            hint = @"\n\nThe binary may be corrupted. Try re-running the SpliceKit patcher.";
        } else if ([e.reason containsString:@"Permission"]) {
            hint = @"\n\nTry: chmod +x ~/Applications/SpliceKit/tools/parakeet-transcriber";
        }
        [self setErrorState:[NSString stringWithFormat:@"Could not launch Parakeet transcriber: %@%@", e.reason, hint]];
        return;
    }

    stdoutPipe.fileHandleForReading.readabilityHandler = nil;
    stderrPipe.fileHandleForReading.readabilityHandler = nil;

    NSData *remaining = [stdoutPipe.fileHandleForReading readDataToEndOfFile];
    if (remaining.length > 0) {
        @synchronized (stdoutAccum) {
            [stdoutAccum appendData:remaining];
        }
    }

    // Clean up manifest
    [[NSFileManager defaultManager] removeItemAtPath:manifestPath error:nil];

    // -[NSTask terminationStatus] throws NSInvalidArgumentException if the task
    // is still running. waitUntilExit normally guarantees termination, but in
    // edge cases (e.g. arm64-only binary launched on x86, signal interruption,
    // pipe failures) the task can be in an inconsistent state. Read it once,
    // defensively, and treat a throw as a non-zero exit. See APPLE-MACOS-17.
    int exitCode = -1;
    @try {
        if (task.isRunning) {
            SpliceKit_log(@"[Transcript] WARNING: task still running after waitUntilExit; terminating");
            [task terminate];
            [task waitUntilExit];
        }
        exitCode = task.terminationStatus;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] ERROR: failed to read terminationStatus: %@", e.reason);
        exitCode = -1;
    }

    // Diagnostic: process exit details
    {
        NSTimeInterval processElapsed = -[processStartTime timeIntervalSinceNow];
        NSData *stderrDiagData = [stderrPipe.fileHandleForReading availableData];
        NSData *stdoutDiagData;
        @synchronized (stdoutAccum) {
            stdoutDiagData = [stdoutAccum copy];
        }
        SpliceKitTranscriptDiag_logProcessExit(exitCode,
                                                stdoutDiagData, stderrDiagData, processElapsed);
        SpliceKitTranscriptDiag_inspectRawOutput(stdoutDiagData);
    }

    if (exitCode != 0) {
        SpliceKit_log(@"[Transcript] ─── Parakeet failed (exit code %d) ───", exitCode);

        // Collect all stderr output for diagnostics
        NSData *stderrRemaining = [stderrPipe.fileHandleForReading readDataToEndOfFile];
        NSString *stderrText = [[NSString alloc] initWithData:stderrRemaining encoding:NSUTF8StringEncoding] ?: @"";

        // Also check stdout for error JSON
        NSString *stdoutText = nil;
        @synchronized (stdoutAccum) {
            stdoutText = [[NSString alloc] initWithData:stdoutAccum encoding:NSUTF8StringEncoding] ?: @"";
        }

        // Log everything we have
        NSString *allOutput = [NSString stringWithFormat:@"%@%@", stderrText, stdoutText];
        if (allOutput.length > 0) {
            // Log full output line by line for readability
            for (NSString *line in [allOutput componentsSeparatedByString:@"\n"]) {
                if (line.length > 0) {
                    SpliceKit_log(@"[Transcript]   parakeet> %@", line);
                }
            }
        } else {
            SpliceKit_log(@"[Transcript]   (no output from parakeet-transcriber)");
        }

        // Build a user-friendly error with specific guidance
        NSString *userError = nil;
        NSString *allLower = [allOutput lowercaseString];

        if ([allLower containsString:@"invalid audio"] || [allLower containsString:@"at least 1 second"]) {
            userError = @"Audio clips are too short for transcription. Parakeet requires at least 1 second of audio per clip.";
        } else if ([allLower containsString:@"no such file"] || [allLower containsString:@"file not found"]) {
            userError = @"Source media file not found. The media may have been moved or is offline. Check File > Relink Files in FCP.";
        } else if ([allLower containsString:@"network"] || [allLower containsString:@"connect"] ||
                   [allLower containsString:@"urlsession"] || [allLower containsString:@"timed out"]) {
            userError = @"Could not download the Parakeet AI model. Check your internet connection and try again. "
                        @"The model (~475 MB) is downloaded once and cached locally.";
        } else if ([allLower containsString:@"rate-limited"] || [allLower containsString:@"rate limit"] ||
                   [allLower containsString:@"429"]) {
            userError = @"Model download was rate-limited. Wait a few minutes and try again.";
        } else if ([allLower containsString:@"disk"] || [allLower containsString:@"no space"] ||
                   [allLower containsString:@"not enough space"]) {
            userError = @"Not enough disk space for the Parakeet model (~475 MB required). Free up some space and try again.";
        } else if ([allLower containsString:@"memory"] || [allLower containsString:@"cannot allocate"] ||
                   [allLower containsString:@"out of memory"]) {
            userError = @"Not enough memory to run Parakeet. Close other apps and try again, or switch to Apple Speech engine.";
        } else if ([allLower containsString:@"intel"] || [allLower containsString:@"neural engine"] ||
                   [allLower containsString:@"coreml"] || [allLower containsString:@"not supported"]) {
            userError = @"Parakeet requires Apple Silicon (M1 or later). Switch to \"Apple Speech\" in the engine dropdown.";
        } else if ([allLower containsString:@"permission"] || [allLower containsString:@"denied"]) {
            userError = @"Permission denied reading media file. Check that FCP has Full Disk Access in System Settings > Privacy.";
        } else if ([allLower containsString:@"corrupt"] || [allLower containsString:@"invalid data"]) {
            userError = @"Media file appears to be corrupted or in an unsupported format.";
        } else if (exitCode == 9) {
            userError = @"Parakeet was killed (likely out of memory). Close other apps and try again with fewer clips.";
        } else if (exitCode == 6) {
            userError = @"Parakeet crashed (SIGABRT). This may be a compatibility issue. Try switching to Apple Speech engine.";
        } else {
            // Generic fallback with the actual output
            NSString *lastLine = @"";
            NSArray *lines = [allOutput componentsSeparatedByString:@"\n"];
            for (NSString *line in [lines reverseObjectEnumerator]) {
                if (line.length > 0 && ![line hasPrefix:@"PROGRESS:"]) {
                    lastLine = line;
                    break;
                }
            }
            if (lastLine.length > 0) {
                userError = [NSString stringWithFormat:@"Parakeet transcription failed: %@", lastLine];
            } else {
                userError = [NSString stringWithFormat:@"Parakeet transcription failed (exit code %d). "
                    @"Try switching to \"Apple Speech\" engine.", exitCode];
            }
        }

        SpliceKit_log(@"[Transcript] User-facing error: %@", userError);
        SpliceKit_log(@"[Transcript] ─── End of Parakeet error ───");
        [self setErrorState:userError];
        return;
    }

    SpliceKit_log(@"[Transcript] Parakeet finished successfully (exit code 0)");

    // Parse batch JSON output: [{"file":"path","words":[...]}, ...]
    NSData *jsonData;
    @synchronized (stdoutAccum) {
        jsonData = [stdoutAccum copy];
    }

    SpliceKit_log(@"[Transcript] Parsing output (%lu bytes)", (unsigned long)jsonData.length);

    if (jsonData.length == 0) {
        SpliceKit_log(@"[Transcript] ERROR: Parakeet produced no output (0 bytes on stdout)");
        [self setErrorState:@"Parakeet produced no output. The audio may be silent or too short. Try a longer clip."];
        return;
    }

    // CoreML's E5RT runtime can print error messages to stdout before the JSON.
    // Detect and strip any non-JSON prefix so parsing succeeds.
    NSString *rawOutput = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    BOOL hadCoreMLWarning = NO;
    if (rawOutput && [rawOutput hasPrefix:@"E5RT "]) {
        hadCoreMLWarning = YES;
        // Find the JSON array start — CoreML error text precedes it
        NSRange bracketRange = [rawOutput rangeOfString:@"["];
        if (bracketRange.location != NSNotFound) {
            NSString *errPrefix = [rawOutput substringToIndex:bracketRange.location];
            SpliceKit_log(@"[Transcript] CoreML warning on stdout (stripped): %@", [errPrefix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
            rawOutput = [rawOutput substringFromIndex:bracketRange.location];
            jsonData = [rawOutput dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    NSError *jsonError = nil;
    NSArray *batchResults = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];

    if (![batchResults isKindOfClass:[NSArray class]]) {
        SpliceKit_log(@"[Transcript] ERROR: Parakeet returned invalid JSON: %@",
            jsonError ? jsonError.localizedDescription : @"not an array");
        // Log first 500 chars of what we got
        NSString *preview = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"(binary data)";
        if (preview.length > 500) preview = [preview substringToIndex:500];
        SpliceKit_log(@"[Transcript] Raw output preview: %@", preview);
        [self setErrorState:@"Parakeet returned unexpected output. Check the log for details."];
        return;
    }

    SpliceKit_log(@"[Transcript] Got results for %lu files", (unsigned long)batchResults.count);
    SpliceKitTranscriptDiag_logParsedResults(batchResults);

    // Map results back to clips by file path
    NSMutableDictionary *resultsByFile = [NSMutableDictionary dictionary];
    for (NSDictionary *result in batchResults) {
        NSString *file = result[@"file"];
        NSArray *words = result[@"words"];
        if (file && [words isKindOfClass:[NSArray class]]) {
            resultsByFile[file] = words;
        }
    }

    // Process results for each clip
    @synchronized (self.mutableWords) {
        for (NSDictionary *clipInfo in transcribableClips) {
            NSURL *mediaURL = clipInfo[@"mediaURL"];
            double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
            double trimStart = [clipInfo[@"trimStart"] doubleValue];
            double clipDuration = [clipInfo[@"duration"] doubleValue];
            double mediaOrigin = [clipInfo[@"mediaOrigin"] doubleValue];
            NSString *clipHandle = clipInfo[@"handle"];

            NSArray *wordDicts = resultsByFile[mediaURL.path];
            if (!wordDicts) {
                SpliceKit_log(@"[Transcript] No results for %@", mediaURL.lastPathComponent);
                continue;
            }

            // Convert trimStart from FCP's timecode coordinate space to file-relative.
            // FCP stores times including embedded timecode offsets (e.g. camera TC at 22:32:24 = 81144s),
            // but Parakeet returns file-relative timestamps starting from 0.
            double fileRelativeTrimStart = trimStart - mediaOrigin;

            // Log diagnostics for coordinate mapping
            if (wordDicts.count > 0) {
                double minTime = [[wordDicts[0] valueForKey:@"startTime"] doubleValue];
                double maxTime = [[wordDicts[wordDicts.count - 1] valueForKey:@"startTime"] doubleValue];
                SpliceKit_log(@"[Transcript] %@ — %lu raw words (%.2fs-%.2fs), filter window: %.2fs-%.2fs (mediaOrigin=%.2fs)",
                    mediaURL.lastPathComponent, (unsigned long)wordDicts.count,
                    minTime, maxTime, fileRelativeTrimStart, fileRelativeTrimStart + clipDuration, mediaOrigin);
            }

            NSUInteger wordsAdded = 0;
            for (NSDictionary *wd in wordDicts) {
                NSString *text = wd[@"word"];
                double startTime = [wd[@"startTime"] doubleValue];
                double endTime = [wd[@"endTime"] doubleValue];
                double confidence = [wd[@"confidence"] doubleValue];
                NSString *speaker = wd[@"speaker"] ?: @"Unknown";
                // Expand short diarization labels (S1, S2) to readable names
                if (speaker.length <= 3 && [speaker hasPrefix:@"S"]) {
                    speaker = [NSString stringWithFormat:@"Speaker %@", [speaker substringFromIndex:1]];
                }

                if (startTime >= fileRelativeTrimStart && startTime < fileRelativeTrimStart + clipDuration) {
                    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                    word.text = text;
                    word.startTime = timelineStart + (startTime - fileRelativeTrimStart);
                    word.duration = MIN(endTime - startTime, (fileRelativeTrimStart + clipDuration) - startTime);
                    word.confidence = confidence;
                    word.clipHandle = clipHandle;
                    word.clipTimelineStart = timelineStart;
                    word.sourceMediaOffset = trimStart;
                    word.sourceMediaTime = startTime + mediaOrigin;
                    word.sourceMediaPath = mediaURL.path;
                    word.speaker = speaker;
                    [self.mutableWords addObject:word];
                    wordsAdded++;
                }
            }

            SpliceKit_log(@"[Transcript] Parakeet got %lu words from %@",
                (unsigned long)wordsAdded, mediaURL.lastPathComponent);
            SpliceKitTranscriptDiag_logWordFiltering(mediaURL.lastPathComponent,
                wordDicts, trimStart, mediaOrigin, clipDuration, wordsAdded);
        }
    }

    // If CoreML had an error and we got 0 words, surface actionable guidance
    NSUInteger totalWords;
    @synchronized (self.mutableWords) {
        totalWords = self.mutableWords.count;
    }
    if (totalWords == 0 && hadCoreMLWarning) {
        SpliceKit_log(@"[Transcript] ERROR: CoreML returned 0 words due to E5RT shape error. "
                       "This is a macOS CoreML compatibility issue with the current model.");
        [self setErrorState:@"CoreML model error (0 words). Try: (1) update macOS, "
                            "(2) switch to a different engine (Apple Speech or FCP Native), "
                            "or (3) delete ~/Library/Application Support/FluidAudio/Models/ and retry."];
        return;
    }

    // Finalize — sort, index, detect silences, build UI
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self.mutableWords) {
            [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                if (a.startTime < b.startTime) return NSOrderedAscending;
                if (a.startTime > b.startTime) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                self.mutableWords[i].wordIndex = i;
            }
        }

        [self detectSilences];
        [self assignSpeakers];

        self.status = SpliceKitTranscriptStatusReady;
        [self rebuildTextView];
        [self startPlayheadTimer];

        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        self.progressBar.hidden = YES;
        self.refreshButton.enabled = YES;
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (Parakeet)",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];

        SpliceKit_log(@"[Transcript] Parakeet transcription complete: %lu words, %lu silences",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count);
        SpliceKitTranscriptDiag_logSummary(
            [NSString stringWithFormat:@"Parakeet %@", self.parakeetModelVersion ?: @"v3"],
            -[diagStartTime timeIntervalSinceNow],
            self.mutableWords.count,
            self.mutableSilences.count,
            transcribableClips.count,
            self.errorMessage);
        [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
    });
}

#pragma mark - Silence Detection

- (NSString *)ffmpegExecutablePath {
    NSArray<NSString *> *fixedCandidates = @[
        @"/opt/homebrew/bin/ffmpeg",
        @"/usr/local/bin/ffmpeg",
        @"/usr/bin/ffmpeg",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in fixedCandidates) {
        if ([fm isExecutableFileAtPath:path]) return path;
    }
    for (NSString *directory in [[NSProcessInfo processInfo].environment[@"PATH"] componentsSeparatedByString:@":"]) {
        NSString *path = [directory stringByAppendingPathComponent:@"ffmpeg"];
        if ([fm isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

- (NSString *)voiceActivityDetectorExecutablePath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *frameworkResource = [[NSBundle mainBundle].privateFrameworksPath
        stringByAppendingPathComponent:@"SpliceKit.framework/Versions/A/Resources/voice-activity-detector"];
    NSString *sharedTool = [@"~/Applications/SpliceKit/tools/voice-activity-detector"
        stringByExpandingTildeInPath];
    for (NSString *path in @[frameworkResource ?: @"", sharedTool]) {
        if ([fm isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

- (NSArray<NSDictionary *> *)audioClipInfosFromFCPXMLWithError:(NSString **)errorOut {
    NSString *xmlPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"splicekit-silence-%@.fcpxml", NSUUID.UUID.UUIDString]];
    NSDictionary *exportResult = SpliceKit_handleFCPXMLExport(@{@"path": xmlPath});
    if (exportResult[@"error"]) {
        if (errorOut) *errorOut = exportResult[@"error"];
        return nil;
    }

    NSData *data = [NSData dataWithContentsOfFile:xmlPath];
    [[NSFileManager defaultManager] removeItemAtPath:xmlPath error:nil];
    if (!data) {
        if (errorOut) *errorOut = @"FCPXML export produced no readable data";
        return nil;
    }
    NSError *xmlError = nil;
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithData:data options:0 error:&xmlError];
    if (!document) {
        if (errorOut) *errorOut = xmlError.localizedDescription ?: @"Unable to parse FCPXML";
        return nil;
    }

    NSMutableDictionary<NSString *, NSXMLElement *> *assets = [NSMutableDictionary dictionary];
    for (NSXMLElement *asset in [document nodesForXPath:@"/fcpxml/resources/asset" error:nil]) {
        NSString *assetID = [[asset attributeForName:@"id"] stringValue];
        if (assetID.length > 0) assets[assetID] = asset;
    }

    NSArray<NSXMLElement *> *sequenceNodes = [document nodesForXPath:@"//project/sequence" error:nil];
    NSXMLElement *sequenceNode = sequenceNodes.firstObject;
    if (!sequenceNode) {
        if (errorOut) *errorOut = @"FCPXML did not contain the active project sequence";
        return nil;
    }
    double sequenceDuration = SpliceKitTranscript_secondsFromFCPXMLTime(
        [[sequenceNode attributeForName:@"duration"] stringValue]);
    NSXMLElement *projectNode = (NSXMLElement *)sequenceNode.parent;
    NSString *sequenceUID = [[projectNode attributeForName:@"uid"] stringValue] ?: @"";
    NSString *sequenceName = [[projectNode attributeForName:@"name"] stringValue] ?: @"";
    if (sequenceDuration <= 0.0) {
        if (errorOut) *errorOut = @"FCPXML active sequence has no valid duration";
        return nil;
    }

    NSMutableDictionary<NSString *, NSXMLElement *> *formats = [NSMutableDictionary dictionary];
    for (NSXMLElement *format in [document nodesForXPath:@"/fcpxml/resources/format" error:nil]) {
        NSString *formatID = [[format attributeForName:@"id"] stringValue];
        if (formatID.length > 0) formats[formatID] = format;
    }
    NSXMLElement *sequenceFormat = formats[[[sequenceNode attributeForName:@"format"] stringValue]];
    double sequenceFrameDuration = SpliceKitTranscript_secondsFromFCPXMLTime(
        [[sequenceFormat attributeForName:@"frameDuration"] stringValue]);
    if (sequenceFrameDuration <= 0.0) sequenceFrameDuration = 1.0 / MAX(self.frameRate, 1.0);

    NSMutableArray<NSDictionary *> *clipInfos = [NSMutableArray array];
    NSUInteger skippedInactiveAudioRanges = 0;
    NSArray<NSXMLElement *> *spineItems = [sequenceNode nodesForXPath:@"./spine/*" error:nil];
    for (NSXMLElement *item in spineItems) {
        NSString *elementName = item.name;
        // deleteTimelineRange can select one exact primary-storyline object.
        // Gaps, transitions, compounds, multicam clips, auditions and unknown
        // container types need different mapping/edit semantics, so fail closed
        // instead of silently building ranges across them.
        if (![elementName isEqualToString:@"sync-clip"] &&
            ![elementName isEqualToString:@"asset-clip"]) {
            if (errorOut) *errorOut = [NSString stringWithFormat:
                @"Silence removal does not yet support %@ timeline items", elementName];
            return nil;
        }

        BOOL hasRetime = [item nodesForXPath:@".//timeMap" error:nil].count > 0;
        BOOL hasMutedRange = [item nodesForXPath:@".//mute" error:nil].count > 0;
        BOOL hasAudioFilter = [item nodesForXPath:@".//filter-audio" error:nil].count > 0;
        BOOL hasVolumeAdjustment = [item nodesForXPath:@".//adjust-volume" error:nil].count > 0;
        BOOL hasChannelOverrides = [item nodesForXPath:@".//audio-channel-source" error:nil].count > 0;
        BOOL hasSplitAudio = [[item attributeForName:@"audioStart"] stringValue].length > 0 ||
            [[item attributeForName:@"audioDuration"] stringValue].length > 0 ||
            [item nodesForXPath:@".//*[@audioStart]" error:nil].count > 0 ||
            [item nodesForXPath:@".//*[@audioDuration]" error:nil].count > 0;
        if (hasRetime || hasMutedRange || hasAudioFilter || hasVolumeAdjustment ||
            hasChannelOverrides || hasSplitAudio) {
            if (errorOut) *errorOut = @"Silence removal requires unretimed audio without split edits, channel overrides, mute ranges, volume automation, or audio filters";
            return nil;
        }
        if ([elementName isEqualToString:@"asset-clip"] &&
            [item nodesForXPath:@".//*[@lane]" error:nil].count > 0) {
            if (errorOut) *errorOut = @"Silence removal does not yet support connected media on an asset clip";
            return nil;
        }

        double timelineStart = SpliceKitTranscript_secondsFromFCPXMLTime([[item attributeForName:@"offset"] stringValue]);
        double duration = SpliceKitTranscript_secondsFromFCPXMLTime([[item attributeForName:@"duration"] stringValue]);
        if (duration <= 0.0) continue;
        NSUInteger itemSourceCountBefore = clipInfos.count;

        NSArray<NSXMLElement *> *references = nil;
        if ([elementName isEqualToString:@"asset-clip"]) {
            references = @[item];
        } else {
            references = [item nodesForXPath:@".//asset-clip" error:nil];
        }
        if (references.count == 0) {
            if (errorOut) *errorOut = @"Synchronized clip has no readable audio reference";
            return nil;
        }
        double syncStart = SpliceKitTranscript_secondsFromFCPXMLTime(
            [[item attributeForName:@"start"] stringValue]);
        BOOL synchronizedClip = [elementName isEqualToString:@"sync-clip"];
        BOOL storylineAudioInactive = synchronizedClip &&
            SpliceKitTranscript_syncSourceAudioIsExplicitlyInactive(item, @"storyline");
        BOOL connectedAudioInactive = synchronizedClip &&
            SpliceKitTranscript_syncSourceAudioIsExplicitlyInactive(item, @"connected");
        NSMutableSet<NSString *> *itemSources = [NSMutableSet set];

        // A synchronized clip can contain camera audio plus one or more
        // external sources. Preserve voice found in any enabled source, using
        // each source's exact sync offset. Choosing only the first waveform was
        // the source of incorrect behavior on synchronized clips.
        for (NSXMLElement *reference in references) {
            BOOL connectedReference = NO;
            double sourcePlacementStart = 0.0;
            if (synchronizedClip &&
                !SpliceKitTranscript_syncReferencePlacement(
                    item, reference, &sourcePlacementStart, &connectedReference, errorOut)) {
                return nil;
            }
            // sourceID="storyline" describes references on the synchronized
            // clip's primary spine. Their audio can be disabled independently
            // of the asset-clip's enabled attribute.
            if (!connectedReference && storylineAudioInactive) {
                skippedInactiveAudioRanges++;
                continue;
            }
            if (connectedReference && connectedAudioInactive) {
                skippedInactiveAudioRanges++;
                continue;
            }
            NSString *enabled = [[reference attributeForName:@"enabled"] stringValue];
            if ([enabled isEqualToString:@"0"]) continue;
            NSXMLElement *asset = assets[[[reference attributeForName:@"ref"] stringValue]];
            if (![[[asset attributeForName:@"hasAudio"] stringValue] boolValue]) continue;
            if (connectedReference &&
                [[[asset attributeForName:@"hasVideo"] stringValue] boolValue]) {
                if (errorOut) *errorOut = @"Connected video inside a synchronized clip is not an audio sync source";
                return nil;
            }

            NSXMLElement *mediaRep = (NSXMLElement *)[[asset elementsForName:@"media-rep"] firstObject];
            NSString *sourceURL = [[mediaRep attributeForName:@"src"] stringValue];
            NSURL *url = sourceURL.length > 0 ? [NSURL URLWithString:sourceURL] : nil;
            if (url.path.length == 0) continue;

            double assetOrigin = SpliceKitTranscript_secondsFromFCPXMLTime(
                [[asset attributeForName:@"start"] stringValue]);
            double sourceDuration = SpliceKitTranscript_secondsFromFCPXMLTime(
                [[asset attributeForName:@"duration"] stringValue]);
            NSString *referenceStartValue = [[reference attributeForName:@"start"] stringValue];
            double referenceStart = referenceStartValue.length > 0
                ? SpliceKitTranscript_secondsFromFCPXMLTime(referenceStartValue)
                : assetOrigin;
            double referenceDuration = SpliceKitTranscript_secondsFromFCPXMLTime(
                [[reference attributeForName:@"duration"] stringValue]);
            if (referenceDuration <= 0.0) referenceDuration = sourceDuration;

            double fileStart = 0.0;
            double mappedTimelineStart = timelineStart;
            double mappedDuration = duration;
            if ([elementName isEqualToString:@"sync-clip"]) {
                // A source may begin after the synchronized clip or end before
                // it. Intersect coverage instead of clamping negative file time:
                // clamping alone incorrectly maps source time zero to timeline
                // zero and recreates the same constant timing displacement.
                double overlapStart = MAX(syncStart, sourcePlacementStart);
                double overlapEnd = MIN(syncStart + duration,
                    sourcePlacementStart + referenceDuration);
                if (overlapEnd <= overlapStart) continue;
                mappedTimelineStart = timelineStart + overlapStart - syncStart;
                mappedDuration = overlapEnd - overlapStart;
                fileStart = referenceStart - assetOrigin + overlapStart - sourcePlacementStart;
            } else {
                fileStart = referenceStart - assetOrigin;
                mappedDuration = MIN(duration, MAX(0.0, sourceDuration - fileStart));
                if (mappedDuration <= 0.0) continue;
            }
            fileStart = MAX(0.0, fileStart);
            NSString *sourceKey = [NSString stringWithFormat:@"%@|%.6f|%.6f|%.6f",
                url.path, fileStart, mappedTimelineStart, mappedDuration];
            if ([itemSources containsObject:sourceKey]) continue;
            [itemSources addObject:sourceKey];

            [clipInfos addObject:@{
                @"timelineStart": @(mappedTimelineStart),
                @"duration": @(mappedDuration),
                @"mediaURL": url,
                @"audioFileStart": @(fileStart),
                @"sourceDuration": @(sourceDuration),
                @"sequenceDuration": @(sequenceDuration),
                @"sequenceFrameDuration": @(sequenceFrameDuration),
                @"sequenceUID": sequenceUID,
                @"sequenceName": sequenceName,
                @"timelineItemStart": @(timelineStart),
                @"timelineItemDuration": @(duration),
                @"audioSource": @"fcpxml",
            }];
        }
        if (clipInfos.count == itemSourceCountBefore) {
            if (errorOut) *errorOut = [NSString stringWithFormat:
                @"%@ has no enabled, readable audio source", elementName];
            return nil;
        }
    }

    if (clipInfos.count == 0 && errorOut) {
        *errorOut = @"FCPXML did not expose any timeline audio ranges";
    }
    SpliceKit_log(@"[Transcript] FCPXML audio plan: %lu ranges (%lu inactive synchronized audio ranges skipped)",
        (unsigned long)clipInfos.count, (unsigned long)skippedInactiveAudioRanges);
    return clipInfos.count > 0 ? clipInfos : nil;
}

- (double)fileRelativeStartForClipInfo:(NSDictionary *)clipInfo {
    // For synchronized clips, collection time and source-file time differ by
    // the sync offset. The collection contributes the changing trim position
    // after every blade; the inner media object contributes the fixed sync
    // offset. Using only the inner object repeats the same source range for
    // every synchronized-clip segment.
    id mediaObject = clipInfo[@"mediaObject"];
    id timelineObject = clipInfo[@"timelineObject"];
    double collectionRelative = MAX(0.0,
        [clipInfo[@"trimStart"] doubleValue] - [clipInfo[@"mediaOrigin"] doubleValue]);
    SEL clippedSel = NSSelectorFromString(@"clippedRange");
    SEL unclippedSel = NSSelectorFromString(@"unclippedRange");
    if (mediaObject && [mediaObject respondsToSelector:clippedSel] &&
        [mediaObject respondsToSelector:unclippedSel]) {
        SpliceKitTranscript_CMTimeRange clipped = {0};
        SpliceKitTranscript_CMTimeRange unclipped = {0};
        for (NSUInteger pass = 0; pass < 2; pass++) {
            SEL selector = pass == 0 ? clippedSel : unclippedSel;
            NSMethodSignature *signature = [mediaObject methodSignatureForSelector:selector];
            if (!signature || signature.methodReturnLength != sizeof(SpliceKitTranscript_CMTimeRange)) break;
            NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
            invocation.target = mediaObject;
            invocation.selector = selector;
            [invocation invoke];
            if (pass == 0) [invocation getReturnValue:&clipped];
            else [invocation getReturnValue:&unclipped];
        }
        double mediaRelative = CMTimeToSeconds(clipped.start) - CMTimeToSeconds(unclipped.start);
        if (mediaRelative >= 0.0) {
            return timelineObject != mediaObject
                ? collectionRelative + mediaRelative
                : mediaRelative;
        }
    }
    return collectionRelative;
}

- (NSArray<NSDictionary *> *)ffmpegSilencesForPath:(NSString *)path
                                         trimStart:(double)trimStart
                                           duration:(double)duration
                                          threshold:(double)thresholdDB
                                        minDuration:(double)minDuration
                                             ffmpeg:(NSString *)ffmpegPath
                                              error:(NSString **)errorOut {
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = ffmpegPath;
    task.arguments = @[
        @"-hide_banner", @"-nostats",
        // FCPXML preferentially resolves the audio-only dialogue asset (WAV in
        // synchronized clips), so input-side seeking is sample-accurate and
        // silencedetect reports clip-relative timestamps. Output-side seeking
        // runs the filter before the seek and reports absolute source times.
        @"-ss", [NSString stringWithFormat:@"%.6f", MAX(0.0, trimStart)],
        @"-t", [NSString stringWithFormat:@"%.6f", MAX(0.0, duration)],
        @"-i", path, @"-vn",
        @"-af", [NSString stringWithFormat:@"silencedetect=noise=%.1fdB:d=%.3f", thresholdDB, minDuration],
        @"-f", @"null", @"-",
    ];
    NSDictionary *run = SpliceKitTranscript_runTaskWithFileOutput(task, errorOut);
    if (!run) return nil;
    NSData *data = run[@"stderr"];
    NSString *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    if ([run[@"status"] intValue] != 0) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"FFmpeg exited with status %d: %@",
            [run[@"status"] intValue], output.length > 500 ? [output substringFromIndex:output.length - 500] : output];
        return nil;
    }

    NSString *timestampPattern = @"([-+]?[0-9]+(?:\\.[0-9]*)?(?:[eE][-+]?[0-9]+)?)";
    NSRegularExpression *startRE = [NSRegularExpression regularExpressionWithPattern:
        [@"silence_start: " stringByAppendingString:timestampPattern] options:0 error:nil];
    NSRegularExpression *endRE = [NSRegularExpression regularExpressionWithPattern:
        [@"silence_end: " stringByAppendingString:timestampPattern] options:0 error:nil];
    NSMutableArray<NSDictionary *> *ranges = [NSMutableArray array];
    __block NSNumber *pendingStart = nil;
    [output enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        NSTextCheckingResult *startMatch = [startRE firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (startMatch) {
            pendingStart = @(MAX(0.0, [[line substringWithRange:[startMatch rangeAtIndex:1]] doubleValue]));
        }
        NSTextCheckingResult *endMatch = [endRE firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (endMatch && pendingStart) {
            double end = [[line substringWithRange:[endMatch rangeAtIndex:1]] doubleValue];
            if (end > pendingStart.doubleValue) {
                [ranges addObject:@{@"start": pendingStart, @"end": @(MIN(end, duration))}];
            }
            pendingStart = nil;
        }
    }];
    if (pendingStart) {
        // FFmpeg emits silence_end at EOF. Never extend incomplete evidence
        // to the requested endpoint, which may include undecoded audio.
        if (errorOut) *errorOut = @"Incomplete FFmpeg silence interval; preserving source";
        return nil;
    }
    return ranges;
}

- (NSArray<NSDictionary *> *)vadSpeechForPath:(NSString *)path
                                     detector:(NSString *)detectorPath
                                     threshold:(double)threshold
                                     duration:(double)expectedDuration
                              analyzedDuration:(double *)analyzedDurationOut
                                   clearSpeech:(NSArray<NSDictionary *> **)clearSpeechOut
                                        error:(NSString **)errorOut {
    if (analyzedDurationOut) *analyzedDurationOut = 0.0;
    if (clearSpeechOut) *clearSpeechOut = nil;
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = detectorPath;
    task.arguments = @[
        @"vad-analyze", path,
        @"--threshold", [NSString stringWithFormat:@"%.3f", threshold],
        @"--neg-threshold", @"0.10",
        @"--min-speech-ms", @"50",
        @"--min-silence-ms", @"300",
        @"--max-speech-s", @"1000",
        @"--pad-ms", @"0",
        @"--compute-units", @"all",
    ];
    NSDictionary *run = SpliceKitTranscript_runTaskWithFileOutput(task, errorOut);
    if (!run) return nil;
    NSString *output = [[NSString alloc] initWithData:run[@"stdout"] encoding:NSUTF8StringEncoding] ?: @"";
    NSString *diagnostic = [[NSString alloc] initWithData:run[@"stderr"] encoding:NSUTF8StringEncoding] ?: @"";
    NSDictionary *parsed = SpliceKitTranscript_parseVADOutput(output);
    if ([run[@"status"] intValue] != 0 || !parsed) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Voice activity detector failed or returned incomplete evidence; preserving source: %@",
            diagnostic.length > 600 ? [diagnostic substringFromIndex:diagnostic.length - 600] : diagnostic];
        return nil;
    }
    double analyzedSeconds = [parsed[@"duration"] doubleValue];
    double coveredDuration = SpliceKitTranscript_vadCoverageDuration(analyzedSeconds, expectedDuration);
    if (coveredDuration <= 0.0) {
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"Voice activity detector covered only %.2fs of %.2fs; preserving source", analyzedSeconds, expectedDuration];
        return nil;
    }
    if (analyzedDurationOut) *analyzedDurationOut = coveredDuration;

    if (clearSpeechOut) *clearSpeechOut = parsed[@"core"];
    return parsed[@"speech"];
}

- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion {
    if (self.audioSilenceDetectionRunning || self.audioSilenceMutationRunning) {
        if (completion) completion(@{@"error": @"Audio silence detection is already running"});
        return;
    }
    // Use the measured VAD/energy intersection as the high-confidence voice
    // core. Edge protection is applied after the exact sequence frame duration
    // is known; zero-buffer destructive edits clip quiet phoneme boundaries.
    self.silenceThreshold = 1.0 / MAX(self.frameRate, 1.0);
    NSString *ffmpegPath = [self ffmpegExecutablePath];
    if (!ffmpegPath) {
        NSDictionary *result = @{ @"error": @"FFmpeg was not found in /opt/homebrew/bin, /usr/local/bin, or PATH" };
        [self updateStatusUI:result[@"error"]];
        if (completion) completion(result);
        return;
    }
    NSString *vadPath = [self voiceActivityDetectorExecutablePath];
    if (!vadPath) {
        NSDictionary *result = @{ @"error": @"voice-activity-detector is not installed; deploy the current SpliceKit build" };
        [self updateStatusUI:result[@"error"]];
        if (completion) completion(result);
        return;
    }

    __block NSArray *clipInfos = nil;
    __block NSString *collectError = nil;
    __block id detectionSequence = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = [self getActiveTimelineModule];
        detectionSequence = [timeline respondsToSelector:@selector(sequence)]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
        if (!detectionSequence) {
            collectError = @"No active project sequence";
            return;
        }
        NSDictionary *sequenceState = SpliceKit_loadSequenceState(detectionSequence);
        NSString *cacheKey = [sequenceState[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
            ? sequenceState[@"sequenceIdentity"][@"cacheKey"] : nil;
        if (cacheKey.length > 0) self.lastRestoredSequenceKey = cacheKey;
        // FCPXML preserves synchronized-clip nesting and identifies the actual
        // external dialogue asset. ObjC collection traversal only exposes the
        // first media component, which is commonly the camera .mov rather than
        // the audio file whose waveform the editor sees.
        clipInfos = [self audioClipInfosFromFCPXMLWithError:&collectError];
        // A non-empty error means FCPXML positively identified an unsupported
        // or unsafe structure. Do not fall back to the less precise ObjC path.
        if (clipInfos.count > 0 || collectError.length > 0) return;

        id sequence = detectionSequence;
        id primary = [sequence respondsToSelector:@selector(primaryObject)]
            ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
        NSArray *collected = [self collectClipInfosForSequence:sequence primaryObject:primary errorMessage:&collectError];
        NSMutableArray *prepared = [NSMutableArray arrayWithCapacity:collected.count];
        for (NSDictionary *clipInfo in collected) {
            NSMutableDictionary *copy = [clipInfo mutableCopy];
            copy[@"audioFileStart"] = @([self fileRelativeStartForClipInfo:clipInfo]);
            [prepared addObject:copy];
        }
        clipInfos = [prepared copy];
    });
    if (!clipInfos) {
        NSDictionary *result = @{ @"error": collectError ?: @"Unable to read the current timeline" };
        [self updateStatusUI:result[@"error"]];
        if (completion) completion(result);
        return;
    }

    double exactFrameDuration = [clipInfos.firstObject[@"sequenceFrameDuration"] doubleValue];
    if (exactFrameDuration > 0.0) {
        self.frameRate = 1.0 / exactFrameDuration;
        self.silenceThreshold = MAX(exactFrameDuration, self.audioMinimumPauseDuration);
    } else {
        exactFrameDuration = 1.0 / MAX(self.frameRate, 1.0);
    }
    NSString *detectionFingerprint = SpliceKitTranscript_audioPlanFingerprint(clipInfos);
    double energyThresholdDB = self.audioSilenceNoiseDB;
    double vadThreshold = self.audioVoiceVADThreshold;
    // Keep the configured speech handle, with a floor of one frame / 30 ms.
    // Apply it in source time before mapping and rounding cuts inward.
    double voicePadding = MAX(self.audioVoicePadding,
        MAX(kSpliceKitMinimumVoiceEdgeProtectionSeconds,
            kSpliceKitMinimumVoiceEdgeProtectionFrames * exactFrameDuration));
    self.audioVoicePadding = voicePadding;
    double minimumVoiceEvidence = self.audioVoiceMinimumEvidence;
    NSString *settingsFingerprint = [NSString stringWithFormat:@"%.4f|%.4f|%.4f|%.4f|%.4f|%.4f",
        energyThresholdDB, vadThreshold, voicePadding, minimumVoiceEvidence,
        self.audioMinimumPauseDuration, self.audioRetainedPauseDuration];
    const double minimumPauseDuration = self.audioMinimumPauseDuration;
    const double retainedPauseDuration = self.audioRetainedPauseDuration;

    self.audioSilenceDetectionRunning = YES;
    self.audioSilenceDetectionSequence = nil;
    self.audioSilenceDetectionTimelineFingerprint = nil;
    self.detectSilencesButton.enabled = NO;
    self.deleteSilencesButton.enabled = NO;
    self.silencePresetPopup.enabled = NO;
    self.silenceSettingsButton.enabled = NO;
    self.spinner.hidden = NO;
    [self.spinner startAnimation:nil];
    [self updateStatusUI:@"Confirming silence with Silero + FFmpeg..."];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *clipsByPath = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSNumber *> *durationsByPath = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *sourcesByItem = [NSMutableDictionary dictionary];
        __block NSString *lastError = nil;
        double timelineDuration = 0.0;
        for (NSDictionary *clipInfo in clipInfos) {
            NSURL *url = clipInfo[@"mediaURL"];
            NSString *path = url.path;
            if (path.length == 0) continue;
            if (!clipsByPath[path]) clipsByPath[path] = [NSMutableArray array];
            [clipsByPath[path] addObject:clipInfo];
            NSString *itemKey = [NSString stringWithFormat:@"%.9f|%.9f",
                [clipInfo[@"timelineItemStart"] doubleValue], [clipInfo[@"timelineItemDuration"] doubleValue]];
            if (!sourcesByItem[itemKey]) sourcesByItem[itemKey] = [NSMutableSet set];
            [sourcesByItem[itemKey] addObject:path];
            double neededExtent = [clipInfo[@"audioFileStart"] doubleValue] + [clipInfo[@"duration"] doubleValue];
            double declaredDuration = [clipInfo[@"sourceDuration"] doubleValue];
            if (declaredDuration > 0.0 && neededExtent > declaredDuration + 0.05) {
                lastError = [NSString stringWithFormat:@"Source audio range exceeds decoded duration for %@", path.lastPathComponent];
                continue;
            }
            // Analyze only the source extent used by timeline placements. A
            // long video resource must not make a short audio edit fail or
            // spend minutes decoding unrelated tail media.
            durationsByPath[path] = @(MAX(neededExtent, [durationsByPath[path] doubleValue]));
            timelineDuration = MAX(timelineDuration, [clipInfo[@"sequenceDuration"] doubleValue]);
            timelineDuration = MAX(timelineDuration,
                [clipInfo[@"timelineStart"] doubleValue] + [clipInfo[@"duration"] doubleValue]);
        }

        NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *confirmedByPlacement = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *placementsByItem = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSDictionary *> *coverageByPlacement = [NSMutableDictionary dictionary];
        __block NSUInteger uncertainCount = 0;
        __block BOOL deepEvidenceUsed = NO;
        NSMutableArray<NSDictionary *> *uncertaintyEvidence = [NSMutableArray array];
        for (NSString *path in clipsByPath) {
            double sourceDuration = [durationsByPath[path] doubleValue];
            if (sourceDuration <= 0.0) continue;
            // Normal agreement or sustained deep quiet can confirm a pause.
            // Other detector disagreement remains protected.
            NSArray *energySilence = [self ffmpegSilencesForPath:path trimStart:0.0 duration:sourceDuration
                threshold:energyThresholdDB minDuration:0.01 ffmpeg:ffmpegPath error:&lastError];
            if (!energySilence) break;
            // Join sub-frame noise spikes before enforcing the user's pause
            // duration. Filtering in FFmpeg first loses the short trailing
            // piece of an otherwise continuous pause after a transient.
            energySilence = SpliceKitTranscript_mergeTimeRanges(energySilence, 0.005);
            NSString *deepError = nil;
            // Require at least 6 dB of extra quiet relative to the chosen
            // energy gate, and never a corroboration threshold above -45 dB.
            // A fixed -50 dB gate misses room-tone pauses on camera recordings.
            double corroborationDB = MIN(-45.0, energyThresholdDB - 6.0);
            NSArray *deepSilence = [self ffmpegSilencesForPath:path trimStart:0.0 duration:sourceDuration
                threshold:corroborationDB minDuration:0.01 ffmpeg:ffmpegPath error:&deepError];
            // Do not bridge sounds in the evidence used to override weak VAD.
            if (deepSilence) deepSilence = SpliceKitTranscript_mergeTimeRanges(deepSilence, 0.0);
            double analyzedDuration = 0.0;
            NSArray *clearSpeech = nil;
            NSArray *speech = [self vadSpeechForPath:path detector:vadPath
                threshold:vadThreshold duration:sourceDuration analyzedDuration:&analyzedDuration
                clearSpeech:&clearSpeech error:&lastError];
            if (!speech) break;
            // Bound both ordinary and deep-quiet evidence to decoded audio.
            // Deep corroboration must not bypass protection of the missing tail.
            NSArray *analyzedRange = @[@{@"start": @0.0, @"end": @(analyzedDuration)}];
            energySilence = SpliceKitTranscript_intersectTimeRanges(energySilence, analyzedRange);
            if (deepSilence) deepSilence = SpliceKitTranscript_intersectTimeRanges(deepSilence, analyzedRange);
            NSMutableArray *protectedSpeech = [speech mutableCopy];
            [protectedSpeech addObjectsFromArray:clearSpeech];
            NSDictionary *evidence = SpliceKitTranscript_planSilenceEvidence(
                energySilence, protectedSpeech, analyzedDuration, minimumVoiceEvidence);
            NSMutableArray *confirmedSilence = [evidence[@"confirmed"] mutableCopy];
            NSArray *deepConfirmed = @[];
            if (deepSilence) {
                deepConfirmed = SpliceKitTranscript_resolveDeepQuiet(
                    energySilence, deepSilence, clearSpeech, analyzedDuration, minimumPauseDuration);
                [confirmedSilence addObjectsFromArray:deepConfirmed];
                confirmedSilence = [SpliceKitTranscript_mergeTimeRanges(confirmedSilence, 0.0) mutableCopy];
            }
            NSArray *unresolved = SpliceKitTranscript_intersectTimeRanges(
                evidence[@"uncertain"], SpliceKitTranscript_complementTimeRanges(
                    deepConfirmed, 0.0, analyzedDuration));
            uncertainCount += unresolved.count;
            for (NSDictionary *range in unresolved) {
                [uncertaintyEvidence addObject:@{@"source": path,
                    @"start": range[@"start"], @"end": range[@"end"],
                    @"reason": @"FFmpeg and VAD disagree"}];
            }
            if (evidence[@"error"]) {
                lastError = evidence[@"error"];
                break;
            }

            for (NSDictionary *clipInfo in clipsByPath[path]) {
                double fileStart = [clipInfo[@"audioFileStart"] doubleValue];
                double duration = [clipInfo[@"duration"] doubleValue];
                double fileEnd = fileStart + duration;
                double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
                NSString *itemKey = [NSString stringWithFormat:@"%.9f|%.9f",
                    [clipInfo[@"timelineItemStart"] doubleValue], [clipInfo[@"timelineItemDuration"] doubleValue]];
                NSString *placementKey = [NSString stringWithFormat:@"%@|%.9f|%.9f", path,
                    [clipInfo[@"timelineStart"] doubleValue], fileStart];
                if (!placementsByItem[itemKey]) placementsByItem[itemKey] = [NSMutableSet set];
                [placementsByItem[itemKey] addObject:placementKey];
                coverageByPlacement[placementKey] = @{
                    @"start": @(timelineStart), @"end": @(timelineStart + duration)
                };
                // Initialize every placement, including an empty detector mask.
                // An empty source must constrain only its own synchronized item.
                if (!confirmedByPlacement[placementKey]) confirmedByPlacement[placementKey] = [NSMutableArray array];
                for (NSDictionary *quiet in confirmedSilence) {
                    NSDictionary *mapped = SpliceKitTranscript_mapSilenceCut(quiet,
                        fileStart, fileEnd, timelineStart, minimumPauseDuration,
                        voicePadding, retainedPauseDuration);
                    if (!mapped) continue;
                    double quietStart = [quiet[@"start"] doubleValue];
                    double quietEnd = [quiet[@"end"] doubleValue];
                    BOOL deepUsed = NO;
                    for (NSDictionary *deepRange in deepConfirmed) {
                        if (MAX(quietStart, [deepRange[@"start"] doubleValue]) <
                            MIN(quietEnd, [deepRange[@"end"] doubleValue])) {
                            deepUsed = YES; break;
                        }
                    }
                    if (deepUsed) deepEvidenceUsed = YES;
                    [confirmedByPlacement[placementKey] addObject:@{
                        @"source": path,
                        @"start": mapped[@"start"],
                        @"end": mapped[@"end"],
                        @"deepEvidence": @(deepUsed),
                    }];
                }
            }
        }

        NSArray *mappedConfirmedSilence = SpliceKitTranscript_combineSilencePlacements(
            placementsByItem, coverageByPlacement, confirmedByPlacement);
        if (!lastError && mappedConfirmedSilence.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateStatusUI:@"Verifying cut boundaries against timeline playback audio..."];
            });
            NSDictionary *mix = [[SpliceKitCaptionPanel sharedPanel] renderTimelineAudioMixForDiagnostics];
            NSString *mixPath = mix[@"path"];
            if (mix[@"error"] || mixPath.length == 0) {
                lastError = mix[@"error"] ?: @"Unable to verify timeline playback audio; preserving source";
            } else {
                @try {
                    double mixDuration = [mix[@"duration"] doubleValue];
                    double mixAnalyzedDuration = 0.0;
                    NSArray *mixCore = nil;
                    NSArray *mixSpeech = [self vadSpeechForPath:mixPath detector:vadPath threshold:vadThreshold
                        duration:mixDuration analyzedDuration:&mixAnalyzedDuration clearSpeech:&mixCore error:&lastError];
                    NSArray *mixQuiet = mixSpeech ? [self ffmpegSilencesForPath:mixPath trimStart:0 duration:mixDuration
                        threshold:energyThresholdDB minDuration:0.01 ffmpeg:ffmpegPath error:&lastError] : nil;
                    if (!mixSpeech || !mixQuiet || fabs(mixDuration - timelineDuration) > exactFrameDuration) {
                        lastError = lastError ?: @"Timeline playback audio could not be verified; run Detect Silences again";
                    } else {
                        mappedConfirmedSilence = SpliceKitTranscript_verifyCutsAgainstMix(
                            mappedConfirmedSilence, mixQuiet, mixCore, mixAnalyzedDuration, voicePadding);
                        SpliceKit_log(@"[Transcript] Playback mix verified %lu cut ranges with %.0f ms speech protection",
                            (unsigned long)mappedConfirmedSilence.count, voicePadding * 1000.0);
                    }
                } @finally {
                    [[NSFileManager defaultManager] removeItemAtPath:mixPath.stringByDeletingLastPathComponent error:nil];
                }
            }
        }
        // Never derive candidates as the complement of protected speech.
        // Unanalysed gaps and detector disagreements must remain untouched.
        NSArray *logicalCandidates = lastError ? @[] :
            SpliceKitTranscript_mergeTimeRanges(mappedConfirmedSilence, 0.0);

        // One delete operation must resolve to one exact primary-storyline
        // object. Split a non-voice range at every original item boundary so a
        // pause spanning an edit never becomes an ambiguous multi-item delete.
        NSMutableSet<NSNumber *> *boundarySet = [NSMutableSet set];
        for (NSDictionary *clipInfo in clipInfos) {
            double itemStart = [clipInfo[@"timelineItemStart"] doubleValue];
            double itemDuration = [clipInfo[@"timelineItemDuration"] doubleValue];
            if (itemDuration <= 0.0) continue;
            if (itemStart > 0.0 && itemStart < timelineDuration) [boundarySet addObject:@(itemStart)];
            double itemEnd = itemStart + itemDuration;
            if (itemEnd > 0.0 && itemEnd < timelineDuration) [boundarySet addObject:@(itemEnd)];
        }
        NSArray<NSNumber *> *itemBoundaries = [[boundarySet allObjects]
            sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray<NSDictionary *> *rawCandidates = [NSMutableArray array];
        for (NSDictionary *candidate in logicalCandidates) {
            double cursor = [candidate[@"start"] doubleValue];
            double candidateEnd = [candidate[@"end"] doubleValue];
            for (NSNumber *boundaryNumber in itemBoundaries) {
                double boundary = boundaryNumber.doubleValue;
                if (boundary <= cursor + 1e-9) continue;
                if (boundary >= candidateEnd - 1e-9) break;
                [rawCandidates addObject:@{@"start": @(cursor), @"end": @(boundary)}];
                cursor = boundary;
            }
            if (candidateEnd > cursor + 1e-9) {
                [rawCandidates addObject:@{@"start": @(cursor), @"end": @(candidateEnd)}];
            }
        }

        NSMutableArray<SpliceKitTranscriptSilence *> *detected = [NSMutableArray array];
        NSUInteger confirmedCount = 0;
        double removableDuration = 0.0;
        double frameDuration = exactFrameDuration;
        for (NSDictionary *candidate in rawCandidates) {
            // Round the non-voice range inward so a cut never crosses the
            // frame-aware voice-edge protection applied above.
            double start = ceil(([candidate[@"start"] doubleValue] / frameDuration) - 1e-9) * frameDuration;
            double end = floor(([candidate[@"end"] doubleValue] / frameDuration) + 1e-9) * frameDuration;
            start = MAX(0.0, start);
            end = MIN(timelineDuration, end);
            if (end - start < frameDuration - 1e-6) continue;
            SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
            silence.startTime = start;
            silence.endTime = end;
            silence.duration = end - start;
            silence.audioDetected = YES;
            // Agreement is represented explicitly; confidence remains a
            // compatibility field and is not an invented probability.
            silence.confidence = -1.0; // agreement is a gate, not a probability
            silence.evidence = deepEvidenceUsed
                ? @"Source quiet + deep quiet corroboration; playback mix quiet and speech handles verified"
                : @"Source quiet + VAD non-speech; playback mix quiet and speech handles verified";
            silence.confirmed = YES;
            silence.selectedForRemoval = YES;
            silence.afterWordIndex = NSNotFound;
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (word.endTime <= silence.startTime) silence.afterWordIndex = word.wordIndex;
                else break;
            }
            if (silence.selectedForRemoval) {
                confirmedCount++;
                removableDuration += silence.duration;
            }
            [detected addObject:silence];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            id activeTimeline = [self getActiveTimelineModule];
            id activeSequence = [activeTimeline respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(activeTimeline, @selector(sequence)) : nil;
            if (activeSequence != detectionSequence) {
                [self.mutableSilences removeAllObjects];
                self.audioSilenceDetectionRunning = NO;
                self.audioSilenceDetectionSequence = nil;
                self.audioSilenceDetectionTimelineFingerprint = nil;
                self.detectSilencesButton.enabled = YES;
                self.deleteSilencesButton.enabled = NO;
                self.silencePresetPopup.enabled = YES;
                self.silenceSettingsButton.enabled = YES;
                self.spinner.hidden = YES;
                [self.spinner stopAnimation:nil];
                NSString *staleError = @"Timeline changed during silence analysis; run Detect Silences again";
                [self updateStatusUI:staleError];
                if (completion) completion(@{@"status": @"error", @"error": staleError});
                return;
            }
            [self.mutableSilences removeAllObjects];
            [self.mutableSilences addObjectsFromArray:detected];
            self.audioSilenceDetectionRunning = NO;
            self.audioSilenceDetectionSequence = detectionSequence;
            self.audioSilenceDetectionTimelineFingerprint = detectionFingerprint;
            self.audioSilenceDetectionSettingsFingerprint = settingsFingerprint;
            self.audioSilenceUncertaintyCount = uncertainCount;
            self.audioSilenceUncertaintyEvidence = uncertaintyEvidence;
            self.detectSilencesButton.enabled = YES;
            self.silencePresetPopup.enabled = YES;
            self.silenceSettingsButton.enabled = YES;
            self.deleteSilencesButton.enabled = confirmedCount > 0;
            self.deleteSilencesButton.title = [NSString stringWithFormat:@"Remove %lu (%.0fs)",
                (unsigned long)confirmedCount, removableDuration];
            self.spinner.hidden = YES;
            [self.spinner stopAnimation:nil];
            [self rebuildTextView];
            NSString *status = [NSString stringWithFormat:
                @"%lu silence ranges — %.1fs removable, %.0f ms voice protection",
                (unsigned long)confirmedCount, removableDuration, voicePadding * 1000.0];
            if (lastError.length > 0) status = lastError;
            [self updateStatusUI:status];
            NSDictionary *result = @{
                @"status": lastError ? @"error" : @"ok",
                @"detectedCount": @(detected.count),
                @"confirmedCount": @(confirmedCount),
                @"reviewCount": @0,
                @"uncertainCount": @(uncertainCount),
                @"removableDuration": @(removableDuration),
                @"energyThresholdDB": @(energyThresholdDB),
                @"vadThreshold": @(vadThreshold),
                @"voicePadding": @(voicePadding),
                @"minimumEvidence": @(minimumVoiceEvidence),
                @"sourceCount": @(clipsByPath.count),
            };
            if (completion) completion(result);
        });
    });
}

- (void)detectSilences {
    [self.mutableSilences removeAllObjects];

    @synchronized (self.mutableWords) {
        if (self.mutableWords.count < 2) return;

        // Compute median word duration to detect silence absorption.
        // Some engines (especially Parakeet) extend a word's endTime through trailing
        // silence instead of leaving a gap, making pauses invisible to gap-only detection.
        NSMutableArray<NSNumber *> *durations = [NSMutableArray arrayWithCapacity:self.mutableWords.count];
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [durations addObject:@(word.duration)];
        }
        [durations sortUsingSelector:@selector(compare:)];
        double medianDuration = [durations[durations.count / 2] doubleValue];
        // Use 75th percentile as a more robust estimate of "normal" word length
        double p75Duration = [durations[(NSUInteger)(durations.count * 0.75)] doubleValue];

        // Words longer than 2x the 75th percentile are suspicious — likely contain
        // absorbed silence. Previous threshold of MAX(3x median, 1.0) was too aggressive
        // and missed pauses absorbed into 0.5-0.9s words.
        double suspectThreshold = MAX(p75Duration * 2.0, self.silenceThreshold * 2.0);

        // Phase 1: Also compute start-to-start intervals to detect silence in engines
        // that produce contiguous timestamps (endTime[i] == startTime[i+1]) with no gaps.
        // A large start-to-start interval relative to typical speech rate implies a pause.
        NSMutableArray<NSNumber *> *intervals = [NSMutableArray arrayWithCapacity:self.mutableWords.count - 1];
        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            double interval = self.mutableWords[i + 1].startTime - self.mutableWords[i].startTime;
            if (interval > 0) [intervals addObject:@(interval)];
        }
        [intervals sortUsingSelector:@selector(compare:)];
        double medianInterval = intervals.count > 0 ? [intervals[intervals.count / 2] doubleValue] : 0;

        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            SpliceKitTranscriptWord *current = self.mutableWords[i];
            SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
            BOOL silenceAdded = NO;

            // Standard inter-word gap detection
            double gap = next.startTime - current.endTime;
            if (gap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = current.endTime;
                silence.endTime = next.startTime;
                silence.duration = gap;
                silence.afterWordIndex = i;
                [self.mutableSilences addObject:silence];
                silenceAdded = YES;
            }

            // Intra-word silence detection: if a word is suspiciously long, the tail
            // portion beyond a typical word duration is likely absorbed silence.
            if (!silenceAdded && current.duration >= suspectThreshold) {
                double estimatedSpeechEnd = current.startTime + medianDuration;
                double intraGap = current.endTime - estimatedSpeechEnd;
                if (intraGap >= self.silenceThreshold) {
                    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                    silence.startTime = estimatedSpeechEnd;
                    silence.endTime = current.endTime;
                    silence.duration = intraGap;
                    silence.afterWordIndex = i;
                    silence.inferred = YES;
                    [self.mutableSilences addObject:silence];
                    silenceAdded = YES;
                }
            }

            // Phase 2: Start-to-start interval detection for contiguous-timestamp engines.
            // If gap was 0 (no inter-word gap) and no intra-word silence was found,
            // check if the interval between word starts is abnormally long.
            if (!silenceAdded && medianInterval > 0) {
                double interval = next.startTime - current.startTime;
                // An interval > 2.5x median with duration >= threshold indicates a pause
                // absorbed into contiguous timing
                if (interval > medianInterval * 2.5 && interval - medianDuration >= self.silenceThreshold) {
                    double silenceStart = current.startTime + medianDuration;
                    double silenceDuration = next.startTime - silenceStart;
                    if (silenceDuration >= self.silenceThreshold) {
                        SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                        silence.startTime = silenceStart;
                        silence.endTime = next.startTime;
                        silence.duration = silenceDuration;
                        silence.afterWordIndex = i;
                        silence.inferred = YES;
                        [self.mutableSilences addObject:silence];
                    }
                }
            }
        }

        // Check last word too
        SpliceKitTranscriptWord *lastWord = self.mutableWords.lastObject;
        if (lastWord.duration >= suspectThreshold) {
            double estimatedSpeechEnd = lastWord.startTime + medianDuration;
            double intraGap = lastWord.endTime - estimatedSpeechEnd;
            if (intraGap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = estimatedSpeechEnd;
                silence.endTime = lastWord.endTime;
                silence.duration = intraGap;
                silence.afterWordIndex = self.mutableWords.count - 1;
                silence.inferred = YES;
                [self.mutableSilences addObject:silence];
            }
        }

        // Sort by start time since intra-word silences may interleave with gap silences
        [self.mutableSilences sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
            return [@(a.startTime) compare:@(b.startTime)];
        }];
    }

    SpliceKit_log(@"[Transcript] Detected %lu silences (threshold: %.2fs, suspectThreshold: %.2fs)",
                  (unsigned long)self.mutableSilences.count, self.silenceThreshold,
                  self.silenceThreshold * 2.0);
}

- (void)redetectSilencesAndRefreshUI {
    [self detectSilences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    });
}

#pragma mark - Speaker Assignment

- (void)assignSpeakers {
    // If speaker diarization provided real labels, keep them.
    // Fill gaps: short runs of "Unknown" between the same speaker inherit that speaker.
    // This is standard diarization cleanup — the diarizer often drops confidence on
    // 1-2 word fragments at sentence boundaries, creating noise in the display.
    // Users can always manually override via setSpeaker:forWordsFrom:count:.
    @synchronized (self.mutableWords) {
        NSUInteger count = self.mutableWords.count;
        if (count == 0) return;

        // Pass 1: fill empty/nil speakers with "Unknown"
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (!word.speaker || word.speaker.length == 0) {
                word.speaker = @"Unknown";
            }
        }

        // Pass 2: propagate known speakers to neighboring "Unknown" runs.
        // For each run of Unknown words, if the speakers before and after the run
        // are the same, assign that speaker to the entire run. If only one side
        // has a known speaker, use that. This merges fragments like:
        //   Speaker 1 | Unknown | Speaker 1  →  Speaker 1 | Speaker 1 | Speaker 1
        NSUInteger i = 0;
        while (i < count) {
            if ([self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                // Find the end of this Unknown run
                NSUInteger runStart = i;
                while (i < count && [self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                    i++;
                }
                NSUInteger runEnd = i; // exclusive
                NSUInteger runLen = runEnd - runStart;

                // Get speakers before and after the run
                NSString *before = (runStart > 0) ? self.mutableWords[runStart - 1].speaker : nil;
                NSString *after = (runEnd < count) ? self.mutableWords[runEnd].speaker : nil;
                BOOL beforeKnown = before && ![before isEqualToString:@"Unknown"];
                BOOL afterKnown = after && ![after isEqualToString:@"Unknown"];

                NSString *assign = nil;
                if (beforeKnown && afterKnown && [before isEqualToString:after]) {
                    // Same speaker on both sides — merge
                    assign = before;
                } else if (runLen <= 3) {
                    // Short run (1-3 words) — assign from whichever side is known
                    if (beforeKnown) assign = before;
                    else if (afterKnown) assign = after;
                }

                if (assign) {
                    for (NSUInteger j = runStart; j < runEnd; j++) {
                        self.mutableWords[j].speaker = assign;
                    }
                }
            } else {
                i++;
            }
        }
    }
}

- (void)setSpeaker:(NSString *)speaker forWordsFrom:(NSUInteger)startIndex count:(NSUInteger)count {
    [self ensurePersistedStateLoaded];

    @synchronized (self.mutableWords) {
        NSUInteger end = MIN(startIndex + count, self.mutableWords.count);
        for (NSUInteger i = startIndex; i < end; i++) {
            self.mutableWords[i].speaker = speaker;
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
    });
}

#pragma mark - Media URL Discovery

- (NSURL *)getMediaURLForClip:(id)clip {
    // Chain 1: clip.media.originalMediaURL
    @try {
        if ([clip respondsToSelector:NSSelectorFromString(@"media")]) {
            id media = ((id (*)(id, SEL))objc_msgSend)(clip, NSSelectorFromString(@"media"));
            if (media) {
                SEL omSel = NSSelectorFromString(@"originalMediaURL");
                if ([media respondsToSelector:omSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(media, omSel);
                    if (url && [url isKindOfClass:[NSURL class]]) return url;
                }

                SEL omrSel = NSSelectorFromString(@"originalMediaRep");
                if ([media respondsToSelector:omrSel]) {
                    id rep = ((id (*)(id, SEL))objc_msgSend)(media, omrSel);
                    if (rep) {
                        SEL fuSel = NSSelectorFromString(@"fileURLs");
                        if ([rep respondsToSelector:fuSel]) {
                            id urls = ((id (*)(id, SEL))objc_msgSend)(rep, fuSel);
                            if ([urls isKindOfClass:[NSArray class]] && [(NSArray *)urls count] > 0) {
                                id url = [(NSArray *)urls firstObject];
                                if ([url isKindOfClass:[NSURL class]]) return url;
                            }
                        }
                        SEL urlSel = NSSelectorFromString(@"URL");
                        if ([rep respondsToSelector:urlSel]) {
                            id url = ((id (*)(id, SEL))objc_msgSend)(rep, urlSel);
                            if ([url isKindOfClass:[NSURL class]]) return url;
                        }
                    }
                }

                SEL crSel = NSSelectorFromString(@"currentRep");
                if ([media respondsToSelector:crSel]) {
                    id rep = ((id (*)(id, SEL))objc_msgSend)(media, crSel);
                    if (rep) {
                        SEL fuSel = NSSelectorFromString(@"fileURLs");
                        if ([rep respondsToSelector:fuSel]) {
                            id urls = ((id (*)(id, SEL))objc_msgSend)(rep, fuSel);
                            if ([urls isKindOfClass:[NSArray class]] && [(NSArray *)urls count] > 0) {
                                id url = [(NSArray *)urls firstObject];
                                if ([url isKindOfClass:[NSURL class]]) return url;
                            }
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 1): %@", e.reason);
    }

    // Chain 1b: FFAnchoredClip -> clipRef (FFClipRef) -> assets -> FFAsset -> originalMediaURL
    // FFAnchoredClip is a media reference, not a container. Its .media returns FFClipRef
    // which doesn't have file URLs directly, but its .assets set contains FFAsset objects.
    @try {
        SEL clipRefSel = NSSelectorFromString(@"clipRef");
        if ([clip respondsToSelector:clipRefSel]) {
            id clipRef = ((id (*)(id, SEL))objc_msgSend)(clip, clipRefSel);
            if (clipRef) {
                SEL assetsSel = NSSelectorFromString(@"assets");
                if ([clipRef respondsToSelector:assetsSel]) {
                    id assets = ((id (*)(id, SEL))objc_msgSend)(clipRef, assetsSel);
                    NSArray *assetArray = nil;
                    if ([assets isKindOfClass:[NSSet class]]) assetArray = [(NSSet *)assets allObjects];
                    else if ([assets isKindOfClass:[NSArray class]]) assetArray = assets;
                    for (id asset in assetArray) {
                        SEL omSel = NSSelectorFromString(@"originalMediaURL");
                        if ([asset respondsToSelector:omSel]) {
                            id url = ((id (*)(id, SEL))objc_msgSend)(asset, omSel);
                            if ([url isKindOfClass:[NSURL class]]) return url;
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 1b clipRef): %@", e.reason);
    }

    // Chain 2: clip.assetMediaReference -> resolvedURL
    @try {
        SEL amrSel = NSSelectorFromString(@"assetMediaReference");
        if ([clip respondsToSelector:amrSel]) {
            id ref = ((id (*)(id, SEL))objc_msgSend)(clip, amrSel);
            if (ref) {
                SEL ruSel = NSSelectorFromString(@"resolvedURL");
                if ([ref respondsToSelector:ruSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(ref, ruSel);
                    if ([url isKindOfClass:[NSURL class]]) return url;
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 2): %@", e.reason);
    }

    // Chain 3: KVC path clip.media.fileURL
    @try {
        id url = [clip valueForKeyPath:@"media.fileURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    // Chain 4: KVC path clip.clipInPlace.asset.originalMediaURL
    @try {
        id url = [clip valueForKeyPath:@"clipInPlace.asset.originalMediaURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    // Chain 5: iterate properties looking for NSURL
    @try {
        if ([clip respondsToSelector:NSSelectorFromString(@"media")]) {
            id media = ((id (*)(id, SEL))objc_msgSend)(clip, NSSelectorFromString(@"media"));
            if (media) {
                unsigned int propCount = 0;
                Class cls = [media class];
                while (cls && cls != [NSObject class]) {
                    objc_property_t *props = class_copyPropertyList(cls, &propCount);
                    for (unsigned int i = 0; i < propCount; i++) {
                        NSString *propName = @(property_getName(props[i]));
                        if ([propName.lowercaseString containsString:@"url"] ||
                            [propName.lowercaseString containsString:@"path"] ||
                            [propName.lowercaseString containsString:@"file"]) {
                            @try {
                                id val = [media valueForKey:propName];
                                if ([val isKindOfClass:[NSURL class]]) {
                                    free(props);
                                    return val;
                                }
                                if ([val isKindOfClass:[NSString class]] &&
                                    [(NSString *)val hasPrefix:@"/"]) {
                                    NSURL *url = [NSURL fileURLWithPath:val];
                                    if ([[NSFileManager defaultManager] fileExistsAtPath:val]) {
                                        free(props);
                                        return url;
                                    }
                                }
                            } @catch (NSException *e) {}
                        }
                    }
                    free(props);
                    cls = class_getSuperclass(cls);
                }
            }
        }
    } @catch (NSException *e) {}

    return nil;
}

#pragma mark - Speech Transcription

- (void)transcribeAudioFile:(NSURL *)audioURL
              timelineStart:(double)timelineStart
                  trimStart:(double)trimStart
               trimDuration:(double)trimDuration
                 clipHandle:(NSString *)clipHandle
                 completion:(void(^)(NSArray<SpliceKitTranscriptWord *> *, NSError *))completion {

    if (!SFSpeechRecognizerClass || !SFSpeechURLRecognitionRequestClass) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"Speech framework not available"}]);
        return;
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:audioURL.path]) {
        SpliceKit_log(@"[Transcript] File not found: %@", audioURL.path);
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"Media file not found"}]);
        return;
    }

    SpliceKit_log(@"[Transcript] Transcribing: %@ (timeline:%.2f, trim:%.2f, dur:%.2f)",
                  audioURL.lastPathComponent, timelineStart, trimStart, trimDuration);

    id recognizer = ((id (*)(id, SEL, id))objc_msgSend)(
        [SFSpeechRecognizerClass alloc],
        NSSelectorFromString(@"initWithLocale:"),
        [NSLocale localeWithLocaleIdentifier:@"en-US"]);

    if (!recognizer) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:3
            userInfo:@{NSLocalizedDescriptionKey: @"Could not create speech recognizer"}]);
        return;
    }

    BOOL isAvailable = ((BOOL (*)(id, SEL))objc_msgSend)(recognizer, NSSelectorFromString(@"isAvailable"));
    if (!isAvailable) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:4
            userInfo:@{NSLocalizedDescriptionKey: @"Speech recognizer not available"}]);
        return;
    }

    id request = ((id (*)(id, SEL, id))objc_msgSend)(
        [SFSpeechURLRecognitionRequestClass alloc],
        NSSelectorFromString(@"initWithURL:"),
        audioURL);

    if (!request) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:5
            userInfo:@{NSLocalizedDescriptionKey: @"Could not create recognition request"}]);
        return;
    }

    // Enable partial results so we get streaming progress for long clips
    ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
        NSSelectorFromString(@"setShouldReportPartialResults:"), YES);

    // Use on-device recognition — faster, no network needed, and avoids stricter
    // authorization requirements that can prevent the app from appearing in Settings
    SEL onDeviceSel = NSSelectorFromString(@"setRequiresOnDeviceRecognition:");
    if ([request respondsToSelector:onDeviceSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request, onDeviceSel, YES);
    }

    // macOS 26+: Enable speaker diarization if user opted in
    __block BOOL useSpeakerDiarization = NO;
    if (self.speakerDetectionEnabled && SpliceKitTranscript_isSpeakerDiarizationAvailable()) {
        SEL speakerSel = NSSelectorFromString(@"setAddsSpeakerAttribution:");
        if ([request respondsToSelector:speakerSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(request, speakerSel, YES);
            useSpeakerDiarization = YES;
            SpliceKit_log(@"[Transcript] Speaker diarization enabled (macOS 26+)");
        } else {
            SpliceKit_log(@"[Transcript] Speaker diarization selector not available on this request");
        }
    }

    // Track last partial word count for progress updates
    __block NSUInteger lastPartialCount = 0;

    SEL taskSel = NSSelectorFromString(@"recognitionTaskWithRequest:resultHandler:");
    ((id (*)(id, SEL, id, id))objc_msgSend)(recognizer, taskSel, request,
        ^(id result, NSError *error) {
            if (error && !result) {
                completion(nil, error);
                return;
            }

            BOOL isFinal = ((BOOL (*)(id, SEL))objc_msgSend)(result, NSSelectorFromString(@"isFinal"));

            id transcription = ((id (*)(id, SEL))objc_msgSend)(result,
                NSSelectorFromString(@"bestTranscription"));
            if (!transcription) {
                if (isFinal) completion(@[], nil);
                return;
            }

            id segments = ((id (*)(id, SEL))objc_msgSend)(transcription,
                NSSelectorFromString(@"segments"));
            if (!segments || ![segments isKindOfClass:[NSArray class]]) {
                if (isFinal) completion(@[], nil);
                return;
            }

            NSUInteger segCount = [(NSArray *)segments count];

            // Update progress on partial results (throttled to every 10 new words)
            if (!isFinal) {
                if (segCount > lastPartialCount + 10) {
                    lastPartialCount = segCount;
                    // Estimate progress based on latest word timestamp vs clip duration
                    double latestTime = 0;
                    if (segCount > 0) {
                        id lastSeg = [(NSArray *)segments lastObject];
                        latestTime = ((double (*)(id, SEL))objc_msgSend)(lastSeg,
                            NSSelectorFromString(@"timestamp"));
                    }
                    double progressFraction = (trimDuration > 0) ? (latestTime - trimStart) / trimDuration : 0;
                    progressFraction = MIN(MAX(progressFraction, 0), 0.99);

                    dispatch_async(dispatch_get_main_queue(), ^{
                        self.progressBar.indeterminate = NO;
                        self.progressBar.doubleValue = progressFraction;
                        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing... %lu words (%.0f%%)",
                            (unsigned long)segCount, progressFraction * 100]];
                    });
                }
                return; // Wait for final result
            }

            // Final result — extract all words
            NSMutableArray<SpliceKitTranscriptWord *> *words = [NSMutableArray array];
            NSMutableSet *speakerNames = [NSMutableSet set];

            for (id segment in (NSArray *)segments) {
                NSString *text = ((id (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"substring"));
                double timestamp = ((double (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"timestamp"));
                double duration = ((double (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"duration"));
                float confidence = ((float (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"confidence"));

                // macOS 26+: Extract speaker label from segment
                NSString *speakerLabel = @"Unknown";
                if (useSpeakerDiarization) {
                    // Try speakerAttribution property (SFSpeakerAttribution object)
                    SEL attrSel = NSSelectorFromString(@"speakerAttribution");
                    if ([segment respondsToSelector:attrSel]) {
                        id attribution = ((id (*)(id, SEL))objc_msgSend)(segment, attrSel);
                        if (attribution) {
                            // SFSpeakerAttribution has a 'speaker' property (SFSpeaker)
                            SEL speakerSel = NSSelectorFromString(@"speaker");
                            if ([attribution respondsToSelector:speakerSel]) {
                                id speaker = ((id (*)(id, SEL))objc_msgSend)(attribution, speakerSel);
                                if (speaker) {
                                    // SFSpeaker has identifier/name
                                    SEL nameSel = NSSelectorFromString(@"identifier");
                                    if ([speaker respondsToSelector:nameSel]) {
                                        NSString *name = ((id (*)(id, SEL))objc_msgSend)(speaker, nameSel);
                                        if (name.length > 0) {
                                            speakerLabel = [NSString stringWithFormat:@"Speaker %@", name];
                                        }
                                    }
                                    if ([speakerLabel isEqualToString:@"Unknown"]) {
                                        // Fallback: try description or displayName
                                        SEL dispSel = NSSelectorFromString(@"displayName");
                                        if ([speaker respondsToSelector:dispSel]) {
                                            NSString *dn = ((id (*)(id, SEL))objc_msgSend)(speaker, dispSel);
                                            if (dn.length > 0) speakerLabel = dn;
                                        }
                                    }
                                }
                            }
                            // Fallback: attribution might directly have speakerIdentifier
                            if ([speakerLabel isEqualToString:@"Unknown"]) {
                                SEL idSel = NSSelectorFromString(@"speakerIdentifier");
                                if ([attribution respondsToSelector:idSel]) {
                                    NSString *sid = ((id (*)(id, SEL))objc_msgSend)(attribution, idSel);
                                    if (sid.length > 0) {
                                        speakerLabel = [NSString stringWithFormat:@"Speaker %@", sid];
                                    }
                                }
                            }
                        }
                    }
                    [speakerNames addObject:speakerLabel];
                }

                if (timestamp >= trimStart && timestamp < trimStart + trimDuration) {
                    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                    word.text = text;
                    word.startTime = timelineStart + (timestamp - trimStart);
                    word.duration = MIN(duration, (trimStart + trimDuration) - timestamp);
                    word.confidence = confidence;
                    word.clipHandle = clipHandle;
                    word.clipTimelineStart = timelineStart;
                    word.sourceMediaOffset = trimStart;
                    word.sourceMediaTime = timestamp; // raw time in source file (immutable)
                    word.sourceMediaPath = audioURL.path;
                    word.speaker = speakerLabel;
                    [words addObject:word];
                }
            }

            if (useSpeakerDiarization) {
                SpliceKit_log(@"[Transcript] Got %lu words with %lu unique speakers from segments",
                    (unsigned long)words.count, (unsigned long)speakerNames.count);
            } else {
                SpliceKit_log(@"[Transcript] Got %lu words from segments", (unsigned long)words.count);
            }
            completion(words, nil);
        });
}

- (void)transcribeFromURL:(NSURL *)audioURL {
    [self transcribeFromURL:audioURL timelineStart:0 trimStart:0 trimDuration:HUGE_VAL];
}

- (void)transcribeFromURL:(NSURL *)audioURL
       timelineStart:(double)timelineStart
       trimStart:(double)trimStart
       trimDuration:(double)trimDuration {

    SpliceKit_log(@"[Transcript] Transcribing file: %@", audioURL.path);

    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Transcribing audio file..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
        if (!authorized) {
            [self openSpeechRecognitionSettings];
            [self setErrorState:@"Speech recognition not authorized. Opening System Settings..."];
            return;
        }

        [self.mutableWords removeAllObjects];
        [self.mutableSilences removeAllObjects];

        [self transcribeAudioFile:audioURL
                    timelineStart:timelineStart
                        trimStart:trimStart
                     trimDuration:(trimDuration == HUGE_VAL ? 7200.0 : trimDuration)
                       clipHandle:nil
                       completion:^(NSArray<SpliceKitTranscriptWord *> *words, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    [self setErrorState:[NSString stringWithFormat:@"Transcription error: %@",
                        error.localizedDescription]];
                } else {
                    @synchronized (self.mutableWords) {
                        [self.mutableWords addObjectsFromArray:words];
                        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                            self.mutableWords[i].wordIndex = i;
                        }
                    }

                    [self detectSilences];
                    [self assignSpeakers];

                    self.status = SpliceKitTranscriptStatusReady;
                    [self rebuildTextView];
                    [self startPlayheadTimer];
                    self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

                    NSUInteger silenceCount = self.mutableSilences.count;
                    [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
                        (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
                }

                self.spinner.hidden = YES;
                [self.spinner stopAnimation:nil];
                self.progressBar.hidden = YES;
                self.refreshButton.enabled = YES;
            });
        }];
    }];
}

#pragma mark - Text View Display

- (void)rebuildTextView {
    self.suppressTextViewCallbacks = YES;
    self.lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

    NSMutableAttributedString *attrStr = [[NSMutableAttributedString alloc] init];
    NSUInteger textPos = 0;

    // Color definitions
    NSColor *normalColor = [NSColor colorWithCalibratedWhite:0.9 alpha:1.0];
    NSColor *lowConfColor = [NSColor systemOrangeColor];
    NSColor *headerSpeakerColor = [NSColor colorWithCalibratedRed:0.6 green:0.75 blue:1.0 alpha:1.0];
    NSColor *headerTimeColor = [NSColor colorWithCalibratedWhite:0.5 alpha:1.0];
    NSColor *silenceBgColor = [NSColor colorWithCalibratedWhite:0.3 alpha:1.0];
    NSColor *silenceFgColor = [NSColor colorWithCalibratedWhite:0.55 alpha:1.0];

    NSFont *normalFont = [NSFont systemFontOfSize:15];
    NSFont *headerSpeakerFont = [NSFont boldSystemFontOfSize:13];
    NSFont *headerTimeFont = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSFont *silenceFont = [NSFont boldSystemFontOfSize:13];

    NSDictionary *normalAttrs = @{
        NSFontAttributeName: normalFont,
        NSForegroundColorAttributeName: normalColor,
        NSCursorAttributeName: [NSCursor IBeamCursor],
        FCPAttrItemType: @"word",
    };

    NSDictionary *lowConfAttrs = @{
        NSFontAttributeName: normalFont,
        NSForegroundColorAttributeName: lowConfColor,
        NSCursorAttributeName: [NSCursor IBeamCursor],
        FCPAttrItemType: @"word",
    };

    // Audio candidates are always shown as a review list, even when no
    // transcript exists. Green candidates are selected for removal; yellow
    // candidates seek for review but remain untouched.
    NSArray<SpliceKitTranscriptSilence *> *audioCandidates = [self.mutableSilences filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(SpliceKitTranscriptSilence *silence, NSDictionary *bindings) {
            return silence.audioDetected;
        }]];
    if (audioCandidates.count > 0) {
        NSString *header = [NSString stringWithFormat:@"Audio silence review — %lu candidates\n",
                            (unsigned long)audioCandidates.count];
        [attrStr appendAttributedString:[[NSAttributedString alloc] initWithString:header attributes:@{
            NSFontAttributeName: headerSpeakerFont,
            NSForegroundColorAttributeName: headerSpeakerColor,
            FCPAttrItemType: @"header",
        }]];
        textPos += header.length;
        for (SpliceKitTranscriptSilence *silence in audioCandidates) {
            NSUInteger silenceIndex = [self.mutableSilences indexOfObject:silence];
            BOOL confirmed = SpliceKitTranscriptSilenceIsConfirmed(silence);
            NSString *line = [NSString stringWithFormat:@"%@  %@ – %@  %.2fs\n",
                confirmed ? @"● Confirmed" : @"● Review",
                SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate),
                silence.duration];
            NSColor *color = confirmed ? [NSColor systemGreenColor] : [NSColor systemYellowColor];
            silence.textRange = NSMakeRange(textPos, line.length);
            [attrStr appendAttributedString:[[NSAttributedString alloc] initWithString:line attributes:@{
                NSFontAttributeName: headerTimeFont,
                NSForegroundColorAttributeName: color,
                NSCursorAttributeName: [NSCursor pointingHandCursor],
                FCPAttrItemType: @"silence",
                FCPAttrSilenceIndex: @(silenceIndex),
                NSToolTipAttributeName: [NSString stringWithFormat:
                    @"%@. Click to audition at this point.%@",
                    silence.confidence >= 0.0 ? [NSString stringWithFormat:@"%.0f%% detector stability", silence.confidence * 100.0] : @"Detector stability unknown",
                    confirmed ? @" Selected for removal." : @" Review only; it will not be removed."],
            }]];
            textPos += line.length;
        }
        [attrStr appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:@{
            NSFontAttributeName: normalFont, FCPAttrItemType: @"spacer"}]];
        textPos += 1;
    }

    // Build transcript-derived silence lookup: audio candidates are already
    // represented above and must not overwrite each other at a word boundary.
    NSMutableDictionary<NSNumber *, SpliceKitTranscriptSilence *> *silenceMap = [NSMutableDictionary dictionary];
    for (SpliceKitTranscriptSilence *s in self.mutableSilences) {
        if (!s.audioDetected) silenceMap[@(s.afterWordIndex)] = s;
    }

    @synchronized (self.mutableWords) {
        if (self.mutableWords.count == 0) {
            [self.textView.textStorage setAttributedString:attrStr];
            self.fullText = attrStr.string;
            self.suppressTextViewCallbacks = NO;
            return;
        }

        // Compute segments: group by speaker + large time gaps
        NSMutableArray *segments = [NSMutableArray array];
        NSMutableDictionary *currentSegment = nil;
        NSString *currentSpeaker = nil;

        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            BOOL newSegment = NO;

            if (i == 0) {
                newSegment = YES;
            } else if (![word.speaker isEqualToString:currentSpeaker]) {
                // Break on speaker change
                newSegment = YES;
            }

            if (newSegment) {
                currentSegment = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"speaker": word.speaker ?: @"Unknown",
                    @"startWordIndex": @(i),
                    @"startTime": @(word.startTime),
                }];
                [segments addObject:currentSegment];
                currentSpeaker = word.speaker;
            }

            currentSegment[@"endWordIndex"] = @(i);
            currentSegment[@"endTime"] = @(word.endTime);
        }

        // Build the attributed string segment by segment
        for (NSDictionary *segment in segments) {
            NSUInteger segStart = [segment[@"startWordIndex"] unsignedIntegerValue];
            NSUInteger segEnd = [segment[@"endWordIndex"] unsignedIntegerValue];
            NSString *speaker = segment[@"speaker"];
            double segStartTime = [segment[@"startTime"] doubleValue];
            double segEndTime = [segment[@"endTime"] doubleValue];

            // Add spacing before segment (except first)
            if (segStart > 0) {
                [attrStr appendAttributedString:[[NSAttributedString alloc]
                    initWithString:@"\n\n" attributes:@{
                        NSFontAttributeName: [NSFont systemFontOfSize:8],
                        FCPAttrItemType: @"spacer",
                    }]];
                textPos += 2;
            }

            // ── Segment Header: "Speaker 1        00:00:00:00 - 00:00:15:19" ──
            NSString *startTC = SpliceKitTranscript_timecodeFromSeconds(segStartTime, self.frameRate);
            NSString *endTC = SpliceKitTranscript_timecodeFromSeconds(segEndTime, self.frameRate);

            // Speaker name (clickable to rename)
            NSString *speakerStr = [NSString stringWithFormat:@"%@", speaker];
            [attrStr appendAttributedString:[[NSAttributedString alloc]
                initWithString:speakerStr attributes:@{
                    NSFontAttributeName: headerSpeakerFont,
                    NSForegroundColorAttributeName: headerSpeakerColor,
                    NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                    NSCursorAttributeName: [NSCursor pointingHandCursor],
                    FCPAttrItemType: @"speakerLabel",
                    FCPAttrSpeakerName: speaker,
                    FCPAttrSegmentStartIndex: @(segStart),
                    FCPAttrSegmentEndIndex: @(segEnd),
                }]];
            textPos += speakerStr.length;

            // Spacer between speaker and timecode
            NSString *spacer = @"        ";
            [attrStr appendAttributedString:[[NSAttributedString alloc]
                initWithString:spacer attributes:@{
                    NSFontAttributeName: headerTimeFont,
                    FCPAttrItemType: @"header",
                }]];
            textPos += spacer.length;

            // Timecode range
            NSString *timeStr = [NSString stringWithFormat:@"%@ - %@", startTC, endTC];
            [attrStr appendAttributedString:[[NSAttributedString alloc]
                initWithString:timeStr attributes:@{
                    NSFontAttributeName: headerTimeFont,
                    NSForegroundColorAttributeName: headerTimeColor,
                    FCPAttrItemType: @"header",
                }]];
            textPos += timeStr.length;

            // Newline after header
            [attrStr appendAttributedString:[[NSAttributedString alloc]
                initWithString:@"\n" attributes:@{
                    NSFontAttributeName: normalFont,
                    FCPAttrItemType: @"header",
                }]];
            textPos += 1;

            // ── Words in this segment ──
            for (NSUInteger i = segStart; i <= segEnd; i++) {
                SpliceKitTranscriptWord *word = self.mutableWords[i];

                // Check for silence before this word
                if (i > 0) {
                    SpliceKitTranscriptSilence *silence = silenceMap[@(i - 1)];
                    if (silence) {
                        // Insert silence marker: " [···] "
                        NSString *silenceStr = @" [\u22EF] ";

                        NSMutableDictionary *silenceAttrs = [NSMutableDictionary dictionaryWithDictionary:@{
                            NSFontAttributeName: silenceFont,
                            NSForegroundColorAttributeName: silenceFgColor,
                            NSBackgroundColorAttributeName: silenceBgColor,
                            FCPAttrItemType: @"silence",
                            FCPAttrSilenceIndex: @([self.mutableSilences indexOfObject:silence]),
                            NSToolTipAttributeName: [NSString stringWithFormat:@"%@Pause: %.1fs (%@ - %@)",
                                silence.inferred ? @"Estimated " : @"",
                                silence.duration,
                                SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                                SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate)],
                        }];

                        silence.textRange = NSMakeRange(textPos, silenceStr.length);

                        [attrStr appendAttributedString:[[NSAttributedString alloc]
                            initWithString:silenceStr attributes:silenceAttrs]];
                        textPos += silenceStr.length;
                    } else if (i > segStart) {
                        // Regular space between words within the same segment
                        [attrStr appendAttributedString:[[NSAttributedString alloc]
                            initWithString:@" " attributes:normalAttrs]];
                        textPos += 1;
                    }
                } else if (i > segStart) {
                    [attrStr appendAttributedString:[[NSAttributedString alloc]
                        initWithString:@" " attributes:normalAttrs]];
                    textPos += 1;
                }

                // Word
                NSDictionary *attrs = (word.confidence < 0.5) ? lowConfAttrs : normalAttrs;
                word.textRange = NSMakeRange(textPos, word.text.length);

                NSMutableDictionary *wordAttrs = [attrs mutableCopy];
                wordAttrs[NSToolTipAttributeName] = [NSString stringWithFormat:@"%@ - %@ (%.0f%%)",
                    SpliceKitTranscript_timecodeFromSeconds(word.startTime, self.frameRate),
                    SpliceKitTranscript_timecodeFromSeconds(word.endTime, self.frameRate),
                    word.confidence * 100];
                wordAttrs[FCPAttrWordIndex] = @(i);

                [attrStr appendAttributedString:[[NSAttributedString alloc]
                    initWithString:word.text attributes:wordAttrs]];
                textPos += word.text.length;
            }
        }
    }

    [self.textView.textStorage setAttributedString:attrStr];
    self.fullText = [attrStr string];

    if (!self.suppressPersistenceWrites && self.status == SpliceKitTranscriptStatusReady) {
        [self persistTranscriptStateForCurrentSequence];
    }

    self.suppressTextViewCallbacks = NO;

    // Re-apply search highlighting if active
    if (self.currentSearchQuery.length > 0 || ![self.currentFilter isEqualToString:@"all"]) {
        [self performSearchHighlighting];
    }
}

#pragma mark - Click Handling (Jump Playhead)

- (void)handleClickAtCharIndex:(NSUInteger)charIdx {
    if (charIdx >= self.textView.textStorage.length) return;

    // Check what type of item was clicked
    NSDictionary *attrs = [self.textView.textStorage attributesAtIndex:charIdx effectiveRange:nil];
    NSString *itemType = attrs[FCPAttrItemType];

    if ([itemType isEqualToString:@"word"]) {
        SpliceKitTranscriptWord *word = [self wordAtCharIndex:charIdx];
        if (!word) return;

        SpliceKit_log(@"[Transcript] Clicked word %lu: \"%@\" at %.2fs",
                      (unsigned long)word.wordIndex, word.text, word.startTime);

        [self setPlayheadToTime:word.startTime];
        [self highlightWordRange:NSMakeRange(word.wordIndex, 1)
                           color:[NSColor selectedTextBackgroundColor]];

    } else if ([itemType isEqualToString:@"speakerLabel"]) {
        NSString *currentName = attrs[FCPAttrSpeakerName];
        NSUInteger segStart = [attrs[FCPAttrSegmentStartIndex] unsignedIntegerValue];
        NSUInteger segEnd = [attrs[FCPAttrSegmentEndIndex] unsignedIntegerValue];
        if (currentName) {
            [self showSpeakerRenamePopoverForSpeaker:currentName
                                        segmentStart:segStart
                                          segmentEnd:segEnd
                                         atCharIndex:charIdx];
        }

    } else if ([itemType isEqualToString:@"silence"]) {
        NSNumber *silenceIdx = attrs[FCPAttrSilenceIndex];
        if (silenceIdx && silenceIdx.unsignedIntegerValue < self.mutableSilences.count) {
            SpliceKitTranscriptSilence *silence = self.mutableSilences[silenceIdx.unsignedIntegerValue];
            SpliceKit_log(@"[Transcript] Clicked silence at %.2fs (%.1fs duration)",
                          silence.startTime, silence.duration);
            [self setPlayheadToTime:silence.startTime];
        }
    }
}

- (SpliceKitTranscriptWord *)wordAtCharIndex:(NSUInteger)charIdx {
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (charIdx >= word.textRange.location &&
                charIdx < NSMaxRange(word.textRange)) {
                return word;
            }
        }
    }
    return nil;
}

#pragma mark - Speaker Rename Popover

- (void)showSpeakerRenamePopoverForSpeaker:(NSString *)currentName
                              segmentStart:(NSUInteger)segStart
                                segmentEnd:(NSUInteger)segEnd
                               atCharIndex:(NSUInteger)charIdx {

    // Build the popover content view
    NSView *contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 280, 80)];

    // Text field for new name
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(12, 44, 256, 24)];
    nameField.stringValue = currentName;
    nameField.placeholderString = @"Enter speaker name...";
    nameField.font = [NSFont systemFontOfSize:13];
    nameField.bezelStyle = NSTextFieldRoundedBezel;
    [nameField selectText:nil];
    [contentView addSubview:nameField];

    // "Rename all" checkbox
    NSButton *renameAllCheckbox = [NSButton checkboxWithTitle:
        [NSString stringWithFormat:@"Rename all \"%@\" instances", currentName]
                                                      target:nil action:nil];
    renameAllCheckbox.frame = NSMakeRect(12, 12, 200, 20);
    renameAllCheckbox.font = [NSFont systemFontOfSize:11];
    renameAllCheckbox.state = NSControlStateValueOn;
    [contentView addSubview:renameAllCheckbox];

    // Apply button
    NSButton *applyButton = [NSButton buttonWithTitle:@"Rename" target:nil action:nil];
    applyButton.frame = NSMakeRect(214, 8, 56, 28);
    applyButton.bezelStyle = NSBezelStyleRounded;
    applyButton.keyEquivalent = @"\r"; // Enter key
    [contentView addSubview:applyButton];

    // Create popover
    NSPopover *popover = [[NSPopover alloc] init];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentSize = NSMakeSize(280, 80);

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = contentView;
    popover.contentViewController = vc;

    // Wire up the apply action
    __weak typeof(self) weakSelf = self;
    __weak NSPopover *weakPopover = popover;
    applyButton.target = self;
    applyButton.action = @selector(_speakerRenameApply:);

    // Store context for the action via objc_setAssociatedObject
    objc_setAssociatedObject(applyButton, "nameField", nameField, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "renameAll", renameAllCheckbox, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "oldName", currentName, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(applyButton, "segStart", @(segStart), OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "segEnd", @(segEnd), OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "popover", popover, OBJC_ASSOCIATION_RETAIN);

    // Show popover relative to the clicked text
    NSRange glyphRange = [self.textView.layoutManager glyphRangeForCharacterRange:NSMakeRange(charIdx, 1) actualCharacterRange:nil];
    NSRect rect = [self.textView.layoutManager boundingRectForGlyphRange:glyphRange inTextContainer:self.textView.textContainer];
    rect.origin.x += self.textView.textContainerOrigin.x;
    rect.origin.y += self.textView.textContainerOrigin.y;

    [popover showRelativeToRect:rect ofView:self.textView preferredEdge:NSMaxYEdge];

    // Focus the text field
    dispatch_async(dispatch_get_main_queue(), ^{
        [nameField selectText:nil];
        [nameField.window makeFirstResponder:nameField];
    });
}

- (void)_speakerRenameApply:(NSButton *)sender {
    NSTextField *nameField = objc_getAssociatedObject(sender, "nameField");
    NSButton *renameAllCheckbox = objc_getAssociatedObject(sender, "renameAll");
    NSString *oldName = objc_getAssociatedObject(sender, "oldName");
    NSNumber *segStartNum = objc_getAssociatedObject(sender, "segStart");
    NSNumber *segEndNum = objc_getAssociatedObject(sender, "segEnd");
    NSPopover *popover = objc_getAssociatedObject(sender, "popover");

    NSString *newName = nameField.stringValue;
    if (newName.length == 0 || [newName isEqualToString:oldName]) {
        [popover close];
        return;
    }

    BOOL renameAll = (renameAllCheckbox.state == NSControlStateValueOn);

    @synchronized (self.mutableWords) {
        if (renameAll) {
            // Rename all words with this speaker name
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if ([word.speaker isEqualToString:oldName]) {
                    word.speaker = newName;
                }
            }
            SpliceKit_log(@"[Transcript] Renamed all \"%@\" -> \"%@\"", oldName, newName);
        } else {
            // Rename only this segment
            NSUInteger start = segStartNum.unsignedIntegerValue;
            NSUInteger end = segEndNum.unsignedIntegerValue;
            for (NSUInteger i = start; i <= end && i < self.mutableWords.count; i++) {
                self.mutableWords[i].speaker = newName;
            }
            SpliceKit_log(@"[Transcript] Renamed segment %lu-%lu \"%@\" -> \"%@\"",
                (unsigned long)start, (unsigned long)end, oldName, newName);
        }
    }

    [popover close];
    [self rebuildTextView];
}

#pragma mark - Delete Words (Text-Based Editing)

- (void)handleDeleteKeyInTextView {
    NSRange selectedRange = self.textView.selectedRange;
    if (selectedRange.length == 0) {
        NSBeep();
        return;
    }

    // Find all words that overlap with the selection
    NSMutableIndexSet *wordIndices = [NSMutableIndexSet indexSet];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSRange intersection = NSIntersectionRange(selectedRange, word.textRange);
            if (intersection.length > 0) {
                [wordIndices addIndex:word.wordIndex];
            }
        }
    }

    // Also check if any silences are fully selected (for deleting pauses)
    NSMutableArray<SpliceKitTranscriptSilence *> *selectedSilences = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        NSRange intersection = NSIntersectionRange(selectedRange, silence.textRange);
        if (intersection.length > 0) {
            [selectedSilences addObject:silence];
        }
    }

    if (wordIndices.count == 0 && selectedSilences.count == 0) {
        NSBeep();
        return;
    }

    // If only silences selected (no words), delete those silence segments
    if (wordIndices.count == 0 && selectedSilences.count > 0) {
        if (self.audioSilenceDetectionRunning || self.audioSilenceMutationRunning) {
            [self updateStatusUI:@"Silence analysis or removal is already running."];
            NSBeep();
            return;
        }
        NSIndexSet *unconfirmed = [selectedSilences indexesOfObjectsPassingTest:
            ^BOOL(SpliceKitTranscriptSilence *silence, NSUInteger index, BOOL *stop) {
                return !SpliceKitTranscriptSilenceIsConfirmed(silence);
            }];
        if (unconfirmed.count > 0) {
            [self updateStatusUI:@"Detect timeline audio before deleting selected pauses."];
            NSBeep();
            return;
        }
        NSString *validationError = [self audioSilencePlanValidationError];
        if (validationError) {
            [self updateStatusUI:validationError];
            NSBeep();
            return;
        }
        [self updateStatusUI:@"Deleting pauses..."];
        self.audioSilenceMutationRunning = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            // Delete from end to start to avoid position shifts
            NSArray *sorted = [selectedSilences sortedArrayUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
                return (a.startTime > b.startTime) ? NSOrderedAscending : NSOrderedDescending;
            }];
            NSUInteger deletedCount = 0;
            NSString *lastError = nil;
            for (SpliceKitTranscriptSilence *silence in sorted) {
                // Descending edits retain every earlier range's original
                // coordinate. Subtracting cumulative time here caused the
                // same progressive displacement as the old bulk-delete path.
                NSDictionary *result = [self deleteTimelineRange:silence.startTime end:silence.endTime];
                if (result[@"error"]) {
                    lastError = result[@"error"];
                    break;
                }
                deletedCount++;
            }

            [self scheduleAudioSilenceRedetection];
            self.audioSilenceMutationRunning = NO;
            if (lastError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self updateStatusUI:[NSString stringWithFormat:
                        @"Deleted %lu selected pauses; stopped: %@",
                        (unsigned long)deletedCount, lastError]];
                });
            }
        });
        return;
    }

    NSUInteger startIdx = wordIndices.firstIndex;
    NSUInteger count = wordIndices.lastIndex - wordIndices.firstIndex + 1;

    SpliceKit_log(@"[Transcript] Deleting %lu words starting at index %lu",
                  (unsigned long)count, (unsigned long)startIdx);

    NSDictionary *result = [self deleteWordsFromIndex:startIdx count:count];
    SpliceKit_log(@"[Transcript] Delete result: %@", result);
}

#pragma mark - Drag & Drop Word Reordering

- (NSRange)selectedWordRange {
    NSRange sel = self.textView.selectedRange;
    if (sel.length == 0) return NSMakeRange(0, 0);

    NSMutableIndexSet *wordIndices = [NSMutableIndexSet indexSet];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSRange intersection = NSIntersectionRange(sel, word.textRange);
            if (intersection.length > 0) {
                [wordIndices addIndex:word.wordIndex];
            }
        }
    }

    if (wordIndices.count == 0) return NSMakeRange(0, 0);

    NSUInteger first = wordIndices.firstIndex;
    NSUInteger last = wordIndices.lastIndex;
    return NSMakeRange(first, last - first + 1);
}

- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx {
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (charIdx <= word.textRange.location) {
                return word.wordIndex;
            }
            if (charIdx < NSMaxRange(word.textRange)) {
                NSUInteger midpoint = word.textRange.location + word.textRange.length / 2;
                if (charIdx <= midpoint) {
                    return word.wordIndex;
                } else {
                    return word.wordIndex + 1;
                }
            }
        }
    }
    return self.mutableWords.count;
}

- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx {
    NSUInteger destWordIdx = [self wordIndexAtCharIndex:charIdx];

    if (destWordIdx >= srcStart && destWordIdx <= srcStart + srcCount) {
        SpliceKit_log(@"[Transcript] Drop at same position — no-op");
        return;
    }

    SpliceKit_log(@"[Transcript] Drag-drop: words %lu-%lu -> before word %lu",
                  (unsigned long)srcStart, (unsigned long)(srcStart + srcCount - 1),
                  (unsigned long)destWordIdx);

    [self updateStatusUI:@"Moving clips on timeline..."];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = [self moveWordsFromIndex:srcStart count:srcCount toIndex:destWordIdx];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (result[@"error"]) {
                [self updateStatusUI:[NSString stringWithFormat:@"Move failed: %@", result[@"error"]]];
                SpliceKit_log(@"[Transcript] Move error: %@", result[@"error"]);
            } else {
                [self updateStatusUI:[NSString stringWithFormat:@"Moved %lu word(s)", (unsigned long)srcCount]];
                SpliceKit_log(@"[Transcript] Move succeeded: %@", result);
            }
        });
    });
}

#pragma mark - Timeline Editing Operations
//
// Low-level timeline manipulation. These methods blade, select, and delete segments
// by driving FCP's own editing commands through the responder chain. The sleeps
// between operations give FCP's undo system and layout engine time to catch up —
// without them, rapid-fire edits can desync the timeline state.
//

- (NSString *)audioSilencePlanValidationError {
    __block id activeSequence = nil;
    __block NSString *currentFingerprint = nil;
    __block NSString *fingerprintError = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = [self getActiveTimelineModule];
        activeSequence = [timeline respondsToSelector:@selector(sequence)]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
        if (activeSequence) {
            NSArray *currentPlan = [self audioClipInfosFromFCPXMLWithError:&fingerprintError];
            if (currentPlan.count > 0) {
                currentFingerprint = SpliceKitTranscript_audioPlanFingerprint(currentPlan);
            }
        }
    });
    BOOL fingerprintMatches = self.audioSilenceDetectionTimelineFingerprint.length > 0 &&
        [currentFingerprint isEqualToString:self.audioSilenceDetectionTimelineFingerprint];
    double frame = 1.0 / MAX(self.frameRate, 1.0);
    NSString *currentSettings = [NSString stringWithFormat:@"%.4f|%.4f|%.4f|%.4f|%.4f|%.4f",
        self.audioSilenceNoiseDB, self.audioVoiceVADThreshold,
        MAX(self.audioVoicePadding, MAX(kSpliceKitMinimumVoiceEdgeProtectionSeconds,
            kSpliceKitMinimumVoiceEdgeProtectionFrames * frame)), self.audioVoiceMinimumEvidence,
        self.audioMinimumPauseDuration, self.audioRetainedPauseDuration];
    BOOL settingsMatch = self.audioSilenceDetectionSettingsFingerprint.length > 0 &&
        [currentSettings isEqualToString:self.audioSilenceDetectionSettingsFingerprint];
    if (!activeSequence || !fingerprintMatches || !settingsMatch) {
        NSString *reason = fingerprintError.length > 0 ? fingerprintError :
            (settingsMatch ? @"Timeline changed after audio detection; run Detect Audio again" :
             @"Silence settings changed after detection; run Detect Audio again");
        SpliceKit_log(@"[Transcript] Audio plan validation refused: active=%@ fingerprint=%@ currentLength=%lu detectedLength=%lu reason=%@",
            activeSequence ? @"yes" : @"no",
            fingerprintMatches ? @"match" : @"mismatch",
            (unsigned long)currentFingerprint.length,
            (unsigned long)self.audioSilenceDetectionTimelineFingerprint.length,
            reason);
        return reason;
    }
    return nil;
}

- (BOOL)audioSilenceCurrentSequenceMatchesDetection {
    __block id current = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = [self getActiveTimelineModule];
        current = [timeline respondsToSelector:@selector(sequence)]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    });
    return current != nil && current == self.audioSilenceDetectionSequence;
}

- (double)durationSecondsForSequence:(id)sequence {
    if (!sequence) return 0.0;

    // FFAnchoredSequence advertises -duration on FCP 11.1, but that selector
    // returns an invalid/zero CMTime for some synchronized-clip projects.  The
    // timeline module and its edit commands operate on the primary object's
    // effective ranges, so derive the duration from that same geometry.  This
    // also makes the before/after verification independent of cached sequence
    // metadata that may not have refreshed immediately after a ripple delete.
    id primary = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    NSArray *items = [primary respondsToSelector:@selector(containedItems)]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)) : nil;
    SEL effectiveRangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![items isKindOfClass:[NSArray class]] ||
        ![primary respondsToSelector:effectiveRangeSel]) {
        return 0.0;
    }

    double timelineEnd = 0.0;
    for (id item in items) {
        @try {
            SpliceKitTranscript_CMTimeRange range =
                ((SpliceKitTranscript_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                    primary, effectiveRangeSel, item);
            double start = CMTimeToSeconds(range.start);
            double itemDuration = CMTimeToSeconds(range.duration);
            if (range.start.timescale > 0 && range.duration.timescale > 0 && itemDuration > 0.0) {
                timelineEnd = MAX(timelineEnd, start + itemDuration);
            }
        } @catch (__unused NSException *e) {
            // A malformed/auxiliary item must not hide the ranges of valid
            // primary-storyline items. Continue and use the maximum valid end.
        }
    }
    return timelineEnd;
}

/// Blade at start, blade at end, select the segment in between, ripple delete it.
- (NSDictionary *)deleteTimelineRange:(double)deleteStart end:(double)deleteEnd {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                result = @{@"error": @"No active timeline"};
                return;
            }
            id sequence = [timeline respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
            double durationBefore = [self durationSecondsForSequence:sequence];
            if (durationBefore <= 0.0 || deleteEnd <= deleteStart) {
                result = @{@"error": @"Unable to verify the timeline duration before deletion"};
                return;
            }

            // Complete every structural/selector check before the first blade.
            // A previous implementation could discover an unsupported range
            // only after creating one or two edit points, leaving a partially
            // modified timeline even though the operation reported failure.
            id primary = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            NSArray *items = [primary respondsToSelector:@selector(containedItems)]
                ? ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)) : nil;
            SEL effectiveRangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
            SEL bladeSel = NSSelectorFromString(@"blade:");
            SEL setSelectedSel = NSSelectorFromString(@"setSelectedItems:");
            SEL deleteSel = NSSelectorFromString(@"delete:");
            if (![items isKindOfClass:[NSArray class]] ||
                ![primary respondsToSelector:effectiveRangeSel] ||
                ![timeline respondsToSelector:bladeSel] ||
                ![timeline respondsToSelector:setSelectedSel] ||
                ![timeline respondsToSelector:deleteSel]) {
                result = @{@"error": @"Timeline does not support exact range deletion"};
                return;
            }
            double frameTolerance = 0.5 / MAX(self.frameRate, 1.0);
            BOOL rangeInsideOneItem = NO;
            for (id item in items) {
                SpliceKitTranscript_CMTimeRange itemRange =
                    ((SpliceKitTranscript_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                        primary, effectiveRangeSel, item);
                double itemStart = CMTimeToSeconds(itemRange.start);
                double itemEnd = itemStart + CMTimeToSeconds(itemRange.duration);
                if (deleteStart >= itemStart - frameTolerance &&
                    deleteEnd <= itemEnd + frameTolerance) {
                    rangeInsideOneItem = YES;
                    break;
                }
            }
            if (!rangeInsideOneItem) {
                result = @{@"error": @"Requested deletion crosses a primary timeline item boundary"};
                return;
            }

            // Blade at start
            [self setPlayheadToTime:deleteStart];
            [NSThread sleepForTimeInterval:0.02];

            ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            [NSThread sleepForTimeInterval:0.02];

            // Blade at end
            [self setPlayheadToTime:deleteEnd];
            [NSThread sleepForTimeInterval:0.02];

            ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            [NSThread sleepForTimeInterval:0.02];

            // Select the freshly bladed range by object bounds.  Midpoint-only
            // selection is ambiguous for a one-frame range because FCP can
            // quantize the playhead onto either adjacent edit point. Require
            // exact object selection; deleting an adjacent equal-duration item
            // could otherwise pass duration verification while removing voice.
            id exactItem = nil;
            items = [primary respondsToSelector:@selector(containedItems)]
                ? ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)) : nil;
            if ([items isKindOfClass:[NSArray class]] &&
                [primary respondsToSelector:effectiveRangeSel]) {
                for (id item in items) {
                    SpliceKitTranscript_CMTimeRange itemRange =
                        ((SpliceKitTranscript_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                            primary, effectiveRangeSel, item);
                    double itemStart = CMTimeToSeconds(itemRange.start);
                    double itemEnd = itemStart + CMTimeToSeconds(itemRange.duration);
                    if (fabs(itemStart - deleteStart) <= frameTolerance &&
                        fabs(itemEnd - deleteEnd) <= frameTolerance) {
                        exactItem = item;
                        break;
                    }
                }
            }

            if (!exactItem) {
                result = @{@"error": @"Unable to select the exact bladed timeline range"};
                return;
            }
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelectedSel, @[exactItem]);
            [NSThread sleepForTimeInterval:0.02];

            // Delete (ripple delete)
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, deleteSel, nil);
            [NSThread sleepForTimeInterval:0.02];

            double durationAfter = [self durationSecondsForSequence:sequence];
            double expectedRemoved = deleteEnd - deleteStart;
            double actualRemoved = durationBefore - durationAfter;
            double frameDuration = 1.0 / MAX(self.frameRate, 1.0);
            NSArray *itemsAfter = [primary respondsToSelector:@selector(containedItems)]
                ? ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems)) : nil;
            BOOL targetRemoved = [itemsAfter isKindOfClass:[NSArray class]] &&
                [(NSArray *)itemsAfter indexOfObjectIdenticalTo:exactItem] == NSNotFound;
            BOOL removedMedia = actualRemoved > frameDuration * 0.5;
            BOOL durationMatches = fabs(actualRemoved - expectedRemoved) <= frameDuration * 1.1;
            if (!targetRemoved || !removedMedia || !durationMatches) {
                result = @{
                    @"error": @"Timeline deletion did not remove the requested duration",
                    @"targetRemoved": @(targetRemoved),
                    @"expectedRemoved": @(expectedRemoved),
                    @"actualRemoved": @(actualRemoved),
                    @"durationBefore": @(durationBefore),
                    @"durationAfter": @(durationAfter),
                };
                return;
            }

            result = @{
                @"status": @"ok",
                @"timeRange": @{@"start": @(deleteStart), @"end": @(deleteEnd)},
                @"duration": @(actualRemoved),
                @"verified": @YES,
            };

        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

/// Deletes a contiguous range of words from both the timeline and our data model.
/// After the timeline edit, we remove the words from the array, re-index, and
/// resync timestamps from FCP's actual clip positions (since blade changes durations).
- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count {
    [self ensurePersistedStateLoaded];

    @synchronized (self.mutableWords) {
        if (startIndex >= self.mutableWords.count) {
            return @{@"error": @"startIndex out of range"};
        }
        if (startIndex + count > self.mutableWords.count) {
            count = self.mutableWords.count - startIndex;
        }
    }

    SpliceKitTranscriptWord *firstWord = self.mutableWords[startIndex];
    SpliceKitTranscriptWord *lastWord = self.mutableWords[startIndex + count - 1];
    double deleteStart = firstWord.startTime;
    double deleteEnd = lastWord.endTime;
    double deletedDuration = deleteEnd - deleteStart;

    SpliceKit_log(@"[Transcript] Deleting words %lu-%lu: %.2fs - %.2fs (%.2fs)",
                  (unsigned long)startIndex, (unsigned long)(startIndex + count - 1),
                  deleteStart, deleteEnd, deletedDuration);

    NSDictionary *result = [self deleteTimelineRange:deleteStart end:deleteEnd];

    if (result[@"error"]) return result;

    // Remove deleted words from the data model
    @synchronized (self.mutableWords) {
        [self.mutableWords removeObjectsInRange:NSMakeRange(startIndex, count)];
        for (NSUInteger i = startIndex; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    // Resync timestamps from the actual FCP timeline state
    [self resyncTimestampsFromTimeline];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    });

    NSMutableDictionary *fullResult = [result mutableCopy];
    fullResult[@"deletedWords"] = @(count);
    return fullResult;
}

#pragma mark - Delete Silences (Batch)
// Removes silence gaps from the timeline. Works from end to start so each
// later removal cannot affect the original coordinates of an earlier silence.
// After all timeline edits, FFmpeg re-analyzes the edited audio so the panel
// cannot offer stale pre-edit pause markers for a second destructive pass.

- (NSDictionary *)deleteAllSilences {
    return [self deleteSilencesLongerThan:0];
}

- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration {
    [self ensurePersistedStateLoaded];

    if (self.audioSilenceDetectionRunning || self.audioSilenceMutationRunning) {
        return @{ @"error": @"Silence analysis or removal is already running" };
    }

    // Persisted or asynchronously produced ranges must never be applied to a
    // different sequence or to any timeline structure changed after the mask
    // was measured.
    NSString *validationError = [self audioSilencePlanValidationError];
    if (validationError) return @{ @"error": validationError };

    // Only the current audio analysis can authorize a destructive edit.
    // Transcript-derived pauses remain useful UI hints but never enter this
    // collection, whether they were explicit gaps or timing heuristics.
    NSMutableArray<SpliceKitTranscriptSilence *> *toDelete = [NSMutableArray array];
    NSUInteger skippedUnconfirmed = 0;
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        if (silence.duration < minDuration) continue;
        if (!SpliceKitTranscriptSilenceIsConfirmed(silence)) {
            skippedUnconfirmed++;
            continue;
        }
        [toDelete addObject:silence];
    }

    if (toDelete.count == 0) {
        return @{
            @"status": @"ok",
            @"deletedCount": @0,
            @"skippedUnconfirmed": @(skippedUnconfirmed),
            @"message": @"No confirmed audio silences found. Run Detect Silences first.",
        };
    }

    self.audioSilenceMutationRunning = YES;
    self.silencePresetPopup.enabled = NO;
    self.silenceSettingsButton.enabled = NO;

    SpliceKit_log(@"[Transcript] Batch deleting %lu confirmed audio silences "
                  @"(min duration: %.2fs)",
                  (unsigned long)toDelete.count, minDuration);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Deleting %lu pauses...", (unsigned long)toDelete.count]];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.deleteSilencesButton.enabled = NO;
    });

    // Sort by startTime descending.  Deleting a later range does not change
    // the coordinates of any earlier range, so every cut below deliberately
    // uses its original timeline coordinates.  Subtracting a cumulative
    // offset here was the source of progressively misplaced cuts.
    [toDelete sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
        return (a.startTime > b.startTime) ? NSOrderedAscending : NSOrderedDescending;
    }];

    __block NSUInteger deletedCount = 0;
    __block NSString *lastError = nil;
    __block double totalTimeRemoved = 0;

    // Use the safe blade+select+delete approach via the responder chain.
    // Sleeps are reduced from 50ms to 20ms since these are direct ObjC calls
    // that execute synchronously — the sleep is just for FCP's internal state to settle.
    for (SpliceKitTranscriptSilence *silence in toDelete) {
        if (![self audioSilenceCurrentSequenceMatchesDetection]) {
            lastError = @"Timeline sequence changed during silence removal; stopping safely";
            break;
        }
        // Voice-edge protection and frame rounding were already applied when
        // this confirmed range was detected. Apply those coordinates exactly.
        NSDictionary *result = [self deleteTimelineRange:silence.startTime end:silence.endTime];
        if (result[@"error"]) {
            lastError = result[@"error"];
            SpliceKit_log(@"[Transcript] Error deleting silence at %.2fs: %@",
                silence.startTime, lastError);
            break;
        } else {
            deletedCount++;
            totalTimeRemoved += [result[@"duration"] doubleValue];
        }

        if (deletedCount % 5 == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateStatusUI:[NSString stringWithFormat:@"Deleting pauses... %lu/%lu",
                    (unsigned long)deletedCount, (unsigned long)toDelete.count]];
            });
        }
    }

    // Verify the edited timeline from its audio. Do not invoke Parakeet (or
    // any transcription service) for silence removal or post-cut validation.
    self.audioSilenceMutationRunning = NO;
    [self scheduleAudioSilenceRedetection];
    dispatch_async(dispatch_get_main_queue(), ^{
        self.silencePresetPopup.enabled = YES;
        self.silenceSettingsButton.enabled = YES;
    });

    NSMutableDictionary *response = [NSMutableDictionary dictionary];
    response[@"status"] = lastError ? @"partial" : @"ok";
    response[@"deletedCount"] = @(deletedCount);
    response[@"totalSilences"] = @(toDelete.count);
    response[@"timeRemoved"] = @(totalTimeRemoved);
    response[@"skippedUnconfirmed"] = @(skippedUnconfirmed);
    response[@"audioVerificationScheduled"] = @YES;
    if (lastError) response[@"lastError"] = lastError;

    return response;
}

#pragma mark - Move Words (Drag to Reorder)

/// Moves a range of words to a new position in the timeline. The operation is:
/// blade at source boundaries, cut the segment, seek to destination, paste.
/// The destination time is adjusted if it's after the source (since cutting
/// the source shifts everything after it earlier by the source duration).
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex {
    [self ensurePersistedStateLoaded];

    @synchronized (self.mutableWords) {
        if (startIndex >= self.mutableWords.count || destIndex > self.mutableWords.count) {
            return @{@"error": @"Index out of range"};
        }
        if (startIndex + count > self.mutableWords.count) {
            count = self.mutableWords.count - startIndex;
        }
        if (destIndex > startIndex && destIndex < startIndex + count) {
            return @{@"error": @"Cannot move to within source range"};
        }
    }

    SpliceKitTranscriptWord *firstWord = self.mutableWords[startIndex];
    SpliceKitTranscriptWord *lastWord = self.mutableWords[startIndex + count - 1];
    double sourceStart = firstWord.startTime;
    double sourceEnd = lastWord.endTime;
    double sourceDuration = sourceEnd - sourceStart;

    double destTime;
    if (destIndex == 0) {
        destTime = 0;
    } else if (destIndex >= self.mutableWords.count) {
        SpliceKitTranscriptWord *lastW = self.mutableWords.lastObject;
        destTime = lastW.endTime;
    } else {
        destTime = self.mutableWords[destIndex].startTime;
    }

    SpliceKit_log(@"[Transcript] Moving words %lu-%lu (%.2fs-%.2fs) to index %lu (time %.2fs)",
                  (unsigned long)startIndex, (unsigned long)(startIndex + count - 1),
                  sourceStart, sourceEnd, (unsigned long)destIndex, destTime);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                result = @{@"error": @"No active timeline"};
                return;
            }

            // Step 1: Blade at source start
            [self setPlayheadToTime:sourceStart];
            [NSThread sleepForTimeInterval:0.05];
            SEL bladeSel = NSSelectorFromString(@"blade:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            [NSThread sleepForTimeInterval:0.05];

            // Step 2: Blade at source end
            [self setPlayheadToTime:sourceEnd];
            [NSThread sleepForTimeInterval:0.05];
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, bladeSel, nil);
            [NSThread sleepForTimeInterval:0.05];

            // Step 3: Select the source segment
            double midPoint = (sourceStart + sourceEnd) / 2.0;
            [self setPlayheadToTime:midPoint];
            [NSThread sleepForTimeInterval:0.05];

            SEL selectSel = NSSelectorFromString(@"selectClipAtPlayhead:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, selectSel, nil);
            [NSThread sleepForTimeInterval:0.05];

            // Step 4: Cut
            SEL cutSel = NSSelectorFromString(@"cut:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, cutSel, nil);
            [NSThread sleepForTimeInterval:0.1];

            // Step 5: Move playhead to destination (adjust for position shift)
            double adjustedDestTime = destTime;
            if (destTime > sourceStart) {
                adjustedDestTime -= sourceDuration;
            }
            [self setPlayheadToTime:adjustedDestTime];
            [NSThread sleepForTimeInterval:0.05];

            // Step 6: Paste
            SEL pasteSel = NSSelectorFromString(@"paste:");
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, pasteSel, nil);

            result = @{@"status": @"ok",
                       @"movedWords": @(count),
                       @"from": @{@"start": @(sourceStart), @"end": @(sourceEnd)},
                       @"to": @(destTime)};

        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    if (result[@"error"]) return result;

    // Update data model locally: reorder words in the array
    @synchronized (self.mutableWords) {
        NSArray *movedWords = [self.mutableWords subarrayWithRange:NSMakeRange(startIndex, count)];
        [self.mutableWords removeObjectsInRange:NSMakeRange(startIndex, count)];

        NSUInteger adjustedDest = destIndex;
        if (destIndex > startIndex) {
            adjustedDest -= count;
        }
        adjustedDest = MIN(adjustedDest, self.mutableWords.count);

        NSIndexSet *insertIndices = [NSIndexSet indexSetWithIndexesInRange:
            NSMakeRange(adjustedDest, count)];
        [self.mutableWords insertObjects:movedWords atIndexes:insertIndices];

        // Re-index
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    // Resync timestamps from the actual FCP timeline state
    [self resyncTimestampsFromTimeline];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"Moved %lu words — %lu words, %lu pauses",
            (unsigned long)count, (unsigned long)self.mutableWords.count,
            (unsigned long)self.mutableSilences.count]];
    });

    return result;
}

- (void)scheduleAudioSilenceRedetection {
    SpliceKit_log(@"[Transcript] Scheduling FFmpeg verification after silence edits...");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.mutableSilences removeAllObjects];
        self.deleteSilencesButton.enabled = NO;
        self.deleteSilencesButton.title = @"Remove Confirmed";
        [self updateStatusUI:@"Verifying edited timeline audio..."];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self detectAudioSilencesWithCompletion:nil];
    });
}

#pragma mark - Resync Timestamps from Timeline
//
// After any edit (move, delete), the word timestamps in our data model may not
// match FCP's actual timeline anymore. This method re-reads the real clip positions
// from FCP and re-maps each word using its immutable sourceMediaTime (position in
// the original source file). This is the most reliable way to stay in sync —
// trying to track cumulative shifts manually is fragile with compound edits.
//

- (void)resyncTimestampsFromTimeline {
    // Each word has an immutable sourceMediaTime (its position in the source file).
    // We match each word to the clip that contains its source time, then compute:
    //   word.startTime = clip.timelineStart + (word.sourceMediaTime - clip.trimStart)
    SpliceKit_log(@"[Transcript] Resyncing timestamps from timeline...");

    // Give FCP a moment to settle after the edit
    [NSThread sleepForTimeInterval:0.3];

    __block NSArray *clipInfos = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) return;

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) return;

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;
            clipInfos = [self collectClipInfosForSequence:sequence primaryObject:primaryObj errorMessage:nil];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Resync error: %@", e.reason);
        }
    });

    if (!clipInfos || clipInfos.count == 0) {
        SpliceKit_log(@"[Transcript] Resync: no clips found");
        return;
    }

    // Build actual clip segments with media paths for matching
    NSMutableArray *actualClips = [NSMutableArray array];
    for (NSDictionary *info in clipInfos) {
        NSURL *mediaURL = info[@"mediaURL"];
        if (mediaURL) {
            [actualClips addObject:@{
                @"timelineStart": info[@"timelineStart"] ?: @0,
                @"trimStart": info[@"trimStart"] ?: @0,
                @"duration": info[@"duration"] ?: @0,
                @"path": mediaURL.path ?: @"",
            }];
        }
    }

    SpliceKit_log(@"[Transcript] Resync: found %lu clips on timeline", (unsigned long)actualClips.count);

    @synchronized (self.mutableWords) {
        if (self.mutableWords.count == 0) return;

        NSUInteger matched = 0, unmatched = 0;

        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            double smt = word.sourceMediaTime;
            NSString *path = word.sourceMediaPath;
            BOOL found = NO;

            // Find the clip on the timeline that contains this word's source media time.
            // After blade operations, the original clip may be split into multiple
            // clips with different trimStart/duration ranges.
            for (NSDictionary *clip in actualClips) {
                double clipTrimStart = [clip[@"trimStart"] doubleValue];
                double clipDuration = [clip[@"duration"] doubleValue];
                double clipTimelineStart = [clip[@"timelineStart"] doubleValue];
                NSString *clipPath = clip[@"path"];

                // Match by source media path and source time within clip's trim range
                BOOL pathMatch = (!path || !clipPath || path.length == 0 ||
                                  [path isEqualToString:clipPath]);
                BOOL timeMatch = (smt >= clipTrimStart - 0.01 &&
                                  smt < clipTrimStart + clipDuration + 0.01);

                if (pathMatch && timeMatch) {
                    double newStartTime = clipTimelineStart + (smt - clipTrimStart);
                    word.startTime = newStartTime;
                    word.clipTimelineStart = clipTimelineStart;
                    word.sourceMediaOffset = clipTrimStart;
                    found = YES;
                    matched++;
                    break;
                }
            }

            if (!found) {
                unmatched++;
            }
        }

        SpliceKit_log(@"[Transcript] Resync: matched %lu words, %lu unmatched",
                      (unsigned long)matched, (unsigned long)unmatched);
    }

    [self detectSilences];
    SpliceKit_log(@"[Transcript] Resync complete");
}

#pragma mark - Playhead Sync
// A 100ms timer that reads FCP's current playhead position and highlights the
// corresponding word in the transcript. Uses three different selector fallbacks
// (currentSequenceTime, playheadTime, playheadSequenceTime) because different
// FCP versions expose the playhead through different methods.
// We only update the highlight when the word changes (not every tick) and
// only clear/set the single affected range to avoid flickering the whole document.

- (void)startPlayheadTimer {
    [self stopPlayheadTimer];
    self.playheadTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                         target:self
                                                       selector:@selector(playheadTimerFired:)
                                                       userInfo:nil
                                                        repeats:YES];
}

- (void)stopPlayheadTimer {
    [self.playheadTimer invalidate];
    self.playheadTimer = nil;
}

- (void)playheadTimerFired:(NSTimer *)timer {
    if (self.status != SpliceKitTranscriptStatusReady) return;
    if (self.mutableWords.count == 0) return;
    if (!self.panel.isVisible) return;

    __block double playheadTime = -1;
    @try {
        id timeline = [self getActiveTimelineModule];
        if (!timeline) return;

        SEL currentTimeSel = NSSelectorFromString(@"currentSequenceTime");
        if ([timeline respondsToSelector:currentTimeSel]) {
            SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, currentTimeSel);
            double secs = CMTimeToSeconds(t);
            if (secs >= 0) playheadTime = secs;
        }

        if (playheadTime < 0 && [timeline respondsToSelector:@selector(playheadTime)]) {
            SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, @selector(playheadTime));
            playheadTime = CMTimeToSeconds(t);
        }

        if (playheadTime < 0) {
            id container = [self getEditorContainer];
            SEL pstSel = NSSelectorFromString(@"playheadSequenceTime");
            if (container && [container respondsToSelector:pstSel]) {
                SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    container, pstSel);
                playheadTime = CMTimeToSeconds(t);
            }
        }
    } @catch (NSException *e) {}

    if (playheadTime >= 0) {
        [self updatePlayheadHighlight:playheadTime];
    }
}

- (void)updatePlayheadHighlight:(double)timeInSeconds {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.suppressTextViewCallbacks) return;
        if (self.searchResultRanges.count > 0) return;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger storageLen = storage.length;
        if (storageLen == 0) return;

        // Find which word the playhead is on
        NSRange newRange = NSMakeRange(NSNotFound, 0);
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (timeInSeconds >= word.startTime && timeInSeconds < word.endTime) {
                    if (word.textRange.location + word.textRange.length <= storageLen) {
                        newRange = word.textRange;
                    }
                    break;
                }
            }
        }

        // Skip update if same word is already highlighted
        if (NSEqualRanges(newRange, self.lastPlayheadHighlightRange)) return;

        self.suppressTextViewCallbacks = YES;

        // Clear only the previous highlight (not the whole document)
        if (self.lastPlayheadHighlightRange.location != NSNotFound &&
            self.lastPlayheadHighlightRange.location + self.lastPlayheadHighlightRange.length <= storageLen) {
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:self.lastPlayheadHighlightRange];
        }

        // Apply new highlight
        if (newRange.location != NSNotFound) {
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.2 green:0.5 blue:1.0 alpha:0.3]
                            range:newRange];
        }

        self.lastPlayheadHighlightRange = newRange;
        self.suppressTextViewCallbacks = NO;
    });
}

- (void)highlightWordRange:(NSRange)wordRange color:(NSColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.mutableWords.count == 0) return;
        self.suppressTextViewCallbacks = YES;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger end = MIN(wordRange.location + wordRange.length, self.mutableWords.count);

        for (NSUInteger i = wordRange.location; i < end; i++) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (word.textRange.location + word.textRange.length <= storage.length) {
                [storage addAttribute:NSBackgroundColorAttributeName
                                value:color
                                range:word.textRange];
            }
        }

        self.suppressTextViewCallbacks = NO;

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.suppressTextViewCallbacks = YES;
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:NSMakeRange(0, storage.length)];
            self.suppressTextViewCallbacks = NO;
        });
    });
}

#pragma mark - FCP Integration Helpers
// These reach into FCP's runtime to get the active timeline module and move the
// playhead. The chain is: NSApp -> delegate -> activeEditorContainer -> timelineModule.

- (id)getEditorContainer {
    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    if (!delegate) return nil;

    SEL aecSel = @selector(activeEditorContainer);
    if (![delegate respondsToSelector:aecSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
}

- (id)getActiveTimelineModule {
    id container = [self getEditorContainer];
    if (!container) return nil;

    SEL tmSel = NSSelectorFromString(@"timelineModule");
    if ([container respondsToSelector:tmSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, tmSel);
    }
    return nil;
}

/// Moves the playhead to an exact time (in seconds) by constructing a CMTime and
/// calling setPlayheadTime: on the timeline module. The timescale is read from
/// the sequence's frame duration so we snap to exact frame boundaries.
- (void)setPlayheadToTime:(double)seconds {
    id timeline = [self getActiveTimelineModule];
    if (!timeline) return;

    int32_t timescale = 600;
    if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
        SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
            timeline, @selector(sequenceFrameDuration));
        if (fd.timescale > 0) timescale = fd.timescale;
    }

    SpliceKitTranscript_CMTime cmTime = {
        .value = (int64_t)(seconds * timescale),
        .timescale = timescale,
        .flags = 1,
        .epoch = 0
    };

    SEL setPlayheadSel = NSSelectorFromString(@"setPlayheadTime:");
    if ([timeline respondsToSelector:setPlayheadSel]) {
        ((void (*)(id, SEL, SpliceKitTranscript_CMTime))objc_msgSend)(timeline, setPlayheadSel, cmTime);
    }
}

#pragma mark - State
// Thread-safe accessors and the getState method used by the MCP API to
// return the full transcript state (words, silences, timecodes, progress).

- (NSArray<SpliceKitTranscriptWord *> *)words {
    @synchronized (self.mutableWords) {
        return [self.mutableWords copy];
    }
}

- (NSArray<SpliceKitTranscriptSilence *> *)silences {
    return [self.mutableSilences copy];
}

- (NSDictionary *)getState {
    [self ensurePersistedStateLoaded];

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    switch (self.status) {
        case SpliceKitTranscriptStatusIdle:        state[@"status"] = @"idle"; break;
        case SpliceKitTranscriptStatusTranscribing: state[@"status"] = @"transcribing"; break;
        case SpliceKitTranscriptStatusReady:       state[@"status"] = @"ready"; break;
        case SpliceKitTranscriptStatusError:       state[@"status"] = @"error"; break;
    }

    state[@"visible"] = @(self.isVisible);
    state[@"wordCount"] = @(self.mutableWords.count);
    state[@"silenceCount"] = @(self.mutableSilences.count);
    state[@"uncertainSilenceCount"] = @(self.audioSilenceUncertaintyCount);
    state[@"uncertainSilenceEvidence"] = self.audioSilenceUncertaintyEvidence ?: @[];
    state[@"silenceThreshold"] = @(self.silenceThreshold);
    state[@"audioSilenceDetectionRunning"] = @(self.audioSilenceDetectionRunning);
    state[@"audioSilenceSettings"] = @{
        @"noiseThresholdDB": @(self.audioSilenceNoiseDB),
        @"vadThreshold": @(self.audioVoiceVADThreshold),
        @"minimumPauseDuration": @(self.audioMinimumPauseDuration),
        @"retainedPauseDuration": @(self.audioRetainedPauseDuration),
        @"voiceEdgeProtection": @(self.audioVoicePadding),
        @"voiceEdgeProtectionFrames": @(self.audioVoicePadding * MAX(self.frameRate, 1.0)),
    };
    state[@"frameRate"] = @(self.frameRate);
    state[@"engine"] = (self.engine == SpliceKitTranscriptEngineFCPNative) ? @"fcpNative" :
                       (self.engine == SpliceKitTranscriptEngineParakeet) ? @"parakeet" : @"appleSpeech";
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        state[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    }
    state[@"speakerDetectionAvailable"] = @(SpliceKitTranscript_isSpeakerDiarizationAvailable());
    state[@"speakerDetectionEnabled"] = @(self.speakerDetectionEnabled);

    if (self.errorMessage) {
        state[@"errorMessage"] = self.errorMessage;
    }

    if (self.fullText) {
        state[@"text"] = self.fullText;
    }

    if (self.status == SpliceKitTranscriptStatusTranscribing) {
        state[@"progress"] = @{
            @"completed": @(self.completedTranscriptions),
            @"total": @(self.totalTranscriptions)
        };
    }

    if (self.mutableWords.count > 0) {
        NSMutableArray *wordList = [NSMutableArray array];
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                [wordList addObject:@{
                    @"index": @(word.wordIndex),
                    @"text": word.text ?: @"",
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"duration": @(word.duration),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
        state[@"words"] = wordList;
    }

    if (self.mutableSilences.count > 0) {
        NSMutableArray *silenceList = [NSMutableArray array];
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [silenceList addObject:@{
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex),
                @"inferred": @(silence.inferred),
                @"audioDetected": @(silence.audioDetected),
                @"confidence": @(silence.confidence),
                @"confirmed": @(SpliceKitTranscriptSilenceIsConfirmed(silence)),
                @"evidence": silence.evidence ?: @"",
                @"selectedForRemoval": @(silence.selectedForRemoval),
                @"startTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                @"endTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate),
            }];
        }
        state[@"silences"] = silenceList;
    }

    // Gap histogram — helps users pick a useful silence threshold
    if (self.mutableWords.count >= 2) {
        NSUInteger gaps01 = 0, gaps03 = 0, gaps05 = 0, gaps10 = 0, gaps20 = 0, gaps50 = 0;
        @synchronized (self.mutableWords) {
            for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
                SpliceKitTranscriptWord *current = self.mutableWords[i];
                SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
                double gap = next.startTime - current.endTime;
                // Also count intra-word gaps from suspiciously long words
                double wordExcess = current.duration - 1.0;
                double effectiveGap = MAX(gap, wordExcess);
                if (effectiveGap >= 0.1) gaps01++;
                if (effectiveGap >= 0.3) gaps03++;
                if (effectiveGap >= 0.5) gaps05++;
                if (effectiveGap >= 1.0) gaps10++;
                if (effectiveGap >= 2.0) gaps20++;
                if (effectiveGap >= 5.0) gaps50++;
            }
        }
        state[@"gapBuckets"] = @{
            @"0.1+": @(gaps01),
            @"0.3+": @(gaps03),
            @"0.5+": @(gaps05),
            @"1.0+": @(gaps10),
            @"2.0+": @(gaps20),
            @"5.0+": @(gaps50),
        };
    }

    return state;
}

#pragma mark - UI Helpers

- (void)updateStatusUI:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.stringValue = message;
    });
}

- (void)openSpeechRecognitionSettings {
    dispatch_async(dispatch_get_main_queue(), ^{
        // macOS 13+ uses the new System Settings URL scheme
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    });
}

- (void)setErrorState:(NSString *)error {
    SpliceKit_log(@"[Transcript] Error: %@", error);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusError;
        self.errorMessage = error;
        [self updateStatusUI:[NSString stringWithFormat:@"Error: %@", error]];
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        self.progressBar.hidden = YES;
        self.refreshButton.enabled = YES;
        self.deleteSilencesButton.enabled = NO;
    });
}

#pragma mark - NSTextView Delegate
// We block all direct text editing — the transcript is not a regular text document.
// Insertions are always rejected. Deletions are handled by keyDown: in the custom
// text view subclass, which calls handleDeleteKeyInTextView instead.

- (BOOL)textView:(NSTextView *)textView shouldChangeTextInRange:(NSRange)range
                                               replacementString:(NSString *)string {
    if (self.suppressTextViewCallbacks) return YES;
    if (string.length > 0) return NO;
    return NO; // Deletions handled by keyDown
}

@end
