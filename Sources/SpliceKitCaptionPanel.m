//
//  SpliceKitCaptionPanel.m
//  Social media-style captions — word-by-word highlighted, animated titles
//  inserted directly into FCP's timeline via the Objective-C runtime.
//
//  FCPXML is still generated for export/debug/fallback. For each caption
//  segment we can build a <title> element with styled text, positioning,
//  and optional keyframe animations. For word-by-word highlight mode, each
//  word in a segment gets its own sequential title where that word is
//  highlighted and the rest are dimmed.
//
//  Transcription is handled directly by the selected engine (no dependency
//  on the Transcript Editor panel's state).
//

#import "SpliceKitCaptionPanel.h"
#import "SpliceKit.h"
#import "SpliceKitTranscriptDiagnostics.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <float.h>
#import <math.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>
#import <CommonCrypto/CommonDigest.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>

// ARM64 returns all structs via objc_msgSend; x86_64 needs _stret for structs >16 bytes.
#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

NSNotificationName const SpliceKitCaptionDidGenerateNotification = @"SpliceKitCaptionDidGenerate";

extern BOOL SpliceKit_queueSequenceExporterSilently(id exporter,
                                                     id destination,
                                                     NSURL *folderURL,
                                                     NSString *fileName,
                                                     NSString **errorOut);

// FCP does not necessarily load Speech.framework before SpliceKit. Resolve the
// classes dynamically so the social captions channel can use Apple Speech
// without introducing a hard dependency on the Transcript Editor panel.
static Class SpliceKitCaption_SFSpeechRecognizerClass = Nil;
static Class SpliceKitCaption_SFSpeechURLRecognitionRequestClass = Nil;
static BOOL SpliceKitCaption_usesWordHighlightRuntimeStyle(SpliceKitCaptionStyle *style);

static BOOL SpliceKitCaption_loadSpeechFramework(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/Frameworks/Speech.framework"];
        if ([bundle load]) {
            SpliceKitCaption_SFSpeechRecognizerClass = objc_getClass("SFSpeechRecognizer");
            SpliceKitCaption_SFSpeechURLRecognitionRequestClass = objc_getClass("SFSpeechURLRecognitionRequest");
        }
        SpliceKit_log(@"[Captions] Speech.framework loaded: recognizer=%@ request=%@",
                      SpliceKitCaption_SFSpeechRecognizerClass,
                      SpliceKitCaption_SFSpeechURLRecognitionRequestClass);
    });
    return SpliceKitCaption_SFSpeechRecognizerClass &&
           SpliceKitCaption_SFSpeechURLRecognitionRequestClass;
}

// Flipped document view so NSScrollView shows content top-down. Without this, an
// unflipped doc view's origin is at the bottom-left and the scroll view can show
// dead space above anchored-to-top content.
@interface SpliceKitCaptionPanelDocView : NSView
@end
@implementation SpliceKitCaptionPanelDocView
- (BOOL)isFlipped { return YES; }
@end

@interface SpliceKitCaptionTranscriptTextView : NSTextView
@end
@implementation SpliceKitCaptionTranscriptTextView
- (void)changeColor:(id)sender {
    self.textColor = [NSColor whiteColor];
    self.insertionPointColor = [NSColor whiteColor];
}
@end

// Forward declare properties for panel UI
@interface SpliceKitCaptionPanel ()
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextView *transcriptTextView;
@property (nonatomic, strong) NSTextField *transcriptMetaLabel;
@property (nonatomic, strong) NSButton *applyTranscriptButton;
@end

extern id SpliceKit_getActiveTimelineModule(void);
extern NSDictionary *SpliceKit_handlePasteboardImportXML(NSDictionary *params);
static id SpliceKitCaption_currentSequence(void);

typedef struct {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} SpliceKitCaption_CMTime;

typedef struct {
    SpliceKitCaption_CMTime start;
    SpliceKitCaption_CMTime duration;
} SpliceKitCaption_CMTimeRange;

static double SpliceKitCaption_CMTimeToSeconds(SpliceKitCaption_CMTime t) {
    return (t.timescale > 0) ? (double)t.value / t.timescale : 0;
}

static BOOL SpliceKitCaption_CMTimesEqual(SpliceKitCaption_CMTime a,
                                         SpliceKitCaption_CMTime b) {
    if (a.timescale <= 0 || b.timescale <= 0) return NO;
    return a.epoch == b.epoch &&
        (__int128)a.value * b.timescale == (__int128)b.value * a.timescale;
}

// Resolve the program duration from the active sequence without assuming that
// every FCP editor configuration advertises -duration on the same object. Some
// timeline presentations expose the authoritative duration on the sequence,
// others on its primary collection. The final fallback derives the latest
// effective spine end while preserving the item's native timebase.
static SpliceKitCaption_CMTime SpliceKitCaption_programDurationForSequence(id sequence,
                                                                           NSString **sourceOut) {
    SpliceKitCaption_CMTime invalid = {0, 0, 0, 0};
    if (!sequence) return invalid;

    SEL durationSel = NSSelectorFromString(@"duration");
    @try {
        if ([sequence respondsToSelector:durationSel]) {
            SpliceKitCaption_CMTime duration =
                ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(sequence, durationSel);
            if (duration.timescale > 0 && duration.value > 0) {
                if (sourceOut) *sourceOut = @"sequence.duration";
                return duration;
            }
        }
    } @catch (__unused NSException *exception) {}

    SEL primarySel = NSSelectorFromString(@"primaryObject");
    id primary = nil;
    @try {
        primary = [sequence respondsToSelector:primarySel]
            ? ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel) : nil;
        if ([primary respondsToSelector:durationSel]) {
            SpliceKitCaption_CMTime duration =
                ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(primary, durationSel);
            if (duration.timescale > 0 && duration.value > 0) {
                if (sourceOut) *sourceOut = @"primaryObject.duration";
                return duration;
            }
        }
    } @catch (__unused NSException *exception) {}

    SEL containedSel = NSSelectorFromString(@"containedItems");
    SEL effectiveRangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    NSArray *items = nil;
    @try {
        items = [primary respondsToSelector:containedSel]
            ? ((id (*)(id, SEL))objc_msgSend)(primary, containedSel) : nil;
    } @catch (__unused NSException *exception) {}
    if (![items isKindOfClass:[NSArray class]] ||
        ![primary respondsToSelector:effectiveRangeSel]) {
        return invalid;
    }

    double latestEndSeconds = 0;
    int32_t preferredTimescale = 0;
    for (id item in items) {
        @try {
            SpliceKitCaption_CMTimeRange range =
                ((SpliceKitCaption_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                    primary, effectiveRangeSel, item);
            if (range.start.timescale <= 0 || range.duration.timescale <= 0) continue;
            double endSeconds = SpliceKitCaption_CMTimeToSeconds(range.start) +
                SpliceKitCaption_CMTimeToSeconds(range.duration);
            if (!isfinite(endSeconds) || endSeconds <= latestEndSeconds) continue;
            latestEndSeconds = endSeconds;
            preferredTimescale = MAX(range.start.timescale, range.duration.timescale);
        } @catch (__unused NSException *exception) {}
    }
    if (latestEndSeconds <= 0 || preferredTimescale <= 0) return invalid;

    SpliceKitCaption_CMTime duration = {
        llround(latestEndSeconds * preferredTimescale), preferredTimescale, 1, 0
    };
    if (sourceOut) *sourceOut = @"primaryObject.effectiveRangeEnd";
    return duration;
}

// Return an FCP share source explicitly ranged to the whole active sequence.
// This avoids inheriting a range selection from the timeline UI.
static NSArray *SpliceKitCaption_fullTimelineShareSources(id timeline,
                                                          SpliceKitCaption_CMTime duration,
                                                          NSString **errorOut) {
    SEL shareSelectionSel = NSSelectorFromString(@"shareSelection:");
    if (!timeline || ![timeline respondsToSelector:shareSelectionSel]) {
        if (errorOut) *errorOut = @"The active timeline cannot create an export source.";
        return nil;
    }

    id rawSources = ((id (*)(id, SEL, id))objc_msgSend)(timeline, shareSelectionSel, nil);
    if (![rawSources isKindOfClass:[NSArray class]] || [(NSArray *)rawSources count] == 0) {
        if (errorOut) *errorOut = @"Final Cut Pro returned no timeline export source.";
        return nil;
    }

    id source = [(NSArray *)rawSources firstObject];
    SpliceKitCaption_CMTime zero = {0, duration.timescale, 1, duration.epoch};
    SpliceKitCaption_CMTimeRange fullRange = {zero, duration};
    id rangedSource = nil;

    // FCP 11 returns FigTimeRangeAndObject here. It conforms to NSCopying but
    // not NSMutableCopying, so sending -mutableCopy reaches the inherited
    // implementation and throws for the missing mutableCopyWithZone:. Use its
    // native range-copy primitive, which also preserves the wrapped sequence.
    SEL copyWithRangeSel = NSSelectorFromString(@"copyWithRange:");
    if ([source respondsToSelector:copyWithRangeSel]) {
        rangedSource = ((id (*)(id, SEL, SpliceKitCaption_CMTimeRange))objc_msgSend)(
            source, copyWithRangeSel, fullRange);
    }

    // Compatibility fallback for other FCP builds: reconstruct the same range
    // wrapper around its represented object using Fig's designated factory.
    if (!rangedSource) {
        SEL objectSel = NSSelectorFromString(@"object");
        id representedObject = [source respondsToSelector:objectSel]
            ? ((id (*)(id, SEL))objc_msgSend)(source, objectSel) : nil;
        Class rangeObjectClass = objc_getClass("FigTimeRangeAndObject");
        SEL factorySel = NSSelectorFromString(@"rangeAndObjectWithRange:andObject:");
        if (representedObject && rangeObjectClass &&
            [(id)rangeObjectClass respondsToSelector:factorySel]) {
            rangedSource = ((id (*)(id, SEL, SpliceKitCaption_CMTimeRange, id))objc_msgSend)(
                (id)rangeObjectClass, factorySel, fullRange, representedObject);
        }
    }
    if (!rangedSource) {
        if (errorOut) *errorOut = @"Final Cut Pro could not create an exact full-project export range.";
        return nil;
    }

    return @[rangedSource];
}

static NSString *SpliceKitCaption_fingerprintForShareSources(NSArray *sources) {
    Class exporterClass = objc_getClass("FFSequenceExporter");
    SEL fingerprintSel = NSSelectorFromString(@"fingerPrintForSelection:");
    if (!exporterClass || ![(id)exporterClass respondsToSelector:fingerprintSel]) return nil;

    if (sources.count == 0) return nil;
    @try {
        id fingerprint = ((id (*)(id, SEL, id))objc_msgSend)(
            // FCP asserts that each member is a FigTimeRangeAndObject whose
            // represented object is an FFAnchoredSequence.
            (id)exporterClass, fingerprintSel, sources);
        return fingerprint ? [fingerprint description] : nil;
    } @catch (NSException *exception) {
        SpliceKit_log(@"[Captions][Render] Snapshot fingerprint unavailable: %@",
                      exception.reason ?: exception.name);
        return nil;
    }
}

#pragma mark - Word-Progress Template Config (SpliceKit Caption)
//
// The legacy word-progress title export emits only 3 params per title:
// Content Position, Content Opacity (fade-out), and Custom Speed
// (word-progress keyframes). All other params (Animate=Word, Speed=Custom,
// highlight colors, glow, etc.) are baked into the Motion template defaults.
//
// Content Position and Content Opacity key paths are universal (on the Widget's
// Content layer 10003). Custom Speed path depends on the template hierarchy:
//   Content (10003) → Text (10061) → behaviors (4) → SeqText (500001) → Controls (201) → CustomSpeed (209)
//
static NSString * const kWP_ContentPositionKey = @"9999/10003/1/100/101";
static NSString * const kWP_ContentOpacityKey  = @"9999/10003/1/200/202";
// Sequence Text behavior key path captured from the legacy template hierarchy.
// Content(10003) → TextGroup01-03 → Text(10061) → SeqText(3291121706)
static NSString * const kWP_CustomSpeedKey     = @"9999/10003/3336225139/3336225138/3336087544/10061/4/3291121706/201/209";
static NSString * const kSpliceKitRuntimeCaptionTemplateMatch =
    @"Bumper:Opener.localized/Basic Title.localized/Basic Title.moti";
static NSString * const kSpliceKitCaptionStorylineName = @"SpliceKit Storyline";

// The runtime/native insertion path uses FCP's built-in Basic Title template so
// connected titles render on any installation without any external template.

static NSString *SpliceKitLegacyCaptionStorylineName(void) {
    static NSString *name = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        name = [@[ @"m", @"Captions Storyline" ] componentsJoinedByString:@""];
    });
    return name;
}

// Content opacity fade-out: 5 frames before clip end
static const double kWP_FadeOutDuration = 5.0 / 30.0;

#pragma mark - NSColor RGBA Helpers

static NSString *SpliceKitCaption_colorToFCPXML(NSColor *color) {
    if (!color) return @"1 1 1 1";
    NSColor *rgb = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (!rgb) rgb = color;
    return [NSString stringWithFormat:@"%.3f %.3f %.3f %.3f",
            rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent];
}

static NSColor *SpliceKitCaption_colorFromString(NSString *str) {
    if (!str || str.length == 0) return [NSColor whiteColor];
    NSArray *parts = [str componentsSeparatedByString:@" "];
    if (parts.count < 3) return [NSColor whiteColor];
    CGFloat r = [parts[0] doubleValue];
    CGFloat g = [parts[1] doubleValue];
    CGFloat b = [parts[2] doubleValue];
    CGFloat a = parts.count >= 4 ? [parts[3] doubleValue] : 1.0;
    return [NSColor colorWithRed:r green:g blue:b alpha:a];
}

static NSString *SpliceKitCaption_escapeXML(NSString *str) {
    if (!str) return @"";
    NSMutableString *s = [str mutableCopy];
    [s replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"'" withString:@"&apos;" options:0 range:NSMakeRange(0, s.length)];
    return s;
}

static NSDictionary *SpliceKitCaption_transcriptWordToDictionary(SpliceKitTranscriptWord *word) {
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

static SpliceKitTranscriptWord *SpliceKitCaption_transcriptWordFromDictionary(NSDictionary *dict) {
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
    word.speaker = dict[@"speaker"] ?: @"Unknown";
    word.clipHandle = dict[@"clipHandle"];
    word.clipTimelineStart = [dict[@"clipTimelineStart"] doubleValue];
    word.sourceMediaOffset = [dict[@"sourceMediaOffset"] doubleValue];
    word.sourceMediaTime = [dict[@"sourceMediaTime"] doubleValue];
    word.sourceMediaPath = dict[@"sourceMediaPath"];
    return word;
}

#pragma mark - SpliceKitCaptionStyle

@implementation SpliceKitCaptionStyle

- (instancetype)init {
    self = [super init];
    if (self) {
        _name = @"Custom";
        _presetID = @"custom";
        _font = @"Helvetica Neue";
        _fontSize = 32;
        _fontFace = @"Bold";
        _textColor = [NSColor whiteColor];
        _highlightColor = [NSColor colorWithRed:1 green:0.85 blue:0 alpha:1];
        _outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1];
        _outlineWidth = 2.0;
        _shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.8];
        _shadowBlurRadius = 4.0;
        _shadowOffsetX = 0;
        _shadowOffsetY = 0;
        _backgroundColor = nil;
        _backgroundPadding = 0;
        _position = SpliceKitCaptionPositionBottom;
        _customYOffset = 0;
        _animation = SpliceKitCaptionAnimationFade;
        _animationDuration = 0.2;
        _allCaps = YES;
        _wordByWordHighlight = YES;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    SpliceKitCaptionStyle *copy = [[SpliceKitCaptionStyle alloc] init];
    copy.name = self.name;
    copy.presetID = self.presetID;
    copy.font = self.font;
    copy.fontSize = self.fontSize;
    copy.fontFace = self.fontFace;
    copy.textColor = self.textColor;
    copy.highlightColor = self.highlightColor;
    copy.outlineColor = self.outlineColor;
    copy.outlineWidth = self.outlineWidth;
    copy.shadowColor = self.shadowColor;
    copy.shadowBlurRadius = self.shadowBlurRadius;
    copy.shadowOffsetX = self.shadowOffsetX;
    copy.shadowOffsetY = self.shadowOffsetY;
    copy.backgroundColor = self.backgroundColor;
    copy.backgroundPadding = self.backgroundPadding;
    copy.position = self.position;
    copy.customYOffset = self.customYOffset;
    copy.animation = self.animation;
    copy.animationDuration = self.animationDuration;
    copy.allCaps = self.allCaps;
    copy.wordByWordHighlight = self.wordByWordHighlight;
    return copy;
}

static NSString *SpliceKitCaption_positionName(SpliceKitCaptionPosition p) {
    switch (p) {
        case SpliceKitCaptionPositionBottom: return @"bottom";
        case SpliceKitCaptionPositionCenter: return @"center";
        case SpliceKitCaptionPositionTop: return @"top";
        case SpliceKitCaptionPositionCustom: return @"custom";
    }
    return @"bottom";
}

static SpliceKitCaptionPosition SpliceKitCaption_positionFromName(NSString *name) {
    if ([name isEqualToString:@"center"]) return SpliceKitCaptionPositionCenter;
    if ([name isEqualToString:@"top"]) return SpliceKitCaptionPositionTop;
    if ([name isEqualToString:@"custom"]) return SpliceKitCaptionPositionCustom;
    return SpliceKitCaptionPositionBottom;
}

static NSString *SpliceKitCaption_animationName(SpliceKitCaptionAnimation a) {
    switch (a) {
        case SpliceKitCaptionAnimationNone: return @"none";
        case SpliceKitCaptionAnimationFade: return @"fade";
        case SpliceKitCaptionAnimationPop: return @"pop";
        case SpliceKitCaptionAnimationSlideUp: return @"slide_up";
        case SpliceKitCaptionAnimationTypewriter: return @"typewriter";
        case SpliceKitCaptionAnimationBounce: return @"bounce";
    }
    return @"none";
}

static SpliceKitCaptionAnimation SpliceKitCaption_animationFromName(NSString *name) {
    if ([name isEqualToString:@"fade"]) return SpliceKitCaptionAnimationFade;
    if ([name isEqualToString:@"pop"]) return SpliceKitCaptionAnimationPop;
    if ([name isEqualToString:@"slide_up"]) return SpliceKitCaptionAnimationSlideUp;
    if ([name isEqualToString:@"typewriter"]) return SpliceKitCaptionAnimationTypewriter;
    if ([name isEqualToString:@"bounce"]) return SpliceKitCaptionAnimationBounce;
    return SpliceKitCaptionAnimationNone;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"name"] = self.name ?: @"Custom";
    d[@"presetID"] = self.presetID ?: @"custom";
    d[@"font"] = self.font ?: @"Helvetica Neue";
    d[@"fontSize"] = @(self.fontSize);
    d[@"fontFace"] = self.fontFace ?: @"Bold";
    d[@"textColor"] = SpliceKitCaption_colorToFCPXML(self.textColor);
    d[@"highlightColor"] = self.highlightColor ? SpliceKitCaption_colorToFCPXML(self.highlightColor) : [NSNull null];
    d[@"outlineColor"] = SpliceKitCaption_colorToFCPXML(self.outlineColor);
    d[@"outlineWidth"] = @(self.outlineWidth);
    d[@"shadowColor"] = SpliceKitCaption_colorToFCPXML(self.shadowColor);
    d[@"shadowBlurRadius"] = @(self.shadowBlurRadius);
    d[@"shadowOffsetX"] = @(self.shadowOffsetX);
    d[@"shadowOffsetY"] = @(self.shadowOffsetY);
    d[@"backgroundColor"] = self.backgroundColor ? SpliceKitCaption_colorToFCPXML(self.backgroundColor) : [NSNull null];
    d[@"backgroundPadding"] = @(self.backgroundPadding);
    d[@"position"] = SpliceKitCaption_positionName(self.position);
    d[@"customYOffset"] = @(self.customYOffset);
    d[@"animation"] = SpliceKitCaption_animationName(self.animation);
    d[@"animationDuration"] = @(self.animationDuration);
    d[@"allCaps"] = @(self.allCaps);
    d[@"wordByWordHighlight"] = @(self.wordByWordHighlight);
    return d;
}

+ (instancetype)fromDictionary:(NSDictionary *)dict {
    SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
    if (dict[@"name"]) s.name = dict[@"name"];
    if (dict[@"presetID"]) s.presetID = dict[@"presetID"];
    if (dict[@"font"]) s.font = dict[@"font"];
    if (dict[@"fontSize"]) s.fontSize = [dict[@"fontSize"] doubleValue];
    if (dict[@"fontFace"]) s.fontFace = dict[@"fontFace"];
    if (dict[@"textColor"]) s.textColor = SpliceKitCaption_colorFromString(dict[@"textColor"]);
    if (dict[@"highlightColor"] && dict[@"highlightColor"] != [NSNull null])
        s.highlightColor = SpliceKitCaption_colorFromString(dict[@"highlightColor"]);
    if (dict[@"outlineColor"]) s.outlineColor = SpliceKitCaption_colorFromString(dict[@"outlineColor"]);
    if (dict[@"outlineWidth"]) s.outlineWidth = [dict[@"outlineWidth"] doubleValue];
    if (dict[@"shadowColor"]) s.shadowColor = SpliceKitCaption_colorFromString(dict[@"shadowColor"]);
    if (dict[@"shadowBlurRadius"]) s.shadowBlurRadius = [dict[@"shadowBlurRadius"] doubleValue];
    if (dict[@"shadowOffsetX"]) s.shadowOffsetX = [dict[@"shadowOffsetX"] doubleValue];
    if (dict[@"shadowOffsetY"]) s.shadowOffsetY = [dict[@"shadowOffsetY"] doubleValue];
    if (dict[@"backgroundColor"] && dict[@"backgroundColor"] != [NSNull null])
        s.backgroundColor = SpliceKitCaption_colorFromString(dict[@"backgroundColor"]);
    if (dict[@"backgroundPadding"]) s.backgroundPadding = [dict[@"backgroundPadding"] doubleValue];
    if (dict[@"position"]) s.position = SpliceKitCaption_positionFromName(dict[@"position"]);
    if (dict[@"customYOffset"]) s.customYOffset = [dict[@"customYOffset"] doubleValue];
    if (dict[@"animation"]) s.animation = SpliceKitCaption_animationFromName(dict[@"animation"]);
    if (dict[@"animationDuration"]) s.animationDuration = [dict[@"animationDuration"] doubleValue];
    if (dict[@"allCaps"]) s.allCaps = [dict[@"allCaps"] boolValue];
    if (dict[@"wordByWordHighlight"]) s.wordByWordHighlight = [dict[@"wordByWordHighlight"] boolValue];
    return s;
}

+ (NSArray<SpliceKitCaptionStyle *> *)builtInPresets {
    static NSArray *presets = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray *list = [NSMutableArray array];

        // 1. Bold Pop — high energy YouTube/TikTok style
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"bold_pop"; s.name = @"Bold Pop";
            s.font = @"Futura-Bold"; s.fontSize = 32; s.fontFace = @"Bold";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:1 green:0.85 blue:0 alpha:1];
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 3.0;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.8]; s.shadowBlurRadius = 4;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationPop; s.animationDuration = 0.2;
            s.allCaps = YES; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 2. Neon Glow
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"neon_glow"; s.name = @"Neon Glow";
            s.font = @"Avenir-Heavy"; s.fontSize = 68; s.fontFace = @"Heavy";
            s.textColor = [NSColor colorWithRed:0 green:1 blue:1 alpha:1];
            s.highlightColor = [NSColor colorWithRed:1 green:0 blue:1 alpha:1];
            s.outlineColor = nil; s.outlineWidth = 0;
            s.shadowColor = [NSColor colorWithRed:0 green:0.8 blue:1 alpha:0.9]; s.shadowBlurRadius = 15;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationFade; s.animationDuration = 0.25;
            s.allCaps = NO; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 3. Clean Minimal
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"clean_minimal"; s.name = @"Clean Minimal";
            s.font = @"HelveticaNeue-Bold"; s.fontSize = 60; s.fontFace = @"Bold";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:0.4 green:0.7 blue:1 alpha:1];
            s.outlineColor = nil; s.outlineWidth = 0;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.5]; s.shadowBlurRadius = 3;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationFade; s.animationDuration = 0.2;
            s.allCaps = NO; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 4. Handwritten
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"handwritten"; s.name = @"Handwritten";
            s.font = @"Bradley Hand"; s.fontSize = 64; s.fontFace = @"Bold";
            s.textColor = [NSColor colorWithRed:0.95 green:0.95 blue:0.9 alpha:1];
            s.highlightColor = [NSColor colorWithRed:1 green:0.6 blue:0.2 alpha:1];
            s.outlineColor = nil; s.outlineWidth = 0;
            s.shadowColor = [NSColor colorWithRed:0.3 green:0.2 blue:0.1 alpha:0.6]; s.shadowBlurRadius = 4;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationNone; s.animationDuration = 0;
            s.allCaps = NO; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 5. Gradient Fire
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"gradient_fire"; s.name = @"Gradient Fire";
            s.font = @"HelveticaNeue-Bold"; s.fontSize = 70; s.fontFace = @"Bold";
            s.textColor = [NSColor colorWithRed:1 green:0.6 blue:0.1 alpha:1];
            s.highlightColor = [NSColor colorWithRed:1 green:0.2 blue:0.1 alpha:1];
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 2;
            s.shadowColor = [NSColor colorWithRed:0.5 green:0.1 blue:0 alpha:0.8]; s.shadowBlurRadius = 6;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationPop; s.animationDuration = 0.2;
            s.allCaps = YES; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 6. Outline Bold — classic meme style
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"outline_bold"; s.name = @"Outline Bold";
            s.font = @"Impact"; s.fontSize = 76; s.fontFace = @"Regular";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:1 green:1 blue:0 alpha:1];
            s.outlineColor = [NSColor blackColor]; s.outlineWidth = 4;
            s.shadowColor = nil; s.shadowBlurRadius = 0;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationNone; s.animationDuration = 0;
            s.allCaps = YES; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 7. Shadow Deep
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"shadow_deep"; s.name = @"Shadow Deep";
            s.font = @"Futura-Bold"; s.fontSize = 68; s.fontFace = @"Bold";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:0.2 green:1 blue:0.4 alpha:1];
            s.outlineColor = nil; s.outlineWidth = 0;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.shadowBlurRadius = 8;
            s.shadowOffsetX = 4; s.shadowOffsetY = 4;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationFade; s.animationDuration = 0.25;
            s.allCaps = NO; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 8. Karaoke — gray base, white highlight
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"karaoke"; s.name = @"Karaoke";
            s.font = @"GillSans-Bold"; s.fontSize = 66; s.fontFace = @"Bold";
            s.textColor = [NSColor colorWithRed:0.5 green:0.5 blue:0.5 alpha:1];
            s.highlightColor = [NSColor whiteColor];
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 2;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.6]; s.shadowBlurRadius = 4;
            s.position = SpliceKitCaptionPositionCenter;
            s.animation = SpliceKitCaptionAnimationNone; s.animationDuration = 0;
            s.allCaps = NO; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 9. Typewriter — terminal/code aesthetic
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"typewriter"; s.name = @"Typewriter";
            s.font = @"Courier-Bold"; s.fontSize = 54; s.fontFace = @"Bold";
            s.textColor = [NSColor colorWithRed:0.2 green:1 blue:0.2 alpha:1];
            s.highlightColor = [NSColor whiteColor];
            s.outlineColor = nil; s.outlineWidth = 0;
            s.shadowColor = nil; s.shadowBlurRadius = 0;
            s.backgroundColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.7];
            s.backgroundPadding = 6;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationTypewriter; s.animationDuration = 0;
            s.allCaps = NO; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 10. Bounce Fun
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"bounce_fun"; s.name = @"Bounce Fun";
            s.font = @"AvenirNext-Heavy"; s.fontSize = 72; s.fontFace = @"Heavy";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:1 green:0.4 blue:0.7 alpha:1];
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 2;
            s.shadowColor = nil; s.shadowBlurRadius = 0;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationBounce; s.animationDuration = 0.3;
            s.allCaps = YES; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 11. Subtitle Pro — traditional, no word highlight
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"subtitle_pro"; s.name = @"Subtitle Pro";
            s.font = @"HelveticaNeue-Medium"; s.fontSize = 48; s.fontFace = @"Medium";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = nil;
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 1.5;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.6]; s.shadowBlurRadius = 2;
            s.position = SpliceKitCaptionPositionBottom;
            s.animation = SpliceKitCaptionAnimationFade; s.animationDuration = 0.15;
            s.allCaps = NO; s.wordByWordHighlight = NO;
            [list addObject:s];
        }

        // 12. Social Bold — TikTok/Reels centered
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"social_bold"; s.name = @"Social Bold";
            s.font = @"HelveticaNeue-Bold"; s.fontSize = 80; s.fontFace = @"Bold";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:1 green:0.9 blue:0 alpha:1];
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 3;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.9]; s.shadowBlurRadius = 5;
            s.position = SpliceKitCaptionPositionCenter;
            s.animation = SpliceKitCaptionAnimationPop; s.animationDuration = 0.2;
            s.allCaps = YES; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        // 13. Social Reels — optimized for 9:16 vertical short-form
        {
            SpliceKitCaptionStyle *s = [[SpliceKitCaptionStyle alloc] init];
            s.presetID = @"social_reels"; s.name = @"Social Reels";
            s.font = @"HelveticaNeue-Bold"; s.fontSize = 100; s.fontFace = @"Bold";
            s.textColor = [NSColor whiteColor];
            s.highlightColor = [NSColor colorWithRed:1 green:0.9 blue:0 alpha:1];
            s.outlineColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:1]; s.outlineWidth = 4.0;
            s.shadowColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.9]; s.shadowBlurRadius = 6;
            s.backgroundColor = [NSColor colorWithRed:0 green:0 blue:0 alpha:0.6];
            s.backgroundPadding = 8;
            s.position = SpliceKitCaptionPositionCenter;
            s.animation = SpliceKitCaptionAnimationPop; s.animationDuration = 0.15;
            s.allCaps = YES; s.wordByWordHighlight = YES;
            [list addObject:s];
        }

        presets = [list copy];
    });
    return presets;
}

+ (instancetype)presetWithID:(NSString *)presetID {
    for (SpliceKitCaptionStyle *s in [self builtInPresets]) {
        if ([s.presetID isEqualToString:presetID]) return [s copy];
    }
    return nil;
}

@end

#pragma mark - SpliceKitCaptionSegment

@implementation SpliceKitCaptionSegment

- (NSDictionary *)toDictionary {
    NSMutableArray *wordDicts = [NSMutableArray array];
    for (SpliceKitTranscriptWord *w in self.words) {
        [wordDicts addObject:@{
            @"text": w.text ?: @"",
            @"startTime": @(w.startTime),
            @"endTime": @(w.endTime),
            @"duration": @(w.duration),
            @"confidence": @(w.confidence),
            @"timingEstimated": @(w.timingEstimated),
            @"timingOverlaps": @(w.timingOverlaps),
            @"rawStartTime": @(w.rawStartTime),
            @"rawEndTime": @(w.rawEndTime),
            @"timingSource": w.timingSource ?: @"",
            @"timingQuality": w.timingQuality ?: @"",
            @"timingModel": w.timingModel ?: @"",
            @"confidenceSource": w.confidenceSource ?: @"",
            @"chunkID": w.chunkID ?: @"",
            @"displayAsSegment": @(w.displayAsSegment),
        }];
    }
    return @{
        @"index": @(self.segmentIndex),
        @"text": self.text ?: @"",
        @"startTime": @(self.startTime),
        @"endTime": @(self.endTime),
        @"duration": @(self.duration),
        @"wordCount": @(self.words.count),
        @"words": wordDicts,
    };
}

@end

#pragma mark - SpliceKitCaptionPanel

@interface SpliceKitCaptionPanel () <NSWindowDelegate>
- (void)performCaptionTranscription;
- (NSDictionary *)recordGenerationOutcome:(NSDictionary *)outcome;
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) SpliceKitCaptionStyle *style;
@property (nonatomic, strong) NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property (nonatomic, strong) NSMutableArray<SpliceKitCaptionSegment *> *mutableSegments;
@property (nonatomic) SpliceKitCaptionStatus status;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, strong) NSDictionary *lastGenerateResult;

// Re-entrancy guards: generation/transcription must never run concurrently
// with themselves or each other (shared mutable state + FCP pasteboard races).
@property (atomic) BOOL generationInFlight;
@property (atomic) BOOL transcriptionInFlight;
@property (atomic) BOOL applyingTranscriptEditInternally;

// Provenance of the most recent successful transcription — persisted alongside
// the transcript so stale/misattributed transcripts are detectable later.
@property (nonatomic, copy) NSString *transcriptionEngineUsed;
@property (nonatomic, copy) NSString *transcribedAtISO;
@property (nonatomic) double transcribedAudioDuration;
@property (nonatomic) double transcribedAudioSampleRate;
// SHA-256 over the canonical PCM payload of the authoritative FCP timeline
// render. This identity excludes title/style/selection metadata while still
// tracking audible edits, trims, retimes, enables, levels, and effects.
@property (nonatomic, copy) NSString *transcribedAudioFingerprint;

// Every asynchronous operation carries the sequence and edit fingerprint it
// started against.  Completion must never apply words or titles to whichever
// sequence happens to be active when the worker returns.
@property (atomic) NSUInteger transcriptionJobGeneration;
@property (nonatomic, strong) id transcriptionJobSequence;
@property (nonatomic, copy) NSString *transcriptionJobSequenceKey;
@property (nonatomic, copy) NSString *transcriptionJobFingerprint;
@property (nonatomic, strong) id generationJobSequence;
@property (nonatomic, copy) NSString *generationJobSequenceKey;
@property (nonatomic, copy) NSString *generationJobFingerprint;

// UI
@property (nonatomic, strong) NSPopUpButton *presetPopup;
@property (nonatomic, strong) NSPopUpButton *enginePopup;
@property (nonatomic, strong) NSPopUpButton *fontPopup;
@property (nonatomic, strong) NSTextField *fontSizeField;
@property (nonatomic, strong) NSSlider *fontSizeSlider;
@property (nonatomic, strong) NSColorWell *textColorWell;
@property (nonatomic, strong) NSColorWell *highlightColorWell;
@property (nonatomic, strong) NSColorWell *outlineColorWell;
@property (nonatomic, strong) NSSlider *outlineWidthSlider;
@property (nonatomic, strong) NSColorWell *shadowColorWell;
@property (nonatomic, strong) NSSlider *shadowBlurSlider;
@property (nonatomic, strong) NSPopUpButton *positionPopup;
@property (nonatomic, strong) NSSlider *positionYSlider;
@property (nonatomic, strong) NSTextField *positionYField;
@property (nonatomic, strong) NSPopUpButton *animationPopup;
@property (nonatomic, strong) NSButton *allCapsCheckbox;
@property (nonatomic, strong) NSButton *wordHighlightCheckbox;
@property (nonatomic, strong) NSPopUpButton *groupingPopup;
@property (nonatomic, strong) NSTextField *groupingValueField;
@property (nonatomic, strong) NSView *previewView;
@property (nonatomic, strong) NSTextField *previewLabel;
@property (nonatomic, strong) NSButton *transcribeButton;
@property (nonatomic, strong) NSButton *generateButton;
@property (nonatomic, strong) NSButton *exportSRTButton;
@property (nonatomic, strong) NSButton *exportTXTButton;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSProgressIndicator *progressBar;

// Frame rate info (detected from timeline)
@property (nonatomic) int fdNum;   // frame duration numerator
@property (nonatomic) int fdDen;   // frame duration denominator
@property (nonatomic) double frameRate;
@property (nonatomic) int videoWidth;
@property (nonatomic) int videoHeight;
@property (nonatomic) BOOL suppressPersistenceWrites;
@property (nonatomic, copy) NSString *lastRestoredSequenceKey;
@property (nonatomic, copy) NSString *lastHeadlessRestoredSequenceKey;
@property (nonatomic, copy) NSString *lastHealedSequenceKey;
@property (nonatomic, strong) id automaticRestoreObserver;
@property (nonatomic) NSUInteger automaticRestoreGeneration;
@property (nonatomic, strong) NSNumber *deferredRepairGeneration;
@property (nonatomic) CFTimeInterval lastUnsafeRepairTime;
- (double)captionFrameDurationSeconds;
- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words
                                                                 context:(NSString *)context;
- (double)captionRangeStart:(id)obj selector:(NSString *)selName;
- (id)findAudioMediaDeep:(id)node depth:(int)depth;
- (id)findFirstMediaDeep:(id)node depth:(int)depth;
- (double)timelineStartOfMedia:(id)media insideContainer:(id)container depth:(int)depth;
- (double)timelineParentAnchorOffsetForTimelineObject:(id)item;
- (BOOL)audioPlaybackEnabledForTimelineObject:(id)item;
- (BOOL)isVideoOnlyTimelineObject:(id)item;
- (NSArray<NSDictionary *> *)deduplicatedTimelineAudioClipInfos:(NSArray<NSDictionary *> *)clipInfos;
- (BOOL)readPCMPropertiesAtURL:(NSURL *)url
                    sampleRate:(double *)sampleRateOut
                   sampleCount:(int64_t *)sampleCountOut
                         error:(NSString **)errorOut;
- (NSURL *)renderActiveTimelineAudioMixWithDuration:(double *)durationOut
                                         sampleRate:(double *)sampleRateOut
                                        sampleCount:(int64_t *)sampleCountOut
                                  audioFingerprint:(NSString **)audioFingerprintOut
                                              error:(NSString **)errorOut;
- (NSArray<NSDictionary *> *)sampleAlignedWhisperChunksForURL:(NSURL *)audioURL
                                                   sampleRate:(double)sampleRate
                                                  sampleCount:(int64_t)sampleCount;
@end

// Swizzle LKTileView's draggingEntered: to log what FCP receives during drags
static IMP sOrigLKTileViewDraggingEntered = NULL;
static NSDragOperation SpliceKit_swizzled_LKTileView_draggingEntered(id self, SEL _cmd, id draggingInfo) {
    // Log the dragging info
    NSPasteboard *pb = [draggingInfo draggingPasteboard];
    NSArray *types = [pb types];
    id source = [draggingInfo draggingSource];
    NSWindow *srcWin = [draggingInfo draggingDestinationWindow];
    NSDragOperation srcMask = [draggingInfo draggingSourceOperationMask];
    SpliceKit_log(@"[DragSpy] LKTileView draggingEntered:");
    SpliceKit_log(@"[DragSpy]   pasteboard types: %@", types);
    SpliceKit_log(@"[DragSpy]   source: %@ (class: %@)", source, [source class]);
    SpliceKit_log(@"[DragSpy]   destWindow: %@", srcWin);
    SpliceKit_log(@"[DragSpy]   sourceMask: %lu", (unsigned long)srcMask);
    SpliceKit_log(@"[DragSpy]   draggingLocation: %@", NSStringFromPoint([draggingInfo draggingLocation]));

    NSDragOperation result = ((NSDragOperation (*)(id, SEL, id))sOrigLKTileViewDraggingEntered)(self, _cmd, draggingInfo);
    SpliceKit_log(@"[DragSpy]   → result: %lu (0=None,1=Copy)", (unsigned long)result);
    return result;
}

static IMP sOrigTLKTimelineViewDraggingEntered = NULL;
static NSDragOperation SpliceKit_swizzled_TLKTimelineView_draggingEntered(id self, SEL _cmd, id draggingInfo) {
    NSPasteboard *pb = [draggingInfo draggingPasteboard];
    NSArray *types = [pb types];
    id source = [draggingInfo draggingSource];
    NSDragOperation srcMask = [draggingInfo draggingSourceOperationMask];
    SpliceKit_log(@"[DragSpy] TLKTimelineView draggingEntered:");
    SpliceKit_log(@"[DragSpy]   pasteboard types: %@", types);
    SpliceKit_log(@"[DragSpy]   source: %@ (class: %@)", source,
                  source ? NSStringFromClass([source class]) : @"nil");
    SpliceKit_log(@"[DragSpy]   sourceMask: %lu", (unsigned long)srcMask);

    NSDragOperation result = ((NSDragOperation (*)(id, SEL, id))sOrigTLKTimelineViewDraggingEntered)(self, _cmd, draggingInfo);
    SpliceKit_log(@"[DragSpy]   → returned: %lu (0=None,1=Copy)", (unsigned long)result);
    return result;
}

__attribute__((constructor))
static void SpliceKit_installDragSpy(void) {
    // Swizzle TLKTimelineView (the actual timeline drop target)
    Class cls = objc_getClass("TLKTimelineView");
    if (cls) {
        Method m = class_getInstanceMethod(cls, @selector(draggingEntered:));
        if (m) {
            sOrigTLKTimelineViewDraggingEntered = method_getImplementation(m);
            method_setImplementation(m, (IMP)SpliceKit_swizzled_TLKTimelineView_draggingEntered);
            SpliceKit_log(@"[DragSpy] Installed TLKTimelineView draggingEntered: swizzle");
        }
    }
    // Also swizzle LKTileView
    cls = objc_getClass("LKTileView");
    if (cls) {
        Method m = class_getInstanceMethod(cls, @selector(draggingEntered:));
        if (m) {
            sOrigLKTileViewDraggingEntered = method_getImplementation(m);
            method_setImplementation(m, (IMP)SpliceKit_swizzled_LKTileView_draggingEntered);
            SpliceKit_log(@"[DragSpy] Installed LKTileView draggingEntered: swizzle");
        }
    }
}

@implementation SpliceKitCaptionPanel

+ (instancetype)sharedPanel {
    static SpliceKitCaptionPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SpliceKitCaptionPanel alloc] init];
        // Arm headless persistence restore so caption positions snap back to
        // their saved offset (e.g. lower-third) on FCP relaunch without
        // requiring the user to open the captions panel.
        [instance enableAutomaticRestore];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _style = [[SpliceKitCaptionStyle builtInPresets] firstObject];
        _mutableWords = [NSMutableArray array];
        _mutableSegments = [NSMutableArray array];
        _status = SpliceKitCaptionStatusIdle;
        _groupingMode = SpliceKitCaptionGroupingByWordCount;
        _maxWordsPerSegment = 3;
        _maxCharsPerSegment = 20;
        _maxSecondsPerSegment = 3.0;
        _fdNum = 100; _fdDen = 2400; // default 24fps
        _frameRate = 24.0;
        _videoWidth = 1920; _videoHeight = 1080;
    }
    return self;
}

#pragma mark - Panel Lifecycle

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    NSRect frame = NSMakeRect(100, 150, 480, 680);
    NSUInteger mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                      NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;

    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:mask
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Social Captions";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(400, 500);
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSView *content = self.panel.contentView;
    content.wantsLayer = YES;

    [self buildUI:content];
}

- (void)buildUI:(NSView *)content {
    // Main stack view for vertical layout
    NSScrollView *scrollView = [[NSScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.hasVerticalScroller = YES;
    scrollView.hasHorizontalScroller = NO;
    scrollView.borderType = NSNoBorder;
    scrollView.drawsBackground = NO;
    scrollView.automaticallyAdjustsContentInsets = NO;
    scrollView.contentInsets = NSEdgeInsetsZero;
    [content addSubview:scrollView];

    NSView *docView = [[SpliceKitCaptionPanelDocView alloc] initWithFrame:NSMakeRect(0, 0, 460, 0)];
    docView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.documentView = docView;

    // Status bar at bottom (fixed, not scrollable)
    NSView *statusBar = [[NSView alloc] init];
    statusBar.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:statusBar];

    self.statusLabel = [NSTextField labelWithString:@"Ready — choose a style and transcribe"];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = [NSColor secondaryLabelColor];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [statusBar addSubview:self.statusLabel];

    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.hidden = YES;
    [statusBar addSubview:self.spinner];

    [NSLayoutConstraint activateConstraints:@[
        [scrollView.topAnchor constraintEqualToAnchor:content.topAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:statusBar.topAnchor],

        [statusBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [statusBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [statusBar.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [statusBar.heightAnchor constraintEqualToConstant:28],

        [self.spinner.leadingAnchor constraintEqualToAnchor:statusBar.leadingAnchor constant:8],
        [self.spinner.centerYAnchor constraintEqualToAnchor:statusBar.centerYAnchor],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.spinner.trailingAnchor constant:6],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:statusBar.trailingAnchor constant:-8],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:statusBar.centerYAnchor],

        [docView.leadingAnchor constraintEqualToAnchor:scrollView.contentView.leadingAnchor],
        [docView.trailingAnchor constraintEqualToAnchor:scrollView.contentView.trailingAnchor],
        [docView.topAnchor constraintEqualToAnchor:scrollView.contentView.topAnchor],
        [docView.widthAnchor constraintEqualToAnchor:scrollView.contentView.widthAnchor],
    ]];

    CGFloat pad = 14;
    CGFloat rowH = 26;
    NSView *prev = nil; // track the last added view for vertical chaining

    // === STYLE PRESET ===
    NSTextField *presetLabel = [self makeLabel:@"Style"];
    [docView addSubview:presetLabel];

    self.presetPopup = [[NSPopUpButton alloc] init];
    self.presetPopup.translatesAutoresizingMaskIntoConstraints = NO;
    self.presetPopup.controlSize = NSControlSizeRegular;
    for (SpliceKitCaptionStyle *s in [SpliceKitCaptionStyle builtInPresets]) {
        [self.presetPopup addItemWithTitle:s.name];
    }
    self.presetPopup.target = self;
    self.presetPopup.action = @selector(presetChanged:);
    [docView addSubview:self.presetPopup];

    [NSLayoutConstraint activateConstraints:@[
        [presetLabel.topAnchor constraintEqualToAnchor:docView.topAnchor constant:pad],
        [presetLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [presetLabel.widthAnchor constraintEqualToConstant:80],
        [self.presetPopup.centerYAnchor constraintEqualToAnchor:presetLabel.centerYAnchor],
        [self.presetPopup.leadingAnchor constraintEqualToAnchor:presetLabel.trailingAnchor constant:4],
        [self.presetPopup.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
    ]];
    prev = presetLabel;

    // === TRANSCRIPTION ENGINE ===
    NSTextField *engineLabel = [self makeLabel:@"Engine"];
    [docView addSubview:engineLabel];

    self.enginePopup = [[NSPopUpButton alloc] init];
    self.enginePopup.translatesAutoresizingMaskIntoConstraints = NO;
    self.enginePopup.controlSize = NSControlSizeRegular;
    [self.enginePopup addItemWithTitle:@"Parakeet v3 (Fast, ~475 MB)"];
    self.enginePopup.lastItem.representedObject = @"parakeetV3";
    [self.enginePopup addItemWithTitle:@"Apple Speech (On-device)"];
    self.enginePopup.lastItem.representedObject = @"appleSpeech";
    [self.enginePopup addItemWithTitle:@"Whisper large-v3-turbo (~800 MB)"];
    self.enginePopup.lastItem.representedObject = @"whisperLargeV3Turbo";
    [self.enginePopup addItemWithTitle:@"Whisper large-v3 (Highest quality, ~1.5 GB)"];
    self.enginePopup.lastItem.representedObject = @"whisperLargeV3";
    NSString *savedEngine = [[NSUserDefaults standardUserDefaults] stringForKey:@"SpliceKitCaptionEngine"] ?: @"whisperLargeV3Turbo";
    for (NSMenuItem *item in self.enginePopup.itemArray) {
        if ([item.representedObject isEqual:savedEngine]) { [self.enginePopup selectItem:item]; break; }
    }
    self.enginePopup.target = self;
    self.enginePopup.action = @selector(engineChanged:);
    [docView addSubview:self.enginePopup];

    [NSLayoutConstraint activateConstraints:@[
        [engineLabel.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:8],
        [engineLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [engineLabel.widthAnchor constraintEqualToConstant:80],
        [self.enginePopup.centerYAnchor constraintEqualToAnchor:engineLabel.centerYAnchor],
        [self.enginePopup.leadingAnchor constraintEqualToAnchor:engineLabel.trailingAnchor constant:4],
        [self.enginePopup.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
    ]];
    prev = engineLabel;

    // === PREVIEW ===
    self.previewView = [[NSView alloc] init];
    self.previewView.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewView.wantsLayer = YES;
    self.previewView.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:0.1 alpha:1] CGColor];
    self.previewView.layer.cornerRadius = 8;
    [docView addSubview:self.previewView];

    self.previewLabel = [[NSTextField alloc] init];
    self.previewLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewLabel.editable = NO;
    self.previewLabel.selectable = NO;
    self.previewLabel.bordered = NO;
    self.previewLabel.drawsBackground = NO;
    self.previewLabel.alignment = NSTextAlignmentCenter;
    self.previewLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.previewLabel.maximumNumberOfLines = 3;
    [self.previewView addSubview:self.previewLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.previewView.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [self.previewView.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [self.previewView.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
        [self.previewView.heightAnchor constraintEqualToConstant:140],

        [self.previewLabel.leadingAnchor constraintEqualToAnchor:self.previewView.leadingAnchor constant:12],
        [self.previewLabel.trailingAnchor constraintEqualToAnchor:self.previewView.trailingAnchor constant:-12],
        [self.previewLabel.centerYAnchor constraintEqualToAnchor:self.previewView.centerYAnchor],
    ]];
    prev = self.previewView;

    // === FONT ===
    NSTextField *fontLabel = [self makeLabel:@"Font"];
    [docView addSubview:fontLabel];

    self.fontPopup = [[NSPopUpButton alloc] init];
    self.fontPopup.translatesAutoresizingMaskIntoConstraints = NO;
    self.fontPopup.controlSize = NSControlSizeSmall;
    NSArray *families = [[[NSFontManager sharedFontManager] availableFontFamilies]
                         sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *fam in families) { [self.fontPopup addItemWithTitle:fam]; }
    self.fontPopup.target = self; self.fontPopup.action = @selector(fontChanged:);
    [docView addSubview:self.fontPopup];

    [self layoutRow:fontLabel control:self.fontPopup in:docView below:prev pad:pad rowH:rowH];
    prev = fontLabel;

    // === FONT SIZE ===
    NSTextField *sizeLabel = [self makeLabel:@"Size"];
    [docView addSubview:sizeLabel];

    self.fontSizeSlider = [[NSSlider alloc] init];
    self.fontSizeSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.fontSizeSlider.minValue = 20; self.fontSizeSlider.maxValue = 120;
    self.fontSizeSlider.target = self; self.fontSizeSlider.action = @selector(fontSizeChanged:);
    self.fontSizeSlider.controlSize = NSControlSizeSmall;
    [docView addSubview:self.fontSizeSlider];

    self.fontSizeField = [[NSTextField alloc] init];
    self.fontSizeField.translatesAutoresizingMaskIntoConstraints = NO;
    self.fontSizeField.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.fontSizeField.alignment = NSTextAlignmentCenter;
    self.fontSizeField.editable = YES; self.fontSizeField.bordered = YES;
    self.fontSizeField.target = self; self.fontSizeField.action = @selector(fontSizeChanged:);
    self.fontSizeField.controlSize = NSControlSizeSmall;
    [docView addSubview:self.fontSizeField];

    [NSLayoutConstraint activateConstraints:@[
        [sizeLabel.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:8],
        [sizeLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [sizeLabel.widthAnchor constraintEqualToConstant:80],
        [self.fontSizeSlider.centerYAnchor constraintEqualToAnchor:sizeLabel.centerYAnchor],
        [self.fontSizeSlider.leadingAnchor constraintEqualToAnchor:sizeLabel.trailingAnchor constant:4],
        [self.fontSizeSlider.trailingAnchor constraintEqualToAnchor:self.fontSizeField.leadingAnchor constant:-6],
        [self.fontSizeField.centerYAnchor constraintEqualToAnchor:sizeLabel.centerYAnchor],
        [self.fontSizeField.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
        [self.fontSizeField.widthAnchor constraintEqualToConstant:44],
    ]];
    prev = sizeLabel;

    // === COLORS (text, highlight, outline, shadow) ===
    NSTextField *colorsLabel = [self makeLabel:@"Colors"];
    [docView addSubview:colorsLabel];

    self.textColorWell = [self makeColorWell]; [docView addSubview:self.textColorWell];
    NSTextField *tcLabel = [self makeTinyLabel:@"Text"]; [docView addSubview:tcLabel];

    self.highlightColorWell = [self makeColorWell]; [docView addSubview:self.highlightColorWell];
    NSTextField *hcLabel = [self makeTinyLabel:@"Highlight"]; [docView addSubview:hcLabel];

    self.outlineColorWell = [self makeColorWell]; [docView addSubview:self.outlineColorWell];
    NSTextField *ocLabel = [self makeTinyLabel:@"Outline"]; [docView addSubview:ocLabel];

    self.shadowColorWell = [self makeColorWell]; [docView addSubview:self.shadowColorWell];
    NSTextField *scLabel = [self makeTinyLabel:@"Shadow"]; [docView addSubview:scLabel];

    self.textColorWell.target = self; self.textColorWell.action = @selector(colorChanged:);
    self.highlightColorWell.target = self; self.highlightColorWell.action = @selector(colorChanged:);
    self.outlineColorWell.target = self; self.outlineColorWell.action = @selector(colorChanged:);
    self.shadowColorWell.target = self; self.shadowColorWell.action = @selector(colorChanged:);

    [NSLayoutConstraint activateConstraints:@[
        [colorsLabel.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [colorsLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [colorsLabel.widthAnchor constraintEqualToConstant:80],

        [self.textColorWell.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [self.textColorWell.leadingAnchor constraintEqualToAnchor:colorsLabel.trailingAnchor constant:4],
        [tcLabel.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [tcLabel.leadingAnchor constraintEqualToAnchor:self.textColorWell.trailingAnchor constant:2],

        [self.highlightColorWell.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [self.highlightColorWell.leadingAnchor constraintEqualToAnchor:tcLabel.trailingAnchor constant:8],
        [hcLabel.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [hcLabel.leadingAnchor constraintEqualToAnchor:self.highlightColorWell.trailingAnchor constant:2],

        [self.outlineColorWell.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [self.outlineColorWell.leadingAnchor constraintEqualToAnchor:hcLabel.trailingAnchor constant:8],
        [ocLabel.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [ocLabel.leadingAnchor constraintEqualToAnchor:self.outlineColorWell.trailingAnchor constant:2],

        [self.shadowColorWell.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [self.shadowColorWell.leadingAnchor constraintEqualToAnchor:ocLabel.trailingAnchor constant:8],
        [scLabel.centerYAnchor constraintEqualToAnchor:colorsLabel.centerYAnchor],
        [scLabel.leadingAnchor constraintEqualToAnchor:self.shadowColorWell.trailingAnchor constant:2],
    ]];
    prev = colorsLabel;

    // === OUTLINE WIDTH ===
    NSTextField *owLabel = [self makeLabel:@"Outline W."];
    [docView addSubview:owLabel];
    self.outlineWidthSlider = [[NSSlider alloc] init];
    self.outlineWidthSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.outlineWidthSlider.minValue = 0; self.outlineWidthSlider.maxValue = 6;
    self.outlineWidthSlider.controlSize = NSControlSizeSmall;
    self.outlineWidthSlider.target = self; self.outlineWidthSlider.action = @selector(outlineWidthChanged:);
    [docView addSubview:self.outlineWidthSlider];
    [self layoutRow:owLabel control:self.outlineWidthSlider in:docView below:prev pad:pad rowH:rowH];
    prev = owLabel;

    // === SHADOW BLUR ===
    NSTextField *sbLabel = [self makeLabel:@"Shadow Blur"];
    [docView addSubview:sbLabel];
    self.shadowBlurSlider = [[NSSlider alloc] init];
    self.shadowBlurSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.shadowBlurSlider.minValue = 0; self.shadowBlurSlider.maxValue = 20;
    self.shadowBlurSlider.controlSize = NSControlSizeSmall;
    self.shadowBlurSlider.target = self; self.shadowBlurSlider.action = @selector(shadowBlurChanged:);
    [docView addSubview:self.shadowBlurSlider];
    [self layoutRow:sbLabel control:self.shadowBlurSlider in:docView below:prev pad:pad rowH:rowH];
    prev = sbLabel;

    // === POSITION ===
    NSTextField *posLabel = [self makeLabel:@"Position"];
    [docView addSubview:posLabel];
    self.positionPopup = [[NSPopUpButton alloc] init];
    self.positionPopup.translatesAutoresizingMaskIntoConstraints = NO;
    self.positionPopup.controlSize = NSControlSizeSmall;
    [self.positionPopup addItemsWithTitles:@[@"Bottom", @"Center", @"Top", @"Custom"]];
    self.positionPopup.target = self; self.positionPopup.action = @selector(positionChanged:);
    [docView addSubview:self.positionPopup];

    self.positionYSlider = [[NSSlider alloc] init];
    self.positionYSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.positionYSlider.minValue = -1080;
    self.positionYSlider.maxValue = 1080;
    self.positionYSlider.doubleValue = 0;
    self.positionYSlider.controlSize = NSControlSizeSmall;
    self.positionYSlider.target = self; self.positionYSlider.action = @selector(positionYChanged:);
    [docView addSubview:self.positionYSlider];

    self.positionYField = [[NSTextField alloc] init];
    self.positionYField.translatesAutoresizingMaskIntoConstraints = NO;
    self.positionYField.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.positionYField.alignment = NSTextAlignmentCenter;
    self.positionYField.controlSize = NSControlSizeSmall;
    self.positionYField.target = self; self.positionYField.action = @selector(positionYChanged:);
    [docView addSubview:self.positionYField];

    [NSLayoutConstraint activateConstraints:@[
        [posLabel.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:8],
        [posLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [posLabel.widthAnchor constraintEqualToConstant:80],
        [self.positionPopup.centerYAnchor constraintEqualToAnchor:posLabel.centerYAnchor],
        [self.positionPopup.leadingAnchor constraintEqualToAnchor:posLabel.trailingAnchor constant:4],
        [self.positionPopup.widthAnchor constraintEqualToConstant:92],
        [self.positionYSlider.centerYAnchor constraintEqualToAnchor:posLabel.centerYAnchor],
        [self.positionYSlider.leadingAnchor constraintEqualToAnchor:self.positionPopup.trailingAnchor constant:6],
        [self.positionYSlider.trailingAnchor constraintEqualToAnchor:self.positionYField.leadingAnchor constant:-6],
        [self.positionYField.centerYAnchor constraintEqualToAnchor:posLabel.centerYAnchor],
        [self.positionYField.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
        [self.positionYField.widthAnchor constraintEqualToConstant:58],
    ]];
    prev = posLabel;

    // === ANIMATION ===
    NSTextField *animLabel = [self makeLabel:@"Animation"];
    [docView addSubview:animLabel];
    self.animationPopup = [[NSPopUpButton alloc] init];
    self.animationPopup.translatesAutoresizingMaskIntoConstraints = NO;
    self.animationPopup.controlSize = NSControlSizeSmall;
    [self.animationPopup addItemsWithTitles:@[@"None", @"Fade", @"Pop", @"Slide Up", @"Typewriter", @"Bounce"]];
    self.animationPopup.target = self; self.animationPopup.action = @selector(animationChanged:);
    [docView addSubview:self.animationPopup];
    [self layoutRow:animLabel control:self.animationPopup in:docView below:prev pad:pad rowH:rowH];
    prev = animLabel;

    // === CHECKBOXES ===
    self.allCapsCheckbox = [NSButton checkboxWithTitle:@"ALL CAPS" target:self action:@selector(capsToggled:)];
    self.allCapsCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    self.allCapsCheckbox.font = [NSFont systemFontOfSize:11];
    [docView addSubview:self.allCapsCheckbox];

    self.wordHighlightCheckbox = [NSButton checkboxWithTitle:@"Word-by-word highlight" target:self action:@selector(highlightToggled:)];
    self.wordHighlightCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    self.wordHighlightCheckbox.font = [NSFont systemFontOfSize:11];
    [docView addSubview:self.wordHighlightCheckbox];

    [NSLayoutConstraint activateConstraints:@[
        [self.allCapsCheckbox.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [self.allCapsCheckbox.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad + 84],
        [self.wordHighlightCheckbox.centerYAnchor constraintEqualToAnchor:self.allCapsCheckbox.centerYAnchor],
        [self.wordHighlightCheckbox.leadingAnchor constraintEqualToAnchor:self.allCapsCheckbox.trailingAnchor constant:16],
    ]];
    prev = self.allCapsCheckbox;

    // === SEPARATOR ===
    NSBox *sep1 = [[NSBox alloc] init]; sep1.boxType = NSBoxSeparator;
    sep1.translatesAutoresizingMaskIntoConstraints = NO;
    [docView addSubview:sep1];
    [NSLayoutConstraint activateConstraints:@[
        [sep1.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [sep1.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [sep1.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
    ]];
    prev = sep1;

    // === GROUPING ===
    NSTextField *groupLabel = [self makeLabel:@"Grouping"];
    [docView addSubview:groupLabel];
    self.groupingPopup = [[NSPopUpButton alloc] init];
    self.groupingPopup.translatesAutoresizingMaskIntoConstraints = NO;
    self.groupingPopup.controlSize = NSControlSizeSmall;
    [self.groupingPopup addItemsWithTitles:@[@"By Words", @"By Sentence", @"By Time", @"By Characters"]];
    self.groupingPopup.target = self; self.groupingPopup.action = @selector(groupingChanged:);
    [docView addSubview:self.groupingPopup];

    self.groupingValueField = [[NSTextField alloc] init];
    self.groupingValueField.translatesAutoresizingMaskIntoConstraints = NO;
    self.groupingValueField.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.groupingValueField.alignment = NSTextAlignmentCenter;
    self.groupingValueField.stringValue = @"5";
    self.groupingValueField.controlSize = NSControlSizeSmall;
    self.groupingValueField.target = self; self.groupingValueField.action = @selector(groupingChanged:);
    [docView addSubview:self.groupingValueField];

    NSTextField *gpSuffix = [self makeTinyLabel:@"max per group"];
    [docView addSubview:gpSuffix];

    [NSLayoutConstraint activateConstraints:@[
        [groupLabel.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [groupLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [groupLabel.widthAnchor constraintEqualToConstant:80],
        [self.groupingPopup.centerYAnchor constraintEqualToAnchor:groupLabel.centerYAnchor],
        [self.groupingPopup.leadingAnchor constraintEqualToAnchor:groupLabel.trailingAnchor constant:4],
        [self.groupingValueField.centerYAnchor constraintEqualToAnchor:groupLabel.centerYAnchor],
        [self.groupingValueField.leadingAnchor constraintEqualToAnchor:self.groupingPopup.trailingAnchor constant:6],
        [self.groupingValueField.widthAnchor constraintEqualToConstant:40],
        [gpSuffix.centerYAnchor constraintEqualToAnchor:groupLabel.centerYAnchor],
        [gpSuffix.leadingAnchor constraintEqualToAnchor:self.groupingValueField.trailingAnchor constant:4],
    ]];
    prev = groupLabel;

    // === TRANSCRIPT EDITOR ===
    NSTextField *transcriptLabel = [self makeLabel:@"Transcript"];
    [docView addSubview:transcriptLabel];

    NSScrollView *transcriptScrollView = [[NSScrollView alloc] init];
    transcriptScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    transcriptScrollView.hasVerticalScroller = YES;
    transcriptScrollView.hasHorizontalScroller = NO;
    transcriptScrollView.borderType = NSBezelBorder;
    transcriptScrollView.drawsBackground = YES;
    transcriptScrollView.backgroundColor = [NSColor textBackgroundColor];
    [docView addSubview:transcriptScrollView];

    self.transcriptTextView = [[SpliceKitCaptionTranscriptTextView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    self.transcriptTextView.editable = YES;
    self.transcriptTextView.selectable = YES;
    self.transcriptTextView.richText = NO;
    self.transcriptTextView.importsGraphics = NO;
    self.transcriptTextView.automaticQuoteSubstitutionEnabled = NO;
    self.transcriptTextView.automaticDashSubstitutionEnabled = NO;
    self.transcriptTextView.font = [NSFont systemFontOfSize:12];
    self.transcriptTextView.textColor = [NSColor whiteColor];
    self.transcriptTextView.insertionPointColor = [NSColor whiteColor];
    self.transcriptTextView.backgroundColor = [NSColor colorWithCalibratedWhite:0.08 alpha:1];
    self.transcriptTextView.typingAttributes = @{
        NSForegroundColorAttributeName: [NSColor whiteColor],
        NSFontAttributeName: self.transcriptTextView.font ?: [NSFont systemFontOfSize:12],
    };
    self.transcriptTextView.textContainerInset = NSMakeSize(6, 6);
    self.transcriptTextView.minSize = NSMakeSize(0, 0);
    self.transcriptTextView.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    self.transcriptTextView.verticallyResizable = YES;
    self.transcriptTextView.horizontallyResizable = NO;
    self.transcriptTextView.autoresizingMask = NSViewWidthSizable;
    self.transcriptTextView.textContainer.widthTracksTextView = YES;
    transcriptScrollView.documentView = self.transcriptTextView;

    self.transcriptMetaLabel = [self makeTinyLabel:@"No transcript loaded"];
    [docView addSubview:self.transcriptMetaLabel];

    self.applyTranscriptButton = [NSButton buttonWithTitle:@"Apply Edits" target:self action:@selector(applyTranscriptClicked:)];
    self.applyTranscriptButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.applyTranscriptButton.bezelStyle = NSBezelStyleRounded;
    self.applyTranscriptButton.font = [NSFont systemFontOfSize:11];
    [docView addSubview:self.applyTranscriptButton];

    [NSLayoutConstraint activateConstraints:@[
        [transcriptLabel.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [transcriptLabel.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [transcriptLabel.widthAnchor constraintEqualToConstant:80],
        [transcriptScrollView.topAnchor constraintEqualToAnchor:transcriptLabel.topAnchor],
        [transcriptScrollView.leadingAnchor constraintEqualToAnchor:transcriptLabel.trailingAnchor constant:4],
        [transcriptScrollView.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
        [transcriptScrollView.heightAnchor constraintEqualToConstant:120],
        [self.transcriptMetaLabel.topAnchor constraintEqualToAnchor:transcriptScrollView.bottomAnchor constant:4],
        [self.transcriptMetaLabel.leadingAnchor constraintEqualToAnchor:transcriptScrollView.leadingAnchor],
        [self.transcriptMetaLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.applyTranscriptButton.leadingAnchor constant:-8],
        [self.applyTranscriptButton.centerYAnchor constraintEqualToAnchor:self.transcriptMetaLabel.centerYAnchor],
        [self.applyTranscriptButton.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
    ]];
    prev = self.transcriptMetaLabel;

    // === SEPARATOR ===
    NSBox *sep2 = [[NSBox alloc] init]; sep2.boxType = NSBoxSeparator;
    sep2.translatesAutoresizingMaskIntoConstraints = NO;
    [docView addSubview:sep2];
    [NSLayoutConstraint activateConstraints:@[
        [sep2.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:10],
        [sep2.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [sep2.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
    ]];
    prev = sep2;

    // === ACTION BUTTONS ===
    self.transcribeButton = [NSButton buttonWithTitle:@"Transcribe" target:self action:@selector(transcribeClicked:)];
    self.transcribeButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.transcribeButton.bezelStyle = NSBezelStyleRounded;
    [docView addSubview:self.transcribeButton];

    self.generateButton = [NSButton buttonWithTitle:@"Generate Captions" target:self action:@selector(generateClicked:)];
    self.generateButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.generateButton.bezelStyle = NSBezelStyleRounded;
    self.generateButton.keyEquivalent = @"\r";
    [docView addSubview:self.generateButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.transcribeButton.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:12],
        [self.transcribeButton.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:pad],
        [self.generateButton.centerYAnchor constraintEqualToAnchor:self.transcribeButton.centerYAnchor],
        [self.generateButton.leadingAnchor constraintEqualToAnchor:self.transcribeButton.trailingAnchor constant:8],
    ]];

    self.exportSRTButton = [NSButton buttonWithTitle:@"SRT" target:self action:@selector(exportSRTClicked:)];
    self.exportSRTButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.exportSRTButton.bezelStyle = NSBezelStyleRounded;
    self.exportSRTButton.font = [NSFont systemFontOfSize:11];
    [docView addSubview:self.exportSRTButton];

    self.exportTXTButton = [NSButton buttonWithTitle:@"TXT" target:self action:@selector(exportTXTClicked:)];
    self.exportTXTButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.exportTXTButton.bezelStyle = NSBezelStyleRounded;
    self.exportTXTButton.font = [NSFont systemFontOfSize:11];
    [docView addSubview:self.exportTXTButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.exportTXTButton.centerYAnchor constraintEqualToAnchor:self.transcribeButton.centerYAnchor],
        [self.exportTXTButton.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-pad],
        [self.exportSRTButton.centerYAnchor constraintEqualToAnchor:self.transcribeButton.centerYAnchor],
        [self.exportSRTButton.trailingAnchor constraintEqualToAnchor:self.exportTXTButton.leadingAnchor constant:-4],
    ]];

    // Bottom constraint for scrollable doc view — Equal (not LessThanOrEqual) so docView's
    // height collapses to fit content. Without this, docView keeps its initial 900pt frame
    // and the scroll view ends up with dead space above the Style row.
    [self.transcribeButton.bottomAnchor constraintEqualToAnchor:docView.bottomAnchor constant:-pad].active = YES;

    [self syncUIFromStyle];

    // Size the panel to the natural content height. Without this the initial
    // 680pt frame leaves ~120pt of dead space below the action buttons, and
    // nothing caps how much larger the user can grow it.
    [content layoutSubtreeIfNeeded];
    CGFloat docHeight = docView.fittingSize.height;
    if (docHeight > 0) {
        CGFloat totalContentHeight = docHeight + 28.0; // status bar is 28pt
        NSSize minSize = NSMakeSize(400, totalContentHeight);
        self.panel.contentMinSize = minSize;
        self.panel.contentMaxSize = NSMakeSize(CGFLOAT_MAX, totalContentHeight);
        [self.panel setContentSize:NSMakeSize(self.panel.contentView.frame.size.width, totalContentHeight)];
    }
}

#pragma mark - UI Helpers

static CGFloat SpliceKitCaption_clampedPositionY(CGFloat value, int videoHeight) {
    // Basic Title's Motion transform channel is authored against a fixed
    // 1080-point reference canvas. Project pixel height (notably portrait
    // 1920) is not the channel's coordinate space.
    CGFloat canvasHeight = 1080.0;
    CGFloat limit = canvasHeight * 0.45;
    if (!isfinite(value)) return 0.0;
    return MIN(MAX(value, -limit), limit);
}

- (NSTextField *)makeLabel:(NSString *)text {
    NSTextField *label = [NSTextField labelWithString:text];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    label.textColor = [NSColor secondaryLabelColor];
    return label;
}

- (NSTextField *)makeTinyLabel:(NSString *)text {
    NSTextField *label = [NSTextField labelWithString:text];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [NSFont systemFontOfSize:9];
    label.textColor = [NSColor tertiaryLabelColor];
    return label;
}

- (NSColorWell *)makeColorWell {
    NSColorWell *well = [[NSColorWell alloc] initWithFrame:NSMakeRect(0, 0, 24, 24)];
    well.translatesAutoresizingMaskIntoConstraints = NO;
    well.bordered = YES;
    [NSLayoutConstraint activateConstraints:@[
        [well.widthAnchor constraintEqualToConstant:24],
        [well.heightAnchor constraintEqualToConstant:24],
    ]];
    return well;
}

- (void)layoutRow:(NSView *)label control:(NSView *)ctrl in:(NSView *)parent below:(NSView *)prev
              pad:(CGFloat)pad rowH:(CGFloat)rowH {
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:8],
        [label.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor constant:pad],
        [label.widthAnchor constraintEqualToConstant:80],
        [ctrl.centerYAnchor constraintEqualToAnchor:label.centerYAnchor],
        [ctrl.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:4],
        [ctrl.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor constant:-pad],
    ]];
}

- (CGFloat)resolvedPositionYForStyle:(SpliceKitCaptionStyle *)style {
    SpliceKitCaptionStyle *s = style ?: self.style;
    switch (s.position) {
        case SpliceKitCaptionPositionBottom: return -236.0;
        case SpliceKitCaptionPositionCenter: return 0;
        case SpliceKitCaptionPositionTop: return 345.6;
        case SpliceKitCaptionPositionCustom:
            return SpliceKitCaption_clampedPositionY(s.customYOffset, self.videoHeight);
    }
    return 0;
}

- (void)syncPositionValueControls {
    if (!self.positionYSlider || !self.positionYField) return;

    CGFloat canvasHeight = 1080.0;
    CGFloat limit = canvasHeight * 0.45;
    self.positionYSlider.minValue = -limit;
    self.positionYSlider.maxValue = limit;

    CGFloat y = [self resolvedPositionYForStyle:self.style];
    self.positionYSlider.doubleValue = MIN(MAX(y, self.positionYSlider.minValue), self.positionYSlider.maxValue);
    self.positionYField.stringValue = [NSString stringWithFormat:@"%.0f", y];
}

- (void)syncUIFromStyle {
    if (!self.panel) return;
    SpliceKitCaptionStyle *s = self.style;

    // Preset popup
    NSArray *presets = [SpliceKitCaptionStyle builtInPresets];
    NSInteger idx = -1;
    for (NSInteger i = 0; i < (NSInteger)presets.count; i++) {
        if ([((SpliceKitCaptionStyle *)presets[i]).presetID isEqualToString:s.presetID]) { idx = i; break; }
    }
    if (idx >= 0) [self.presetPopup selectItemAtIndex:idx];

    // Font
    [self.fontPopup selectItemWithTitle:s.font ?: @"Helvetica Neue"];

    // Font size
    self.fontSizeSlider.doubleValue = s.fontSize;
    self.fontSizeField.stringValue = [NSString stringWithFormat:@"%.0f", s.fontSize];

    // Colors
    self.textColorWell.color = s.textColor ?: [NSColor whiteColor];
    self.highlightColorWell.color = s.highlightColor ?: [NSColor yellowColor];
    self.outlineColorWell.color = s.outlineColor ?: [NSColor blackColor];
    self.shadowColorWell.color = s.shadowColor ?: [NSColor blackColor];

    // Sliders
    self.outlineWidthSlider.doubleValue = s.outlineWidth;
    self.shadowBlurSlider.doubleValue = s.shadowBlurRadius;

    // Popups
    [self.positionPopup selectItemAtIndex:(NSInteger)s.position];
    [self syncPositionValueControls];
    [self.animationPopup selectItemAtIndex:(NSInteger)s.animation];

    // Checkboxes
    self.allCapsCheckbox.state = s.allCaps ? NSControlStateValueOn : NSControlStateValueOff;
    self.wordHighlightCheckbox.state = s.wordByWordHighlight ? NSControlStateValueOn : NSControlStateValueOff;

    // Grouping
    [self.groupingPopup selectItemAtIndex:(NSInteger)self.groupingMode];
    if (self.groupingMode == SpliceKitCaptionGroupingByTime) {
        self.groupingValueField.stringValue = [NSString stringWithFormat:@"%.2g", self.maxSecondsPerSegment];
    } else {
        NSUInteger val = self.groupingMode == SpliceKitCaptionGroupingByCharCount
            ? self.maxCharsPerSegment : self.maxWordsPerSegment;
        self.groupingValueField.stringValue = [NSString stringWithFormat:@"%lu", (unsigned long)val];
    }

    [self updatePreview];
}

- (void)updatePreview {
    if (!self.previewLabel) return;
    SpliceKitCaptionStyle *s = self.style;

    NSString *word1 = s.allCaps ? @"THE " : @"The ";
    NSString *word2 = s.allCaps ? @"QUICK " : @"quick ";
    NSString *word3 = s.allCaps ? @"BROWN FOX" : @"brown fox";

    CGFloat previewFontSize = MIN(s.fontSize * 0.4, 36);
    NSFont *font = [NSFont fontWithName:s.font size:previewFontSize] ?:
                   [NSFont boldSystemFontOfSize:previewFontSize];

    NSMutableDictionary *normalAttrs = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: s.textColor ?: [NSColor whiteColor],
    } mutableCopy];

    NSMutableDictionary *highlightAttrs = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: (s.highlightColor && s.wordByWordHighlight)
            ? s.highlightColor : (s.textColor ?: [NSColor whiteColor]),
    } mutableCopy];

    if (SpliceKitCaption_usesWordHighlightRuntimeStyle(s)) {
        normalAttrs[NSKernAttributeName] = @(-1.28);
        highlightAttrs[NSKernAttributeName] = @(-1.28);
    }

    // Outline via stroke
    if (s.outlineColor && s.outlineWidth > 0) {
        normalAttrs[NSStrokeColorAttributeName] = s.outlineColor;
        normalAttrs[NSStrokeWidthAttributeName] = @(-s.outlineWidth); // negative = fill + stroke
        highlightAttrs[NSStrokeColorAttributeName] = s.outlineColor;
        highlightAttrs[NSStrokeWidthAttributeName] = @(-s.outlineWidth);
    }

    // Shadow
    if (s.shadowColor && s.shadowBlurRadius > 0) {
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = s.shadowColor;
        if (SpliceKitCaption_usesWordHighlightRuntimeStyle(s)) {
            shadow.shadowBlurRadius = 0.97;
            shadow.shadowOffset = NSMakeSize(1.42, -1.42);
        } else {
            shadow.shadowBlurRadius = s.shadowBlurRadius * 0.4;
            shadow.shadowOffset = NSMakeSize(s.shadowOffsetX * 0.4, -s.shadowOffsetY * 0.4);
        }
        normalAttrs[NSShadowAttributeName] = shadow;
        highlightAttrs[NSShadowAttributeName] = shadow;
    }

    NSMutableAttributedString *attrStr = [[NSMutableAttributedString alloc] init];
    [attrStr appendAttributedString:[[NSAttributedString alloc] initWithString:word1 attributes:normalAttrs]];
    [attrStr appendAttributedString:[[NSAttributedString alloc] initWithString:word2 attributes:highlightAttrs]];
    [attrStr appendAttributedString:[[NSAttributedString alloc] initWithString:word3 attributes:normalAttrs]];

    self.previewLabel.attributedStringValue = attrStr;
}

#pragma mark - UI Actions

- (BOOL)captionSettingsMutable {
    if (self.transcriptionInFlight || self.generationInFlight) {
        SpliceKit_log(@"[Captions] Ignoring settings change while caption processing is in flight");
        return NO;
    }
    // Keep the lazy sequence switch check here, but make restore idempotent:
    // a matching sequence key must not reapply a style during the action that
    // just changed it (especially for style-only state with no transcript).
    [self ensurePersistedStateLoaded];
    return YES;
}

- (void)presetChanged:(id)sender {
    if (![self captionSettingsMutable]) return;
    NSArray *presets = [SpliceKitCaptionStyle builtInPresets];
    NSInteger idx = self.presetPopup.indexOfSelectedItem;
    if (idx >= 0 && idx < (NSInteger)presets.count) {
        self.style = [presets[idx] copy];
        [self syncUIFromStyle];
    }
}

- (void)engineChanged:(id)sender {
    if (self.transcriptionInFlight || self.generationInFlight) {
        SpliceKit_log(@"[Captions] Ignoring engine change while caption processing is in flight");
        [self syncUIFromStyle];
        return;
    }
    NSString *engineID = [self currentEngineID];
    [[NSUserDefaults standardUserDefaults] setObject:engineID forKey:@"SpliceKitCaptionEngine"];
    SpliceKit_log(@"[Captions] Transcription engine switched to: %@", engineID);
}

- (NSString *)currentEngineID {
    id obj = self.enginePopup.selectedItem.representedObject;
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    return [[NSUserDefaults standardUserDefaults] stringForKey:@"SpliceKitCaptionEngine"] ?: @"whisperLargeV3Turbo";
}

- (BOOL)setTranscriptionEngine:(NSString *)engineID {
    NSSet *validEngines = [NSSet setWithObjects:@"appleSpeech", @"parakeetV3",
        @"whisperLargeV3Turbo", @"whisperLargeV3", nil];
    if (![validEngines containsObject:engineID]) return NO;
    if (self.transcriptionInFlight || self.generationInFlight) {
        self.errorMessage = @"Transcription engine cannot change while captions are being processed";
        return NO;
    }

    [[NSUserDefaults standardUserDefaults] setObject:engineID forKey:@"SpliceKitCaptionEngine"];
    if (self.enginePopup) {
        SpliceKit_executeOnMainThread(^{
            for (NSMenuItem *item in self.enginePopup.itemArray) {
                if ([item.representedObject isEqual:engineID]) {
                    [self.enginePopup selectItem:item];
                    break;
                }
            }
        });
    }
    SpliceKit_log(@"[Captions] Transcription engine set to: %@", engineID);
    return YES;
}

- (NSString *)transcriptionEngine {
    return [self currentEngineID];
}

- (void)fontChanged:(id)sender { if (![self captionSettingsMutable]) return; self.style.font = self.fontPopup.titleOfSelectedItem; [self updatePreview]; [self persistCaptionDraftStateForCurrentSequence]; }
static double SpliceKitCaption_fontSizeFromControl(id sender, NSSlider *slider, NSTextField *field) {
    double value = (sender == field) ? field.doubleValue : slider.doubleValue;
    if (!isfinite(value)) value = slider.doubleValue;
    if (!isfinite(value)) value = 32.0;
    double minValue = isfinite(slider.minValue) ? slider.minValue : 20.0;
    double maxValue = isfinite(slider.maxValue) ? slider.maxValue : 120.0;
    if (maxValue < minValue) { double tmp = minValue; minValue = maxValue; maxValue = tmp; }
    return MIN(MAX(value, minValue), maxValue);
}

- (void)fontSizeChanged:(id)sender {
    if (![self captionSettingsMutable]) return;
    self.style.fontSize = SpliceKitCaption_fontSizeFromControl(sender, self.fontSizeSlider, self.fontSizeField);
    self.fontSizeSlider.doubleValue = self.style.fontSize;
    self.fontSizeField.stringValue = [NSString stringWithFormat:@"%.0f", self.style.fontSize];
    [self updatePreview];
    [self persistCaptionDraftStateForCurrentSequence];
}
- (void)colorChanged:(id)sender {
    if (![self captionSettingsMutable]) return;
    self.style.textColor = self.textColorWell.color;
    self.style.highlightColor = self.highlightColorWell.color;
    self.style.outlineColor = self.outlineColorWell.color;
    self.style.shadowColor = self.shadowColorWell.color;
    [self updatePreview];
    [self persistCaptionDraftStateForCurrentSequence];
}
- (void)outlineWidthChanged:(id)sender { if (![self captionSettingsMutable]) return; self.style.outlineWidth = self.outlineWidthSlider.doubleValue; [self updatePreview]; [self persistCaptionDraftStateForCurrentSequence]; }
- (void)shadowBlurChanged:(id)sender { if (![self captionSettingsMutable]) return; self.style.shadowBlurRadius = self.shadowBlurSlider.doubleValue; [self updatePreview]; [self persistCaptionDraftStateForCurrentSequence]; }
- (void)positionChanged:(id)sender {
    if (![self captionSettingsMutable]) return;
    SpliceKitCaptionPosition position = (SpliceKitCaptionPosition)self.positionPopup.indexOfSelectedItem;
    self.style.position = position;
    if (position == SpliceKitCaptionPositionCustom) {
        self.style.customYOffset = self.positionYField.doubleValue;
    }
    [self syncPositionValueControls];
    [self persistCaptionDraftStateForCurrentSequence];
}
- (void)positionYChanged:(id)sender {
    if (![self captionSettingsMutable]) return;
    double y = (sender == self.positionYSlider) ? self.positionYSlider.doubleValue : self.positionYField.doubleValue;
    self.style.position = SpliceKitCaptionPositionCustom;
    self.style.customYOffset = SpliceKitCaption_clampedPositionY(y, self.videoHeight);
    [self.positionPopup selectItemAtIndex:(NSInteger)SpliceKitCaptionPositionCustom];
    [self syncPositionValueControls];
    [self persistCaptionDraftStateForCurrentSequence];
}
- (void)animationChanged:(id)sender { if (![self captionSettingsMutable]) return; self.style.animation = (SpliceKitCaptionAnimation)self.animationPopup.indexOfSelectedItem; [self persistCaptionDraftStateForCurrentSequence]; }
- (void)capsToggled:(id)sender { if (![self captionSettingsMutable]) return; self.style.allCaps = (self.allCapsCheckbox.state == NSControlStateValueOn); [self updatePreview]; [self persistCaptionDraftStateForCurrentSequence]; }
- (void)highlightToggled:(id)sender { if (![self captionSettingsMutable]) return; self.style.wordByWordHighlight = (self.wordHighlightCheckbox.state == NSControlStateValueOn); [self updatePreview]; [self persistCaptionDraftStateForCurrentSequence]; }

- (void)groupingChanged:(id)sender {
    if (![self captionSettingsMutable]) return;
    self.groupingMode = (SpliceKitCaptionGrouping)self.groupingPopup.indexOfSelectedItem;
    if (sender == self.groupingValueField) {
        double entered = self.groupingValueField.doubleValue;
        if (!isfinite(entered)) entered = 5.0;
        if (self.groupingMode == SpliceKitCaptionGroupingByTime) {
            self.maxSecondsPerSegment = MIN(MAX(entered, 0.25), 60.0);
        } else {
            double upper = self.groupingMode == SpliceKitCaptionGroupingByCharCount ? 500.0 : 100.0;
            entered = MIN(MAX(entered, 1.0), upper);
            NSUInteger count = (NSUInteger)llround(entered);
            if (self.groupingMode == SpliceKitCaptionGroupingByCharCount) self.maxCharsPerSegment = count;
            else if (self.groupingMode == SpliceKitCaptionGroupingByWordCount) self.maxWordsPerSegment = count;
        }
    }
    [self syncUIFromStyle];
    if (self.mutableWords.count > 0) [self regroupSegments];
    [self persistCaptionDraftStateForCurrentSequence];
}

- (NSArray<NSString *> *)captionTokensFromTranscriptText:(NSString *)text {
    NSCharacterSet *splitSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *part in [text ?: @"" componentsSeparatedByCharactersInSet:splitSet]) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:splitSet];
        if (trimmed.length > 0) [tokens addObject:trimmed];
    }
    return tokens;
}

- (SpliceKitTranscriptWord *)copyCaptionWord:(SpliceKitTranscriptWord *)source
                                        text:(NSString *)text
                                       start:(double)start
                                         end:(double)end
                                       index:(NSUInteger)index {
    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
    word.text = text ?: @"";
    word.startTime = start;
    word.endTime = end;
    // Preserve the local alignment span exactly.  Expanding every inserted
    // token to a frame here can overlap the next unchanged anchor and force
    // the normalizer to move that anchor. A tiny positive width is enough for
    // a zero-width edit while retaining the neighboring boundary.
    word.duration = MAX(end - start, 0.000001);
    word.confidence = source ? source.confidence : 1.0;
    word.timingEstimated = source ? source.timingEstimated : NO;
    word.timingOverlaps = source ? source.timingOverlaps : NO;
    word.rawStartTime = source ? source.rawStartTime : start;
    word.rawEndTime = source ? source.rawEndTime : end;
    word.timingSource = source.timingSource ?: @"transcript-edit";
    word.timingQuality = source.timingQuality ?: @"aligned";
    word.timingModel = source.timingModel;
    word.confidenceSource = source.confidenceSource;
    word.chunkID = source.chunkID;
    word.wordIndex = index;
    word.speaker = source.speaker ?: @"Unknown";
    word.clipHandle = source.clipHandle;
    word.clipTimelineStart = source ? source.clipTimelineStart : start;
    word.sourceMediaOffset = source ? source.sourceMediaOffset : 0;
    word.sourceMediaTime = source ? source.sourceMediaTime : start;
    word.sourceMediaPath = source.sourceMediaPath;
    return word;
}

- (NSString *)editableTranscriptText {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSString *text = [word.text ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (text.length > 0) [parts addObject:text];
        }
    }
    return [parts componentsJoinedByString:@" "];
}

- (void)updateTranscriptEditorFromWords {
    if (!self.panel || !self.transcriptTextView) return;

    void (^updateBlock)(void) = ^{
        NSString *text = [self editableTranscriptText];
        self.transcriptTextView.string = text ?: @"";
        self.transcriptTextView.textColor = [NSColor whiteColor];
        self.transcriptTextView.insertionPointColor = [NSColor whiteColor];
        self.transcriptTextView.typingAttributes = @{
            NSForegroundColorAttributeName: [NSColor whiteColor],
            NSFontAttributeName: self.transcriptTextView.font ?: [NSFont systemFontOfSize:12],
        };
        if (self.transcriptMetaLabel) {
            NSUInteger estimatedCount = 0;
            @synchronized (self.mutableWords) {
                for (SpliceKitTranscriptWord *word in self.mutableWords) {
                    if (word.timingEstimated) estimatedCount++;
                }
            }
            self.transcriptMetaLabel.stringValue = self.mutableWords.count > 0
                ? (estimatedCount > 0
                    ? [NSString stringWithFormat:@"%lu words, %lu segments (%lu estimated)",
                        (unsigned long)self.mutableWords.count,
                        (unsigned long)self.mutableSegments.count,
                        (unsigned long)estimatedCount]
                    : [NSString stringWithFormat:@"%lu words, %lu segments",
                        (unsigned long)self.mutableWords.count,
                        (unsigned long)self.mutableSegments.count])
                : @"No transcript loaded";
        }
    };

    if ([NSThread isMainThread]) updateBlock();
    else dispatch_async(dispatch_get_main_queue(), updateBlock);
}

// Text editing must preserve the recognizer's time anchors. A previous
// implementation redistributed the entire transcript interval by character
// count whenever the edited word count changed, which moved every untouched
// word. These helpers perform a small monotonic token alignment instead:
// unchanged tokens retain their original range and only inserted/replaced
// runs receive locally interpolated ranges between neighboring anchors.
static NSString *SpliceKitCaption_alignmentKey(NSString *token) {
    if (![token isKindOfClass:[NSString class]]) return @"";
    NSString *folded = [[token lowercaseString]
        stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:[NSLocale currentLocale]];
    NSMutableString *key = [NSMutableString stringWithCapacity:folded.length];
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar c = [folded characterAtIndex:i];
        if ([allowed characterIsMember:c]) [key appendFormat:@"%C", c];
    }
    return key;
}

- (NSArray<SpliceKitTranscriptWord *> *)alignedCaptionWordsForTokens:(NSArray<NSString *> *)tokens
                                                        existingWords:(NSArray<SpliceKitTranscriptWord *> *)existingWords {
    if (tokens.count == 0 || existingWords.count == 0) return @[];

    NSUInteger *mapping = calloc(tokens.count, sizeof(NSUInteger));
    if (!mapping) return @[];
    for (NSUInteger i = 0; i < tokens.count; i++) mapping[i] = NSNotFound;

    // LCS gives repeated tokens a stable monotonic match (for example, adding
    // a second "one" before an existing "one two ... one"). Keep the matrix
    // bounded so a pathological multi-hour transcript cannot exhaust FCP's
    // process; large edits use the same monotonic walk only after retaining
    // their exact common prefix and suffix below.
    NSUInteger targetCount = tokens.count;
    NSUInteger sourceCount = existingWords.count;
    NSUInteger cellCount = (targetCount + 1) * (sourceCount + 1);
    if (targetCount > 0 && sourceCount > 0 && cellCount <= 4000001) {
        uint32_t *lcs = calloc(cellCount, sizeof(uint32_t));
        if (lcs) {
            for (NSInteger ti = (NSInteger)targetCount - 1; ti >= 0; ti--) {
                NSString *targetKey = SpliceKitCaption_alignmentKey(tokens[(NSUInteger)ti]);
                for (NSInteger si = (NSInteger)sourceCount - 1; si >= 0; si--) {
                    NSUInteger row = ((NSUInteger)ti) * (sourceCount + 1);
                    NSUInteger nextRow = ((NSUInteger)ti + 1) * (sourceCount + 1);
                    NSString *sourceKey = SpliceKitCaption_alignmentKey(
                        existingWords[(NSUInteger)si].text);
                    if (targetKey.length > 0 && [targetKey isEqualToString:sourceKey]) {
                        lcs[row + (NSUInteger)si] = 1 + lcs[nextRow + (NSUInteger)si + 1];
                    } else {
                        lcs[row + (NSUInteger)si] = MAX(lcs[nextRow + (NSUInteger)si],
                                                         lcs[row + (NSUInteger)si + 1]);
                    }
                }
            }
            NSUInteger ti = 0, si = 0;
            while (ti < targetCount && si < sourceCount) {
                NSString *targetKey = SpliceKitCaption_alignmentKey(tokens[ti]);
                NSString *sourceKey = SpliceKitCaption_alignmentKey(existingWords[si].text);
                if (targetKey.length > 0 && [targetKey isEqualToString:sourceKey]) {
                    mapping[ti++] = si++;
                } else if (lcs[(ti + 1) * (sourceCount + 1) + si] >=
                           lcs[ti * (sourceCount + 1) + si + 1]) {
                    ti++;
                } else {
                    si++;
                }
            }
            free(lcs);
        }
    } else {
        // Bounded fallback for unusually large edits. Matching a common prefix
        // and suffix prevents a single repeated token from stealing all later
        // anchors while keeping memory proportional to the transcript size.
        NSUInteger prefix = 0;
        while (prefix < targetCount && prefix < sourceCount &&
               [SpliceKitCaption_alignmentKey(tokens[prefix])
                   isEqualToString:SpliceKitCaption_alignmentKey(existingWords[prefix].text)]) {
            mapping[prefix] = prefix;
            prefix++;
        }
        NSUInteger targetEnd = targetCount, sourceEnd = sourceCount;
        while (targetEnd > prefix && sourceEnd > prefix &&
               [SpliceKitCaption_alignmentKey(tokens[targetEnd - 1])
                   isEqualToString:SpliceKitCaption_alignmentKey(existingWords[sourceEnd - 1].text)]) {
            mapping[targetEnd - 1] = sourceEnd - 1;
            targetEnd--; sourceEnd--;
        }
    }

    NSMutableArray<SpliceKitTranscriptWord *> *editedWords =
        [NSMutableArray arrayWithCapacity:tokens.count];
    NSUInteger targetIndex = 0;
    while (targetIndex < tokens.count) {
        NSUInteger sourceIndex = mapping[targetIndex];
        if (sourceIndex != NSNotFound) {
            SpliceKitTranscriptWord *source = existingWords[sourceIndex];
            [editedWords addObject:[self copyCaptionWord:source
                                                   text:tokens[targetIndex]
                                                  start:source.startTime
                                                    end:source.endTime
                                                  index:editedWords.count]];
            targetIndex++;
            continue;
        }

        NSUInteger runStart = targetIndex;
        while (targetIndex < tokens.count && mapping[targetIndex] == NSNotFound) targetIndex++;
        NSUInteger runEnd = targetIndex;
        BOOL hasPreviousAnchor = (runStart > 0 && mapping[runStart - 1] != NSNotFound);
        NSUInteger nextSource = (runEnd < tokens.count) ? mapping[runEnd] : NSNotFound;

        double localStart = 0;
        NSUInteger regionSourceStart = hasPreviousAnchor ? mapping[runStart - 1] + 1 : 0;
        NSUInteger regionSourceEnd = nextSource != NSNotFound ? nextSource : sourceCount;
        if (regionSourceStart < regionSourceEnd) {
            localStart = existingWords[regionSourceStart].startTime;
        } else if (hasPreviousAnchor) {
            localStart = existingWords[mapping[runStart - 1]].endTime;
        } else if (nextSource != NSNotFound) {
            localStart = existingWords[nextSource].startTime;
        } else {
            localStart = existingWords.firstObject.startTime;
        }

        double localEnd = (nextSource != NSNotFound)
            ? existingWords[nextSource].startTime
            : (regionSourceStart < regionSourceEnd
                ? existingWords[regionSourceEnd - 1].endTime
                : localStart);
        NSUInteger runCount = runEnd - runStart;
        if (!isfinite(localStart)) localStart = 0;
        if (!isfinite(localEnd)) localEnd = localStart;
        double slot = (localEnd - localStart) / MAX((double)runCount, 1.0);
        if (!isfinite(slot) || slot < 0) slot = 0;

        SpliceKitTranscriptWord *metadataSource = nil;
        if (hasPreviousAnchor) metadataSource = existingWords[mapping[runStart - 1]];
        else if (nextSource != NSNotFound) metadataSource = existingWords[nextSource];
        else metadataSource = existingWords.lastObject;
        for (NSUInteger i = runStart; i < runEnd; i++) {
            double start = localStart + slot * (double)(i - runStart);
            double end = (i + 1 == runEnd) ? localEnd : (start + slot);
            if (end < start) end = start;
            SpliceKitTranscriptWord *inserted = [self copyCaptionWord:metadataSource
                                                   text:tokens[i]
                                                  start:start
                                                    end:end
                                                  index:editedWords.count];
            inserted.timingEstimated = YES;
            inserted.timingSource = @"transcript-edit-local-interpolation";
            inserted.timingQuality = @"estimated";
            [editedWords addObject:inserted];
        }
    }
    free(mapping);
    return [editedWords copy];
}

- (NSDictionary *)setTranscriptText:(NSString *)text {
    if (self.transcriptionInFlight ||
        (self.generationInFlight && !self.applyingTranscriptEditInternally)) {
        return @{@"status": @"busy",
                 @"error": @"Transcript edits are unavailable while captions are being processed"};
    }
    NSString *trimmedText = [text ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *tokens = [self captionTokensFromTranscriptText:trimmedText];
    if (tokens.count == 0) return @{@"error": @"Transcript text is empty"};

    NSArray<SpliceKitTranscriptWord *> *existingWords = nil;
    @synchronized (self.mutableWords) {
        existingWords = [self.mutableWords copy];
    }

    if (existingWords.count == 0) {
        return @{@"error": @"No timed words to edit — transcribe first or use captions.setWords"};
    }

    NSArray<SpliceKitTranscriptWord *> *editedWords =
        [self alignedCaptionWordsForTokens:tokens existingWords:existingWords];

    NSArray<SpliceKitTranscriptWord *> *normalizedWords =
        [self normalizedCaptionWordsFromWords:editedWords context:@"Edited caption transcript"];
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.mutableWords addObjectsFromArray:normalizedWords];
    }

    self.status = SpliceKitCaptionStatusReady;
    self.errorMessage = nil;
    [self regroupSegments];
    [self persistCaptionDraftStateForCurrentSequence];
    [self updateTranscriptEditorFromWords];

    NSString *message = [NSString stringWithFormat:@"Applied transcript edits: %lu words, %lu segments",
        (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count];
    if (self.panel) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusLabel.stringValue = message;
        });
    }

    return @{
        @"status": @"ok",
        @"wordCount": @(self.mutableWords.count),
        @"segmentCount": @(self.mutableSegments.count),
        @"text": [self editableTranscriptText],
    };
}

- (NSDictionary *)applyTranscriptEditorTextIfNeeded {
    if (!self.panel || !self.transcriptTextView) return @{@"status": @"ok", @"applied": @NO};

    __block NSString *editorText = nil;
    void (^readBlock)(void) = ^{
        editorText = self.transcriptTextView.string ?: @"";
    };
    if ([NSThread isMainThread]) readBlock();
    else dispatch_sync(dispatch_get_main_queue(), readBlock);

    NSString *trimmed = [editorText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || self.mutableWords.count == 0) {
        return @{@"status": @"ok", @"applied": @NO};
    }
    if ([trimmed isEqualToString:[[self editableTranscriptText] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]]) {
        return @{@"status": @"ok", @"applied": @NO};
    }

    NSMutableDictionary *result = [[self setTranscriptText:editorText] mutableCopy];
    if (!result[@"error"]) result[@"applied"] = @YES;
    return result;
}

- (void)applyTranscriptClicked:(id)sender {
    NSDictionary *result = [self setTranscriptText:self.transcriptTextView.string ?: @""];
    if (result[@"error"]) {
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", result[@"error"]];
    }
}

- (void)transcribeClicked:(id)sender { [self transcribeTimeline]; }
- (void)generateClicked:(id)sender {
    self.generateButton.enabled = NO;
    self.statusLabel.stringValue = @"Generating captions...";
    // Must run on background thread — generateCaptions does dispatch_sync to main
    // for the import step, which would deadlock if called from main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = [self generateCaptions];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.generateButton.enabled = YES;
            if (result[@"error"]) {
                self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", result[@"error"]];
            }
        });
    });
}

- (void)exportSRTClicked:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"srt"]];
    panel.nameFieldStringValue = @"captions.srt";
    [panel beginSheetModalForWindow:self.panel completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            [self exportSRT:panel.URL.path];
        }
    }];
}

- (void)exportTXTClicked:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"txt"]];
    panel.nameFieldStringValue = @"captions.txt";
    [panel beginSheetModalForWindow:self.panel completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            [self exportTXT:panel.URL.path];
        }
    }];
}

- (void)windowWillClose:(NSNotification *)notification {
    // Panel closed by user — just let it hide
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
    [self.panel makeKeyAndOrderFront:nil];

    // Motion title channels are not always ready at the first open tick after
    // relaunch, so repair after the panel is visible and the project is active.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.panel.isVisible) {
            [self repairPersistedCaptionsOnCurrentSequenceIfNeeded];
        }
    });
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
    return self.panel && self.panel.isVisible;
}

- (void)enableAutomaticRestore {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self enableAutomaticRestore];
        });
        return;
    }

    if (!self.automaticRestoreObserver) {
        __weak typeof(self) weakSelf = self;
        // We fire restore whenever an FCP window becomes main — including on
        // launch-time timeline restoration — because caption positions don't
        // survive in the project XML and must be reapplied via ObjC.
        self.automaticRestoreObserver =
            [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidBecomeMainNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(__unused NSNotification *note) {
            [weakSelf scheduleAutomaticRestoreAttemptsWithInitialDelay:0.15];
        }];
    }

    // Always kick off a restore attempt on enable so captions repair even if
    // the current window became main before the observer was attached.
    [self scheduleAutomaticRestoreAttemptsWithInitialDelay:0.6];
}

- (void)scheduleAutomaticRestoreAttemptsWithInitialDelay:(NSTimeInterval)initialDelay {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self scheduleAutomaticRestoreAttemptsWithInitialDelay:initialDelay];
        });
        return;
    }

    self.automaticRestoreGeneration += 1;
    NSUInteger generation = self.automaticRestoreGeneration;
    NSArray<NSNumber *> *offsets = @[ @0.0, @0.35, @0.9, @1.8, @3.5, @6.0, @10.0 ];
    __weak typeof(self) weakSelf = self;

    for (NSNumber *offset in offsets) {
        NSTimeInterval delay = initialDelay + offset.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!weakSelf) return;
            if (weakSelf.automaticRestoreGeneration != generation) return;
            [weakSelf repairPersistedCaptionsOnCurrentSequenceIfNeeded];
        });
    }
}

- (NSDictionary *)captionDraftGroupingDictionary {
    return @{
        @"mode": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
        @"maxWords": @(self.maxWordsPerSegment),
        @"maxChars": @(self.maxCharsPerSegment),
        @"maxSeconds": @(self.maxSecondsPerSegment),
    };
}

static double SpliceKitCaption_displayEndForInterGroupGap(double segmentEnd,
                                                           double nextSegmentStart,
                                                           double maxHold) {
    double gap = nextSegmentStart - segmentEnd;
    return (gap > 0.0 && gap <= maxHold) ? nextSegmentStart : segmentEnd;
}

static double SpliceKitCaption_wordDisplayEnd(double acousticEnd, double nextStart, double maxHold) {
    // Switch highlights at the next acoustic onset, but do not leave the old
    // word highlighted across a real pause within a manually sized group.
    return MIN(nextStart, SpliceKitCaption_displayEndForInterGroupGap(acousticEnd, nextStart, maxHold));
}

static NSUInteger SpliceKitCaption_canonicalPositionIndex(NSArray<NSNumber *> *depths) {
    NSUInteger index = NSNotFound;
    NSUInteger best = NSUIntegerMax;
    for (NSUInteger i = 0; i < depths.count; i++) {
        NSUInteger depth = depths[i].unsignedIntegerValue;
        if (depth < best) { best = depth; index = i; }
    }
    return index;
}

- (NSArray<NSDictionary *> *)runtimeEntriesForStyle:(SpliceKitCaptionStyle *)style {
    SpliceKitCaptionStyle *s = style ?: self.style;
    BOOL useWordHighlightRuntime = (s.wordByWordHighlight && s.highlightColor != nil);
    NSMutableArray<NSDictionary *> *runtimeEntries = [NSMutableArray array];
    // Keep acoustic word anchors untouched, but avoid a visible flash of the
    // blank gap created by grouping around a short inter-group pause.  Holds
    // are deliberately bounded so a real silence remains a real silence.
    const double kInterGroupDisplayHoldMax = 0.45;

    for (NSUInteger segIndex = 0; segIndex < self.mutableSegments.count; segIndex++) {
        SpliceKitCaptionSegment *seg = self.mutableSegments[segIndex];
        NSString *segmentText = s.allCaps ? [seg.text uppercaseString] : seg.text;
        NSString *trimmed = [segmentText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;
        double displayEnd = seg.endTime;
        if (segIndex + 1 < self.mutableSegments.count) {
            SpliceKitCaptionSegment *next = self.mutableSegments[segIndex + 1];
            displayEnd = SpliceKitCaption_displayEndForInterGroupGap(
                seg.endTime, next.startTime, kInterGroupDisplayHoldMax);
        }

        BOOL segmentTimingFallback = NO;
        for (SpliceKitTranscriptWord *word in seg.words) {
            if (word.displayAsSegment ||
                [word.timingQuality isEqualToString:@"segment-fallback"]) {
                segmentTimingFallback = YES;
                break;
            }
        }
        if (useWordHighlightRuntime && seg.words.count > 0 && !segmentTimingFallback) {
            NSMutableArray<NSString *> *displayWords = [NSMutableArray arrayWithCapacity:seg.words.count];
            for (SpliceKitTranscriptWord *sourceWord in seg.words) {
                NSString *wordText = sourceWord.text ?: @"";
                if (s.allCaps) wordText = [wordText uppercaseString];
                [displayWords addObject:wordText];
            }

            for (NSUInteger wordIndex = 0; wordIndex < seg.words.count; wordIndex++) {
                SpliceKitTranscriptWord *word = seg.words[wordIndex];
                double titleStart = word.startTime;
                double titleEnd = (wordIndex + 1 < seg.words.count)
                    ? SpliceKitCaption_wordDisplayEnd(word.endTime,
                        seg.words[wordIndex + 1].startTime, kInterGroupDisplayHoldMax) : seg.endTime;
                if (wordIndex + 1 == seg.words.count && displayEnd > titleEnd) {
                    titleEnd = displayEnd;
                }
                double frameDuration = [self captionFrameDurationSeconds];
                if (!isfinite(titleEnd) || titleEnd <= titleStart) {
                    titleEnd = titleStart + frameDuration;
                }
                double titleDuration = MAX(titleEnd - titleStart, frameDuration);
                [runtimeEntries addObject:@{
                    @"segmentIndex": @(segIndex),
                    @"activeWordIndex": @(wordIndex),
                    @"words": displayWords,
                    @"text": trimmed,
                    @"startTime": @(titleStart),
                    @"endTime": @(titleEnd),
                    @"acousticEndTime": @(word.endTime),
                    @"duration": @(titleDuration),
                    @"displayHold": @(titleEnd > word.endTime + 1e-9),
                    @"mode": @"wordHighlight",
                }];
            }
        } else {
            [runtimeEntries addObject:@{
                @"segmentIndex": @(segIndex),
                @"text": trimmed,
                @"startTime": @(seg.startTime),
                @"endTime": @(displayEnd),
                @"acousticEndTime": @(seg.endTime),
                @"duration": @(MAX(displayEnd - seg.startTime, seg.duration)),
                @"displayHold": @(displayEnd > seg.endTime + 1e-9),
                @"mode": @"segment",
                @"timingQuality": segmentTimingFallback ? @"segment-fallback" : @"acoustic",
            }];
        }
    }

    return runtimeEntries;
}

- (NSDictionary *)captionTranscriptPersistenceSection {
    NSMutableArray *wordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [wordDicts addObject:SpliceKitCaption_transcriptWordToDictionary(word)];
        }
    }
    NSMutableDictionary *section = [@{
        @"status": @"ready",
        @"frameRate": @(self.frameRate),
        @"words": wordDicts,
    } mutableCopy];
    // Provenance: which engine produced this, when, and against what audio.
    // Without these fields a restored transcript is indistinguishable from one
    // made against the current timeline arrangement.
    if (self.transcriptionEngineUsed.length > 0) section[@"engine"] = self.transcriptionEngineUsed;
    if (self.transcribedAtISO.length > 0) section[@"transcribedAt"] = self.transcribedAtISO;
    if (self.transcribedAudioDuration > 0) section[@"audioDuration"] = @(self.transcribedAudioDuration);
    if (self.transcribedAudioSampleRate > 0) section[@"audioSampleRate"] = @(self.transcribedAudioSampleRate);
    if (self.transcribedAudioFingerprint.length > 0) {
        section[@"audioFingerprint"] = self.transcribedAudioFingerprint;
    }
    NSString *fingerprint = self.transcriptionJobFingerprint;
    NSString *sequenceKey = self.transcriptionJobSequenceKey;
    if (fingerprint.length == 0 || sequenceKey.length == 0) {
        NSDictionary *snapshot = [self captureCaptionTimelineSnapshot];
        if (fingerprint.length == 0) fingerprint = snapshot[@"fingerprint"];
        if (sequenceKey.length == 0) sequenceKey = snapshot[@"sequenceKey"];
    }
    if (fingerprint.length > 0) section[@"timelineFingerprint"] = fingerprint;
    if (sequenceKey.length > 0) section[@"sequenceKey"] = sequenceKey;
    return section;
}

- (void)ensurePersistedStateLoaded {
    // This method may be reached by one-shot RPC style/generate calls on a
    // worker queue. Keep the mutable words/segments and status transitions on
    // the main thread, just like the restore path itself.
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self ensurePersistedStateLoaded];
        });
        return;
    }
    if (self.status == SpliceKitCaptionStatusTranscribing ||
        self.status == SpliceKitCaptionStatusGenerating) {
        return;
    }
    if (self.mutableWords.count > 0) {
        id sequence = SpliceKitCaption_currentSequence();
        NSDictionary *identity = SpliceKit_sequenceIdentity(sequence);
        NSString *currentKey = [identity[@"cacheKey"] isKindOfClass:[NSString class]]
            ? identity[@"cacheKey"] : nil;
        if (currentKey.length > 0 &&
            ([self.lastRestoredSequenceKey isEqualToString:currentKey] ||
             [self.transcriptionJobSequenceKey isEqualToString:currentKey])) {
            return;
        }
        // The panel is shared across projects. Do not let a nonempty transcript
        // from the previous sequence leak into a newly active sequence.
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
            [self.mutableSegments removeAllObjects];
        }
        self.transcriptionEngineUsed = nil;
        self.transcribedAtISO = nil;
        self.transcribedAudioDuration = 0;
        self.transcribedAudioSampleRate = 0;
        self.transcribedAudioFingerprint = nil;
        self.transcriptionJobSequence = nil;
        self.transcriptionJobSequenceKey = nil;
        self.transcriptionJobFingerprint = nil;
        self.status = SpliceKitCaptionStatusIdle;
    }
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

- (void)persistCaptionDraftStateForCurrentSequence {
    if (self.suppressPersistenceWrites) return;

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    NSMutableDictionary *captions = [[state[@"captions"] isKindOfClass:[NSDictionary class]]
        ? [state[@"captions"] mutableCopy]
        : [NSMutableDictionary dictionary] mutableCopy];
    captions[@"draftStyle"] = [self.style toDictionary];
    captions[@"draftGrouping"] = [self captionDraftGroupingDictionary];
    state[@"captions"] = captions;
    if (self.mutableWords.count > 0) {
        state[@"transcript"] = [self captionTranscriptPersistenceSection];
    }

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Captions] Failed to persist draft state: %@", error.localizedDescription);
    }
}

- (void)persistGeneratedCaptionStateWithRuntimeEntries:(NSArray<NSDictionary *> *)runtimeEntries
                                                 style:(SpliceKitCaptionStyle *)style {
    if (self.suppressPersistenceWrites || runtimeEntries.count == 0) return;

    id sequence = self.generationJobSequence ?: SpliceKitCaption_currentSequence();
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    NSMutableDictionary *captions = [[state[@"captions"] isKindOfClass:[NSDictionary class]]
        ? [state[@"captions"] mutableCopy]
        : [NSMutableDictionary dictionary] mutableCopy];
    captions[@"draftStyle"] = [self.style toDictionary];
    captions[@"draftGrouping"] = [self captionDraftGroupingDictionary];
    captions[@"generatedStyle"] = [(style ?: self.style) toDictionary];
    captions[@"generatedRuntimeEntries"] = runtimeEntries;
    captions[@"generatedStorylineName"] = kSpliceKitCaptionStorylineName;
    captions[@"generatedAt"] = @([[NSDate date] timeIntervalSince1970]);
    state[@"captions"] = captions;
    if (self.mutableWords.count > 0) {
        state[@"transcript"] = [self captionTranscriptPersistenceSection];
    }

    NSString *sequenceKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
        ? state[@"sequenceIdentity"][@"cacheKey"] : nil;
    if (self.generationJobSequenceKey.length > 0 &&
        sequenceKey.length > 0 &&
        ![self.generationJobSequenceKey isEqualToString:sequenceKey]) {
        SpliceKit_log(@"[Captions] Refusing generated-state write to unexpected sequence %@ (job target %@)",
                      sequenceKey, self.generationJobSequenceKey);
        return;
    }

    NSError *error = nil;
    BOOL saved = SpliceKit_saveSequenceState(sequence, state, &error);
    if (!saved && error) {
        SpliceKit_log(@"[Captions] Failed to persist generated caption state: %@", error.localizedDescription);
    }

    // Direct insertion has already applied text, styling, and position to every
    // generated title. Mark this sequence healed and invalidate restore timers
    // scheduled before generation began. Clearing these keys here previously
    // caused a delayed retry to rewrite all fresh titles while FCP's text
    // inspector was rendering, crashing TXStylePreviewController.
    if (saved && sequenceKey.length > 0) {
        SpliceKit_executeOnMainThread(^{
            self.lastHeadlessRestoredSequenceKey = sequenceKey;
            self.lastHealedSequenceKey = sequenceKey;
            self.automaticRestoreGeneration += 1;
        });
        SpliceKit_log(@"[Captions] Freshly generated titles marked healed for %@; pending restore retries cancelled",
                      sequenceKey);
    }
}

- (CGFloat)yOffsetForStyle:(SpliceKitCaptionStyle *)style {
    SpliceKitCaptionStyle *resolvedStyle = style ?: self.style;
    switch (resolvedStyle.position) {
        case SpliceKitCaptionPositionBottom: return -236.0;
        case SpliceKitCaptionPositionCenter: return 0;
        case SpliceKitCaptionPositionTop: return 345.6;
        case SpliceKitCaptionPositionCustom:
            return SpliceKitCaption_clampedPositionY(resolvedStyle.customYOffset, self.videoHeight);
    }
    return 0;
}

#pragma mark - Style Management

- (void)setStyle:(SpliceKitCaptionStyle *)style {
    if ((self.transcriptionInFlight || self.generationInFlight) && !self.applyingTranscriptEditInternally) {
        SpliceKit_log(@"[Captions] Ignoring style change while caption processing is in flight");
        return;
    }
    // API callers can set a style immediately after relaunch, before opening
    // the panel or polling getState. Restore the current sequence first so a
    // draft write never runs against an empty in-memory transcript.
    [self ensurePersistedStateLoaded];
    _style = [style copy];
    // Keep API supplied and restored styles in the same coordinate domain as
    // runtime rendering. This prevents currentStyle/getState from exposing a
    // stale pixel-space value that the renderer later clamps differently.
    if (_style.position == SpliceKitCaptionPositionCustom) {
        _style.customYOffset = SpliceKitCaption_clampedPositionY(
            _style.customYOffset, self.videoHeight);
    }
    if (self.panel) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncUIFromStyle];
        });
    }
    if (!self.suppressPersistenceWrites) {
        [self persistCaptionDraftStateForCurrentSequence];
    }
}

- (SpliceKitCaptionStyle *)currentStyle {
    // captions.generate merges one-shot style parameters from currentStyle
    // before it enters its worker. Make that read participate in lazy restore.
    [self ensurePersistedStateLoaded];
    return [self.style copy];
}

#pragma mark - Transcription

static NSString *SpliceKitCaption_isoTimestampNow(void) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSISO8601DateFormatter alloc] init];
    });
    return [formatter stringFromDate:[NSDate date]];
}

- (NSDictionary *)captureCaptionTimelineSnapshot {
    __block NSMutableDictionary *snapshot = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        id sequence = timeline && [timeline respondsToSelector:@selector(sequence)]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
        if (!timeline || !sequence) return;

        NSDictionary *identity = SpliceKit_sequenceIdentity(sequence);
        NSString *fingerprint = nil;
        NSString *durationSource = nil;
        SpliceKitCaption_CMTime duration =
            SpliceKitCaption_programDurationForSequence(sequence, &durationSource);
        NSString *sourceError = nil;
        NSArray *sources = SpliceKitCaption_fullTimelineShareSources(
            timeline, duration, &sourceError);
        if (sources.count > 0) {
            fingerprint = SpliceKitCaption_fingerprintForShareSources(sources);
        }
        snapshot = [@{
            @"sequence": sequence,
            @"sequenceKey": identity[@"cacheKey"] ?: @"",
            @"mediaIdentifier": identity[@"mediaIdentifier"] ?: @"",
            @"fingerprint": fingerprint ?: @"",
            @"duration": @(SpliceKitCaption_CMTimeToSeconds(duration)),
            @"durationSource": durationSource ?: @"",
        } mutableCopy];
        if (sourceError.length > 0) snapshot[@"sourceError"] = sourceError;
    });
    return snapshot;
}

- (BOOL)captionTimelineSnapshotMatchesSequence:(id)expectedSequence
                                      sequenceKey:(NSString *)expectedKey
                                       fingerprint:(NSString *)expectedFingerprint
                                             error:(NSString **)errorOut {
    NSDictionary *current = [self captureCaptionTimelineSnapshot];
    id currentSequence = current[@"sequence"];
    if (!currentSequence) {
        if (errorOut) *errorOut = @"The active project disappeared while captions were being processed.";
        return NO;
    }
    if (expectedFingerprint.length == 0) {
        if (errorOut) *errorOut = @"Could not capture an immutable timeline fingerprint for this caption job.";
        return NO;
    }
    if (expectedSequence && currentSequence != expectedSequence) {
        if (errorOut) *errorOut = @"The active project changed while captions were being processed.";
        return NO;
    }
    NSString *currentKey = current[@"sequenceKey"];
    if (expectedKey.length > 0 && currentKey.length > 0 &&
        ![expectedKey isEqualToString:currentKey]) {
        if (errorOut) *errorOut = @"The active sequence changed while captions were being processed.";
        return NO;
    }
    if (expectedFingerprint.length > 0) {
        NSString *currentFingerprint = current[@"fingerprint"];
        if (currentFingerprint.length == 0 ||
            ![expectedFingerprint isEqualToString:currentFingerprint]) {
            if (errorOut) *errorOut = @"The project edits changed while captions were being processed.";
            return NO;
        }
    }
    return YES;
}

- (BOOL)beginCaptionTranscriptionJob {
    NSDictionary *snapshot = [self captureCaptionTimelineSnapshot];
    id sequence = snapshot[@"sequence"];
    if (!sequence) {
        [self transcriptionFailedWithError:@"No active timeline. Open a project first."];
        return NO;
    }
    NSString *fingerprint = snapshot[@"fingerprint"];
    if (fingerprint.length == 0) {
        [self transcriptionFailedWithError:
            @"Could not capture an immutable timeline fingerprint. Transcription was not started."];
        return NO;
    }
    self.transcriptionJobSequence = sequence;
    self.transcriptionJobSequenceKey = snapshot[@"sequenceKey"];
    self.transcriptionJobFingerprint = fingerprint;
    self.transcriptionJobGeneration += 1;
    self.errorMessage = nil;
    SpliceKit_log(@"[Captions] Transcription job %@ sequence=%@ fingerprint=%@",
                  @(self.transcriptionJobGeneration),
                  self.transcriptionJobSequenceKey ?: @"<none>",
                  self.transcriptionJobFingerprint.length > 0 ? @"captured" : @"unavailable");
    return YES;
}

- (void)transcribeTimeline {
    // Re-entrancy guard: never stack concurrent transcriptions (they fight over
    // mutableWords and the progress UI) and never transcribe during generation.
    if (self.transcriptionInFlight || self.status == SpliceKitCaptionStatusTranscribing) {
        SpliceKit_log(@"[Captions] transcribeTimeline ignored — transcription already in progress");
        return;
    }
    if (self.generationInFlight || self.status == SpliceKitCaptionStatusGenerating) {
        SpliceKit_log(@"[Captions] transcribeTimeline ignored — generation in progress");
        return;
    }
    self.transcriptionInFlight = YES;
    if (![self beginCaptionTranscriptionJob]) {
        self.transcriptionInFlight = NO;
        return;
    }
    self.status = SpliceKitCaptionStatusTranscribing;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.transcribeButton.enabled = NO;
        self.statusLabel.stringValue = @"Transcribing timeline...";
        if (self.progressBar) {
            self.progressBar.hidden = NO;
            self.progressBar.indeterminate = YES;
            [self.progressBar startAnimation:nil];
        }
    });

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self performCaptionTranscription];
    });
}

- (double)captionFrameDurationSeconds {
    double frameDuration = 0;
    if (self.fdNum > 0 && self.fdDen > 0) {
        frameDuration = (double)self.fdNum / (double)self.fdDen;
    }
    if ((!isfinite(frameDuration) || frameDuration <= 0) &&
        self.frameRate > 0 && isfinite(self.frameRate)) {
        frameDuration = 1.0 / self.frameRate;
    }
    if (!isfinite(frameDuration) || frameDuration <= 0) {
        frameDuration = 1.0 / 30.0;
    }
    return frameDuration;
}

- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words
                                                                 context:(NSString *)context {
    if (words.count == 0) return @[];

    double minDuration = MAX([self captionFrameDurationSeconds], 0.001);
    NSCharacterSet *trimSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSMutableArray<SpliceKitTranscriptWord *> *validWords = [NSMutableArray arrayWithCapacity:words.count];

    NSUInteger droppedWords = 0;
    NSUInteger clampedStarts = 0;
    NSUInteger repairedDurations = 0;
    NSUInteger overlappingRanges = 0;

    for (SpliceKitTranscriptWord *word in words) {
        if (![word isKindOfClass:[SpliceKitTranscriptWord class]]) {
            droppedWords++;
            continue;
        }

        NSString *trimmedText = [word.text ?: @"" stringByTrimmingCharactersInSet:trimSet];
        if (trimmedText.length == 0) {
            droppedWords++;
            continue;
        }

        double start = word.startTime;
        double end = word.endTime;
        double duration = word.duration;
        if (!isfinite(start)) {
            droppedWords++;
            continue;
        }

        if (start < 0) {
            double usableDuration = (isfinite(end) && end > start) ? (end - start)
                : ((isfinite(duration) && duration > 0) ? duration : minDuration);
            start = 0;
            end = start + usableDuration;
            clampedStarts++;
        }

        if (!isfinite(end) || end <= start) {
            if (isfinite(duration) && duration > 0) {
                end = start + duration;
            } else {
                end = start + minDuration;
            }
            repairedDurations++;
        }

        if (!isfinite(end) || end <= start) {
            droppedWords++;
            continue;
        }

        word.text = trimmedText;
        word.startTime = start;
        word.endTime = end;
        word.duration = end - start;
        if (!isfinite(word.rawStartTime)) word.rawStartTime = start;
        if (!isfinite(word.rawEndTime)) word.rawEndTime = end;
        if (word.rawEndTime <= word.rawStartTime) {
            word.rawStartTime = start;
            word.rawEndTime = end;
        }
        if (word.timingSource.length == 0) word.timingSource = @"normalized";
        if (word.timingQuality.length == 0) word.timingQuality = word.timingEstimated
            ? @"estimated" : @"recognizer";
        [validWords addObject:word];
    }

    // Equal onsets are common with coarse or fallback alignment. Preserve the
    // recognizer's token order instead of sorting a phrase by duration/text.
    [validWords sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
        if (a.startTime < b.startTime) return NSOrderedAscending;
        if (a.startTime > b.startTime) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    // Preserve each model range exactly. Overlap is a quality signal for the
    // caller and must not be repaired by moving later words, which destroys
    // the recognizer's raw anchors and can accumulate seconds of drift.
    for (NSUInteger i = 1; i < validWords.count; i++) {
        SpliceKitTranscriptWord *previous = validWords[i - 1];
        SpliceKitTranscriptWord *word = validWords[i];
        if (word.startTime < previous.endTime) {
            previous.timingOverlaps = YES;
            word.timingOverlaps = YES;
            overlappingRanges++;
        }
    }

    for (NSUInteger i = 0; i < validWords.count; i++) {
        validWords[i].wordIndex = i;
    }

    if (droppedWords > 0 || clampedStarts > 0 || repairedDurations > 0 ||
        overlappingRanges > 0) {
        SpliceKit_log(@"[Captions][Timing] %@ normalized %lu words: dropped=%lu clampedStarts=%lu repairedDurations=%lu overlappingRanges=%lu",
                      context ?: @"caption words",
                      (unsigned long)validWords.count,
                      (unsigned long)droppedWords,
                      (unsigned long)clampedStarts,
                      (unsigned long)repairedDurations,
                      (unsigned long)overlappingRanges);
    } else {
        SpliceKit_log(@"[Captions][Timing] %@ normalized %lu words with no repairs",
                      context ?: @"caption words",
                      (unsigned long)validWords.count);
    }

    return [validWords copy];
}

- (void)transcriptionFinishedWithWords:(NSArray<SpliceKitTranscriptWord *> *)words {
    NSString *snapshotError = nil;
    if (![self captionTimelineSnapshotMatchesSequence:self.transcriptionJobSequence
                                           sequenceKey:self.transcriptionJobSequenceKey
                                            fingerprint:self.transcriptionJobFingerprint
                                                  error:&snapshotError]) {
        [self transcriptionFailedWithError:snapshotError ?: @"The project changed while transcription was running."];
        return;
    }
    self.transcriptionInFlight = NO;
    // A successful run supersedes any stale error from a previous attempt —
    // otherwise getState keeps surfacing the old failure forever.
    self.errorMessage = nil;
    NSArray<SpliceKitTranscriptWord *> *normalizedWords =
        [self normalizedCaptionWordsFromWords:words context:@"Transcriber output"];
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.mutableWords addObjectsFromArray:normalizedWords ?: @[]];
    }

    self.status = SpliceKitCaptionStatusReady;
    self.lastRestoredSequenceKey = self.transcriptionJobSequenceKey;
    [self regroupSegments];
    [self persistCaptionDraftStateForCurrentSequence];
    [self updateTranscriptEditorFromWords];

    dispatch_async(dispatch_get_main_queue(), ^{
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        if (self.progressBar) {
            self.progressBar.hidden = YES;
        }
        self.transcribeButton.enabled = YES;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu words, %lu segments",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count];
    });

    SpliceKit_log(@"[Captions] Transcription complete: %lu words",
                  (unsigned long)self.mutableWords.count);
}

- (void)transcriptionFailedWithError:(NSString *)error {
    // The previous words remain available for recovery, but the attempted job
    // may already have recorded a NEW rendered-audio fingerprint. Never let
    // generation validate those old timings against the failed job's audio.
    self.transcribedAudioFingerprint = nil;
    self.transcribedAudioDuration = 0;
    self.transcribedAudioSampleRate = 0;
    self.transcriptionEngineUsed = nil;
    self.transcribedAtISO = nil;
    self.transcriptionInFlight = NO;
    self.status = SpliceKitCaptionStatusError;
    self.errorMessage = error;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        if (self.progressBar) {
            self.progressBar.hidden = YES;
        }
        self.transcribeButton.enabled = YES;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", error];
    });
    SpliceKit_log(@"[Captions] Transcription error: %@", error);
}

#pragma mark - Parakeet Transcription Engine

- (NSString *)parakeetTranscriberPath {
    return [self transcriberBinaryPathForName:@"parakeet-transcriber"];
}

- (NSString *)whisperTranscriberPath {
    return [self transcriberBinaryPathForName:@"whisper-transcriber"];
}

- (NSString *)transcriberBinaryPathForName:(NSString *)name {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1. Inside the FCP framework bundle (deployed by patcher)
    NSString *buildDir = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"Contents/Frameworks/SpliceKit.framework/Versions/A/Resources"];
    NSString *builtPath = [buildDir stringByAppendingPathComponent:name];
    if ([fm fileExistsAtPath:builtPath]) return builtPath;

    // 2. Standard tool locations
    NSString *home = NSHomeDirectory();
    NSArray *searchPaths = @[
        [home stringByAppendingPathComponent:[@"Applications/SpliceKit/tools/" stringByAppendingString:name]],
        [home stringByAppendingPathComponent:[@"Library/Application Support/SpliceKit/tools/" stringByAppendingString:name]],
        [home stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/Caches/SpliceKit/tools/%@/.build/release/%@", name, name]],
    ];
    for (NSString *path in searchPaths) {
        if ([fm fileExistsAtPath:path]) return path;
    }
    return nil;
}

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
    } @catch (NSException *e) {}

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
    } @catch (NSException *e) {}

    // Chain 3: KVC paths
    @try {
        id url = [clip valueForKeyPath:@"media.fileURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}
    @try {
        id url = [clip valueForKeyPath:@"clipInPlace.asset.originalMediaURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    return nil;
}

- (void)collectClipsFrom:(NSArray *)items
            primaryObject:(id)primaryObject
               atTimeline:(double *)timelinePos
                     into:(NSMutableArray *)clipInfos {
    for (id item in items) {
        NSString *className = NSStringFromClass([item class]);
        double itemTimelineStart = *timelinePos;

        double clipDuration = 0;
        if ([item respondsToSelector:@selector(duration)]) {
            SpliceKitCaption_CMTime d = ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
            clipDuration = SpliceKitCaption_CMTimeToSeconds(d);
        }

        BOOL isMedia = [className containsString:@"MediaComponent"];
        BOOL isCollection = [className containsString:@"Collection"] || [className containsString:@"AnchoredClip"];
        BOOL isTransition = [className containsString:@"Transition"];

        if (isMedia && clipDuration > 0) {
            [self addTimelineObject:item defaultTimeline:itemTimelineStart primaryObject:primaryObject into:clipInfos];

        } else if (isCollection && clipDuration > 0) {
            [self addTimelineObject:item defaultTimeline:itemTimelineStart primaryObject:primaryObject into:clipInfos];
        }

        for (id anchoredItem in [self anchoredItemsForTimelineItem:item]) {
            [self addTimelineObject:anchoredItem defaultTimeline:itemTimelineStart primaryObject:primaryObject into:clipInfos];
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

- (double)captionRangeStart:(id)obj selector:(NSString *)selName {
    if (!obj) return 0;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return 0;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || [sig methodReturnLength] != sizeof(SpliceKitCaption_CMTimeRange)) return 0;
    SpliceKitCaption_CMTimeRange range;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:obj];
    [inv setSelector:sel];
    [inv invoke];
    [inv getReturnValue:&range];
    return SpliceKitCaption_CMTimeToSeconds(range.start);
}

- (BOOL)isAudioFileURL:(NSURL *)url {
    static NSSet<NSString *> *audioExts;
    if (!audioExts) {
        audioExts = [NSSet setWithObjects:@"wav", @"wave", @"aif", @"aiff", @"aifc",
            @"caf", @"mp3", @"m4a", @"aac", @"flac", nil];
    }
    return url && [audioExts containsObject:url.pathExtension.lowercaseString];
}

- (BOOL)audioPlaybackEnabledForTimelineObject:(id)item {
    if (!item) return NO;
    @try {
        SEL audioSel = NSSelectorFromString(@"audioPlayEnable");
        if ([item respondsToSelector:audioSel] &&
            !((BOOL (*)(id, SEL))objc_msgSend)(item, audioSel)) {
            return NO;
        }
        SEL playbackSel = NSSelectorFromString(@"isPlaybackEnabled");
        if ([item respondsToSelector:playbackSel] &&
            !((BOOL (*)(id, SEL))objc_msgSend)(item, playbackSel)) {
            return NO;
        }
    } @catch (__unused NSException *e) {
        return YES;
    }
    return YES;
}

- (BOOL)isVideoOnlyTimelineObject:(id)item {
    if (!item) return NO;
    SEL videoOnlySel = NSSelectorFromString(@"isVideoOnly");
    if (![item respondsToSelector:videoOnlySel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(item, videoOnlySel);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (id)findAudioMediaDeep:(id)node depth:(int)depth {
    if (!node || depth > 10) return nil;
    NSString *cls = NSStringFromClass([node class]) ?: @"";
    if ([cls containsString:@"MediaComponent"]) {
        NSURL *url = [self getMediaURLForClip:node];
        BOOL isAudioOnly = NO;
        BOOL hasAudioSources = NO;
        SEL audioOnlySel = NSSelectorFromString(@"isAudioOnly");
        SEL hasAudioSel = NSSelectorFromString(@"hasAudioComponentSources");
        @try {
            if ([node respondsToSelector:audioOnlySel]) {
                isAudioOnly = ((BOOL (*)(id, SEL))objc_msgSend)(node, audioOnlySel);
            }
            if ([node respondsToSelector:hasAudioSel]) {
                hasAudioSources = ((BOOL (*)(id, SEL))objc_msgSend)(node, hasAudioSel);
            }
        } @catch (__unused NSException *e) {}
        if ((isAudioOnly || hasAudioSources || [self isAudioFileURL:url]) &&
            [self audioPlaybackEnabledForTimelineObject:node]) {
            return node;
        }
    }

    if ([node respondsToSelector:@selector(containedItems)]) {
        id items = ((id (*)(id, SEL))objc_msgSend)(node, @selector(containedItems));
        if ([items isKindOfClass:[NSArray class]]) {
            for (id sub in (NSArray *)items) {
                id found = [self findAudioMediaDeep:sub depth:depth + 1];
                if (found) return found;
            }
        }
    }

    if ([node respondsToSelector:@selector(primaryObject)]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(node, @selector(primaryObject));
        if (primary && primary != node) {
            id found = [self findAudioMediaDeep:primary depth:depth + 1];
            if (found) return found;
        }
    }

    // FFAnchoredClip exposes the media it references through referencedPrimary,
    // not primaryObject/containedItems. Do not walk anchoredItems here: those are
    // connected siblings in timeline space, not media owned by this collection.
    // Walking them caused a parent clip to claim its connected audio, after which
    // collectClipsFrom: collected that same audio a second time.
    SEL referencedPrimarySel = NSSelectorFromString(@"referencedPrimary");
    if ([node respondsToSelector:referencedPrimarySel]) {
        id referencedPrimary = ((id (*)(id, SEL))objc_msgSend)(node, referencedPrimarySel);
        if (referencedPrimary && referencedPrimary != node) {
            id found = [self findAudioMediaDeep:referencedPrimary depth:depth + 1];
            if (found) return found;
        }
    }
    return nil;
}

- (double)timelineStartOfMedia:(id)media insideContainer:(id)container depth:(int)depth {
    if (!media || !container || depth > 10) return NAN;
    if (media == container) return 0;

    id primary = nil;
    if ([container respondsToSelector:@selector(primaryObject)]) {
        primary = ((id (*)(id, SEL))objc_msgSend)(container, @selector(primaryObject));
    }
    if (!primary) {
        SEL referencedPrimarySel = NSSelectorFromString(@"referencedPrimary");
        if ([container respondsToSelector:referencedPrimarySel]) {
            primary = ((id (*)(id, SEL))objc_msgSend)(container, referencedPrimarySel);
        }
    }

    id rangeOwner = primary ?: container;
    double directStart = 0;
    double directDuration = 0;
    if ([self effectiveRangeForTimelineObject:media
                                primaryObject:rangeOwner
                                        start:&directStart
                                     duration:&directDuration]) {
        return directStart;
    }

    double parentAnchorOffset = [self timelineParentAnchorOffsetForTimelineObject:media];
    if (parentAnchorOffset >= 0) return parentAnchorOffset;

    NSMutableArray *children = [NSMutableArray array];
    if ([container respondsToSelector:@selector(containedItems)]) {
        id items = ((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems));
        if ([items isKindOfClass:[NSArray class]]) [children addObjectsFromArray:(NSArray *)items];
    }
    if (primary && primary != container) [children addObject:primary];

    for (id child in children) {
        if (child == media) return 0;
        double childStart = 0;
        double childDuration = 0;
        BOOL hasChildStart = [self effectiveRangeForTimelineObject:child
                                                     primaryObject:rangeOwner
                                                             start:&childStart
                                                          duration:&childDuration];
        if (!hasChildStart) {
            double childParentOffset = [self timelineParentAnchorOffsetForTimelineObject:child];
            if (childParentOffset >= 0) {
                childStart = childParentOffset;
                hasChildStart = YES;
            }
        }

        double nested = [self timelineStartOfMedia:media insideContainer:child depth:depth + 1];
        if (isfinite(nested)) return (hasChildStart ? childStart : 0) + nested;
    }

    return NAN;
}

- (BOOL)effectiveRangeForTimelineObject:(id)item
                          primaryObject:(id)primaryObject
                                  start:(double *)startOut
                               duration:(double *)durationOut {
    if (startOut) *startOut = 0;
    if (durationOut) *durationOut = 0;
    if (!item || !primaryObject) return NO;

    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObject respondsToSelector:rangeSel]) return NO;

    @try {
        SpliceKitCaption_CMTimeRange range =
            ((SpliceKitCaption_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObject, rangeSel, item);
        double start = SpliceKitCaption_CMTimeToSeconds(range.start);
        double duration = SpliceKitCaption_CMTimeToSeconds(range.duration);
        if (duration <= 0) return NO;
        if (startOut) *startOut = start;
        if (durationOut) *durationOut = duration;
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (double)timelineParentAnchorOffsetForTimelineObject:(id)item {
    // FCP 11.1 connected timeline objects expose their offset relative to the
    // parent through timelineParentAnchorOffset. There is no anchoredOffset
    // selector on FFAnchoredCollection/FFAnchoredClip.
    SEL offsetSel = NSSelectorFromString(@"timelineParentAnchorOffset");
    if (![item respondsToSelector:offsetSel]) return -1;

    @try {
        SpliceKitCaption_CMTime offset =
            ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(item, offsetSel);
        return SpliceKitCaption_CMTimeToSeconds(offset);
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
    BOOL isCollection = [className containsString:@"Collection"] || [className containsString:@"AnchoredClip"];
    if (!isMedia && !isCollection) return;
    // isVideoOnly is meaningful on the timeline edit wrapper: FCP may leave an
    // audio-bearing source file behind a video-only edit, but that source audio
    // is not part of the audible timeline. Do not apply this test to inner media
    // components; their isVideoOnly flag describes component type, not edit state.
    if ([self isVideoOnlyTimelineObject:item]) {
        SpliceKit_log(@"[Captions] Skipping video-only timeline item %@", className);
        return;
    }
    if (![self audioPlaybackEnabledForTimelineObject:item]) {
        SpliceKit_log(@"[Captions] Skipping audio-disabled timeline item %@", className);
        return;
    }

    double clipDuration = 0;
    if ([item respondsToSelector:@selector(duration)]) {
        SpliceKitCaption_CMTime d = ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
        clipDuration = SpliceKitCaption_CMTimeToSeconds(d);
    }
    if (clipDuration <= 0) return;

    double timelineStart = defaultTimelinePos;
    double effectiveDuration = clipDuration;
    if (![self effectiveRangeForTimelineObject:item
                                  primaryObject:primaryObject
                                          start:&timelineStart
                                       duration:&effectiveDuration]) {
        double parentAnchorOffset = [self timelineParentAnchorOffsetForTimelineObject:item];
        if (parentAnchorOffset >= 0) timelineStart = defaultTimelinePos + parentAnchorOffset;
    }

    if (isMedia) {
        [self addMediaClip:item timelineObject:item duration:effectiveDuration atTimeline:timelineStart into:clipInfos];
        return;
    }

    id innerMedia = [self findAudioMediaDeep:item depth:0];
    if (!innerMedia) innerMedia = [self findFirstMediaInContainer:item];
    if (!innerMedia) return;

    double collTrimStart = 0;
    SEL crSel = NSSelectorFromString(@"clippedRange");
    if ([item respondsToSelector:crSel]) {
        NSMethodSignature *sig = [item methodSignatureForSelector:crSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitCaption_CMTimeRange)) {
            SpliceKitCaption_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:item];
            [inv setSelector:crSel];
            [inv invoke];
            [inv getReturnValue:&range];
            collTrimStart = SpliceKitCaption_CMTimeToSeconds(range.start);
        }
    }

    double mediaSourceStart = [self captionRangeStart:innerMedia selector:@"clippedRange"];
    double mediaOffsetInCollection = [self timelineStartOfMedia:innerMedia insideContainer:item depth:0];
    if (!isfinite(mediaOffsetInCollection)) mediaOffsetInCollection = 0;

    double sourceTrimStart = mediaSourceStart + MAX(0, collTrimStart - mediaOffsetInCollection);
    double wordTimeOffset = MAX(0, mediaOffsetInCollection - collTrimStart);
    double transcribeDuration = MAX(0, effectiveDuration - wordTimeOffset);
    double mediaOrigin = [self captionRangeStart:innerMedia selector:@"unclippedRange"];

    SpliceKit_log(@"[Captions] Sync/compound media mapping: container=%@ media=%@ collTrim=%.3f mediaOffset=%.3f mediaStart=%.3f origin=%.3f sourceTrim=%.3f wordOffset=%.3f transcribeDur=%.3f",
                  className,
                  NSStringFromClass([innerMedia class]) ?: @"",
                  collTrimStart,
                  mediaOffsetInCollection,
                  mediaSourceStart,
                  mediaOrigin,
                  sourceTrimStart,
                  wordTimeOffset,
                  transcribeDuration);

    NSUInteger beforeCount = clipInfos.count;
    [self addMediaClip:innerMedia
          timelineObject:innerMedia
               duration:effectiveDuration
              trimStart:sourceTrimStart
             atTimeline:timelineStart
                   into:clipInfos];
    if (clipInfos.count > beforeCount) {
        id added = [clipInfos lastObject];
        if ([added isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *info = (NSMutableDictionary *)added;
            info[@"wordTimeOffset"] = @(wordTimeOffset);
            info[@"transcribeDuration"] = @(transcribeDuration);
        }
    }
}

- (id)findFirstMediaDeep:(id)node depth:(int)depth {
    if (!node || depth > 10) return nil;
    NSString *className = NSStringFromClass([node class]) ?: @"";
    if ([className containsString:@"MediaComponent"]) {
        // A media component may report isVideoOnly even when its owning A/V clip
        // has an audible embedded audio component. Do not use that component-level
        // flag to decide whether the timeline clip can be transcribed.
        return node;
    }

    id subItems = nil;
    if ([node respondsToSelector:@selector(containedItems)]) {
        subItems = ((id (*)(id, SEL))objc_msgSend)(node, @selector(containedItems));
    }
    NSArray *children = nil;
    if ([subItems isKindOfClass:[NSArray class]]) children = subItems;
    else if ([subItems isKindOfClass:[NSSet class]]) children = [(NSSet *)subItems allObjects];
    for (id child in children ?: @[]) {
        id found = [self findFirstMediaDeep:child depth:depth + 1];
        if (found) return found;
    }

    NSArray<NSString *> *ownedPrimarySelectors = @[@"primaryObject", @"referencedPrimary"];
    for (NSString *selectorName in ownedPrimarySelectors) {
        SEL selector = NSSelectorFromString(selectorName);
        if ([node respondsToSelector:selector]) {
            id primary = ((id (*)(id, SEL))objc_msgSend)(node, selector);
            if (primary && primary != node) {
                id found = [self findFirstMediaDeep:primary depth:depth + 1];
                if (found) return found;
            }
        }
    }
    return nil;
}

- (id)findFirstMediaInContainer:(id)container {
    return [self findFirstMediaDeep:container depth:0];
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip timelineObject:clip duration:clipDuration atTimeline:timelinePos into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    // The clip's in-point in source-media timecode space. Use clippedRange.start
    // (the trimmed/visible range), NOT unclippedRange.start (the full-media origin,
    // which is also captured separately as mediaOrigin). The transcriber decodes
    // [trimStart - mediaOrigin, +duration] of the file, so trimStart must reflect
    // where the visible portion begins. In FCP 11, bladed spine clips arrive as
    // plain FFAnchoredMediaComponents (not collections); reading unclippedRange.start
    // here made trimStart == mediaOrigin, collapsing every clip to source offset 0
    // — so the whole timeline transcribed as the uncut start of the first clip.
    double trimStart = 0;
    SEL clippedSel = NSSelectorFromString(@"clippedRange");
    SEL unclippedSel = NSSelectorFromString(@"unclippedRange");
    SEL rangeSel = [clip respondsToSelector:clippedSel] ? clippedSel
                 : ([clip respondsToSelector:unclippedSel] ? unclippedSel : NULL);
    if (rangeSel) {
        NSMethodSignature *sig = [clip methodSignatureForSelector:rangeSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitCaption_CMTimeRange)) {
            SpliceKitCaption_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:clip];
            [inv setSelector:rangeSel];
            [inv invoke];
            [inv getReturnValue:&range];
            trimStart = SpliceKitCaption_CMTimeToSeconds(range.start);
        }
    }
    [self addMediaClip:clip
          timelineObject:timelineObject
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration trimStart:(double)trimStart atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip
          timelineObject:clip
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration trimStart:(double)trimStart atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"timelineStart"] = @(timelinePos);
    info[@"duration"] = @(clipDuration);
    info[@"trimStart"] = @(trimStart);
    info[@"handle"] = SpliceKit_storeHandle(clip);
    if (timelineObject) info[@"timelineObject"] = timelineObject;
    if (clip) info[@"mediaObject"] = clip;

    // Get the media's timecode origin (unclippedRange.start) for coordinate
    // conversion. CRITICAL: read it from the SAME object whose clippedRange
    // produced trimStart — that is `timelineObject`, not `clip`. For a plain
    // media component the two are identical. But for a synchronized-clip
    // collection, `clip` is the INNER media component (whose unclippedRange is
    // in the source file's embedded time-of-day timecode space, e.g. ~50,348s
    // for DJI footage), while trimStart came from the COLLECTION's clippedRange
    // (zero-based internal timeline, e.g. 25.9s). Subtracting those mismatched
    // spaces yields a large negative number that gets clamped to 0, so every
    // bladed sync-clip piece collapsed to source offset 0 — transcribing the
    // uncut start of the file instead of each clip's real range.
    id originObject = timelineObject ?: clip;
    double mediaOrigin = 0;
    SEL ucSel = NSSelectorFromString(@"unclippedRange");
    if ([originObject respondsToSelector:ucSel]) {
        NSMethodSignature *sig = [originObject methodSignatureForSelector:ucSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitCaption_CMTimeRange)) {
            SpliceKitCaption_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:originObject];
            [inv setSelector:ucSel];
            [inv invoke];
            [inv getReturnValue:&range];
            mediaOrigin = SpliceKitCaption_CMTimeToSeconds(range.start);
        }
    }
    info[@"mediaOrigin"] = @(mediaOrigin);

    NSURL *mediaURL = [self getMediaURLForClip:clip];
    if (mediaURL) info[@"mediaURL"] = mediaURL;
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

- (NSArray<NSDictionary *> *)deduplicatedTimelineAudioClipInfos:(NSArray<NSDictionary *> *)clipInfos {
    NSMutableArray<NSDictionary *> *deduped = [NSMutableArray arrayWithCapacity:clipInfos.count];
    NSMutableDictionary<NSString *, NSNumber *> *indexByRange = [NSMutableDictionary dictionary];
    NSUInteger duplicateCount = 0;

    for (NSDictionary *clipInfo in clipInfos) {
        NSURL *mediaURL = clipInfo[@"mediaURL"];
        if (![mediaURL isKindOfClass:[NSURL class]]) continue;

        double wordTimeOffset = clipInfo[@"wordTimeOffset"]
            ? [clipInfo[@"wordTimeOffset"] doubleValue] : 0;
        double sourceStart = MAX(0,
            [clipInfo[@"trimStart"] doubleValue] - [clipInfo[@"mediaOrigin"] doubleValue]);
        double destinationStart = [clipInfo[@"timelineStart"] doubleValue] + wordTimeOffset;
        double clipDuration = [clipInfo[@"duration"] doubleValue];
        double audibleDuration = clipInfo[@"transcribeDuration"]
            ? [clipInfo[@"transcribeDuration"] doubleValue]
            : MAX(0, clipDuration - wordTimeOffset);
        audibleDuration = MIN(audibleDuration, MAX(0, clipDuration - wordTimeOffset));

        // FCP can expose the same audible range through both a collection wrapper
        // and its A/V media component. Keep deliberate repeats at different timeline
        // positions, but collapse identical source + destination ranges. Quantizing
        // to the composition timescale absorbs harmless CMTime conversion noise.
        NSString *key = [NSString stringWithFormat:@"%@|%lld|%lld",
            mediaURL.standardizedURL.path ?: mediaURL.path,
            (long long)llround(sourceStart * 60000.0),
            (long long)llround(destinationStart * 60000.0)];
        NSNumber *existingIndex = indexByRange[key];
        if (!existingIndex) {
            indexByRange[key] = @(deduped.count);
            [deduped addObject:clipInfo];
            continue;
        }

        duplicateCount++;
        NSUInteger index = existingIndex.unsignedIntegerValue;
        NSDictionary *existing = deduped[index];
        double existingOffset = existing[@"wordTimeOffset"]
            ? [existing[@"wordTimeOffset"] doubleValue] : 0;
        double existingDuration = existing[@"transcribeDuration"]
            ? [existing[@"transcribeDuration"] doubleValue]
            : MAX(0, [existing[@"duration"] doubleValue] - existingOffset);
        existingDuration = MIN(existingDuration,
            MAX(0, [existing[@"duration"] doubleValue] - existingOffset));

        // Wrapper and component durations can differ. Their common (shorter)
        // interval is the range that is definitely audible in both views.
        if (audibleDuration < existingDuration) deduped[index] = clipInfo;
        SpliceKit_log(@"[Captions] Deduped duplicate timeline audio range %@ source=%.3f timeline=%.3f",
                      mediaURL.lastPathComponent, sourceStart, destinationStart);
    }

    if (duplicateCount > 0) {
        SpliceKit_log(@"[Captions] Deduplicated %lu -> %lu timeline audio ranges",
                      (unsigned long)clipInfos.count, (unsigned long)deduped.count);
    }
    return [deduped copy];
}

#pragma mark - Persistent Whisper serve helper

// Keeps a single `whisper-transcriber --serve` process alive for the FCP session
// so the CoreML/ANE model is loaded and specialized exactly once, instead of on
// every transcription (each fresh subprocess otherwise re-ran the expensive
// "Compiling CoreML models for your device..." step). Requests are manifest
// paths sent over stdin; each response is a single JSON line on stdout. Progress
// and a READY marker arrive on stderr.
static NSLock *sWhisperServeLock = nil;
static NSTask *sWhisperServeTask = nil;
static NSPipe *sWhisperServeStdin = nil;
static NSPipe *sWhisperServeStdout = nil;
static NSPipe *sWhisperServeStderr = nil;
static NSString *sWhisperServeModel = nil;
static NSString *sWhisperServeBinary = nil;
static NSMutableData *sWhisperServeStdoutAccum = nil;
static NSMutableData *sWhisperServeStderrAccum = nil;
static dispatch_semaphore_t sWhisperServeResponseSem = nil;
static dispatch_semaphore_t sWhisperServeReadySem = nil;
static NSData *sWhisperServeResponseLine = nil;
static BOOL sWhisperServeReady = NO;
static void (^sWhisperServeProgress)(double, NSString *) = nil;
// Progress is replaced for every request.  Keep access synchronized because
// stderr readability handlers run on a pipe queue while the request itself
// is serialized by sWhisperServeLock.
static NSObject *sWhisperServeProgressSync = nil;
static NSUInteger sWhisperServeGeneration = 0;
static NSTimeInterval sWhisperServeLastProgressAt = 0;

static void SpliceKitWhisperServe_initialize(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sWhisperServeLock = [[NSLock alloc] init];
        sWhisperServeProgressSync = [NSObject new];
    });
}

static int SpliceKitWhisperServe_exitStatus(void) {
    NSTask *task = sWhisperServeTask;
    if (!task || task.isRunning) return -1;
    @try {
        return task.terminationStatus;
    } @catch (__unused NSException *e) {
        return -1;
    }
}

// Environment for transcriber subprocesses: inherit FCP's environment but strip
// DYLD_INSERT_LIBRARIES so the SpliceKit dylib doesn't inject into these plain
// CLIs (its constructor — Sentry, CloudContent guard, etc. — just adds noise and
// startup cost, and reports the child as "SpliceKit initializing").
static NSDictionary *SpliceKitTranscriber_childEnvironment(void) {
    NSMutableDictionary *env = [[[NSProcessInfo processInfo] environment] mutableCopy];
    [env removeObjectForKey:@"DYLD_INSERT_LIBRARIES"];
    [env removeObjectForKey:@"DYLD_FORCE_FLAT_NAMESPACE"];
    return env;
}

static void SpliceKitWhisperServe_teardown(void) {
    sWhisperServeGeneration += 1;
    if (sWhisperServeTask) {
        if (sWhisperServeTask.isRunning) {
            @try { [sWhisperServeStdin.fileHandleForWriting writeData:[@"__QUIT__\n" dataUsingEncoding:NSUTF8StringEncoding]]; } @catch (__unused NSException *e) {}
            @try { [sWhisperServeTask terminate]; } @catch (__unused NSException *e) {}
        }
    }
    sWhisperServeStdout.fileHandleForReading.readabilityHandler = nil;
    sWhisperServeStderr.fileHandleForReading.readabilityHandler = nil;
    sWhisperServeTask = nil;
    sWhisperServeStdin = nil;
    sWhisperServeStdout = nil;
    sWhisperServeStderr = nil;
    sWhisperServeModel = nil;
    sWhisperServeBinary = nil;
    sWhisperServeReady = NO;
    sWhisperServeLastProgressAt = 0;
}

// Launch (or relaunch) the serve process for binary+model. Caller holds the lock.
static BOOL SpliceKitWhisperServe_ensureRunning(NSString *binaryPath, NSString *modelArg,
                                                NSString *engineLabel, NSString **errorOut) {
    BOOL alive = (sWhisperServeTask && sWhisperServeTask.isRunning);
    BOOL sameConfig = ([sWhisperServeModel isEqualToString:modelArg] && [sWhisperServeBinary isEqualToString:binaryPath]);
    if (alive && sameConfig && sWhisperServeReady) return YES;

    SpliceKitWhisperServe_teardown();

    // Every handler captures this launch generation and its own pipe/semaphore
    // objects. A late read or termination callback from a retired process can
    // therefore never signal a new request or overwrite its response.
    NSUInteger launchGeneration = ++sWhisperServeGeneration;

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = binaryPath;
    task.arguments = @[@"--serve", @"--model", modelArg, @"--progress"];
    task.environment = SpliceKitTranscriber_childEnvironment();
    sWhisperServeStdin = [NSPipe pipe];
    sWhisperServeStdout = [NSPipe pipe];
    sWhisperServeStderr = [NSPipe pipe];
    task.standardInput = sWhisperServeStdin;
    task.standardOutput = sWhisperServeStdout;
    task.standardError = sWhisperServeStderr;
    sWhisperServeStdoutAccum = [NSMutableData data];
    sWhisperServeStderrAccum = [NSMutableData data];
    sWhisperServeResponseSem = dispatch_semaphore_create(0);
    sWhisperServeReadySem = dispatch_semaphore_create(0);
    sWhisperServeReady = NO;
    sWhisperServeResponseLine = nil;
    sWhisperServeLastProgressAt = [NSDate timeIntervalSinceReferenceDate];
    NSMutableData *launchStdoutAccum = sWhisperServeStdoutAccum;
    NSMutableData *launchStderrAccum = sWhisperServeStderrAccum;
    NSMutableData *launchStderrLineBuffer = [NSMutableData data];
    dispatch_semaphore_t launchResponseSem = sWhisperServeResponseSem;
    dispatch_semaphore_t launchReadySem = sWhisperServeReadySem;
    // stdout: each result is "__SK_JSON__<json>\n". Extract the JSON between the
    // token and the next newline; ignore any other stdout noise (e.g. CoreML E5RT).
    sWhisperServeStdout.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) return;
        NSData *tokenData = [@"__SK_JSON__" dataUsingEncoding:NSUTF8StringEncoding];
        if (sWhisperServeGeneration != launchGeneration || sWhisperServeTask != task) return;
        @synchronized (launchStdoutAccum) {
            [launchStdoutAccum appendData:data];
            while (1) {
                NSRange tr = [launchStdoutAccum rangeOfData:tokenData
                                                          options:0
                                                            range:NSMakeRange(0, launchStdoutAccum.length)];
                if (tr.location == NSNotFound) {
                    // No token yet — keep only a small tail so a token split across
                    // reads survives, and discard accumulated noise.
                    if (launchStdoutAccum.length > 32) {
                        [launchStdoutAccum replaceBytesInRange:NSMakeRange(0, launchStdoutAccum.length - 32)
                                                      withBytes:NULL length:0];
                    }
                    break;
                }
                NSUInteger jsonStart = tr.location + tr.length;
                const char *bytes = (const char *)launchStdoutAccum.bytes;
                NSUInteger len = launchStdoutAccum.length;
                NSInteger nl = -1;
                for (NSUInteger i = jsonStart; i < len; i++) { if (bytes[i] == '\n') { nl = (NSInteger)i; break; } }
                if (nl < 0) break; // JSON not fully arrived yet
                NSData *resp = [launchStdoutAccum subdataWithRange:NSMakeRange(jsonStart, (NSUInteger)nl - jsonStart)];
                NSUInteger restOffset = (NSUInteger)nl + 1;
                [launchStdoutAccum replaceBytesInRange:NSMakeRange(0, restOffset)
                                              withBytes:NULL length:0];
                sWhisperServeResponseLine = resp;
                dispatch_semaphore_signal(launchResponseSem);
            }
        }
    };

    // stderr: READY marker + PROGRESS lines.
    sWhisperServeStderr.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) return;
        if (sWhisperServeGeneration != launchGeneration || sWhisperServeTask != task) return;
        @synchronized (launchStderrAccum) { [launchStderrAccum appendData:data]; }
        static const NSUInteger kMaxDiagnosticLineBytes = 64 * 1024;
        @synchronized (launchStderrLineBuffer) {
            [launchStderrLineBuffer appendData:data];
            while (1) {
                const unsigned char *bytes = launchStderrLineBuffer.bytes;
                const unsigned char *newline = memchr(bytes, '\n', launchStderrLineBuffer.length);
                if (!newline) {
                    if (launchStderrLineBuffer.length > kMaxDiagnosticLineBytes) {
                        [launchStderrLineBuffer replaceBytesInRange:NSMakeRange(0, launchStderrLineBuffer.length - kMaxDiagnosticLineBytes)
                                                      withBytes:NULL length:0];
                    }
                    break;
                }
                NSUInteger lineLength = (NSUInteger)(newline - bytes);
                NSString *line = [[NSString alloc] initWithData:
                    [launchStderrLineBuffer subdataWithRange:NSMakeRange(0, lineLength)]
                    encoding:NSUTF8StringEncoding];
                [launchStderrLineBuffer replaceBytesInRange:NSMakeRange(0, lineLength + 1)
                                              withBytes:NULL length:0];
                if (!line) continue;
            if ([line hasPrefix:@"READY"]) {
                if (!sWhisperServeReady) { sWhisperServeReady = YES; dispatch_semaphore_signal(launchReadySem); }
            } else if ([line hasPrefix:@"PROGRESS:"]) {
                NSArray *parts = [line componentsSeparatedByString:@":"];
                if (parts.count >= 3) {
                    double frac = [parts[1] doubleValue];
                    NSString *msg = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@":"];
                    // A warm helper serves many requests; resolve the
                    // callback at delivery time instead of retaining the
                    // first request's UI callback in the launch handler.
                    void (^activeProgress)(double, NSString *) = nil;
                    @synchronized (sWhisperServeProgressSync) {
                        sWhisperServeLastProgressAt = [NSDate timeIntervalSinceReferenceDate];
                        activeProgress = [sWhisperServeProgress copy];
                    }
                    if (activeProgress) activeProgress(frac, msg);
                }
            }
            }
        }
    };

    // Unblock any waiter if the process dies.
    task.terminationHandler = ^(__unused NSTask *t) {
        if (sWhisperServeGeneration != launchGeneration || sWhisperServeTask != task) return;
        dispatch_semaphore_signal(launchReadySem);
        dispatch_semaphore_signal(launchResponseSem);
    };

    sWhisperServeTask = task;
    sWhisperServeModel = modelArg;
    sWhisperServeBinary = binaryPath;

    @try {
        [task launch];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Failed to launch %@ serve helper: %@", engineLabel, e.reason);
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"%@ helper launch failed: %@", engineLabel, e.reason ?: e.name];
        SpliceKitWhisperServe_teardown();
        return NO;
    }
    SpliceKit_log(@"[Captions] %@ serve helper started (PID %d); loading model once...", engineLabel, task.processIdentifier);

    // Wait for the model to load (first run may download ~1 GB + specialize).
    long r = dispatch_semaphore_wait(sWhisperServeReadySem,
                                     dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1800.0 * NSEC_PER_SEC)));
    if (r != 0 || !sWhisperServeReady || !sWhisperServeTask.isRunning) {
        NSString *stderrTail = nil;
        @synchronized (sWhisperServeStderrAccum) {
            stderrTail = [[NSString alloc] initWithData:sWhisperServeStderrAccum encoding:NSUTF8StringEncoding];
        }
        SpliceKit_log(@"[Captions] %@ serve helper did not become ready (timedOut=%@). Helper stderr:\n%@",
                      engineLabel, (r != 0) ? @"YES" : @"NO",
                      stderrTail.length ? stderrTail : @"(no stderr — likely an old binary without --serve, or it crashed on launch)");
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"%@ helper did not become ready (timedOut=%@, exitStatus=%d). stderr tail: %@",
            engineLabel, (r != 0) ? @"YES" : @"NO",
            SpliceKitWhisperServe_exitStatus(),
            stderrTail.length ? stderrTail : @"<empty>"];
        SpliceKitWhisperServe_teardown();
        return NO;
    }
    SpliceKit_log(@"[Captions] %@ serve helper ready (model warm for the session)", engineLabel);
    return YES;
}

- (void)prewarmDefaultWhisperModel {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                NSString *binaryPath = [self whisperTranscriberPath];
                if (!binaryPath || ![[NSFileManager defaultManager] isExecutableFileAtPath:binaryPath]) {
                    SpliceKit_log(@"[Captions] Startup Whisper warmup skipped: helper not installed or executable");
                    return;
                }
                SpliceKitWhisperServe_initialize();
                // If a transcription already started, let it own the helper.
                // Do not queue a Turbo warmup that could replace its model later.
                if (![sWhisperServeLock tryLock]) return;
                @try {
                    SpliceKit_log(@"[Captions] Preparing default Whisper large-v3-turbo model in the background at startup");
                    NSString *error = nil;
                    if (!SpliceKitWhisperServe_ensureRunning(binaryPath, @"large-v3-turbo",
                                                            @"Whisper large-v3-turbo", &error)) {
                        // Keep startup failure out of panel state; transcription
                        // will retry normally when the user requests it.
                        SpliceKit_log(@"[Captions] Startup Whisper warmup failed: %@", error);
                    }
                } @catch (NSException *exception) {
                    SpliceKit_log(@"[Captions] Startup Whisper warmup failed: %@", exception.reason);
                    SpliceKitWhisperServe_teardown();
                } @finally {
                    [sWhisperServeLock unlock];
                }
            }
        });
    });
}

// Run one request against the warm helper. Returns the stdout JSON line, or nil.
static NSData *SpliceKitWhisperServe_request(NSString *binaryPath, NSString *modelArg, NSString *engineLabel,
                                             NSString *manifestPath, void (^progress)(double, NSString *),
                                             NSString **errorOut) {
    SpliceKitWhisperServe_initialize();
    [sWhisperServeLock lock];
    NSData *result = nil;
    @try {
        @synchronized (sWhisperServeProgressSync) {
            sWhisperServeProgress = [progress copy];
            // A reused helper may have been idle since the previous request;
            // the watchdog starts from this request's dispatch time.
            sWhisperServeLastProgressAt = [NSDate timeIntervalSinceReferenceDate];
        }
        NSString *startupError = nil;
        if (!SpliceKitWhisperServe_ensureRunning(binaryPath, modelArg, engineLabel, &startupError)) {
            if (errorOut) *errorOut = startupError ?: [NSString stringWithFormat:@"%@ helper failed to start. Check log for details.", engineLabel];
            return nil;
        }
        @synchronized (sWhisperServeProgressSync) {
            sWhisperServeLastProgressAt = [NSDate timeIntervalSinceReferenceDate];
        }
        sWhisperServeResponseLine = nil;
        @try {
            [sWhisperServeStdin.fileHandleForWriting writeData:
                [[manifestPath stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (NSException *e) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"%@ helper write failed: %@", engineLabel, e.reason];
            SpliceKitWhisperServe_teardown();
            return nil;
        }
        long r = 0;
        NSTimeInterval responseDeadline = [NSDate timeIntervalSinceReferenceDate] + 1800.0;
        NSTimeInterval noProgressLimit = 300.0;
        while (sWhisperServeResponseLine == nil && sWhisperServeTask && sWhisperServeTask.isRunning &&
               [NSDate timeIntervalSinceReferenceDate] < responseDeadline) {
            r = dispatch_semaphore_wait(sWhisperServeResponseSem,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30.0 * NSEC_PER_SEC)));
            if (r != 0) {
                NSTimeInterval lastProgress = 0;
                @synchronized (sWhisperServeProgressSync) {
                    lastProgress = sWhisperServeLastProgressAt;
                }
                if (lastProgress > 0 &&
                    [NSDate timeIntervalSinceReferenceDate] - lastProgress >= noProgressLimit) {
                    break;
                }
            }
        }
        if (sWhisperServeResponseLine == nil || !(sWhisperServeTask && sWhisperServeTask.isRunning)) {
            NSString *stderrTail = nil;
            @synchronized (sWhisperServeStderrAccum) {
                NSData *tailData = sWhisperServeStderrAccum.length > 8192
                    ? [sWhisperServeStderrAccum subdataWithRange:NSMakeRange(sWhisperServeStderrAccum.length - 8192, 8192)]
                    : [sWhisperServeStderrAccum copy];
                stderrTail = [[NSString alloc] initWithData:tailData encoding:NSUTF8StringEncoding];
            }
            NSTimeInterval lastProgress = 0;
            @synchronized (sWhisperServeProgressSync) {
                lastProgress = sWhisperServeLastProgressAt;
            }
            if (errorOut) *errorOut = [NSString stringWithFormat:
                @"%@ transcription did not return (timedOut=%@, noProgress=%@, exitStatus=%d). stderr tail: %@",
                engineLabel, ([NSDate timeIntervalSinceReferenceDate] >= responseDeadline) ? @"YES" : @"NO",
                (lastProgress > 0 &&
                 [NSDate timeIntervalSinceReferenceDate] - lastProgress >= noProgressLimit) ? @"YES" : @"NO",
                SpliceKitWhisperServe_exitStatus(),
                stderrTail.length ? stderrTail : @"<empty>"];
            SpliceKitWhisperServe_teardown();
            return nil;
        }
        result = sWhisperServeResponseLine;
        sWhisperServeResponseLine = nil;
    } @finally {
        @synchronized (sWhisperServeProgressSync) {
            sWhisperServeProgress = nil;
        }
        [sWhisperServeLock unlock];
    }
    return result;
}

#pragma mark - Apple Speech caption transcription

- (NSURL *)appleSpeechAudioRangeForURL:(NSURL *)mediaURL
                                  start:(double)rangeStart
                               duration:(double)rangeDuration
                                  error:(NSString **)errorOut {
    if (!isfinite(rangeStart) || rangeStart < 0 ||
        !isfinite(rangeDuration) || rangeDuration <= 0) {
        if (errorOut) *errorOut = @"Invalid source range for Apple Speech transcription.";
        return nil;
    }

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:mediaURL options:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc]
        initWithAsset:asset presetName:AVAssetExportPresetAppleM4A];
    if (!exporter) {
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"Could not prepare the audio range from %@ for Apple Speech.", mediaURL.lastPathComponent];
        return nil;
    }

    NSString *filename = [NSString stringWithFormat:@"splicekit-apple-speech-%@.m4a",
        [NSUUID UUID].UUIDString];
    NSURL *outputURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:filename]];
    exporter.outputURL = outputURL;
    exporter.outputFileType = AVFileTypeAppleM4A;
    exporter.shouldOptimizeForNetworkUse = NO;
    exporter.timeRange = CMTimeRangeMake(
        CMTimeMakeWithSeconds(rangeStart, 600),
        CMTimeMakeWithSeconds(rangeDuration, 600));

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    NSTimeInterval timeout = MIN(MAX(60.0, rangeDuration + 30.0), 300.0);
    long waitResult = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (waitResult != 0) {
        [exporter cancelExport];
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"Timed out extracting audio from %@.", mediaURL.lastPathComponent];
        return nil;
    }
    if (exporter.status != AVAssetExportSessionStatusCompleted) {
        NSString *detail = exporter.error.localizedDescription ?: @"Unsupported media range";
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"Could not extract audio from %@: %@", mediaURL.lastPathComponent, detail];
        return nil;
    }

    SpliceKit_log(@"[Captions] Apple Speech extracted %@ [%.3f, %.3f] to %@",
        mediaURL.lastPathComponent, rangeStart, rangeStart + rangeDuration,
        outputURL.lastPathComponent);
    return outputURL;
}

- (BOOL)ensureAppleSpeechAuthorization:(NSString **)errorOut {
    if (!SpliceKitCaption_loadSpeechFramework()) {
        if (errorOut) *errorOut = @"Apple Speech framework is not available.";
        return NO;
    }

    SEL statusSel = NSSelectorFromString(@"authorizationStatus");
    NSInteger status = ((NSInteger (*)(Class, SEL))objc_msgSend)(
        SpliceKitCaption_SFSpeechRecognizerClass, statusSel);
    SpliceKit_log(@"[Captions] Apple Speech authorization status: %ld", (long)status);
    if (status == 3) return YES;

    if (status == 0) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSInteger newStatus = status;
        SEL requestSel = NSSelectorFromString(@"requestAuthorization:");
        ((void (*)(Class, SEL, id))objc_msgSend)(
            SpliceKitCaption_SFSpeechRecognizerClass, requestSel, ^(NSInteger callbackStatus) {
                newStatus = callbackStatus;
                dispatch_semaphore_signal(sem);
            });
        long waitResult = dispatch_semaphore_wait(sem,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60.0 * NSEC_PER_SEC)));
        if (waitResult != 0) {
            if (errorOut) *errorOut = @"Apple Speech authorization request timed out.";
            return NO;
        }
        status = newStatus;
        SpliceKit_log(@"[Captions] Apple Speech authorization callback: %ld", (long)status);
    }

    // Match the Transcript Editor behavior: on-device recognition can work even
    // when the host application's authorization state is denied or restricted.
    // The recognition task will return a precise error if this machine disallows it.
    return YES;
}

- (NSArray<NSDictionary *> *)appleSpeechSegmentsForURL:(NSURL *)mediaURL
                                                  start:(double)rangeStart
                                               duration:(double)rangeDuration
                                                  error:(NSString **)errorOut {
    if (![[NSFileManager defaultManager] fileExistsAtPath:mediaURL.path]) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Media file not found: %@", mediaURL.lastPathComponent];
        return nil;
    }

    id recognizer = ((id (*)(id, SEL, id))objc_msgSend)(
        [SpliceKitCaption_SFSpeechRecognizerClass alloc],
        NSSelectorFromString(@"initWithLocale:"),
        [NSLocale localeWithLocaleIdentifier:@"en-US"]);
    if (!recognizer) {
        if (errorOut) *errorOut = @"Could not create the Apple Speech recognizer.";
        return nil;
    }
    if (!((BOOL (*)(id, SEL))objc_msgSend)(recognizer, NSSelectorFromString(@"isAvailable"))) {
        if (errorOut) *errorOut = @"Apple Speech recognizer is currently unavailable.";
        return nil;
    }

    NSString *extractError = nil;
    NSURL *recognitionURL = [self appleSpeechAudioRangeForURL:mediaURL
        start:rangeStart duration:rangeDuration error:&extractError];
    if (!recognitionURL) {
        if (errorOut) *errorOut = extractError ?: @"Could not extract timeline audio for Apple Speech.";
        return nil;
    }

    id request = ((id (*)(id, SEL, id))objc_msgSend)(
        [SpliceKitCaption_SFSpeechURLRecognitionRequestClass alloc],
        NSSelectorFromString(@"initWithURL:"), recognitionURL);
    if (!request) {
        [[NSFileManager defaultManager] removeItemAtURL:recognitionURL error:nil];
        if (errorOut) *errorOut = @"Could not create an Apple Speech file request.";
        return nil;
    }
    ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
        NSSelectorFromString(@"setShouldReportPartialResults:"), NO);
    SEL onDeviceSel = NSSelectorFromString(@"setRequiresOnDeviceRecognition:");
    if ([request respondsToSelector:onDeviceSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request, onDeviceSel, YES);
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSArray<NSDictionary *> *finalSegments = nil;
    __block NSError *recognitionError = nil;
    __block BOOL completed = NO;

    SEL taskSel = NSSelectorFromString(@"recognitionTaskWithRequest:resultHandler:");
    id task = ((id (*)(id, SEL, id, id))objc_msgSend)(recognizer, taskSel, request,
        ^(id result, NSError *error) {
            @synchronized (request) {
                if (completed) return;
                BOOL isFinal = result
                    ? ((BOOL (*)(id, SEL))objc_msgSend)(result, NSSelectorFromString(@"isFinal"))
                    : NO;
                if (error && (!result || !isFinal)) {
                    recognitionError = error;
                    completed = YES;
                    dispatch_semaphore_signal(sem);
                    return;
                }
                if (!result || !isFinal) {
                    return;
                }

                id transcription = ((id (*)(id, SEL))objc_msgSend)(result,
                    NSSelectorFromString(@"bestTranscription"));
                NSArray *segments = transcription
                    ? ((id (*)(id, SEL))objc_msgSend)(transcription, NSSelectorFromString(@"segments"))
                    : nil;
                NSMutableArray *parsed = [NSMutableArray array];
                SpliceKit_log(@"[Captions] Apple Speech raw result for %@ range %.3f-%.3f: %lu segments",
                    mediaURL.lastPathComponent, rangeStart, rangeStart + rangeDuration,
                    (unsigned long)segments.count);
                for (id segment in segments ?: @[]) {
                    double timestamp = ((double (*)(id, SEL))objc_msgSend)(segment,
                        NSSelectorFromString(@"timestamp"));
                    if (timestamp < 0 || timestamp >= rangeDuration) continue;
                    double duration = ((double (*)(id, SEL))objc_msgSend)(segment,
                        NSSelectorFromString(@"duration"));
                    NSString *word = ((id (*)(id, SEL))objc_msgSend)(segment,
                        NSSelectorFromString(@"substring"));
                    float confidence = ((float (*)(id, SEL))objc_msgSend)(segment,
                        NSSelectorFromString(@"confidence"));
                    if (word.length == 0) continue;
                    [parsed addObject:@{
                        @"word": word,
                        // The extracted file starts at zero. Restore source-file
                        // coordinates so the caller's existing timeline mapping
                        // remains identical to the helper-engine path.
                        @"startTime": @(rangeStart + timestamp),
                        @"duration": @(MAX(duration, 0)),
                        @"confidence": @(confidence),
                    }];
                }
                finalSegments = [parsed copy];
                recognitionError = error;
                completed = YES;
                dispatch_semaphore_signal(sem);
            }
        });

    NSTimeInterval timeout = MIN(MAX(120.0, rangeDuration * 2.0 + 30.0), 1800.0);
    long waitResult = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (waitResult != 0) {
        SEL cancelSel = NSSelectorFromString(@"cancel");
        if ([task respondsToSelector:cancelSel]) ((void (*)(id, SEL))objc_msgSend)(task, cancelSel);
        [[NSFileManager defaultManager] removeItemAtURL:recognitionURL error:nil];
        if (errorOut) *errorOut = [NSString stringWithFormat:
            @"Apple Speech timed out while transcribing %@.", mediaURL.lastPathComponent];
        return nil;
    }
    if (recognitionError && !finalSegments) {
        [[NSFileManager defaultManager] removeItemAtURL:recognitionURL error:nil];
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Apple Speech failed for %@: %@",
            mediaURL.lastPathComponent, recognitionError.localizedDescription ?: @"Unknown error"];
        return nil;
    }
    [[NSFileManager defaultManager] removeItemAtURL:recognitionURL error:nil];
    return finalSegments ?: @[];
}

- (void)performAppleSpeechCaptionTranscription {
    NSString *authorizationError = nil;
    if (![self ensureAppleSpeechAuthorization:&authorizationError]) {
        [self transcriptionFailedWithError:authorizationError ?: @"Apple Speech is not authorized."];
        return;
    }
    SpliceKitTranscriptDiag_logAppleSpeechState();

    // Apple Speech must hear the same edited playback mix as every other
    // caption engine.  Source-clip extraction loses gaps, disabled media,
    // retimes, and connected-storyline mixing.  Render once through FCP and
    // ask Speech for bounded ranges of that render (Speech becomes unreliable
    // on very long URL requests).  The helper restores each range's absolute
    // render timestamp, so no clip-origin arithmetic is involved here.
    // The retired source-clip calculation was: double relativeStart = sourceTimestamp - fileRelativeTrimStart;
    // Its retired assignment was: word.startTime = timelineStart + wordTimeOffset + relativeStart;
    // Its retired source mapping was: word.sourceMediaTime = sourceTimestamp + mediaOrigin;
    __block BOOL timelineAvailable = NO;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                [self transcriptionFailedWithError:@"No active timeline. Open a project first."];
                return;
            }
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitCaption_CMTime fd = ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                    self.fdNum = (int)fd.value;
                    self.fdDen = (int)fd.timescale;
                }
            }
            timelineAvailable = [timeline respondsToSelector:@selector(sequence)] &&
                ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) != nil;
        } @catch (NSException *e) {
            [self transcriptionFailedWithError:[NSString stringWithFormat:
                @"Error reading timeline: %@", e.reason ?: e.name]];
        }
    });
    if (!timelineAvailable) {
        if (self.status != SpliceKitCaptionStatusError) {
            [self transcriptionFailedWithError:@"No sequence in timeline."];
        }
        return;
    }

    double renderedDuration = 0;
    double renderedSampleRate = 0;
    int64_t renderedSampleCount = 0;
    NSString *renderedAudioFingerprint = nil;
    NSString *renderError = nil;
    NSURL *renderURL = [self renderActiveTimelineAudioMixWithDuration:&renderedDuration
                                                           sampleRate:&renderedSampleRate
                                                          sampleCount:&renderedSampleCount
                                                    audioFingerprint:&renderedAudioFingerprint
                                                                error:&renderError];
    if (!renderURL) {
        [self transcriptionFailedWithError:renderError ?: @"Could not render timeline audio for Apple Speech."];
        return;
    }
    self.transcribedAudioDuration = renderedDuration;
    self.transcribedAudioSampleRate = renderedSampleRate;
    self.transcribedAudioFingerprint = renderedAudioFingerprint;

    NSMutableArray<SpliceKitTranscriptWord *> *allWords = [NSMutableArray array];
    NSString *recognitionError = nil;
    const double maxSpeechRange = 45.0;
    for (double rangeStart = 0; rangeStart < renderedDuration; rangeStart += maxSpeechRange) {
        double rangeDuration = MIN(maxSpeechRange, renderedDuration - rangeStart);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusLabel.stringValue = [NSString stringWithFormat:
                @"Apple Speech: timeline %.1f%%...", (rangeStart / renderedDuration) * 100.0];
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = renderedDuration > 0 ? rangeStart / renderedDuration : 0;
        });

        NSArray<NSDictionary *> *segments = [self appleSpeechSegmentsForURL:renderURL
            start:rangeStart duration:rangeDuration error:&recognitionError];
        if (!segments) {
            [[NSFileManager defaultManager] removeItemAtURL:renderURL.URLByDeletingLastPathComponent error:nil];
            [self transcriptionFailedWithError:recognitionError ?: @"Apple Speech transcription failed."];
            return;
        }
        for (NSDictionary *segment in segments) {
            double absoluteStart = [segment[@"startTime"] doubleValue];
            double duration = [segment[@"duration"] doubleValue];
            if (!isfinite(absoluteStart) || absoluteStart < 0 || absoluteStart >= renderedDuration) continue;
            if (!isfinite(duration) || duration <= 0) duration = [self captionFrameDurationSeconds];
            duration = MIN(duration, MAX([self captionFrameDurationSeconds], renderedDuration - absoluteStart));
            SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
            word.text = segment[@"word"] ?: @"";
            word.startTime = absoluteStart;
            word.duration = duration;
            word.endTime = absoluteStart + duration;
            word.confidence = [segment[@"confidence"] doubleValue];
            word.rawStartTime = absoluteStart;
            word.rawEndTime = absoluteStart + duration;
            word.timingSource = @"apple-speech-rendered-timeline";
            word.timingQuality = @"acoustic";
            word.timingModel = @"Apple Speech";
            word.confidenceSource = @"apple-speech-segment-confidence";
            word.displayAsSegment = NO;
            [allWords addObject:word];
        }
    }
    [[NSFileManager defaultManager] removeItemAtURL:renderURL.URLByDeletingLastPathComponent error:nil];
    if (allWords.count == 0) {
        [self transcriptionFailedWithError:@"Apple Speech produced no words. The rendered timeline may be silent or the selected locale may not support on-device recognition."];
        return;
    }
    SpliceKit_log(@"[Captions] Apple Speech rendered-timeline transcription complete: %lu words",
                  (unsigned long)allWords.count);
    [self transcriptionFinishedWithWords:allWords];
    return;

}

// Read the physical PCM clock from a rendered file. Caption timing is derived from
// this integer sample count, never from chained clip durations or AAC timestamps.
- (BOOL)readPCMPropertiesAtURL:(NSURL *)url
                    sampleRate:(double *)sampleRateOut
                   sampleCount:(int64_t *)sampleCountOut
                         error:(NSString **)errorOut {
    if (!url || ![[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
        if (errorOut) *errorOut = @"The rendered timeline audio file does not exist.";
        return NO;
    }

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    AVAssetTrack *track = tracks.firstObject;
    if (!track) {
        if (errorOut) *errorOut = @"Final Cut Pro's timeline render contains no audio track.";
        return NO;
    }

    double sampleRate = 0;
    id formatObject = track.formatDescriptions.firstObject;
    if (formatObject) {
        CMAudioFormatDescriptionRef format = (__bridge CMAudioFormatDescriptionRef)formatObject;
        const AudioStreamBasicDescription *asbd =
            CMAudioFormatDescriptionGetStreamBasicDescription(format);
        if (asbd) sampleRate = asbd->mSampleRate;
    }
    if (!isfinite(sampleRate) || sampleRate <= 0) {
        if (errorOut) *errorOut = @"Could not read the timeline render's PCM sample rate.";
        return NO;
    }

    NSError *readerError = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&readerError];
    if (!reader) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not inspect timeline PCM: %@",
            readerError.localizedDescription ?: @"reader setup failed"];
        return NO;
    }
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc]
        initWithTrack:track outputSettings:nil];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) {
        if (errorOut) *errorOut = @"Could not inspect the timeline render's PCM samples.";
        return NO;
    }
    [reader addOutput:output];
    if (![reader startReading]) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not read timeline PCM: %@",
            reader.error.localizedDescription ?: @"reader failed to start"];
        return NO;
    }

    int64_t sampleCount = 0;
    while (reader.status == AVAssetReaderStatusReading) {
        CMSampleBufferRef buffer = [output copyNextSampleBuffer];
        if (!buffer) break;
        sampleCount += CMSampleBufferGetNumSamples(buffer);
        CFRelease(buffer);
    }
    if (reader.status == AVAssetReaderStatusFailed || sampleCount <= 0) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not count timeline PCM samples: %@",
            reader.error.localizedDescription ?: @"empty render"];
        return NO;
    }

    if (sampleRateOut) *sampleRateOut = sampleRate;
    if (sampleCountOut) *sampleCountOut = sampleCount;
    return YES;
}

// Hash only the canonical WAV format description and data chunks. RIFF
// headers may contain exporter timestamps or other metadata that changes when
// captions/styles change even though the audible timeline is identical.
static NSString *SpliceKitCaption_pcmFingerprintAtURL(NSURL *url,
                                                       double sampleRate,
                                                       int64_t sampleCount,
                                                       NSString **errorOut) {
    if (errorOut) *errorOut = nil;
    NSError *fileError = nil;
    NSFileHandle *file = [NSFileHandle fileHandleForReadingFromURL:url error:&fileError];
    if (!file) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not open timeline PCM for hashing: %@",
            fileError.localizedDescription ?: @"unknown error"];
        return nil;
    }

    @try {
        NSData *header = [file readDataOfLength:12];
        const uint8_t *headerBytes = header.bytes;
        if (header.length != 12 || memcmp(headerBytes, "RIFF", 4) != 0 ||
            memcmp(headerBytes + 8, "WAVE", 4) != 0) {
            if (errorOut) *errorOut = @"The timeline render is not a RIFF/WAVE file; cannot establish an audio identity.";
            [file closeFile];
            return nil;
        }

        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);
        NSString *preamble = [NSString stringWithFormat:@"splicekit-pcm-v1|rate=%.9f|samples=%lld|",
                              sampleRate, sampleCount];
        NSData *preambleData = [preamble dataUsingEncoding:NSUTF8StringEncoding];
        CC_SHA256_Update(&context, preambleData.bytes, (CC_LONG)preambleData.length);

        BOOL foundFormat = NO;
        NSUInteger dataChunkCount = 0;
        while (YES) {
            NSData *chunkHeader = [file readDataOfLength:8];
            if (chunkHeader.length == 0) break;
            if (chunkHeader.length != 8) {
                if (errorOut) *errorOut = @"The timeline render contains a truncated RIFF chunk header.";
                [file closeFile];
                return nil;
            }
            const uint8_t *chunk = chunkHeader.bytes;
            uint32_t chunkSize = (uint32_t)chunk[4] |
                ((uint32_t)chunk[5] << 8) | ((uint32_t)chunk[6] << 16) | ((uint32_t)chunk[7] << 24);
            BOOL hashChunk = (memcmp(chunk, "fmt ", 4) == 0 || memcmp(chunk, "data", 4) == 0);
            uint64_t remaining = chunkSize;
            while (remaining > 0) {
                NSUInteger readLength = (NSUInteger)MIN((uint64_t)(1024 * 1024), remaining);
                NSData *payload = [file readDataOfLength:readLength];
                if (payload.length != readLength) {
                    if (errorOut) *errorOut = @"The timeline render contains a truncated RIFF chunk payload.";
                    [file closeFile];
                    return nil;
                }
                if (hashChunk) CC_SHA256_Update(&context, payload.bytes, (CC_LONG)payload.length);
                remaining -= payload.length;
            }
            if (memcmp(chunk, "fmt ", 4) == 0) foundFormat = YES;
            if (memcmp(chunk, "data", 4) == 0) dataChunkCount++;
            if (chunkSize & 1U) {
                NSData *padding = [file readDataOfLength:1];
                if (padding.length != 1) {
                    if (errorOut) *errorOut = @"The timeline render contains a truncated RIFF padding byte.";
                    [file closeFile];
                    return nil;
                }
            }
        }
        [file closeFile];
        if (!foundFormat || dataChunkCount == 0) {
            if (errorOut) *errorOut = @"The timeline render has no complete PCM format/data chunks.";
            return nil;
        }

        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &context);
        NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
        for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
            [hex appendFormat:@"%02x", digest[i]];
        }
        return hex;
    } @catch (NSException *exception) {
        @try { [file closeFile]; } @catch (__unused NSException *closeException) {}
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not hash timeline PCM: %@",
            exception.reason ?: exception.name];
        return nil;
    }
}

// Ask FCP's own sequence exporter to render the exact full-project playback mix.
// This is the authoritative source for roles, enabled state, synchronized clips,
// compounds, effects, fades, retiming, overlaps, and timeline silence.
- (NSURL *)renderActiveTimelineAudioMixWithDuration:(double *)durationOut
                                         sampleRate:(double *)sampleRateOut
                                        sampleCount:(int64_t *)sampleCountOut
                                  audioFingerprint:(NSString **)audioFingerprintOut
                                              error:(NSString **)errorOut {
    if (audioFingerprintOut) *audioFingerprintOut = nil;
    NSString *directoryName = [NSString stringWithFormat:@"splicekit-caption-render-%@",
                               NSUUID.UUID.UUIDString];
    NSURL *renderDirectory = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:directoryName]
                                    isDirectory:YES];
    NSError *directoryError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:renderDirectory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&directoryError]) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not create timeline render folder: %@",
            directoryError.localizedDescription ?: @"unknown error"];
        return nil;
    }
    NSURL *requestedOutputURL = [renderDirectory URLByAppendingPathComponent:@"timeline-mix.wav"];

    __block id capturedSequence = nil;
    __block SpliceKitCaption_CMTime capturedDuration = {0, 0, 0, 0};
    __block NSString *capturedFingerprint = nil;
    __block NSString *setupError = nil;
    // Keep the export graph alive until the asynchronous share operation finishes.
    __block id queuedExporter = nil;
    __block id queuedDestination = nil;
    __block NSString *setupStage = @"resolve active timeline";

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { setupError = @"No active timeline. Open a project first."; return; }
            SEL sequenceSel = NSSelectorFromString(@"sequence");
            capturedSequence = [timeline respondsToSelector:sequenceSel]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, sequenceSel) : nil;
            if (!capturedSequence) {
                setupError = @"The active timeline has no sequence. Open a project first.";
                return;
            }
            NSString *durationSource = nil;
            capturedDuration = SpliceKitCaption_programDurationForSequence(
                capturedSequence, &durationSource);
            double sequenceSeconds = SpliceKitCaption_CMTimeToSeconds(capturedDuration);
            if (capturedDuration.timescale <= 0 || !isfinite(sequenceSeconds) || sequenceSeconds <= 0) {
                setupError = [NSString stringWithFormat:
                    @"Could not resolve the active %@ project duration.",
                    NSStringFromClass([capturedSequence class]) ?: @"timeline"];
                return;
            }
            SpliceKit_log(@"[Captions][Render] Duration %@ = %lld/%d (%.6fs)",
                          durationSource ?: @"unknown", capturedDuration.value,
                          capturedDuration.timescale, sequenceSeconds);

            setupStage = @"create full-project share source";
            NSString *sourceError = nil;
            NSArray *sources = SpliceKitCaption_fullTimelineShareSources(
                timeline, capturedDuration, &sourceError);
            if (sources.count == 0) {
                setupError = sourceError ?: @"Could not create a full-project audio source.";
                return;
            }
            setupStage = @"fingerprint timeline snapshot";
            capturedFingerprint = SpliceKitCaption_fingerprintForShareSources(sources);

            setupStage = @"configure audio export destination";
            Class destinationClass = objc_getClass("FFShareDestination");
            SEL allDestinationsSel = NSSelectorFromString(@"allDestinations");
            NSArray *destinations = destinationClass && [(id)destinationClass respondsToSelector:allDestinationsSel]
                ? ((id (*)(id, SEL))objc_msgSend)((id)destinationClass, allDestinationsSel) : nil;
            id baseDestination = nil;
            Class exportMediaClass = objc_getClass("FFShareExportMediaDestination");
            for (id candidate in destinations ?: @[]) {
                if (exportMediaClass && [candidate isKindOfClass:exportMediaClass]) {
                    baseDestination = candidate;
                    break;
                }
            }
            queuedDestination = [baseDestination respondsToSelector:@selector(copyWithZone:)]
                ? ((id (*)(id, SEL, NSZone *))objc_msgSend)(baseDestination,
                    @selector(copyWithZone:), NULL) : nil;
            if (!queuedDestination) {
                setupError = @"Final Cut Pro's Export File destination is unavailable.";
                return;
            }

            SEL setExportOptionSel = NSSelectorFromString(@"setExportOption:");
            if (![queuedDestination respondsToSelector:setExportOptionSel]) {
                setupError = @"Final Cut Pro cannot configure an audio-only timeline export.";
                return;
            }
            // FFShareExportMediaDestination export option 3 is audio-only.
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(
                queuedDestination, setExportOptionSel, (NSInteger)3);

            id waveSetting = nil;
            SEL audioSettingsSel = NSSelectorFromString(@"audioStompSettings");
            NSArray *audioSettings = [queuedDestination respondsToSelector:audioSettingsSel]
                ? ((id (*)(id, SEL))objc_msgSend)(queuedDestination, audioSettingsSel) : nil;
            for (id setting in audioSettings ?: @[]) {
                NSString *description = [setting description] ?: @"";
                if ([description localizedCaseInsensitiveContainsString:@"Waveform Audio File Format"] ||
                    [description localizedCaseInsensitiveContainsString:@"WAV"]) {
                    waveSetting = setting;
                    break;
                }
            }
            SEL setAudioSettingSel = NSSelectorFromString(@"setAudioStompSetting:applyPreset:");
            if (!waveSetting || ![queuedDestination respondsToSelector:setAudioSettingSel]) {
                setupError = @"Final Cut Pro's uncompressed WAV export setting is unavailable.";
                return;
            }
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                queuedDestination, setAudioSettingSel, waveSetting, YES);
            SEL setRangeOnlySel = NSSelectorFromString(@"setExportInOutRangeOnly:");
            if ([queuedDestination respondsToSelector:setRangeOnlySel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(queuedDestination, setRangeOnlySel, NO);
            }
            SEL setActionSel = NSSelectorFromString(@"setAction:");
            if ([queuedDestination respondsToSelector:setActionSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(queuedDestination, setActionSel, nil);
            }

            setupStage = @"create sequence exporter";
            Class exporterClass = objc_getClass("FFSequenceExporter");
            SEL exporterSel = NSSelectorFromString(@"sequenceExporterWithSelection:useTimelinePlayback:");
            Class pairClass = objc_getClass("FCPair");
            SEL pairSel = NSSelectorFromString(@"pairWithFirst:second:");
            NSMutableArray *timelinePlaybackPairs = [NSMutableArray arrayWithCapacity:sources.count];
            if (pairClass && [(id)pairClass respondsToSelector:pairSel]) {
                for (id source in sources) {
                    id pair = ((id (*)(id, SEL, id, id))objc_msgSend)(
                        (id)pairClass, pairSel, source, @YES);
                    if (pair) [timelinePlaybackPairs addObject:pair];
                }
            }
            if (timelinePlaybackPairs.count != sources.count) {
                setupError = @"Final Cut Pro could not describe the timeline-playback share sources.";
                return;
            }
            queuedExporter = exporterClass && [(id)exporterClass respondsToSelector:exporterSel]
                ? ((id (*)(id, SEL, id, id))objc_msgSend)(
                    // Despite its Boolean-sounding name, this argument is an
                    // enumerable object (type encoding @). Each member is an
                    // FCPair whose first value is the Fig range source and whose
                    // second value says to render it through timeline playback.
                    (id)exporterClass, exporterSel, sources, timelinePlaybackPairs) : nil;
            if (!queuedExporter) {
                setupError = @"Final Cut Pro could not create a timeline-playback exporter.";
                return;
            }

            setupStage = @"convert and queue FCP share sources";
            NSString *silentShareError = nil;
            if (!SpliceKit_queueSequenceExporterSilently(
                    queuedExporter, queuedDestination, renderDirectory,
                    requestedOutputURL.lastPathComponent, &silentShareError)) {
                setupError = silentShareError ?: @"Final Cut Pro could not queue the timeline audio render.";
                return;
            }
            SpliceKit_log(@"[Captions][Render] Queued authoritative FCP timeline mix: %.6fs fingerprint=%@",
                          sequenceSeconds, capturedFingerprint ?: @"<unavailable>");
        } @catch (NSException *exception) {
            setupError = [NSString stringWithFormat:
                @"Final Cut Pro timeline render failed while attempting to %@: %@",
                setupStage ?: @"prepare the export", exception.reason ?: exception.name];
        }
    });

    if (setupError.length > 0) {
        [[NSFileManager defaultManager] removeItemAtURL:renderDirectory error:nil];
        if (errorOut) *errorOut = setupError;
        return nil;
    }

    double sequenceDuration = SpliceKitCaption_CMTimeToSeconds(capturedDuration);
    NSTimeInterval timeout = MIN(MAX(120.0, sequenceDuration * 4.0 + 60.0), 1800.0);
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + timeout;
    NSURL *completedURL = nil;
    double renderedSampleRate = 0;
    int64_t renderedSampleCount = 0;
    NSString *lastValidationError = nil;

    while ([NSDate timeIntervalSinceReferenceDate] < deadline) {
        NSArray<NSURL *> *files = [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:renderDirectory
            includingPropertiesForKeys:nil options:0 error:nil];
        for (NSURL *candidate in files ?: @[]) {
            if (![candidate.pathExtension.lowercaseString isEqualToString:@"wav"]) continue;
            double candidateRate = 0;
            int64_t candidateSamples = 0;
            NSString *candidateError = nil;
            if (![self readPCMPropertiesAtURL:candidate sampleRate:&candidateRate
                                  sampleCount:&candidateSamples error:&candidateError]) {
                lastValidationError = candidateError;
                continue;
            }
            int64_t expectedSamples = llround(sequenceDuration * candidateRate);
            int64_t delta = llabs(candidateSamples - expectedSamples);
            if (delta > 1) {
                lastValidationError = [NSString stringWithFormat:
                    @"Timeline PCM length mismatch: expected %lld samples, got %lld (%lld-sample difference).",
                    expectedSamples, candidateSamples, delta];
                continue;
            }
            completedURL = candidate;
            renderedSampleRate = candidateRate;
            renderedSampleCount = candidateSamples;
            break;
        }
        if (completedURL) break;
        [NSThread sleepForTimeInterval:0.25];
    }

    if (!completedURL) {
        [[NSFileManager defaultManager] removeItemAtURL:renderDirectory error:nil];
        if (errorOut) *errorOut = lastValidationError ?: @"Timed out rendering Final Cut Pro's timeline audio mix.";
        return nil;
    }

    __block BOOL snapshotMatches = NO;
    __block NSString *snapshotError = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        id currentSequence = timeline && [timeline respondsToSelector:NSSelectorFromString(@"sequence")]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, NSSelectorFromString(@"sequence")) : nil;
        if (currentSequence != capturedSequence) {
            snapshotError = @"The active project changed while transcription audio was rendering.";
            return;
        }
        SpliceKitCaption_CMTime currentDuration =
            SpliceKitCaption_programDurationForSequence(currentSequence, NULL);
        if (!SpliceKitCaption_CMTimesEqual(currentDuration, capturedDuration)) {
            snapshotError = @"The project duration changed while transcription audio was rendering.";
            return;
        }
        NSString *sourceError = nil;
        NSArray *currentSources = SpliceKitCaption_fullTimelineShareSources(
            timeline, currentDuration, &sourceError);
        NSString *currentFingerprint = currentSources.count > 0
            ? SpliceKitCaption_fingerprintForShareSources(currentSources) : nil;
        if (capturedFingerprint.length > 0 && currentFingerprint.length > 0 &&
            ![capturedFingerprint isEqualToString:currentFingerprint]) {
            snapshotError = @"The project edits changed while transcription audio was rendering.";
            return;
        }
        snapshotMatches = YES;
    });
    if (!snapshotMatches) {
        [[NSFileManager defaultManager] removeItemAtURL:renderDirectory error:nil];
        if (errorOut) *errorOut = snapshotError ?: @"The project changed during timeline rendering.";
        return nil;
    }

    NSString *fingerprintError = nil;
    NSString *pcmFingerprint = SpliceKitCaption_pcmFingerprintAtURL(
        completedURL, renderedSampleRate, renderedSampleCount, &fingerprintError);
    if (pcmFingerprint.length == 0) {
        [[NSFileManager defaultManager] removeItemAtURL:renderDirectory error:nil];
        if (errorOut) *errorOut = fingerprintError ?: @"Could not establish an identity for the rendered timeline audio.";
        return nil;
    }

    SpliceKit_log(@"[Captions][Render] Verified FCP mix %@: %.0f Hz, %lld samples, %.6fs",
                  completedURL.lastPathComponent, renderedSampleRate,
                  renderedSampleCount, renderedSampleCount / renderedSampleRate);
    if (durationOut) *durationOut = sequenceDuration;
    if (sampleRateOut) *sampleRateOut = renderedSampleRate;
    if (sampleCountOut) *sampleCountOut = renderedSampleCount;
    if (audioFingerprintOut) *audioFingerprintOut = pcmFingerprint;
    return completedURL;
}

static NSString *SpliceKitCaption_stableChunkID(NSString *file, int64_t startSample,
                                                 int64_t sampleCount, double sampleRate) {
    // Match the helper's deterministic FNV-1a identity.  Chunk IDs are part of
    // the result contract: a response may only use global sample ownership when
    // it proves that it belongs to the exact manifest chunk that produced it.
    NSString *key = [NSString stringWithFormat:@"%@|%lld|%lld|%.0f",
        file ?: @"", startSample, sampleCount, sampleRate];
    const unsigned char *bytes = (const unsigned char *)key.UTF8String;
    NSUInteger length = [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    uint64_t hash = 14695981039346656037ULL;
    for (NSUInteger i = 0; i < length; i++) {
        hash ^= bytes[i];
        hash *= 1099511628211ULL;
    }
    return [NSString stringWithFormat:@"chunk-%016llx", hash];
}

// Use fixed integer sample windows with symmetric context overlap. The helper
// receives explicit ownership bounds and returns a stable chunk identity, so
// the panel can reconcile overlap in the shared source sample clock.
- (NSArray<NSDictionary *> *)sampleAlignedWhisperChunksForURL:(NSURL *)audioURL
                                                   sampleRate:(double)sampleRate
                                                  sampleCount:(int64_t)sampleCount {
    if (!audioURL || sampleRate <= 0 || sampleCount <= 0) return @[];
    int64_t chunkSamples = MAX((int64_t)1, llround(45.0 * sampleRate));
    int64_t overlapSamples = MAX((int64_t)0, llround(2.0 * sampleRate));
    int64_t stepSamples = MAX((int64_t)1, chunkSamples - overlapSamples);
    NSMutableArray<NSDictionary *> *chunks = [NSMutableArray array];
    for (int64_t startSample = 0; startSample < sampleCount; startSample += stepSamples) {
        int64_t count = MIN(chunkSamples, sampleCount - startSample);
        [chunks addObject:@{
            @"file": audioURL.path,
            @"chunkId": SpliceKitCaption_stableChunkID(audioURL.path, startSample, count, sampleRate),
            @"startSample": @(startSample),
            @"sampleCount": @(count),
            @"sampleRate": @(sampleRate),
            // Retain seconds for diagnostics and older helper compatibility.
            @"start": @(startSample / sampleRate),
            @"duration": @(count / sampleRate),
        }];
        if (startSample + count >= sampleCount) break;
    }
    NSUInteger chunkCount = chunks.count;
    for (NSUInteger index = 0; index < chunkCount; index++) {
        NSMutableDictionary *chunk = [chunks[index] mutableCopy];
        int64_t startSample = [chunk[@"startSample"] longLongValue];
        int64_t count = [chunk[@"sampleCount"] longLongValue];
        int64_t endSample = startSample + count;
        int64_t ownershipStart = index == 0 ? startSample : MIN(endSample, startSample + overlapSamples);
        int64_t ownershipEnd = index + 1 == chunkCount
            ? endSample : MAX(ownershipStart, endSample - overlapSamples);
        chunk[@"chunkIndex"] = @(index);
        chunk[@"chunkCount"] = @(chunkCount);
        chunk[@"ownershipStartSample"] = @(ownershipStart);
        chunk[@"ownershipEndSample"] = @(ownershipEnd);
        chunk[@"overlapLeftSamples"] = @(index == 0 ? 0 : overlapSamples);
        chunk[@"overlapRightSamples"] = @(index + 1 == chunkCount ? 0 : overlapSamples);
        chunks[index] = chunk;
    }
    return [chunks copy];
}

- (NSDictionary *)renderTimelineAudioMixForDiagnostics {
    double duration = 0;
    double sampleRate = 0;
    int64_t sampleCount = 0;
    NSString *audioFingerprint = nil;
    NSString *renderError = nil;
    NSURL *url = [self renderActiveTimelineAudioMixWithDuration:&duration
                                                    sampleRate:&sampleRate
                                                   sampleCount:&sampleCount
                                             audioFingerprint:&audioFingerprint
                                                         error:&renderError];
    if (!url) return @{@"error": renderError ?: @"Timeline audio render failed."};
    return @{
        @"status": @"ok",
        @"path": url.path,
        @"duration": @(duration),
        @"sampleRate": @(sampleRate),
        @"sampleCount": @(sampleCount),
        @"audioFingerprint": audioFingerprint ?: @"",
        @"message": @"Rendered and sample-validated Final Cut Pro timeline audio mix.",
    };
}

- (void)performCaptionTranscription {
    // generateCaptions can invoke this worker directly when it auto-transcribes
    // an empty panel, bypassing transcribeTimeline's UI entry point.
    if (!self.transcriptionJobSequence || !self.transcriptionInFlight) {
        if (![self beginCaptionTranscriptionJob]) return;
    }
    NSString *engineID = [self currentEngineID];

    // Provenance: recorded up-front so a completed transcript always carries
    // which engine produced it and when the run began.
    self.transcriptionEngineUsed = engineID;
    self.transcribedAtISO = SpliceKitCaption_isoTimestampNow();
    self.transcribedAudioDuration = 0;
    self.transcribedAudioSampleRate = 0;
    self.transcribedAudioFingerprint = nil;

    if ([engineID isEqualToString:@"appleSpeech"]) {
        SpliceKit_log(@"[Captions] Starting transcription with engine: Apple Speech");
        [self performAppleSpeechCaptionTranscription];
        return;
    }

    // Engine-specific resolution: binary path, model arg, user-facing label.
    NSString *binaryPath = nil;
    NSString *modelArg = nil;
    NSString *engineLabel = nil;
    NSString *binaryName = nil;
    if ([engineID isEqualToString:@"whisperLargeV3"]) {
        binaryPath = [self whisperTranscriberPath];
        modelArg = @"large-v3";
        engineLabel = @"Whisper large-v3";
        binaryName = @"whisper-transcriber";
    } else if ([engineID isEqualToString:@"whisperLargeV3Turbo"]) {
        binaryPath = [self whisperTranscriberPath];
        modelArg = @"large-v3-turbo";
        engineLabel = @"Whisper large-v3-turbo";
        binaryName = @"whisper-transcriber";
    } else {
        binaryPath = [self parakeetTranscriberPath];
        modelArg = @"v3";
        engineLabel = @"Parakeet v3";
        binaryName = @"parakeet-transcriber";
    }

    SpliceKit_log(@"[Captions] Starting transcription with engine: %@", engineLabel);

    if (!binaryPath) {
        [self transcriptionFailedWithError:
            [NSString stringWithFormat:@"%@ transcriber not found. Re-run the SpliceKit patcher, or pick a different engine.", engineLabel]];
        return;
    }
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:binaryPath]) {
        [self transcriptionFailedWithError:
            [NSString stringWithFormat:@"%@ binary is not executable. Try: chmod +x ~/Applications/SpliceKit/tools/%@", engineLabel, binaryName]];
        return;
    }

    SpliceKit_log(@"[Captions] Using %@ at: %@", binaryName, binaryPath);
    SpliceKitTranscriptDiag_logBinaryInfo(binaryPath);

    // Every engine consumes one authoritative FCP playback render.  This keeps
    // Parakeet and Apple Speech aligned with Whisper for gaps, retimes, muted
    // roles, connected clips, and effects.  The old per-source path remains
    // below for compatibility with diagnostics and legacy callers, but is not
    // used by caption transcription.
    BOOL usesRenderedTimelineAudio = YES;
    __block NSArray *clips = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                [self transcriptionFailedWithError:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitCaption_CMTime fd = ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                    self.fdNum = (int)fd.value;
                    self.fdDen = (int)fd.timescale;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { [self transcriptionFailedWithError:@"No sequence in timeline."]; return; }

            if (!usesRenderedTimelineAudio) {
                id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                    ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                    : nil;

                NSString *collectError = nil;
                clips = [self collectClipInfosForSequence:sequence
                                             primaryObject:primaryObj
                                              errorMessage:&collectError];
                if (!clips) {
                    [self transcriptionFailedWithError:collectError ?: @"No items on timeline."];
                    return;
                }
            }
        } @catch (NSException *e) {
            [self transcriptionFailedWithError:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!usesRenderedTimelineAudio && (!clips || clips.count == 0)) {
        if (self.status != SpliceKitCaptionStatusError) {
            [self transcriptionFailedWithError:@"No media clips found on timeline."];
        }
        return;
    }

    if (!usesRenderedTimelineAudio) {
        SpliceKit_log(@"[Captions] Found %lu items on timeline", (unsigned long)clips.count);
        SpliceKitTranscriptDiag_logClipInfos(clips, engineLabel);
    }

    // Filter to clips with media URLs
    static NSSet<NSString *> *imageExtensions;
    if (!imageExtensions) {
        imageExtensions = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"heic", @"heif",
            @"gif", @"tiff", @"tif", @"bmp", @"webp", nil];
    }
    NSMutableArray *transcribableClips = [NSMutableArray array];
    if (!usesRenderedTimelineAudio) {
        for (NSDictionary *clipInfo in clips) {
            NSURL *mediaURL = clipInfo[@"mediaURL"];
            if (!mediaURL) continue;
            if ([imageExtensions containsObject:mediaURL.pathExtension.lowercaseString]) continue;
            double dur = [clipInfo[@"duration"] doubleValue];
            if (dur < 0.5) continue;
            [transcribableClips addObject:clipInfo];
        }
        transcribableClips = [[self deduplicatedTimelineAudioClipInfos:transcribableClips] mutableCopy];
    }

    if (!usesRenderedTimelineAudio && transcribableClips.count == 0) {
        [self transcriptionFailedWithError:@"No transcribable clips found on timeline."];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.stringValue = usesRenderedTimelineAudio
            ? [NSString stringWithFormat:@"Rendering Final Cut timeline mix for %@...", engineLabel]
            : [NSString stringWithFormat:@"Transcribing %lu clips with %@...",
                (unsigned long)transcribableClips.count, engineLabel];
        if (self.progressBar) {
            self.progressBar.hidden = NO;
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = 0;
        }
    });

    // Assemble the exact audible timeline once and decode it in bounded ranges
    // so model timestamps are already timeline-relative.
    BOOL usesContinuousTimelineAudio = usesRenderedTimelineAudio;
    NSString *manifestName = [NSString stringWithFormat:@"splicekit_caption_batch_%@.json",
                              NSUUID.UUID.UUIDString];
    NSString *manifestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:manifestName];
    NSMutableArray *manifestEntries = [NSMutableArray arrayWithCapacity:
        usesRenderedTimelineAudio ? 4 : transcribableClips.count];
    NSURL *continuousTimelineAudioURL = nil;
    void (^cleanupRenderedTimelineAudio)(void) = ^{
        NSURL *renderURL = continuousTimelineAudioURL;
        if (renderURL) {
            [[NSFileManager defaultManager] removeItemAtURL:renderURL.URLByDeletingLastPathComponent error:nil];
        }
    };
    double renderedTimelineDuration = 0;
    double renderedTimelineSampleRate = 0;
    int64_t renderedTimelineSampleCount = 0;
    NSString *renderedTimelineAudioFingerprint = nil;
    NSArray<NSDictionary *> *renderedChunkInfos = nil;
    if (usesContinuousTimelineAudio) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusLabel.stringValue = [NSString stringWithFormat:
                @"Rendering Final Cut timeline audio for %@...", engineLabel];
        });
        NSString *assemblyError = nil;
        continuousTimelineAudioURL = [self renderActiveTimelineAudioMixWithDuration:&renderedTimelineDuration
                                                                          sampleRate:&renderedTimelineSampleRate
                                                                         sampleCount:&renderedTimelineSampleCount
                                                                   audioFingerprint:&renderedTimelineAudioFingerprint
                                                                               error:&assemblyError];
        if (!continuousTimelineAudioURL) {
            [self transcriptionFailedWithError:assemblyError ?: @"Could not prepare timeline audio for transcription."];
            return;
        }
        self.transcribedAudioDuration = renderedTimelineDuration;
        self.transcribedAudioSampleRate = renderedTimelineSampleRate;
        self.transcribedAudioFingerprint = renderedTimelineAudioFingerprint;
        renderedChunkInfos = [self sampleAlignedWhisperChunksForURL:continuousTimelineAudioURL
                                                          sampleRate:renderedTimelineSampleRate
                                                         sampleCount:renderedTimelineSampleCount];
        if (renderedChunkInfos.count == 0) {
            cleanupRenderedTimelineAudio();
            [self transcriptionFailedWithError:@"The rendered timeline audio has no PCM samples."];
            return;
        }
        [manifestEntries addObjectsFromArray:renderedChunkInfos];
    } else {
        for (NSDictionary *clipInfo in transcribableClips) {
            NSURL *mediaURL = clipInfo[@"mediaURL"];
            double trimStart = [clipInfo[@"trimStart"] doubleValue];
            double mediaOrigin = [clipInfo[@"mediaOrigin"] doubleValue];
            double clipDuration = [clipInfo[@"duration"] doubleValue];
            double transcribeDuration = clipInfo[@"transcribeDuration"]
                ? [clipInfo[@"transcribeDuration"] doubleValue] : clipDuration;
            double fileRelativeTrimStart = MAX(0, trimStart - mediaOrigin);
            if (transcribeDuration <= 0) transcribeDuration = MIN(clipDuration, 0.05);
            [manifestEntries addObject:@{
                @"file": mediaURL.path,
                @"start": @(fileRelativeTrimStart),
                @"duration": @(transcribeDuration),
            }];
        }
    }
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:manifestEntries options:0 error:nil];
    if (![manifestData writeToFile:manifestPath atomically:YES]) {
        if (continuousTimelineAudioURL) {
            cleanupRenderedTimelineAudio();
        }
        [self transcriptionFailedWithError:@"Could not create the caption transcription request."];
        return;
    }
    SpliceKitTranscriptDiag_logBatchManifest(manifestEntries);

    NSUInteger uniqueFileCount = [[NSSet setWithArray:[manifestEntries valueForKey:@"file"]] count];
    if (usesContinuousTimelineAudio) {
        SpliceKit_log(@"[Captions] %@ batch: %lu sample-aligned chunk(s) from authoritative FCP timeline mix",
            engineLabel, (unsigned long)renderedChunkInfos.count);
    } else {
        SpliceKit_log(@"[Captions] %@ batch: %lu clips (per-clip ranges), %lu unique source files",
            engineLabel, (unsigned long)transcribableClips.count, (unsigned long)uniqueFileCount);
    }

    // Whisper engines use a persistent warm helper so the CoreML model is
    // loaded/specialized once per session instead of on every transcription.
    NSData *stdoutData = nil;
    if ([engineID hasPrefix:@"whisper"]) {
        __weak typeof(self) weakSelf = self;
        NSString *serveErr = nil;
        stdoutData = SpliceKitWhisperServe_request(binaryPath, modelArg, engineLabel, manifestPath,
            ^(double frac, NSString *msg) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s) return;
                    if (s.progressBar) {
                        s.progressBar.indeterminate = NO;
                        s.progressBar.doubleValue = frac;
                    }
                    s.statusLabel.stringValue = [NSString stringWithFormat:@"%@: %@", engineLabel, msg];
                });
            }, &serveErr);
        [[NSFileManager defaultManager] removeItemAtPath:manifestPath error:nil];
        if (continuousTimelineAudioURL) {
            cleanupRenderedTimelineAudio();
        }
        if (!stdoutData) {
            [self transcriptionFailedWithError:serveErr ?: [NSString stringWithFormat:@"%@ transcription failed. Check log for details.", engineLabel]];
            return;
        }
        SpliceKitTranscriptDiag_logProcessExit(0, stdoutData, [NSData data], 0);
    } else {
    // Run transcriber binary (one-shot subprocess; e.g. Parakeet)
    NSMutableArray *taskArgs = [NSMutableArray arrayWithObjects:@"--batch", manifestPath, @"--progress", @"--model", modelArg, nil];

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = binaryPath;
    task.arguments = taskArgs;
    task.environment = SpliceKitTranscriber_childEnvironment();

    NSPipe *stdoutPipe = [NSPipe pipe];
    NSPipe *stderrPipe = [NSPipe pipe];
    task.standardOutput = stdoutPipe;
    task.standardError = stderrPipe;

    __block NSMutableData *stdoutAccum = [NSMutableData data];
    __block NSMutableData *stderrAccum = [NSMutableData data];
    stdoutPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length > 0) {
            @synchronized (stdoutAccum) {
                [stdoutAccum appendData:data];
            }
        }
    };

    // Stream stderr for progress updates
    stderrPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) return;
        @synchronized (stderrAccum) {
            [stderrAccum appendData:data];
        }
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
                        if (self.progressBar) {
                            self.progressBar.indeterminate = NO;
                            self.progressBar.doubleValue = frac;
                        }
                        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@: %@", engineLabel, msg];
                    });
                }
            }
        }
    };

    NSTimeInterval taskStart = [NSDate timeIntervalSinceReferenceDate];
    SpliceKitTranscriptDiag_logProcessLaunch(binaryPath, taskArgs);
    @try {
        [task launch];
        SpliceKit_log(@"[Captions] %@ process started (PID %d)", engineLabel, task.processIdentifier);
        [task waitUntilExit];
    } @catch (NSException *e) {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil;
        stderrPipe.fileHandleForReading.readabilityHandler = nil;
        cleanupRenderedTimelineAudio();
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"Could not launch %@: %@", engineLabel, e.reason]];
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
    NSData *remainingStderr = [stderrPipe.fileHandleForReading readDataToEndOfFile];
    if (remainingStderr.length > 0) {
        @synchronized (stderrAccum) {
            [stderrAccum appendData:remainingStderr];
        }
    }
    NSTimeInterval taskElapsed = [NSDate timeIntervalSinceReferenceDate] - taskStart;

    [[NSFileManager defaultManager] removeItemAtPath:manifestPath error:nil];

    NSData *stderrData;
    @synchronized (stdoutAccum) {
        stdoutData = [stdoutAccum copy];
    }
    @synchronized (stderrAccum) {
        stderrData = [stderrAccum copy];
    }
    // -[NSTask terminationStatus] throws if task is still running. Defensively
    // ensure exit before reading. See APPLE-MACOS-1D / APPLE-MACOS-17.
    int exitCode = -1;
    @try {
        if (task.isRunning) {
            SpliceKit_log(@"[Captions] WARNING: task still running after waitUntilExit; terminating");
            [task terminate];
            [task waitUntilExit];
        }
        exitCode = task.terminationStatus;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] ERROR: failed to read terminationStatus: %@", e.reason);
        exitCode = -1;
    }
    SpliceKitTranscriptDiag_logProcessExit(exitCode, stdoutData, stderrData, taskElapsed);

    if (exitCode != 0) {
        SpliceKit_log(@"[Captions] %@ failed (exit code %d)", engineLabel, exitCode);
        cleanupRenderedTimelineAudio();
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"%@ transcription failed (exit code %d). Check log for details.", engineLabel, exitCode]];
        return;
    }
    } // end one-shot (non-whisper) branch

    // The helper has consumed the render by this point. Keep no unbounded
    // temporary audio tree around while parsing or persisting the transcript.
    cleanupRenderedTimelineAudio();

    // Parse JSON output
    NSData *jsonData = stdoutData;

    if (jsonData.length == 0) {
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"%@ produced no output. The audio may be silent or too short.", engineLabel]];
        return;
    }
    SpliceKitTranscriptDiag_inspectRawOutput(jsonData);

    // CoreML's E5RT runtime can print error messages to stdout before the JSON.
    // Detect and strip any non-JSON prefix so parsing succeeds.
    NSString *rawOutput = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    if (rawOutput && [rawOutput hasPrefix:@"E5RT "]) {
        NSRange bracketRange = [rawOutput rangeOfString:@"["];
        if (bracketRange.location != NSNotFound) {
            NSString *errPrefix = [rawOutput substringToIndex:bracketRange.location];
            SpliceKit_log(@"[Captions] CoreML warning on stdout (stripped): %@", [errPrefix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
            rawOutput = [rawOutput substringFromIndex:bracketRange.location];
            jsonData = [rawOutput dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    NSError *jsonError = nil;
    NSArray *batchResults = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];
    if (![batchResults isKindOfClass:[NSArray class]]) {
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"%@ returned unexpected output. Check the log for details.", engineLabel]];
        return;
    }

    SpliceKitTranscriptDiag_logParsedResults(batchResults);
    NSMutableArray<SpliceKitTranscriptWord *> *allWords = [NSMutableArray array];
    if (usesContinuousTimelineAudio) {
        if (batchResults.count != renderedChunkInfos.count) {
            [self transcriptionFailedWithError:[NSString stringWithFormat:
                @"%@ returned %lu timeline chunks; expected %lu. No captions were applied.",
                engineLabel, (unsigned long)batchResults.count,
                (unsigned long)renderedChunkInfos.count]];
            return;
        }

        int64_t halfOverlapSamples = llround(renderedTimelineSampleRate);
        NSUInteger rawWordCount = 0;
        for (NSUInteger chunkIndex = 0; chunkIndex < renderedChunkInfos.count; chunkIndex++) {
            NSDictionary *chunk = renderedChunkInfos[chunkIndex];
            NSDictionary *result = batchResults[chunkIndex];
            NSString *chunkError = [result[@"error"] isKindOfClass:[NSString class]]
                ? result[@"error"] : nil;
            if (chunkError.length > 0) {
                [self transcriptionFailedWithError:[NSString stringWithFormat:
                    @"%@ failed for timeline chunk %lu (%.3f–%.3fs): %@. No captions were applied.",
                    engineLabel, (unsigned long)chunkIndex,
                    [chunk[@"start"] doubleValue],
                    [chunk[@"start"] doubleValue] + [chunk[@"duration"] doubleValue],
                    chunkError]];
                return;
            }
            NSArray *wordDicts = [result[@"words"] isKindOfClass:[NSArray class]]
                ? result[@"words"] : nil;
            if (!wordDicts) {
                [self transcriptionFailedWithError:[NSString stringWithFormat:
                    @"%@ returned no word list for timeline chunk %lu. No captions were applied.",
                    engineLabel, (unsigned long)chunkIndex]];
                return;
            }
            rawWordCount += wordDicts.count;

            int64_t chunkStartSample = [chunk[@"startSample"] longLongValue];
            int64_t chunkSampleCount = [chunk[@"sampleCount"] longLongValue];
            int64_t chunkEndSample = chunkStartSample + chunkSampleCount;
            int64_t coreStartSample = chunkIndex == 0
                ? chunkStartSample : MIN(chunkEndSample, chunkStartSample + halfOverlapSamples);
            int64_t coreEndSample = chunkIndex + 1 == renderedChunkInfos.count
                ? chunkEndSample : MAX(coreStartSample, chunkEndSample - halfOverlapSamples);
            BOOL stableChunkMatch = [result[@"chunkId"] isKindOfClass:[NSString class]] &&
                [result[@"chunkId"] isEqualToString:chunk[@"chunkId"]] &&
                [result[@"file"] isEqualToString:chunk[@"file"]] &&
                [result[@"startSample"] longLongValue] == chunkStartSample;
            BOOL helperOwnershipResolved = stableChunkMatch &&
                [result[@"ownershipResolved"] boolValue];
            if ([engineID hasPrefix:@"whisper"] &&
                (!stableChunkMatch || !helperOwnershipResolved)) {
                [self transcriptionFailedWithError:[NSString stringWithFormat:
                    @"%@ returned an unverified chunk ownership result for chunk %lu. Expected stable chunk identity and ownershipResolved=true; no captions were applied.",
                    engineLabel, (unsigned long)chunkIndex]];
                return;
            }
            for (NSDictionary *wd in wordDicts) {
                double localStart = [wd[@"startTime"] doubleValue];
                double localEnd = [wd[@"endTime"] doubleValue];
                if (!isfinite(localStart) || localStart < 0) continue;
                if (!isfinite(localEnd) || localEnd <= localStart) {
                    localEnd = localStart + [self captionFrameDurationSeconds];
                }

                BOOL hasGlobalSamples = [wd[@"globalStartSample"] respondsToSelector:@selector(longLongValue)] &&
                    [wd[@"globalEndSample"] respondsToSelector:@selector(longLongValue)];
                int64_t wordStartSample = helperOwnershipResolved && hasGlobalSamples
                    ? [wd[@"globalStartSample"] longLongValue]
                    : chunkStartSample + llround(localStart * renderedTimelineSampleRate);
                int64_t wordEndSample = helperOwnershipResolved && hasGlobalSamples
                    ? [wd[@"globalEndSample"] longLongValue]
                    : chunkStartSample + llround(localEnd * renderedTimelineSampleRate);
                wordStartSample = MAX((int64_t)0, MIN(renderedTimelineSampleCount, wordStartSample));
                wordEndSample = MAX(wordStartSample + 1,
                    MIN(renderedTimelineSampleCount, wordEndSample));
                int64_t midpointSample = wordStartSample +
                    (wordEndSample - wordStartSample) / 2;
                BOOL ownsWord = helperOwnershipResolved
                    ? (wordStartSample < renderedTimelineSampleCount && wordEndSample > 0)
                    : (midpointSample >= coreStartSample &&
                        (chunkIndex + 1 == renderedChunkInfos.count
                            ? midpointSample <= coreEndSample : midpointSample < coreEndSample));
                if (!ownsWord || wordStartSample >= renderedTimelineSampleCount) continue;

                SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                word.text = wd[@"word"] ?: @"";
                double absoluteStart = wordStartSample / renderedTimelineSampleRate;
                double absoluteEnd = wordEndSample / renderedTimelineSampleRate;
                word.startTime = absoluteStart;
                // SpliceKitTranscriptWord's endTime getter is derived from
                // startTime + duration. Set duration from the local endpoints;
                // reading word.endTime before duration is assigned collapses
                // every model word to zero width.
                word.duration = absoluteEnd - absoluteStart;
                word.endTime = absoluteEnd;
                word.confidence = [wd[@"confidence"] doubleValue];
                double rawStart = [wd[@"rawStartTime"] respondsToSelector:@selector(doubleValue)]
                    ? [wd[@"rawStartTime"] doubleValue] : localStart;
                double rawEnd = [wd[@"rawEndTime"] respondsToSelector:@selector(doubleValue)]
                    ? [wd[@"rawEndTime"] doubleValue] : localEnd;
                word.rawStartTime = chunkStartSample / renderedTimelineSampleRate + rawStart;
                word.rawEndTime = chunkStartSample / renderedTimelineSampleRate + rawEnd;
                word.timingSource = wd[@"timingSource"] ?: [NSString stringWithFormat:@"%@-token-alignment", engineID];
                word.timingQuality = wd[@"timingQuality"] ?: @"acoustic";
                word.timingModel = wd[@"model"] ?: wd[@"asrModel"] ?: result[@"alignment"][@"asrModel"] ?: engineLabel;
                word.confidenceSource = wd[@"confidenceSource"] ?: [NSString stringWithFormat:@"%@-confidence", engineID];
                word.chunkID = result[@"chunkId"] ?: chunk[@"chunkId"];
                word.displayAsSegment = [wd[@"displayAsSegment"] boolValue] ||
                    [wd[@"isSegmentFallback"] boolValue];
                [allWords addObject:word];
            }
        }
        SpliceKit_log(@"[Captions][Render] Sample-clock mapping kept %lu/%lu words across %lu chunk(s); timeline %.6fs",
                      (unsigned long)allWords.count, (unsigned long)rawWordCount,
                      (unsigned long)renderedChunkInfos.count, renderedTimelineDuration);
    } else {
        // Non-Whisper engines still return one exact, clip-relative result per
        // manifest entry. Preserve their existing mapping behavior.
        if (batchResults.count != transcribableClips.count) {
            SpliceKit_log(@"[Captions] WARNING: result count %lu != clip count %lu; "
                @"falling back to (file,start) matching",
                (unsigned long)batchResults.count, (unsigned long)transcribableClips.count);
        }
        NSMutableDictionary<NSString *, NSArray *> *resultsByKey = [NSMutableDictionary dictionary];
        for (NSDictionary *result in batchResults) {
            NSString *file = result[@"file"];
            NSArray *words = result[@"words"];
            if (file && [words isKindOfClass:[NSArray class]]) {
                resultsByKey[[NSString stringWithFormat:@"%@|%.3f", file,
                    [result[@"start"] doubleValue]]] = words;
            }
        }

        for (NSUInteger i = 0; i < transcribableClips.count; i++) {
            NSDictionary *clipInfo = transcribableClips[i];
            NSDictionary *clipResult = (i < batchResults.count && [batchResults[i] isKindOfClass:[NSDictionary class]])
                ? batchResults[i] : nil;
            NSURL *mediaURL = clipInfo[@"mediaURL"];
            double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
            double trimStart = [clipInfo[@"trimStart"] doubleValue];
            double clipDuration = [clipInfo[@"duration"] doubleValue];
            double wordTimeOffset = clipInfo[@"wordTimeOffset"]
                ? [clipInfo[@"wordTimeOffset"] doubleValue] : 0;
            double mediaOrigin = [clipInfo[@"mediaOrigin"] doubleValue];
            double fileRelativeTrimStart = MAX(0, trimStart - mediaOrigin);
            NSArray *wordDicts = (i < batchResults.count &&
                [batchResults[i][@"words"] isKindOfClass:[NSArray class]])
                ? batchResults[i][@"words"]
                : resultsByKey[[NSString stringWithFormat:@"%@|%.3f",
                    mediaURL.path, fileRelativeTrimStart]];
            if (!wordDicts) continue;

            NSUInteger wordsAddedForClip = 0;
            for (NSDictionary *wd in wordDicts) {
                double startTime = [wd[@"startTime"] doubleValue];
                double endTime = [wd[@"endTime"] doubleValue];
                if (!isfinite(startTime)) continue;
                if (startTime < 0) startTime = 0;
                if (startTime + wordTimeOffset >= clipDuration) continue;
                if (!isfinite(endTime) || endTime <= startTime) {
                    endTime = startTime + [self captionFrameDurationSeconds];
                }
                endTime = MIN(endTime, clipDuration - wordTimeOffset);
                if (endTime <= startTime) continue;

                SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                word.text = wd[@"word"] ?: @"";
                double absoluteStart = timelineStart + wordTimeOffset + startTime;
                double absoluteEnd = timelineStart + wordTimeOffset + endTime;
                word.startTime = absoluteStart;
                word.duration = absoluteEnd - absoluteStart;
                word.endTime = absoluteEnd;
                word.confidence = [wd[@"confidence"] doubleValue];
                double rawStart = [wd[@"rawStartTime"] respondsToSelector:@selector(doubleValue)]
                    ? [wd[@"rawStartTime"] doubleValue] : startTime;
                double rawEnd = [wd[@"rawEndTime"] respondsToSelector:@selector(doubleValue)]
                    ? [wd[@"rawEndTime"] doubleValue] : endTime;
                word.rawStartTime = timelineStart + wordTimeOffset + rawStart;
                word.rawEndTime = timelineStart + wordTimeOffset + rawEnd;
                word.timingSource = wd[@"timingSource"] ?: @"transcriber";
                word.timingQuality = wd[@"timingQuality"] ?: @"acoustic";
                word.timingModel = wd[@"model"] ?: wd[@"asrModel"] ?: engineLabel;
                word.confidenceSource = wd[@"confidenceSource"] ?: @"transcriber-confidence";
                word.chunkID = clipResult[@"chunkId"];
                word.displayAsSegment = [wd[@"displayAsSegment"] boolValue] ||
                    [wd[@"isSegmentFallback"] boolValue];
                word.clipHandle = clipInfo[@"handle"];
                word.clipTimelineStart = timelineStart;
                word.sourceMediaOffset = trimStart;
                word.sourceMediaTime = trimStart + startTime;
                word.sourceMediaPath = mediaURL.path;
                [allWords addObject:word];
                wordsAddedForClip++;
            }
            SpliceKitTranscriptDiag_logWordFiltering(mediaURL.lastPathComponent,
                wordDicts, trimStart, mediaOrigin, clipDuration, wordsAddedForClip);
        }
    }

    SpliceKit_log(@"[Captions] %@ transcription complete: %lu words", engineLabel, (unsigned long)allWords.count);
    [self transcriptionFinishedWithWords:allWords];
}

- (void)setWordsManually:(NSArray<NSDictionary *> *)wordDicts {
    if (self.transcriptionInFlight || self.generationInFlight) {
        self.errorMessage = @"Timed words cannot be replaced while captions are being processed";
        return;
    }
    NSMutableArray<SpliceKitTranscriptWord *> *words = [NSMutableArray arrayWithCapacity:wordDicts.count];
    for (NSUInteger i = 0; i < wordDicts.count; i++) {
        NSDictionary *d = wordDicts[i];
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        SpliceKitTranscriptWord *w = [[SpliceKitTranscriptWord alloc] init];
        w.text = d[@"text"] ?: d[@"word"] ?: @"";
        w.startTime = [d[@"startTime"] doubleValue];
        double explicitEnd = d[@"endTime"] ? [d[@"endTime"] doubleValue] : NAN;
        double duration = [d[@"duration"] doubleValue];
        if ((!isfinite(duration) || duration <= 0) && isfinite(explicitEnd) && explicitEnd > w.startTime) {
            duration = explicitEnd - w.startTime;
        }
        w.duration = duration;
        w.endTime = isfinite(explicitEnd) && explicitEnd > w.startTime ? explicitEnd : (w.startTime + duration);
        w.confidence = d[@"confidence"] ? [d[@"confidence"] doubleValue] : 1.0;
        w.timingEstimated = [d[@"timingEstimated"] boolValue];
        w.timingOverlaps = [d[@"timingOverlaps"] boolValue];
        w.rawStartTime = d[@"rawStartTime"] ? [d[@"rawStartTime"] doubleValue] : w.startTime;
        w.rawEndTime = d[@"rawEndTime"] ? [d[@"rawEndTime"] doubleValue] : w.endTime;
        w.timingSource = d[@"timingSource"] ?: @"manual";
        w.timingQuality = d[@"timingQuality"] ?: @"manual";
        w.timingModel = d[@"timingModel"];
        w.confidenceSource = d[@"confidenceSource"] ?: @"manual";
        w.chunkID = d[@"chunkID"];
        w.displayAsSegment = [d[@"displayAsSegment"] boolValue];
        w.wordIndex = i;
        w.speaker = d[@"speaker"] ?: @"Unknown";
        w.clipHandle = d[@"clipHandle"];
        w.clipTimelineStart = [d[@"clipTimelineStart"] doubleValue];
        w.sourceMediaOffset = [d[@"sourceMediaOffset"] doubleValue];
        w.sourceMediaTime = [d[@"sourceMediaTime"] doubleValue];
        w.sourceMediaPath = d[@"sourceMediaPath"];
        [words addObject:w];
    }

    NSArray<SpliceKitTranscriptWord *> *normalizedWords =
        [self normalizedCaptionWordsFromWords:words context:@"Manual caption words"];
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.mutableWords addObjectsFromArray:normalizedWords];
    }
    self.status = SpliceKitCaptionStatusReady;
    [self regroupSegments];
    [self persistCaptionDraftStateForCurrentSequence];
    [self updateTranscriptEditorFromWords];
}

#pragma mark - Word Grouping

static BOOL SpliceKitCaption_endsPhrase(NSString *text, BOOL includeClause) {
    // Closing quotes/brackets belong to the preceding punctuation, including
    // the curly quotes commonly returned by speech recognizers.
    NSCharacterSet *closing = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n\"'”’»)]}」』】"];
    NSString *trimmed = [text stringByTrimmingCharactersInSet:closing];
    if (trimmed.length == 0) return NO;
    NSCharacterSet *punctuation = [NSCharacterSet characterSetWithCharactersInString:
        includeClause ? @".!?;:,。！？；：，…" : @".!?;。！？；…"];
    return [punctuation characterIsMember:[trimmed characterAtIndex:trimmed.length - 1]];
}

static BOOL SpliceKitCaption_speakerChanged(SpliceKitTranscriptWord *left, SpliceKitTranscriptWord *right) {
    NSString *a = left.speaker, *b = right.speaker;
    return a.length && b.length && [a caseInsensitiveCompare:@"Unknown"] != NSOrderedSame &&
        [b caseInsensitiveCompare:@"Unknown"] != NSOrderedSame && ![a isEqualToString:b];
}

- (void)regroupSegments {
    // Don't let an RPC-driven regroup (captions.setGrouping) swap segments out
    // from under an in-flight generation — the build loop indexes segments by
    // position and would produce titles inconsistent with its expectations.
    if (self.generationInFlight) {
        SpliceKit_log(@"[Captions] regroupSegments skipped — generation in flight");
        return;
    }
    [self regroupSegmentsForcing:YES];
}

- (void)regroupSegmentsForcing:(BOOL)force {
    NSMutableArray<SpliceKitCaptionSegment *> *segments = [NSMutableArray array];
    NSArray *words = nil;
    @synchronized (self.mutableWords) {
        words = [self.mutableWords copy];
    }
    if (words.count == 0) {
        self.mutableSegments = segments;
        return;
    }

    NSMutableArray<SpliceKitTranscriptWord *> *group = [NSMutableArray array];
    NSUInteger segIdx = 0;

    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];
        BOOL shouldBreak = NO;
        BOOL compactGrouping = self.groupingMode == SpliceKitCaptionGroupingSocial ||
                               self.groupingMode == SpliceKitCaptionGroupingByWordCount;
        double silenceThreshold = compactGrouping ? 0.5 : 1.0;

        // Keep speaker turns and unaligned segment text out of a word-level
        // phrase. One fallback should not disable highlighting for its neighbors.
        if (group.count > 0) {
            SpliceKitTranscriptWord *previous = group.lastObject;
            double gap = word.startTime - previous.endTime;
            shouldBreak = gap >= silenceThreshold || SpliceKitCaption_speakerChanged(previous, word) ||
                previous.displayAsSegment || word.displayAsSegment ||
                [previous.timingQuality isEqualToString:@"segment-fallback"] ||
                [word.timingQuality isEqualToString:@"segment-fallback"];
            if (compactGrouping && SpliceKitCaption_endsPhrase(previous.text, YES)) shouldBreak = YES;
        }

        if (!shouldBreak && group.count > 0) {
            switch (self.groupingMode) {
                case SpliceKitCaptionGroupingByWordCount:
                    shouldBreak = (group.count >= self.maxWordsPerSegment);
                    break;
                case SpliceKitCaptionGroupingBySentence: {
                    NSString *prevText = ((SpliceKitTranscriptWord *)group.lastObject).text;
                    shouldBreak = SpliceKitCaption_endsPhrase(prevText, NO);
                    if (!shouldBreak) shouldBreak = (group.count >= 8);
                    break;
                }
                case SpliceKitCaptionGroupingByTime: {
                    double groupStart = ((SpliceKitTranscriptWord *)group.firstObject).startTime;
                    shouldBreak = (word.endTime - groupStart) > self.maxSecondsPerSegment;
                    break;
                }
                case SpliceKitCaptionGroupingByCharCount: {
                    NSUInteger totalChars = 0;
                    for (SpliceKitTranscriptWord *w in group) totalChars += w.text.length + 1;
                    shouldBreak = (totalChars + word.text.length > self.maxCharsPerSegment);
                    break;
                }
                case SpliceKitCaptionGroupingSocial: {
                    // Optimized for social media: 2-3 words, break on short pauses & punctuation
                    BOOL hitMax = (group.count >= 3);
                    NSUInteger chars = word.text.length;
                    for (SpliceKitTranscriptWord *w in group) chars += w.text.length + 1;
                    double span = word.endTime - ((SpliceKitTranscriptWord *)group.firstObject).startTime;
                    shouldBreak = hitMax || chars > MAX(self.maxCharsPerSegment, 1) ||
                        span > MAX(self.maxSecondsPerSegment, 0.1);
                    break;
                }
            }
        }

        // Balance a phrase ending in N+1 words as (N-1)+2, rather than N+1
        // with a one-word flash. Never balance across a pause or phrase boundary.
        NSUInteger limit = self.groupingMode == SpliceKitCaptionGroupingSocial ? 3 : self.maxWordsPerSegment;
        if (!shouldBreak && compactGrouping && limit >= 3 && group.count == limit - 1 && i + 1 < words.count) {
            SpliceKitTranscriptWord *next = words[i + 1];
            SpliceKitTranscriptWord *afterNext = i + 2 < words.count ? words[i + 2] : nil;
            BOOL phraseEndsAfterNext = !afterNext || SpliceKitCaption_endsPhrase(next.text, YES) ||
                afterNext.startTime - next.endTime >= silenceThreshold || SpliceKitCaption_speakerChanged(next, afterNext);
            if (phraseEndsAfterNext && !SpliceKitCaption_endsPhrase(word.text, YES) &&
                next.startTime - word.endTime < silenceThreshold && !SpliceKitCaption_speakerChanged(word, next) &&
                !word.displayAsSegment && !next.displayAsSegment &&
                ![next.timingQuality isEqualToString:@"segment-fallback"]) shouldBreak = YES;
        }

        if (shouldBreak && group.count > 0) {
            SpliceKitCaptionSegment *seg = [self segmentFromWords:group index:segIdx++];
            [segments addObject:seg];
            [group removeAllObjects];
        }
        [group addObject:word];
    }

    // Flush remaining
    if (group.count > 0) {
        [segments addObject:[self segmentFromWords:group index:segIdx]];
    }

    self.mutableSegments = segments;
    SpliceKit_log(@"[Captions] Grouped %lu words into %lu segments",
                  (unsigned long)words.count, (unsigned long)segments.count);
    if (!self.suppressPersistenceWrites) {
        [self persistCaptionDraftStateForCurrentSequence];
    }
}

- (SpliceKitCaptionSegment *)segmentFromWords:(NSArray *)words index:(NSUInteger)idx {
    SpliceKitCaptionSegment *seg = [[SpliceKitCaptionSegment alloc] init];
    seg.words = [words copy];
    seg.startTime = ((SpliceKitTranscriptWord *)words.firstObject).startTime;
    seg.endTime = seg.startTime;
    for (SpliceKitTranscriptWord *word in words) seg.endTime = MAX(seg.endTime, word.endTime);
    seg.duration = seg.endTime - seg.startTime;
    NSMutableArray *texts = [NSMutableArray array];
    for (SpliceKitTranscriptWord *w in words) { [texts addObject:w.text ?: @""]; }
    seg.text = [texts componentsJoinedByString:@" "];
    seg.segmentIndex = idx;
    return seg;
}

#pragma mark - Accessors

- (NSArray<SpliceKitCaptionSegment *> *)segments { return [self.mutableSegments copy]; }
- (NSArray<SpliceKitTranscriptWord *> *)words { return [self.mutableWords copy]; }

#pragma mark - FCPXML Generation

// FCP11 no longer exposes renderSize on FFAnchoredSequence.  The sequence's
// pixelFrameSize/frameSize (and, as a final fallback, videoProps' pixel bounds)
// are the authoritative canvas dimensions.  Keep this probe KVC based so the
// boxed NSValue handles both arm64 and Intel struct-return ABIs.
static id SpliceKitCaption_safeValueForKey(id object, NSString *key) {
    if (!object || key.length == 0) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        SpliceKit_log(@"[Captions] Resolution probe %@.%@ failed: %@",
                      NSStringFromClass([object class]), key, exception.reason);
        return nil;
    }
}

static BOOL SpliceKitCaption_dimensionsFromValue(id value, int *widthOut, int *heightOut) {
    if (!value || !widthOut || !heightOut) return NO;

    CGFloat width = 0;
    CGFloat height = 0;
    if ([value isKindOfClass:[NSValue class]]) {
        const char *type = [(NSValue *)value objCType];
        if (type && (strcmp(type, @encode(NSSize)) == 0 || strcmp(type, @encode(CGSize)) == 0)) {
            NSSize size = NSZeroSize;
            [(NSValue *)value getValue:&size];
            width = size.width;
            height = size.height;
        } else if (type && (strcmp(type, @encode(NSRect)) == 0 || strcmp(type, @encode(CGRect)) == 0)) {
            NSRect rect = NSZeroRect;
            [(NSValue *)value getValue:&rect];
            width = rect.size.width;
            height = rect.size.height;
        }
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)value;
        id w = dict[@"width"] ?: dict[@"pixelWidth"] ?: dict[@"w"];
        id h = dict[@"height"] ?: dict[@"pixelHeight"] ?: dict[@"h"];
        if ([w respondsToSelector:@selector(doubleValue)] &&
            [h respondsToSelector:@selector(doubleValue)]) {
            width = [w doubleValue];
            height = [h doubleValue];
        }
    }

    // Canvas dimensions are integral pixels. Reject NaN, infinity, fractional
    // values, and implausibly large values rather than silently truncating a
    // malformed FCP object into a usable-looking caption layout.
    if (!isfinite(width) || !isfinite(height) || width < 1 || height < 1 ||
        width > 100000 || height > 100000 || fabs(width - round(width)) > 0.01 ||
        fabs(height - round(height)) > 0.01) {
        return NO;
    }
    *widthOut = (int)llround(width);
    *heightOut = (int)llround(height);
    return *widthOut > 0 && *heightOut > 0;
}

static BOOL SpliceKitCaption_resolutionFromSequence(id sequence,
                                                     int *widthOut,
                                                     int *heightOut,
                                                     NSString **sourceOut) {
    if (sourceOut) *sourceOut = nil;
    if (!sequence || !widthOut || !heightOut) return NO;

    // Prefer pixelFrameSize because it describes the actual title canvas. The
    // older renderSize selector remains a compatibility probe for prior FCP.
    NSArray<NSString *> *directKeys = @[
        @"pixelFrameSize", @"frameSize", @"renderSize"
    ];
    for (NSString *key in directKeys) {
        int width = 0, height = 0;
        if (SpliceKitCaption_dimensionsFromValue(SpliceKitCaption_safeValueForKey(sequence, key),
                                                  &width, &height)) {
            *widthOut = width;
            *heightOut = height;
            if (sourceOut) *sourceOut = [NSString stringWithFormat:@"sequence.%@", key];
            return YES;
        }
    }

    // FCP11's FFAnchoredSequence exposes videoProps and sequenceInfo. Both
    // carry the same pixel bounds, while renderSize can be absent on the
    // sequence object entirely.
    NSArray<NSString *> *containerKeys = @[@"videoProps", @"sequenceInfo"];
    for (NSString *containerKey in containerKeys) {
        id container = SpliceKitCaption_safeValueForKey(sequence, containerKey);
        for (NSString *key in @[@"pixelSpaceFrameBounds", @"pixelFrameSize", @"frameSize", @"displaySize"]) {
            int width = 0, height = 0;
            if (SpliceKitCaption_dimensionsFromValue(SpliceKitCaption_safeValueForKey(container, key),
                                                      &width, &height)) {
                *widthOut = width;
                *heightOut = height;
                if (sourceOut) *sourceOut = [NSString stringWithFormat:@"sequence.%@.%@", containerKey, key];
                return YES;
            }
        }
    }
    return NO;
}

- (BOOL)detectTimelinePropertiesWithError:(NSString **)errorOut {
    if (errorOut) *errorOut = nil;

    // These constructor values are UI defaults only. Clear them before every
    // probe so a missing or invalid FCP getter cannot make stale frame math
    // look authoritative for the current sequence.
    self.fdNum = 0;
    self.fdDen = 0;
    self.frameRate = 0;

    // Detect frame rate and resolution from the active timeline.
    // Frame duration is REQUIRED for all caption frame math — if it cannot be
    // detected we must fail rather than silently use stale/default values.
    id timelineModule = SpliceKit_getActiveTimelineModule();
    if (!timelineModule) {
        SpliceKit_log(@"[Captions] detectTimelineProperties: no active timeline module");
        if (errorOut) *errorOut = @"No active timeline module — open a project first";
        return NO;
    }

    SEL seqSel = NSSelectorFromString(@"sequence");
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel);
    if (!sequence) {
        SpliceKit_log(@"[Captions] detectTimelineProperties: no sequence");
        if (errorOut) *errorOut = @"Active timeline has no sequence";
        return NO;
    }

    // Frame duration — CMTime is a 24-byte struct (value:8 + timescale:4 + flags:4 + epoch:8)
    // ARM64: returned by value from objc_msgSend
    // x86_64: returned via pointer (objc_msgSend_stret) for structs > 16 bytes
    SEL fdSel = NSSelectorFromString(@"sequenceFrameDuration");
    if ([timelineModule respondsToSelector:fdSel]) {
        @try {
            typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } CMTimeStruct;
#if defined(__arm64__)
            CMTimeStruct fd = ((CMTimeStruct (*)(id, SEL))objc_msgSend)(timelineModule, fdSel);
#else
            CMTimeStruct fd;
            ((void (*)(CMTimeStruct *, id, SEL))objc_msgSend_stret)(&fd, timelineModule, fdSel);
#endif
            SpliceKit_log(@"[Captions] Frame duration: %lld/%d", fd.value, fd.timescale);
            if (fd.timescale > 0 && fd.value > 0) {
                self.fdNum = (int)fd.value;
                self.fdDen = fd.timescale;
                self.frameRate = (double)fd.timescale / fd.value;
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions] Exception getting frame duration: %@", e.reason);
        }
    }

    if (self.fdNum <= 0 || self.fdDen <= 0 || self.frameRate <= 0 ||
        !isfinite(self.frameRate)) {
        SpliceKit_log(@"[Captions] detectTimelineProperties: invalid frame duration (%d/%d)",
                      self.fdNum, self.fdDen);
        if (errorOut) *errorOut = @"Could not detect the timeline's frame duration — captions need exact frame math";
        return NO;
    }

    // Never retain the constructor's 1920x1080 defaults (or a previous
    // sequence's dimensions). A missing resolution must stop generation before
    // a title is positioned against the wrong canvas.
    int videoWidth = 0;
    int videoHeight = 0;
    NSString *resolutionSource = nil;
    if (!SpliceKitCaption_resolutionFromSequence(sequence, &videoWidth, &videoHeight,
                                                  &resolutionSource)) {
        SpliceKit_log(@"[Captions] detectTimelineProperties: no authoritative video resolution on %@",
                      NSStringFromClass([sequence class]));
        if (errorOut) {
            *errorOut = @"Could not detect the timeline's video resolution — FCP did not expose pixelFrameSize, frameSize, or video pixel bounds";
        }
        return NO;
    }
    self.videoWidth = videoWidth;
    self.videoHeight = videoHeight;

    SpliceKit_log(@"[Captions] Timeline: %dx%d @ %.2f fps (fd=%d/%d, resolution=%@)",
                  self.videoWidth, self.videoHeight, self.frameRate, self.fdNum, self.fdDen,
                  resolutionSource ?: @"unknown");
    return YES;
}

static NSString *SpliceKitCaption_durRational(double seconds, int fdNum, int fdDen) {
    if (seconds <= 0) return @"0s";
    long long frames = (long long)round(seconds * fdDen / fdNum);
    if (frames <= 0) frames = 1;
    return [NSString stringWithFormat:@"%lld/%ds", frames * fdNum, fdDen];
}

static NSString *SpliceKitCaption_frameRational(long long frames, int fdNum, int fdDen) {
    if (frames <= 0) return @"0s";
    return [NSString stringWithFormat:@"%lld/%ds", frames * MAX(fdNum, 1), MAX(fdDen, 1)];
}

static NSString *SpliceKitCaption_previewText(NSString *text, NSUInteger maxLength) {
    NSString *safe = text ?: @"";
    safe = [[safe stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    if (safe.length <= maxLength) return safe;
    return [[safe substringToIndex:maxLength] stringByAppendingString:@"..."];
}

static NSString *SpliceKitCaption_formatCMTime(SpliceKitCaption_CMTime time) {
    if (time.timescale <= 0) return @"invalid";
    return [NSString stringWithFormat:@"%lld/%ds (%.4fs)",
            time.value, time.timescale, SpliceKitCaption_CMTimeToSeconds(time)];
}

static NSString *SpliceKitCaption_describeObject(id obj) {
    if (!obj) return @"(nil)";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"%@ %p",
                      NSStringFromClass([obj class]) ?: @"(unknown)",
                      obj]];

    @try {
        SEL displayNameSel = NSSelectorFromString(@"displayName");
        if ([obj respondsToSelector:displayNameSel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(obj, displayNameSel);
            if ([value isKindOfClass:[NSString class]] && [value length] > 0) {
                [parts addObject:[NSString stringWithFormat:@"displayName=\"%@\"",
                                  SpliceKitCaption_previewText(value, 80)]];
            }
        }
    } @catch (NSException *e) {}

    @try {
        SEL nameSel = NSSelectorFromString(@"name");
        if ([obj respondsToSelector:nameSel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(obj, nameSel);
            if ([value isKindOfClass:[NSString class]] && [value length] > 0) {
                [parts addObject:[NSString stringWithFormat:@"name=\"%@\"",
                                  SpliceKitCaption_previewText(value, 80)]];
            }
        }
    } @catch (NSException *e) {}

    return [parts componentsJoinedByString:@" "];
}

static void SpliceKitCaption_writeDataDebugFile(NSData *data, NSString *path, NSString *label) {
    if (!data || !path) return;
    NSError *writeError = nil;
    BOOL ok = [data writeToFile:path options:NSDataWritingAtomic error:&writeError];
    if (ok) {
        SpliceKit_log(@"[Captions][Debug] Wrote %@ (%lu bytes) to %@",
                      label, (unsigned long)data.length, path);
    } else {
        SpliceKit_log(@"[Captions][Debug] Failed to write %@ to %@: %@",
                      label, path, writeError.localizedDescription ?: @"unknown error");
    }
}

static void SpliceKitCaption_writeJSONDebugFile(id object, NSString *path, NSString *label) {
    if (!object || !path) return;
    if (![NSJSONSerialization isValidJSONObject:object]) {
        SpliceKit_log(@"[Captions][Debug] %@ JSON object invalid for %@", label, path);
        return;
    }
    NSError *jsonError = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:object
                                                       options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                         error:&jsonError];
    if (!jsonData) {
        SpliceKit_log(@"[Captions][Debug] Failed to encode %@ JSON: %@",
                      label, jsonError.localizedDescription ?: @"unknown error");
        return;
    }
    SpliceKitCaption_writeDataDebugFile(jsonData, path, label);
}

static SpliceKitCaption_CMTime SpliceKitCaption_makeCMTime(double seconds, int timescale) {
    int safeTimescale = MAX(timescale, 1);
    SpliceKitCaption_CMTime time;
    time.value = (int64_t)llround(seconds * safeTimescale);
    time.timescale = safeTimescale;
    time.flags = 1;
    time.epoch = 0;
    return time;
}

static long long SpliceKitCaption_frameCountForSeconds(double seconds, int fdNum, int fdDen, BOOL allowZero) {
    int safeFdNum = MAX(fdNum, 1);
    int safeFdDen = MAX(fdDen, 1);
    long long frames = (long long)llround(seconds * safeFdDen / safeFdNum);
    if (!allowZero && seconds > 0 && frames <= 0) frames = 1;
    if (frames < 0) frames = 0;
    return frames;
}

static SpliceKitCaption_CMTime SpliceKitCaption_makeFrameAlignedCMTime(long long frames, int fdNum, int fdDen) {
    SpliceKitCaption_CMTime time;
    time.value = frames * MAX(fdNum, 1);
    time.timescale = MAX(fdDen, 1);
    time.flags = 1;
    time.epoch = 0;
    return time;
}

static id SpliceKitCaption_newGapComponent(SpliceKitCaption_CMTime duration, SpliceKitCaption_CMTime sampleDuration) {
    Class gapClass = objc_getClass("FFAnchoredGapGeneratorComponent");
    if (!gapClass) return nil;
    SEL gapSel = NSSelectorFromString(@"newGap:ofSampleDuration:");
    if (![gapClass respondsToSelector:gapSel]) return nil;
    return ((id (*)(id, SEL, SpliceKitCaption_CMTime, SpliceKitCaption_CMTime))objc_msgSend)(
        gapClass, gapSel, duration, sampleDuration);
}

static id SpliceKitCaption_findFirstChannelNode(id root, Class targetClass, NSString *targetName) {
    if (!root || !targetClass) return nil;

    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    SEL childSel = NSSelectorFromString(@"children");
    SEL nameSel = NSSelectorFromString(@"name");

    while (stack.count > 0) {
        id node = stack.lastObject;
        [stack removeLastObject];

        if ([node isKindOfClass:targetClass]) {
            if (!targetName) return node;
            @try {
                if ([node respondsToSelector:nameSel]) {
                    id name = ((id (*)(id, SEL))objc_msgSend)(node, nameSel);
                    if ([name isKindOfClass:[NSString class]] &&
                        [(NSString *)name isEqualToString:targetName]) {
                        return node;
                    }
                }
            } @catch (NSException *e) {}
        }

        @try {
            if ([node respondsToSelector:childSel]) {
                NSArray *children = ((id (*)(id, SEL))objc_msgSend)(node, childSel);
                if ([children isKindOfClass:[NSArray class]] && children.count > 0) {
                    [stack addObjectsFromArray:children];
                }
            }
        } @catch (NSException *e) {}
    }

    return nil;
}

static NSString *SpliceKitCaption_colorDebugString(NSColor *color) {
    if (![color isKindOfClass:[NSColor class]]) return @"(nil)";
    NSColor *rgb = [color colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]];
    if (!rgb) return color.description ?: @"(unconvertible)";
    return [NSString stringWithFormat:@"rgba(%.3f,%.3f,%.3f,%.3f)",
            rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent];
}

static NSString *SpliceKitCaption_fontDebugString(NSFont *font) {
    if (![font isKindOfClass:[NSFont class]]) return @"(nil)";
    return [NSString stringWithFormat:@"%@ %.1f",
            font.fontName ?: font.familyName ?: @"(unknown)", font.pointSize];
}

static NSUInteger SpliceKitCaption_attributedStringRunCount(NSAttributedString *attr) {
    if (![attr isKindOfClass:[NSAttributedString class]] || attr.length == 0) return 0;
    __block NSUInteger runCount = 0;
    [attr enumerateAttributesInRange:NSMakeRange(0, attr.length)
                             options:0
                          usingBlock:^(__unused NSDictionary<NSAttributedStringKey, id> *attrs,
                                       __unused NSRange range,
                                       __unused BOOL *stop) {
        runCount += 1;
    }];
    return runCount;
}

static NSString *SpliceKitCaption_attributedStringSummary(NSAttributedString *attr) {
    if (![attr isKindOfClass:[NSAttributedString class]] || attr.length == 0) return @"runs=0";

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    __block NSUInteger runIndex = 0;
    [attr enumerateAttributesInRange:NSMakeRange(0, attr.length)
                             options:0
                          usingBlock:^(NSDictionary<NSAttributedStringKey, id> *attrs,
                                       NSRange range,
                                       BOOL *stop) {
        if (runIndex >= 6) {
            [parts addObject:@"..."];
            *stop = YES;
            return;
        }
        NSString *snippet = [[attr.string substringWithRange:range]
            stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
        if (snippet.length > 18) snippet = [[snippet substringToIndex:18] stringByAppendingString:@"..."];
        NSFont *font = attrs[NSFontAttributeName];
        NSColor *color = attrs[NSForegroundColorAttributeName];
        NSNumber *strokeWidth = attrs[NSStrokeWidthAttributeName];
        NSNumber *kern = attrs[NSKernAttributeName];
        [parts addObject:[NSString stringWithFormat:@"[%lu]{%@} font=%@ color=%@ stroke=%@ kern=%@ keys=%lu",
                          (unsigned long)range.location,
                          snippet ?: @"",
                          SpliceKitCaption_fontDebugString(font),
                          SpliceKitCaption_colorDebugString(color),
                          strokeWidth ?: @"(nil)",
                          kern ?: @"(nil)",
                          (unsigned long)attrs.count]];
        runIndex += 1;
    }];

    return [NSString stringWithFormat:@"runs=%lu %@",
            (unsigned long)SpliceKitCaption_attributedStringRunCount(attr),
            [parts componentsJoinedByString:@" | "]];
}

static id SpliceKitCaption_directTextChannelForEffect(id effect) {
    if (!effect) return nil;

    id textChannel = nil;
    SEL channelSel = NSSelectorFromString(@"channelForField:");
    if ([effect respondsToSelector:channelSel]) {
        @try {
            textChannel = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, channelSel, 0);
        } @catch (__unused NSException *e) {}
    }

    Class textClass = objc_getClass("CHChannelText");
    if (textClass && [textChannel isKindOfClass:textClass]) {
        return textChannel;
    }

    SEL folderSel = NSSelectorFromString(@"channelFolder");
    if (![effect respondsToSelector:folderSel]) return nil;
    id channelFolder = ((id (*)(id, SEL))objc_msgSend)(effect, folderSel);
    if (!channelFolder) return nil;

    textChannel = SpliceKitCaption_findFirstChannelNode(channelFolder, textClass, @"Text");
    if (!textChannel) {
        textChannel = SpliceKitCaption_findFirstChannelNode(channelFolder, textClass, nil);
    }
    return textChannel;
}

static BOOL SpliceKitCaption_usesWordHighlightRuntimeStyle(SpliceKitCaptionStyle *style) {
    return (style &&
            style.wordByWordHighlight &&
            [style.highlightColor isKindOfClass:[NSColor class]]);
}

static NSMutableDictionary<NSAttributedStringKey, id> *SpliceKitCaption_generatorTextAttributes(SpliceKitCaptionStyle *style,
                                                                                                 NSColor *fillColor);

static NSAttributedString *SpliceKitCaption_makeGeneratorAttributedString(NSString *text,
                                                                         SpliceKitCaptionStyle *style) {
    NSString *safeText = text ?: @"";
    NSDictionary *attrs = SpliceKitCaption_generatorTextAttributes(style, style.textColor ?: [NSColor whiteColor]);
    return [[NSAttributedString alloc] initWithString:safeText attributes:attrs];
}

static NSMutableDictionary<NSAttributedStringKey, id> *SpliceKitCaption_generatorTextAttributes(SpliceKitCaptionStyle *style,
                                                                                                 NSColor *fillColor) {
    NSString *fontName = style.font ?: @"Helvetica-Bold";
    CGFloat fontSize = style.fontSize > 0 ? style.fontSize : 32.0;
    NSFont *font = [NSFont fontWithName:fontName size:fontSize];
    if (!font) font = [NSFont boldSystemFontOfSize:fontSize];

    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByWordWrapping;

    NSMutableDictionary<NSAttributedStringKey, id> *attrs = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: fillColor ?: [NSColor whiteColor],
        NSParagraphStyleAttributeName: paragraph,
        NSLigatureAttributeName: @0,
    } mutableCopy];

    if (SpliceKitCaption_usesWordHighlightRuntimeStyle(style)) {
        // Match the older word-progress generator more closely so runtime titles
        // keep the tighter, heavier-looking tracking the user expects.
        attrs[NSKernAttributeName] = @(-3.2);
    }

    if (style.outlineColor && style.outlineWidth > 0) {
        attrs[NSStrokeColorAttributeName] = style.outlineColor;
        // Negative width renders fill + stroke, which is what the preview and FCPXML path use.
        attrs[NSStrokeWidthAttributeName] = @(-style.outlineWidth);
    }

    if (style.shadowColor && style.shadowBlurRadius > 0) {
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = style.shadowColor;
        if (SpliceKitCaption_usesWordHighlightRuntimeStyle(style)) {
            shadow.shadowBlurRadius = 2.43;
            shadow.shadowOffset = NSMakeSize(3.54, -3.54);
        } else {
            shadow.shadowBlurRadius = style.shadowBlurRadius;
            shadow.shadowOffset = NSMakeSize(style.shadowOffsetX, -style.shadowOffsetY);
        }
        attrs[NSShadowAttributeName] = shadow;
    }

    return attrs;
}

static NSAttributedString *SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(NSArray<NSString *> *displayWords,
                                                                                              NSUInteger activeWordIndex,
                                                                                              SpliceKitCaptionStyle *style) {
    if (![displayWords isKindOfClass:[NSArray class]] || displayWords.count == 0) {
        return SpliceKitCaption_makeGeneratorAttributedString(@"", style);
    }

    NSColor *baseColor = style.textColor ?: [NSColor whiteColor];
    NSColor *highlightColor = style.highlightColor ?: [NSColor yellowColor];

    NSDictionary *baseAttrs = SpliceKitCaption_generatorTextAttributes(style, baseColor);
    NSDictionary *highlightAttrs = SpliceKitCaption_generatorTextAttributes(style, highlightColor);

    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] init];
    for (NSUInteger i = 0; i < displayWords.count; i++) {
        NSString *wordText = [displayWords[i] isKindOfClass:[NSString class]] ? displayWords[i] : @"";
        if (i > 0) {
            [result appendAttributedString:[[NSAttributedString alloc] initWithString:@" " attributes:baseAttrs]];
        }
        NSDictionary *attrs = (i == activeWordIndex) ? highlightAttrs : baseAttrs;
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:wordText attributes:attrs]];
    }
    return result;
}

static NSAttributedString *SpliceKitCaption_makeHighlightedGeneratorAttributedString(SpliceKitCaptionSegment *seg,
                                                                                    NSUInteger activeWordIndex,
                                                                                    SpliceKitCaptionStyle *style) {
    if (!seg || seg.words.count == 0) {
        return SpliceKitCaption_makeGeneratorAttributedString(seg.text ?: @"", style);
    }
    NSMutableArray<NSString *> *displayWords = [NSMutableArray arrayWithCapacity:seg.words.count];
    for (SpliceKitTranscriptWord *word in seg.words) {
        NSString *wordText = word.text ?: @"";
        if (style.allCaps) wordText = [wordText uppercaseString];
        [displayWords addObject:wordText];
    }
    return SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(displayWords,
                                                                              activeWordIndex,
                                                                              style);
}

static NSAttributedString *SpliceKitCaption_effectFieldAttributedTextTemplate(id effect) {
    if (!effect) return nil;

    SEL getTextSel = NSSelectorFromString(@"textForField:");
    if (![effect respondsToSelector:getTextSel]) return nil;

    @try {
        id readBack = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, 0);
        if ([readBack isKindOfClass:[NSAttributedString class]] &&
            [(NSAttributedString *)readBack length] > 0) {
            return readBack;
        }
    } @catch (__unused NSException *e) {}

    return nil;
}

static NSAttributedString *SpliceKitCaption_channelAttributedTextTemplate(id textChannel) {
    if (!textChannel) return nil;

    SEL attrSel = NSSelectorFromString(@"attributedString");
    if ([textChannel respondsToSelector:attrSel]) {
        @try {
            id attr = ((id (*)(id, SEL))objc_msgSend)(textChannel, attrSel);
            if ([attr isKindOfClass:[NSAttributedString class]] &&
                [(NSAttributedString *)attr length] > 0) {
                return attr;
            }
        } @catch (__unused NSException *e) {}
    }

    return nil;
}

static NSAttributedString *SpliceKitCaption_mergeAttributedTextWithTemplate(NSAttributedString *desired,
                                                                            NSAttributedString *template) {
    if (![desired isKindOfClass:[NSAttributedString class]] || desired.length == 0) return desired;
    if (![template isKindOfClass:[NSAttributedString class]] || template.length == 0) return desired;

    NSDictionary<NSAttributedStringKey, id> *templateAttrs =
        [template attributesAtIndex:0 effectiveRange:NULL];
    if (templateAttrs.count == 0) return desired;

    NSMutableAttributedString *merged = [[NSMutableAttributedString alloc] initWithString:desired.string];
    [desired enumerateAttributesInRange:NSMakeRange(0, desired.length)
                                options:0
                             usingBlock:^(NSDictionary<NSAttributedStringKey, id> *attrs,
                                          NSRange range,
                                          __unused BOOL *stop) {
        NSMutableDictionary<NSAttributedStringKey, id> *runAttrs = [templateAttrs mutableCopy];
        if (attrs.count > 0) {
            [runAttrs addEntriesFromDictionary:attrs];
        }
        [merged setAttributes:runAttrs range:range];
    }];
    return merged;
}

static void SpliceKitCaption_pumpMainRunLoopFor(NSTimeInterval duration) {
    if (!isfinite(duration) || duration <= 0) return;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:duration];
    while ([deadline timeIntervalSinceNow] > 0) {
        NSDate *next = [NSDate dateWithTimeIntervalSinceNow:MIN(0.05, [deadline timeIntervalSinceNow])];
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:next];
    }
}

static BOOL SpliceKitCaption_setGeneratorAttributedTextWithOptions(id generator,
                                                                   NSAttributedString *attr,
                                                                   BOOL saveDirty,
                                                                   BOOL allowChannelFallback,
                                                                   BOOL notifyChange) {
    if (!attr) return NO;
    SEL effectSel = NSSelectorFromString(@"effect");
    if (![generator respondsToSelector:effectSel]) return NO;
    id effect = ((id (*)(id, SEL))objc_msgSend)(generator, effectSel);
    if (!effect) return NO;

    SEL setTextSel = NSSelectorFromString(@"setText:forField:");
    SEL getTextSel = NSSelectorFromString(@"textForField:");
    SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
    SEL normalizeSel = NSSelectorFromString(@"_newAttributedString:forField:");
    SEL wantsXMLSel = NSSelectorFromString(@"wantsXMLStyledText");
    SEL syncXMLSel = NSSelectorFromString(@"syncChannelStateForXMLExport");

    BOOL wantsXMLStyledText = NO;
    if ([effect respondsToSelector:wantsXMLSel]) {
        @try {
            wantsXMLStyledText = ((BOOL (*)(id, SEL))objc_msgSend)(effect, wantsXMLSel);
        } @catch (__unused NSException *e) {}
    }

    NSAttributedString *templateAttr = SpliceKitCaption_effectFieldAttributedTextTemplate(effect);
    if (templateAttr && SpliceKitCaption_attributedStringRunCount(templateAttr) > 0) {
        SpliceKit_log(@"[Captions][RuntimeTitle] Live effect template summary: %@",
                      SpliceKitCaption_attributedStringSummary(templateAttr));
    }
    NSAttributedString *mergedAttr = SpliceKitCaption_mergeAttributedTextWithTemplate(attr, templateAttr);

    if ([effect respondsToSelector:setTextSel]) {
        @try {
            NSAttributedString *attrToApply = mergedAttr ?: attr;
            NSUInteger inputRunCount = SpliceKitCaption_attributedStringRunCount(attrToApply);
            if (inputRunCount > 1) {
                SpliceKit_log(@"[Captions][RuntimeTitle] Applying attributed text summary: %@",
                              SpliceKitCaption_attributedStringSummary(attrToApply));
            }
            if ([effect respondsToSelector:normalizeSel]) {
                @try {
                    NSMutableAttributedString *mutableInput = [attrToApply mutableCopy];
                    id normalized = ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, normalizeSel, mutableInput, 0);
                    if ([normalized isKindOfClass:[NSAttributedString class]] &&
                        [(NSAttributedString *)normalized length] > 0) {
                        attrToApply = normalized;
                        SpliceKit_log(@"[Captions][RuntimeTitle] _newAttributedString:forField: normalized attributed text=\"%@\"",
                                      SpliceKitCaption_previewText(attrToApply.string, 80));
                        NSUInteger normalizedRunCount = SpliceKitCaption_attributedStringRunCount(attrToApply);
                        if (normalizedRunCount > 1) {
                            SpliceKit_log(@"[Captions][RuntimeTitle] Normalized attributed text summary: %@",
                                          SpliceKitCaption_attributedStringSummary(attrToApply));
                        }
                    }
                } @catch (NSException *e) {
                    SpliceKit_log(@"[Captions][RuntimeTitle] _newAttributedString:forField: failed on %@: %@",
                                  SpliceKitCaption_describeObject(effect), e.reason);
                }
            }

            ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, attrToApply, 0);

            NSString *readBackText = nil;
            if ([effect respondsToSelector:getTextSel]) {
                id readBack = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, 0);
                if ([readBack isKindOfClass:[NSAttributedString class]]) {
                    readBackText = [(NSAttributedString *)readBack string];
                    NSUInteger readBackRunCount = SpliceKitCaption_attributedStringRunCount(readBack);
                    if (readBackRunCount > 1) {
                        SpliceKit_log(@"[Captions][RuntimeTitle] Read-back attributed text summary: %@",
                                      SpliceKitCaption_attributedStringSummary(readBack));
                    }
                } else if ([readBack isKindOfClass:[NSString class]]) {
                    readBackText = readBack;
                } else {
                    readBackText = [readBack description];
                }
            }
            BOOL textApplied = (readBackText.length > 0 &&
                                [readBackText isEqualToString:attrToApply.string]);
            // Automatic repair must return to its outer restore scheduler if
            // Motion is not ready. Pumping here admits skimming/inspector
            // updates and other restore timers while text is being replaced.
            if (!textApplied && notifyChange &&
                [effect respondsToSelector:NSSelectorFromString(@"setTextString:forField:")]) {
                // Newly pasted Motion titles can report a valid effect and
                // accept setText:forField:, while their text channel is still
                // lazy and remains the built-in "Title" placeholder. Prime
                // that channel with the plain string, then retry the styled
                // value so the first title(s) are not lost to paste settling.
                @try {
                    SEL setStringSel = NSSelectorFromString(@"setTextString:forField:");
                    for (NSUInteger attempt = 0; attempt < 8 && !textApplied; attempt++) {
                        // The first pasted Motion titles may finish wiring their
                        // channel asynchronously. Pump the main run loop
                        // between bounded retries so a lazy field cannot leave
                        // the default placeholder while later titles succeed.
                        if (attempt > 0) SpliceKitCaption_pumpMainRunLoopFor(0.15);
                        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setStringSel, attrToApply.string ?: @"", 0);
                        id primedReadBack = [effect respondsToSelector:getTextSel]
                            ? ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, 0) : nil;
                        NSString *primedText = [primedReadBack isKindOfClass:[NSAttributedString class]]
                            ? [(NSAttributedString *)primedReadBack string]
                            : ([primedReadBack isKindOfClass:[NSString class]] ? primedReadBack : nil);
                        textApplied = (primedText.length > 0 &&
                                       [primedText isEqualToString:attrToApply.string]);
                        if (textApplied) {
                            // The priming call establishes the channel; reapply
                            // the attributed value to retain highlight/font runs.
                            ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, attrToApply, 0);
                            id styledReadBack = [effect respondsToSelector:getTextSel]
                                ? ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, 0) : nil;
                            NSString *styledText = [styledReadBack isKindOfClass:[NSAttributedString class]]
                                ? [(NSAttributedString *)styledReadBack string]
                                : ([styledReadBack isKindOfClass:[NSString class]] ? styledReadBack : nil);
                            // Require the final styled read-back to match. A
                            // successful plain-string prime alone is not enough:
                            // the attributed setter can still silently restore
                            // the template placeholder or an empty value.
                            textApplied = (styledText.length > 0 &&
                                           [styledText isEqualToString:attrToApply.string]);
                        }
                    }
                } @catch (NSException *e) {
                    SpliceKit_log(@"[Captions][RuntimeTitle] setTextString:forField: priming failed on %@: %@",
                                  SpliceKitCaption_describeObject(effect), e.reason);
                }
            }
            SpliceKit_log(@"[Captions][RuntimeTitle] FFMotionEffect setText:forField: text=\"%@\" readBack=\"%@\" applied=%@",
                          SpliceKitCaption_previewText(attrToApply.string, 80),
                          SpliceKitCaption_previewText(readBackText, 80),
                          textApplied ? @"YES" : @"NO");

            if (!textApplied) {
                SpliceKit_log(@"[Captions][RuntimeTitle] Effect text read-back did not match expected text; trying channel fallback");
            } else {
                if (wantsXMLStyledText && [effect respondsToSelector:syncXMLSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(effect, syncXMLSel);
                    SpliceKit_log(@"[Captions][RuntimeTitle] syncChannelStateForXMLExport completed after attributed text update");
                }

                if (saveDirty && [effect respondsToSelector:saveSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
                    SpliceKit_log(@"[Captions][RuntimeTitle] saveDirtyTextToEffectValues completed after attributed text update");
                }
                if (notifyChange) {
                    SpliceKitCaption_notifyEffectChannelChanged(effect, nil, NO);
                    SpliceKitCaption_scheduleEffectTextRefreshPulses(effect, NO);
                }
                return YES;
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions][RuntimeTitle] setText:forField: failed on %@: %@",
                          SpliceKitCaption_describeObject(effect), e.reason);
        }
    }

    id textChannel = allowChannelFallback ? SpliceKitCaption_directTextChannelForEffect(effect) : nil;
    SEL setAttrSel = NSSelectorFromString(@"setAttributedString:");
    SEL strSel = NSSelectorFromString(@"string");
    if (textChannel && [textChannel respondsToSelector:setAttrSel]) {
        @try {
            NSAttributedString *channelTemplateAttr = SpliceKitCaption_channelAttributedTextTemplate(textChannel);
            NSAttributedString *channelAttr = SpliceKitCaption_mergeAttributedTextWithTemplate(
                mergedAttr ?: attr, channelTemplateAttr);
            NSUInteger inputRunCount = SpliceKitCaption_attributedStringRunCount(channelAttr);
            if (inputRunCount > 1) {
                SpliceKit_log(@"[Captions][RuntimeTitle] Applying CHChannelText attributed summary: %@",
                              SpliceKitCaption_attributedStringSummary(channelAttr));
            }
            ((void (*)(id, SEL, id))objc_msgSend)(textChannel, setAttrSel, channelAttr);

            id readBack = nil;
            BOOL channelTextApplied = NO;
            if ([textChannel respondsToSelector:strSel]) {
                readBack = ((id (*)(id, SEL))objc_msgSend)(textChannel, strSel);
                NSString *readBackString = [readBack isKindOfClass:[NSAttributedString class]]
                    ? [(NSAttributedString *)readBack string]
                    : ([readBack isKindOfClass:[NSString class]] ? readBack : nil);
                channelTextApplied = (readBackString.length > 0 &&
                                       [readBackString isEqualToString:channelAttr.string]);
            }
            SpliceKit_log(@"[Captions][RuntimeTitle] CHChannelText %@ setAttributedString text=\"%@\" readBack=\"%@\"",
                          SpliceKitCaption_describeObject(textChannel),
                          SpliceKitCaption_previewText(channelAttr.string, 80),
                          SpliceKitCaption_previewText([readBack description], 80));

            if (!channelTextApplied) {
                SpliceKit_log(@"[Captions][RuntimeTitle] CHChannelText read-back did not match expected text");
                return NO;
            }

            if (wantsXMLStyledText && [effect respondsToSelector:syncXMLSel]) {
                ((void (*)(id, SEL))objc_msgSend)(effect, syncXMLSel);
                SpliceKit_log(@"[Captions][RuntimeTitle] syncChannelStateForXMLExport completed after CHChannelText update");
            }

            if (saveDirty && [effect respondsToSelector:saveSel]) {
                ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
                SpliceKit_log(@"[Captions][RuntimeTitle] saveDirtyTextToEffectValues completed after CHChannelText update");
            }
            if ([effect respondsToSelector:getTextSel]) {
                id effectReadBack = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, 0);
                if ([effectReadBack isKindOfClass:[NSAttributedString class]]) {
                    SpliceKit_log(@"[Captions][RuntimeTitle] Effect read-back after CHChannelText update: %@",
                                  SpliceKitCaption_attributedStringSummary(effectReadBack));
                } else if (effectReadBack) {
                    SpliceKit_log(@"[Captions][RuntimeTitle] Effect read-back after CHChannelText update: %@",
                                  SpliceKitCaption_previewText([effectReadBack description], 120));
                }
            }
            if (notifyChange) {
                SpliceKitCaption_notifyEffectChannelChanged(effect, textChannel, NO);
                SpliceKitCaption_scheduleEffectTextRefreshPulses(effect, NO);
            }
            return YES;
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions][RuntimeTitle] CHChannelText setAttributedString failed on %@: %@",
                          SpliceKitCaption_describeObject(textChannel), e.reason);
        }
    }

    return NO;
}

static BOOL SpliceKitCaption_setGeneratorAttributedText(id generator,
                                                        NSAttributedString *attr) {
    return SpliceKitCaption_setGeneratorAttributedTextWithOptions(generator, attr, YES, YES, YES);
}

static BOOL SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(id generator,
                                                                          NSAttributedString *attr) {
    // Window activation can schedule repair long after launch. Never invalidate
    // a healthy Motion text field just because a restore timer fired: the text
    // inspector may still hold its style-preview state while the user skims.
    SEL effectSel = NSSelectorFromString(@"effect");
    if (![generator respondsToSelector:effectSel] || !attr.length) return NO;
    id effect = ((id (*)(id, SEL))objc_msgSend)(generator, effectSel);
    NSAttributedString *current = SpliceKitCaption_effectFieldAttributedTextTemplate(effect);
    if ([current.string isEqualToString:attr.string]) {
        // Compare the requested attributes per run, ignoring Motion's private
        // metadata. Text equality alone would miss lost fonts or highlights.
        __block BOOL matches = YES;
        [attr enumerateAttributesInRange:NSMakeRange(0, attr.length)
                                options:0
                             usingBlock:^(NSDictionary *desired, NSRange range, BOOL *stop) {
            [current enumerateAttributesInRange:range options:0
                                    usingBlock:^(NSDictionary *actual, NSRange currentRange, BOOL *innerStop) {
                (void)currentRange;
                for (id key in desired) {
                    if (![desired[key] isEqual:actual[key]]) {
                        matches = NO;
                        *innerStop = YES;
                        *stop = YES;
                        break;
                    }
                }
            }];
        }];
        if (matches) return YES;
    }

    // Relaunch repair must commit the effect-level text field state or the viewer
    // can continue rendering the template placeholder even when read-back looks correct.
    // Keep the low-level channel fallback and inspector refresh notifications disabled here
    // to avoid crashing TextFramework style-preview rendering while FCP is still restoring.
    return SpliceKitCaption_setGeneratorAttributedTextWithOptions(generator, attr, YES, NO, NO);
}

static void SpliceKitCaption_notifyEffectChannelChanged(id effect,
                                                        id channel,
                                                        BOOL rebuildAllTextFromCurrentStringState) {
    if (!effect) return;

    SEL changedSel = NSSelectorFromString(@"channelParameterChanged:");
    SEL rebuildSel = NSSelectorFromString(@"_rebuildAllTextFromCurrentStringChannelState");
    SEL channelsChangedSel = NSSelectorFromString(@"_channelsChanged");
    SEL userInfoSel = NSSelectorFromString(@"userInfo");

    @try {
        if (channel && [effect respondsToSelector:changedSel] && [channel respondsToSelector:userInfoSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(effect, changedSel, channel);
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions][RuntimeTitle] channelParameterChanged failed on %@: %@",
                      SpliceKitCaption_describeObject(effect), e.reason);
    }

    @try {
        if (rebuildAllTextFromCurrentStringState && [effect respondsToSelector:rebuildSel]) {
            ((void (*)(id, SEL))objc_msgSend)(effect, rebuildSel);
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions][RuntimeTitle] _rebuildAllTextFromCurrentStringChannelState failed on %@: %@",
                      SpliceKitCaption_describeObject(effect), e.reason);
    }

    @try {
        if ([effect respondsToSelector:channelsChangedSel]) {
            ((void (*)(id, SEL))objc_msgSend)(effect, channelsChangedSel);
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions][RuntimeTitle] _channelsChanged failed on %@: %@",
                      SpliceKitCaption_describeObject(effect), e.reason);
    }
}

static void SpliceKitCaption_scheduleEffectTextRefreshPulses(id effect,
                                                             BOOL rebuildAllTextFromCurrentStringState) {
    if (!effect) return;
    NSArray<NSNumber *> *delays = @[ @0.2, @0.75, @1.5 ];
    for (NSNumber *delay in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SpliceKitCaption_notifyEffectChannelChanged(effect, nil, rebuildAllTextFromCurrentStringState);
        });
    }
}

static BOOL SpliceKitCaption_setGeneratorChannelText(id generator,
                                                     NSString *text,
                                                     SpliceKitCaptionStyle *style) {
    NSAttributedString *attr = SpliceKitCaption_makeGeneratorAttributedString(text, style);
    return SpliceKitCaption_setGeneratorAttributedText(generator, attr);
}

static BOOL SpliceKitCaption_setGeneratorTextFields(id generator,
                                                    NSArray<NSString *> *fields,
                                                    BOOL notifyChange) {
    SpliceKit_log(@"[Captions][RuntimeTitle] Configuring generator text fields: generator=%@ fields=%@",
                  SpliceKitCaption_describeObject(generator), fields ?: @[]);
    if (!generator) {
        SpliceKit_log(@"[Captions] runtime title text setup skipped: generator missing");
        return NO;
    }
    SEL effectSel = NSSelectorFromString(@"effect");
    if (![generator respondsToSelector:effectSel]) {
        SpliceKit_log(@"[Captions] runtime title generator has no effect selector");
        return NO;
    }
    id effect = ((id (*)(id, SEL))objc_msgSend)(generator, effectSel);
    if (!effect) {
        SpliceKit_log(@"[Captions] runtime title generator effect is nil");
        return NO;
    }
    SpliceKit_log(@"[Captions][RuntimeTitle] effect=%@", SpliceKitCaption_describeObject(effect));

    SEL countSel = NSSelectorFromString(@"textFieldCount");
    SEL setTextSel = NSSelectorFromString(@"setTextString:forField:");
    SEL getTextSel = NSSelectorFromString(@"stringForField:");
    if (![effect respondsToSelector:countSel] || ![effect respondsToSelector:setTextSel]) {
        SpliceKit_log(@"[Captions] runtime title effect text selectors missing on %@",
                      NSStringFromClass([effect class]));
        return NO;
    }

    NSUInteger fieldCount = ((NSUInteger (*)(id, SEL))objc_msgSend)(effect, countSel);
    SpliceKit_log(@"[Captions][RuntimeTitle] textFieldCount=%lu stringForField=%@ saveDirtyTextToEffectValues=%@",
                  (unsigned long)fieldCount,
                  [effect respondsToSelector:getTextSel] ? @"YES" : @"NO",
                  [effect respondsToSelector:NSSelectorFromString(@"saveDirtyTextToEffectValues")] ? @"YES" : @"NO");
    if (fieldCount == 0) {
        SpliceKit_log(@"[Captions] runtime title effect reports zero text fields during generator creation; deferring CHChannelText update until post-paste");
        return NO;
    }

    NSUInteger applied = 0;
    for (NSUInteger i = 0; i < fieldCount; i++) {
        NSString *value = (i < fields.count) ? fields[i] : @"";
        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, value ?: @"", i);
        if ([effect respondsToSelector:getTextSel]) {
            id readBack = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, i);
            SpliceKit_log(@"[Captions][RuntimeTitle] field[%lu] set=\"%@\" readBack=\"%@\"",
                          (unsigned long)i,
                          SpliceKitCaption_previewText(value, 80),
                          SpliceKitCaption_previewText([readBack description], 80));
        } else {
            SpliceKit_log(@"[Captions][RuntimeTitle] field[%lu] set=\"%@\"",
                          (unsigned long)i,
                          SpliceKitCaption_previewText(value, 80));
        }
        applied++;
    }

    SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
    if ([effect respondsToSelector:saveSel]) {
        ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
        SpliceKit_log(@"[Captions][RuntimeTitle] saveDirtyTextToEffectValues completed");
    }

    if (notifyChange) {
        // Do not resolve CHChannel wrappers here. During relaunch the effect can
        // expose text fields before ProChannel has wired the OZChannel wrappers.
        SpliceKitCaption_notifyEffectChannelChanged(effect, nil, YES);
        SpliceKitCaption_scheduleEffectTextRefreshPulses(effect, YES);
    }

    return (applied > 0);
}

static id SpliceKitCaption_newRuntimeCaptionGenerator(NSString *text,
                                                      SpliceKitCaptionStyle *style,
                                                      int fdNum,
                                                      int fdDen,
                                                      long long durationFrames) {
    Class genClass = objc_getClass("FFAnchoredGeneratorComponent");
    if (!genClass) {
        SpliceKit_log(@"[Captions][RuntimeTitle] FFAnchoredGeneratorComponent class missing");
        return nil;
    }

    SEL createSel = NSSelectorFromString(@"newGeneratorForEffectIDContainingSubstring:duration:sampleDuration:");
    if (![genClass respondsToSelector:createSel]) {
        SpliceKit_log(@"[Captions][RuntimeTitle] Generator create selector missing on %@",
                      NSStringFromClass(genClass));
        return nil;
    }

    SpliceKitCaption_CMTime sampleDuration = SpliceKitCaption_makeFrameAlignedCMTime(1, fdNum, fdDen);
    SpliceKitCaption_CMTime duration = SpliceKitCaption_makeFrameAlignedCMTime(MAX(durationFrames, 1), fdNum, fdDen);
    SpliceKit_log(@"[Captions][RuntimeTitle] Requesting generator template=\"%@\" text=\"%@\" durationFrames=%lld duration=%@ sample=%@",
                  kSpliceKitRuntimeCaptionTemplateMatch,
                  SpliceKitCaption_previewText(text, 100),
                  durationFrames,
                  SpliceKitCaption_formatCMTime(duration),
                  SpliceKitCaption_formatCMTime(sampleDuration));
    id generator = nil;
    @try {
        generator = ((id (*)(id, SEL, id, SpliceKitCaption_CMTime, SpliceKitCaption_CMTime))objc_msgSend)(
            genClass, createSel, kSpliceKitRuntimeCaptionTemplateMatch, duration, sampleDuration);
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions][RuntimeTitle] Generator creation threw: %@\n%@",
                      e.reason, [[e callStackSymbols] componentsJoinedByString:@"\n"]);
        return nil;
    }
    SpliceKit_log(@"[Captions][RuntimeTitle] Generator result=%@", SpliceKitCaption_describeObject(generator));
    if (!generator) return nil;

    NSArray<NSString *> *fields = @[text ?: @""];
    BOOL shouldSkipInitialTextSetup = (style.wordByWordHighlight && style.highlightColor != nil);
    if (shouldSkipInitialTextSetup) {
        SpliceKit_log(@"[Captions][RuntimeTitle] Skipping initial plain text setup for word-highlight generator=%@",
                      SpliceKitCaption_describeObject(generator));
    } else if (!SpliceKitCaption_setGeneratorTextFields(generator, fields, YES)) {
        SpliceKit_log(@"[Captions] Continuing with runtime title generator despite text setup failure");
    }
    return generator;
}

// During cold relaunch FCP may expose a title object before Motion has wired
// its text fields. Calling the attributed setter in that state blocks while
// repeatedly probing an empty channel set. Leave the title for the existing
// bounded restore retry instead.
static BOOL SpliceKitCaption_generatorTextFieldsLoaded(id titleObject) {
    if (!titleObject) return NO;
    @try {
        id effect = [titleObject respondsToSelector:NSSelectorFromString(@"effect")]
            ? ((id (*)(id, SEL))objc_msgSend)(titleObject, NSSelectorFromString(@"effect")) : nil;
        SEL countSel = NSSelectorFromString(@"textFieldCount");
        if (!effect || ![effect respondsToSelector:countSel]) return YES;
        return ((NSUInteger (*)(id, SEL))objc_msgSend)(effect, countSel) > 0;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// Only request/check loading here. Motion completes title setup through deferred
// main-thread work, so waiting or pumping a nested run loop inside this call can
// prevent that completion from running. The generation worker polls between
// separate main-thread calls instead. Never restart an existing Motion document:
// doing so invalidates the cached parameter channels used by XML export.
static BOOL SpliceKitCaption_prepareGeneratedTextFields(NSArray *titleInfos, id sequence) {
    if (SpliceKitCaption_currentSequence() != sequence) return NO;
    BOOL ready = YES;
    for (NSDictionary *info in titleInfos) {
        id title = info[@"title"];
        if (SpliceKitCaption_generatorTextFieldsLoaded(title)) continue;
        ready = NO;
        id effect = [title respondsToSelector:NSSelectorFromString(@"effect")]
            ? ((id (*)(id, SEL))objc_msgSend)(title, NSSelectorFromString(@"effect")) : nil;
        SEL priority = NSSelectorFromString(@"increaseBackgroundLoadPriority");
        if ([effect respondsToSelector:priority]) ((void (*)(id, SEL))objc_msgSend)(effect, priority);
    }
    return ready;
}

static BOOL SpliceKitCaption_setRuntimeGeneratorDuration(id generator,
                                                         long long durationFrames,
                                                         int fdNum,
                                                         int fdDen) {
    if (!generator) return NO;
    SEL setDurationSel = NSSelectorFromString(@"setDuration:");
    if (![generator respondsToSelector:setDurationSel]) return NO;
    SpliceKitCaption_CMTime duration =
        SpliceKitCaption_makeFrameAlignedCMTime(MAX(durationFrames, 1), fdNum, fdDen);
    @try {
        ((void (*)(id, SEL, SpliceKitCaption_CMTime))objc_msgSend)(
            generator, setDurationSel, duration);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static id SpliceKitCaption_primaryObjectForSequence(id sequence) {
    if (!sequence) return nil;
    SEL primarySel = NSSelectorFromString(@"primaryObject");
    if (![sequence respondsToSelector:primarySel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel);
}

static NSUInteger SpliceKitCaption_removeExistingCaptionStorylines(id sequence, NSString *storylineName) {
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return 0;

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return 0;

    NSUInteger removed = 0;
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL removeAnchoredItemsSel = NSSelectorFromString(@"removeAnchoredItemsObject:");
    SEL removeAnchoredSel = NSSelectorFromString(@"removeAnchoredObject:");

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = anchoredRaw;
        }
        if (anchored.count == 0) continue;

        for (id anchoredObject in anchored) {
            NSString *className = NSStringFromClass([anchoredObject class]) ?: @"";
            if (![className containsString:@"Collection"]) continue;

            NSString *displayName = nil;
            @try {
                if ([anchoredObject respondsToSelector:displayNameSel]) {
                    id name = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, displayNameSel);
                    if ([name isKindOfClass:[NSString class]]) displayName = name;
                }
            } @catch (NSException *e) {}

            if (storylineName.length > 0 && ![displayName isEqualToString:storylineName]) continue;

            if ([item respondsToSelector:removeAnchoredItemsSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(item, removeAnchoredItemsSel, anchoredObject);
                removed++;
            } else if ([item respondsToSelector:removeAnchoredSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(item, removeAnchoredSel, anchoredObject);
                removed++;
            }
        }
    }

    return removed;
}

static BOOL SpliceKitCaption_isGeneratorTitleObject(id obj);

static BOOL SpliceKitCaption_storylineNameMatches(NSString *displayName) {
    if (displayName.length == 0) return NO;
    return [displayName isEqualToString:kSpliceKitCaptionStorylineName] ||
           [displayName isEqualToString:SpliceKitLegacyCaptionStorylineName()];
}

static BOOL SpliceKitCaption_effectiveRangeForObject(id primary,
                                                     id object,
                                                     double *startOut,
                                                     double *endOut) {
    if (startOut) *startOut = 0.0;
    if (endOut) *endOut = 0.0;
    if (!primary || !object) return NO;

    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primary respondsToSelector:rangeSel]) return NO;

    @try {
        SpliceKitCaption_CMTimeRange range =
            ((SpliceKitCaption_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primary, rangeSel, object);
        if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;
        double start = (double)range.start.value / (double)range.start.timescale;
        double duration = (double)range.duration.value / (double)range.duration.timescale;
        if (startOut) *startOut = start;
        if (endOut) *endOut = start + duration;
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static NSArray *SpliceKitCaption_collectTitlesForPersistedStorylines(id sequence) {
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return @[];

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return @[];

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL containedSel = NSSelectorFromString(@"containedItems");
    NSMutableSet *seenTitles = [NSMutableSet set];
    NSMutableArray *titles = [NSMutableArray array];

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = anchoredRaw;
        }
        if (anchored.count == 0) continue;

        for (id anchoredObject in anchored) {
            NSString *displayName = nil;
            @try {
                if ([anchoredObject respondsToSelector:displayNameSel]) {
                    id name = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, displayNameSel);
                    if ([name isKindOfClass:[NSString class]]) displayName = name;
                }
            } @catch (NSException *e) {}
            if (!SpliceKitCaption_storylineNameMatches(displayName)) continue;

            if ([anchoredObject respondsToSelector:containedSel]) {
                NSArray *contained = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, containedSel);
                if (![contained isKindOfClass:[NSArray class]]) continue;
                for (id sub in contained) {
                    if (SpliceKitCaption_isGeneratorTitleObject(sub) &&
                        ![seenTitles containsObject:sub]) {
                        [seenTitles addObject:sub];
                        [titles addObject:sub];
                    }
                }
            } else if (SpliceKitCaption_isGeneratorTitleObject(anchoredObject) &&
                       ![seenTitles containsObject:anchoredObject]) {
                [seenTitles addObject:anchoredObject];
                [titles addObject:anchoredObject];
            }
        }
    }

    if (titles.count > 1) {
        [titles sortUsingComparator:^NSComparisonResult(id a, id b) {
            double aStart = 0.0, aEnd = 0.0, bStart = 0.0, bEnd = 0.0;
            BOOL hasARange = SpliceKitCaption_effectiveRangeForObject(primary, a, &aStart, &aEnd);
            BOOL hasBRange = SpliceKitCaption_effectiveRangeForObject(primary, b, &bStart, &bEnd);
            if (hasARange && hasBRange) {
                if (aStart < bStart) return NSOrderedAscending;
                if (aStart > bStart) return NSOrderedDescending;
                if (aEnd < bEnd) return NSOrderedAscending;
                if (aEnd > bEnd) return NSOrderedDescending;
            } else if (hasARange) {
                return NSOrderedAscending;
            } else if (hasBRange) {
                return NSOrderedDescending;
            }
            uintptr_t aPtr = (uintptr_t)(__bridge void *)a;
            uintptr_t bPtr = (uintptr_t)(__bridge void *)b;
            if (aPtr < bPtr) return NSOrderedAscending;
            if (aPtr > bPtr) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }

    return titles;
}

#pragma mark - Caption Insert Robustness Helpers

// Pointer-identity containment (FFAnchoredCollection may override isEqual:,
// so NSSet membership is not reliable for distinguishing storylines).
static BOOL SpliceKitCaption_arrayContainsPointer(NSArray *array, id object) {
    if (!object) return NO;
    void *objPtr = (__bridge void *)object;
    for (id candidate in array) {
        if ((__bridge void *)candidate == objPtr) return YES;
    }
    return NO;
}

// Resolve quantized title collisions without moving the requested timeline
// boundary.  A later entry may shorten the immediately preceding title; two
// entries quantized to the same frame have one owner and the duplicate is
// explicitly skipped.  The result is intentionally pure so the frame policy
// can be exercised without an FCP object graph.
static NSDictionary *SpliceKitCaption_frameCollisionDecision(long long startFrames,
                                                             long long previousStartFrames,
                                                             long long cursorFrames) {
    if (startFrames >= cursorFrames) return @{@"status": @"noCollision"};
    if (startFrames <= previousStartFrames) {
        return @{@"status": @"skipDuplicateFrame",
                 @"startFrames": @(startFrames)};
    }
    return @{@"status": @"shortenPrevious",
             @"previousEndFrames": @(startFrames),
             @"startFrames": @(startFrames)};
}

// Build the exact native storyline plan before constructing any FCP objects.
// Same-frame states are coalesced without changing their start; differing
// text becomes one plain full-text state so no caption content is dropped.
static NSArray<NSDictionary *> *SpliceKitCaption_planRuntimeEntries(
    NSArray<NSDictionary *> *rawEntries, int fdN, int fdD, NSString **errorOut) {
    if (errorOut) *errorOut = nil;
    NSMutableArray *planned = [NSMutableArray array];
    double frameDuration = (double)MAX(fdN, 1) / (double)MAX(fdD, 1);
    for (NSUInteger sourceIndex = 0; sourceIndex < rawEntries.count; sourceIndex++) {
        NSDictionary *raw = rawEntries[sourceIndex];
        NSString *text = [raw[@"text"] isKindOfClass:[NSString class]] ? raw[@"text"] : @"";
        if (text.length == 0) continue;
        double start = [raw[@"startTime"] doubleValue];
        double end = [raw[@"endTime"] doubleValue];
        double duration = [raw[@"duration"] doubleValue];
        if (!isfinite(start) || start < 0) {
            if (errorOut) *errorOut = @"Caption entry has an invalid start time";
            return @[];
        }
        if (!isfinite(end) || end <= start) end = start + (isfinite(duration) && duration > 0 ? duration : frameDuration);
        long double startScaled = (long double)start * (long double)MAX(fdD, 1) / (long double)MAX(fdN, 1);
        long double endScaled = (long double)end * (long double)MAX(fdD, 1) / (long double)MAX(fdN, 1);
        if (!isfinite((double)end) || startScaled > (long double)LLONG_MAX - 2.0L ||
            endScaled > (long double)LLONG_MAX - 2.0L) {
            if (errorOut) *errorOut = @"Caption entry exceeds representable frame range";
            return @[];
        }
        long long startFrames = SpliceKitCaption_frameCountForSeconds(start, fdN, fdD, YES);
        long long endFrames = MAX(SpliceKitCaption_frameCountForSeconds(end, fdN, fdD, NO), startFrames + 1);
        NSMutableDictionary *entry = [raw mutableCopy];
        entry[@"sourceIndex"] = @(sourceIndex);
        entry[@"_startFrames"] = @(startFrames);
        entry[@"_endFrames"] = @(endFrames);
        entry[@"_durationFrames"] = @(MAX(endFrames - startFrames, 1));
        entry[@"_coalescedTexts"] = @[text];
        NSDictionary *previous = planned.lastObject;
        if (previous && startFrames < [previous[@"_startFrames"] longLongValue]) {
            if (errorOut) *errorOut = @"Caption entries are not ordered by start frame";
            return @[];
        }
        if (previous && [previous[@"_startFrames"] longLongValue] == startFrames) {
            NSArray *previousTexts = previous[@"_coalescedTexts"] ?: @[previous[@"text"] ?: @""];
            BOOL sameText = (previousTexts.count == 1 && [previousTexts.firstObject isEqualToString:text]);
            NSMutableDictionary *merged = [previous mutableCopy];
            long long maxEnd = MAX([previous[@"_endFrames"] longLongValue], endFrames);
            NSMutableArray *sourceIndices = [NSMutableArray arrayWithArray:
                previous[@"sourceIndices"] ?: @[previous[@"sourceIndex"]]];
            [sourceIndices addObject:@(sourceIndex)];
            if (sameText) {
                // Keep the latest highlight state at this frame while
                // retaining the full display span.
                if (raw[@"activeWordIndex"]) merged[@"activeWordIndex"] = raw[@"activeWordIndex"];
                else [merged removeObjectForKey:@"activeWordIndex"];
                if (raw[@"words"]) merged[@"words"] = raw[@"words"];
                else [merged removeObjectForKey:@"words"];
                merged[@"_endFrames"] = @(maxEnd);
                merged[@"_durationFrames"] = @(MAX(maxEnd - startFrames, 1));
                merged[@"sourceIndices"] = sourceIndices;
            } else {
                NSMutableArray *mergedTexts = [previousTexts mutableCopy];
                if (![mergedTexts containsObject:text]) [mergedTexts addObject:text];
                merged[@"_coalescedTexts"] = mergedTexts;
                merged[@"text"] = [mergedTexts componentsJoinedByString:@" "];
                [merged removeObjectForKey:@"activeWordIndex"];
                merged[@"mode"] = @"segment";
                merged[@"_endFrames"] = @(maxEnd);
                merged[@"_durationFrames"] = @(MAX(maxEnd - startFrames, 1));
                merged[@"sourceIndices"] = sourceIndices;
            }
            planned[planned.count - 1] = merged;
            continue;
        }
        [planned addObject:entry];
    }
    for (NSUInteger i = 0; i + 1 < planned.count; i++) {
        NSMutableDictionary *current = planned[i];
        long long start = [current[@"_startFrames"] longLongValue];
        long long end = [current[@"_endFrames"] longLongValue];
        long long nextStart = [planned[i + 1][@"_startFrames"] longLongValue];
        if (nextStart > start && nextStart < end) {
            current[@"_endFrames"] = @(nextStart);
            current[@"_durationFrames"] = @(MAX(nextStart - start, 1));
        }
    }
    return planned;
}

// All anchored collection objects on the sequence (regardless of name).
// Used to diff pre-paste vs post-paste state so we only ever remove
// objects we can positively attribute to SpliceKit.
static NSArray *SpliceKitCaption_allAnchoredCollections(id sequence) {
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return @[];

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return @[];

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    NSMutableArray *collections = [NSMutableArray array];
    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = anchoredRaw;
        }
        for (id anchoredObject in anchored) {
            NSString *className = NSStringFromClass([anchoredObject class]) ?: @"";
            if ([className containsString:@"Collection"]) {
                [collections addObject:anchoredObject];
            }
        }
    }
    return collections;
}

// Snapshot of existing SpliceKit caption storyline objects (by display name).
static NSArray *SpliceKitCaption_spliceKitStorylineObjects(id sequence) {
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    NSMutableArray *matches = [NSMutableArray array];
    for (id collection in SpliceKitCaption_allAnchoredCollections(sequence)) {
        @try {
            if (![collection respondsToSelector:displayNameSel]) continue;
            id name = ((id (*)(id, SEL))objc_msgSend)(collection, displayNameSel);
            if (SpliceKitCaption_storylineNameMatches(
                    [name isKindOfClass:[NSString class]] ? name : @"")) {
                [matches addObject:collection];
            }
        } @catch (NSException *e) {}
    }
    return matches;
}

static NSUInteger SpliceKitCaption_removeSpecificStorylines(id sequence, NSArray *targets) {
    if (targets.count == 0) return 0;
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return 0;

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return 0;

    NSUInteger removed = 0;
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL removeAnchoredItemsSel = NSSelectorFromString(@"removeAnchoredItemsObject:");
    SEL removeAnchoredSel = NSSelectorFromString(@"removeAnchoredObject:");

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = anchoredRaw;
        }

        for (id anchoredObject in anchored) {
            if (!SpliceKitCaption_arrayContainsPointer(targets, anchoredObject)) continue;
            @try {
                if ([item respondsToSelector:removeAnchoredItemsSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(item, removeAnchoredItemsSel, anchoredObject);
                    removed++;
                } else if ([item respondsToSelector:removeAnchoredSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(item, removeAnchoredSel, anchoredObject);
                    removed++;
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"[Captions][Native] Failed to remove storyline %@: %@",
                              SpliceKitCaption_describeObject(anchoredObject), e.reason);
            }
        }
    }
    return removed;
}

// Titles under SpliceKit-named storylines, EXCLUDING any storyline whose
// object is in excludeCollections (pointer identity — used to ignore pre-existing
// caption storylines when processing a freshly pasted one). Returns dicts:
// {title, start, end} sorted by start time. Frame-range based matching replaces
// the old enumeration-order cursor, which depended on unordered NSSet iteration.
static NSArray *SpliceKitCaption_newTitleInfos(id sequence,
                                               id primary,
                                               NSArray *excludeCollections) {
    id itemsPrimary = primary ?: SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!itemsPrimary) return @[];

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [itemsPrimary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(itemsPrimary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return @[];

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL containedSel = NSSelectorFromString(@"containedItems");
    NSMutableArray<NSDictionary *> *infos = [NSMutableArray array];

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = anchoredRaw;
        }

        for (id anchoredObject in anchored) {
            NSString *className = NSStringFromClass([anchoredObject class]) ?: @"";
            if (![className containsString:@"Collection"]) continue;
            if (SpliceKitCaption_arrayContainsPointer(excludeCollections, anchoredObject)) continue;

            NSString *displayName = nil;
            @try {
                if ([anchoredObject respondsToSelector:displayNameSel]) {
                    id name = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, displayNameSel);
                    if ([name isKindOfClass:[NSString class]]) displayName = name;
                }
            } @catch (NSException *e) {}
            if (!SpliceKitCaption_storylineNameMatches(displayName)) continue;

            NSArray *contained = [anchoredObject respondsToSelector:containedSel]
                ? ((id (*)(id, SEL))objc_msgSend)(anchoredObject, containedSel)
                : nil;
            if (![contained isKindOfClass:[NSArray class]]) continue;

            for (id title in contained) {
                if (!SpliceKitCaption_isGeneratorTitleObject(title)) continue;
                double startSeconds = 0, endSeconds = 0;
                if (!SpliceKitCaption_effectiveRangeForObject(
                        itemsPrimary, title, &startSeconds, &endSeconds)) {
                    continue;
                }
                [infos addObject:@{
                    @"title": title,
                    @"start": @(startSeconds),
                    @"end": @(endSeconds),
                }];
            }
        }
    }

    [infos sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double as = [a[@"start"] doubleValue], bs = [b[@"start"] doubleValue];
        if (as < bs) return NSOrderedAscending;
        if (as > bs) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return infos;
}

#pragma mark - Clipboard Backup

// Library document's undo manager. Same path as SpliceKitServer's
// SpliceKit_getUndoManager: PEAppController delegate -> _targetLibrary ->
// libraryDocument -> undoManager (with a copyActiveLibraries fallback).
static id SpliceKitCaption_undoManager(void) {
    id delegate = [[NSApplication sharedApplication] delegate];
    SEL libSel = NSSelectorFromString(@"_targetLibrary");
    id library = nil;
    if ([delegate respondsToSelector:libSel]) {
        library = ((id (*)(id, SEL))objc_msgSend)(delegate, libSel);
    }
    if (!library) {
        id libs = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("FFLibraryDocument"), NSSelectorFromString(@"copyActiveLibraries"));
        if ([libs isKindOfClass:[NSArray class]] && [(NSArray *)libs count] > 0) {
            library = [(NSArray *)libs firstObject];
        }
    }
    if (!library) return nil;

    SEL docSel = NSSelectorFromString(@"libraryDocument");
    if (![library respondsToSelector:docSel]) return nil;
    id doc = ((id (*)(id, SEL))objc_msgSend)(library, docSel);
    if (!doc) return nil;

    SEL umSel = NSSelectorFromString(@"undoManager");
    if (![doc respondsToSelector:umSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(doc, umSel);
}

// Snapshot every pasteboard item's typed data so generation can restore the
// user's clipboard when it finishes (generation overwrites the general
// pasteboard with its native storyline payload).
static NSArray *SpliceKitCaption_savedPasteboardContents(NSPasteboard *pb) {
    NSMutableArray *savedItems = [NSMutableArray array];
    @try {
        for (NSPasteboardItem *item in pb.pasteboardItems) {
            NSMutableDictionary *itemData = [NSMutableDictionary dictionary];
            for (NSString *type in item.types) {
                NSData *data = [item dataForType:type];
                if (data) itemData[type] = data;
            }
            if (itemData.count > 0) [savedItems addObject:itemData];
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions][Native] Clipboard snapshot failed: %@", e.reason);
    }
    return savedItems;
}

// Returns number of types successfully restored; best-effort — lazily-provided
// (promised) data cannot be re-serialized and is silently skipped.
static NSUInteger SpliceKitCaption_restorePasteboardContents(NSPasteboard *pb, NSArray *savedItems) {
    if (savedItems.count == 0) return 0;
    @try {
        [pb clearContents];
        NSUInteger restoredTypes = 0;
        NSMutableArray<NSPasteboardItem *> *items = [NSMutableArray array];
        for (NSDictionary *itemData in savedItems) {
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            for (NSString *type in itemData) {
                if ([item setData:itemData[type] forType:type]) restoredTypes++;
                else SpliceKit_log(@"[Captions][Native] Clipboard restore skipped type %@", type);
            }
            [items addObject:item];
        }
        [pb writeObjects:items];
        SpliceKit_log(@"[Captions][Native] Clipboard restored (%lu types across %lu item(s))",
                      (unsigned long)restoredTypes, (unsigned long)savedItems.count);
        return restoredTypes;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions][Native] Clipboard restore failed: %@", e.reason);
        return 0;
    }
}


static BOOL SpliceKitCaption_isGeneratorTitleObject(id obj) {
    if (!obj) return NO;
    NSString *className = NSStringFromClass([obj class]) ?: @"";
    if ([className containsString:@"Gap"]) return NO;
    if ([className containsString:@"Generator"]) return YES;
    SEL effectSel = NSSelectorFromString(@"effect");
    if ([obj respondsToSelector:effectSel]) {
        id effect = ((id (*)(id, SEL))objc_msgSend)(obj, effectSel);
        return (effect != nil);
    }
    return NO;
}

static id SpliceKitCaption_hostItemForTime(id sequence, double seconds, int timescale) {
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return nil;

    SpliceKitCaption_CMTime targetTime = SpliceKitCaption_makeCMTime(seconds, timescale);
    SEL containedAtTimeSel = NSSelectorFromString(@"containedItemAtTime:");
    if ([primary respondsToSelector:containedAtTimeSel]) {
        id item = ((id (*)(id, SEL, SpliceKitCaption_CMTime))objc_msgSend)(
            primary, containedAtTimeSel, targetTime);
        if (item) return item;
    }

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return nil;

    id bestItem = nil;
    double bestStart = -DBL_MAX;

    for (id item in items) {
        double start = 0.0, end = 0.0;
        if (SpliceKitCaption_effectiveRangeForObject(primary, item, &start, &end)) {
            if (seconds >= start && seconds <= end) return item;
            if (start <= seconds && start > bestStart) {
                bestStart = start;
                bestItem = item;
            }
        }
    }

    return bestItem ?: [items lastObject];
}

static BOOL SpliceKitCaption_setChannelDouble(id channel, double value) {
    if (!channel) return NO;
    @try {
        SpliceKitCaption_CMTime t = {0, 0, 17, 0}; // kCMTimeIndefinite
        SEL readSel = NSSelectorFromString(@"curveDoubleValueAtTime:");
        if (![channel respondsToSelector:readSel]) {
            readSel = NSSelectorFromString(@"doubleValueAtTime:");
        }
        if ([channel respondsToSelector:readSel]) {
            double current = ((double (*)(id, SEL, SpliceKitCaption_CMTime))objc_msgSend)(
                channel, readSel, t);
            if (isfinite(current) && fabs(current - value) < 0.000001) return NO;
        }
        SEL setSel = NSSelectorFromString(@"setCurveDoubleValue:atTime:options:");
        if ([channel respondsToSelector:setSel]) {
            ((void (*)(id, SEL, double, SpliceKitCaption_CMTime, unsigned int))objc_msgSend)(
                channel, setSel, value, t, 0);
            return YES;
        }
    } @catch (NSException *e) {
    }
    return NO;
}

static id SpliceKitCaption_subChannel(id parentChannel, NSString *axis) {
    if (!parentChannel) return nil;
    NSString *selectorName = [NSString stringWithFormat:@"%@Channel", axis];
    SEL selector = NSSelectorFromString(selectorName);
    if (![parentChannel respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(parentChannel, selector);
}

static BOOL SpliceKitCaption_saveChannelToEffectValues(id effect, id channel, BOOL writeDescendants) {
    if (!effect || !channel) return NO;

    @try {
        SEL ozSel = NSSelectorFromString(@"ozChannel");
        SEL saveSel = NSSelectorFromString(@"saveDataForChannel:writeDescendants:");
        if (![channel respondsToSelector:ozSel] || ![effect respondsToSelector:saveSel]) {
            return NO;
        }

        void *ozChannel = ((void *(*)(id, SEL))objc_msgSend)(channel, ozSel);
        if (!ozChannel) return NO;

        ((void (*)(id, SEL, void *, BOOL))objc_msgSend)(effect, saveSel, ozChannel, writeDescendants);
        return YES;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Failed to save channel to effect values: %@", e.reason);
    }
    return NO;
}

static BOOL SpliceKitCaption_applyGeneratorPositionYOffset(id titleObject,
                                                           CGFloat yOffset,
                                                           BOOL notifyChange) {
    if (!titleObject) return NO;

    @try {
        SEL effectSel = NSSelectorFromString(@"effect");
        id effect = [titleObject respondsToSelector:effectSel]
            ? ((id (*)(id, SEL))objc_msgSend)(titleObject, effectSel)
            : nil;
        id channelFolder = effect ? ((id (*)(id, SEL))objc_msgSend)(effect, NSSelectorFromString(@"channelFolder")) : nil;
        if (!channelFolder) return NO;

        Class pos3DClass = objc_getClass("CHChannelPosition3D");
        NSMutableArray *stack = [NSMutableArray arrayWithObject:channelFolder];
        NSMutableArray *positions = [NSMutableArray array];
        while (stack.count > 0) {
            id node = stack.lastObject;
            [stack removeLastObject];
            if (pos3DClass && [node isKindOfClass:pos3DClass]) {
                NSString *name = ((id (*)(id, SEL))objc_msgSend)(node, NSSelectorFromString(@"name"));
                id parent = [node respondsToSelector:NSSelectorFromString(@"parent")]
                    ? ((id (*)(id, SEL))objc_msgSend)(node, NSSelectorFromString(@"parent")) : nil;
                NSString *parentName = parent
                    ? ((id (*)(id, SEL))objc_msgSend)(parent, NSSelectorFromString(@"name")) : nil;
                if ([name isEqualToString:@"Position"] && [parentName isEqualToString:@"Transform"]) {
                    [positions addObject:node];
                }
            }
            SEL childSel = NSSelectorFromString(@"children");
            if ([node respondsToSelector:childSel]) {
                NSArray *children = ((id (*)(id, SEL))objc_msgSend)(node, childSel);
                if ([children isKindOfClass:[NSArray class]]) [stack addObjectsFromArray:children];
            }
        }
        if (positions.count == 0) return NO;
        // Basic Title may expose outer and legacy inner Position channels.
        // Keep the shallowest (outer) transform as the canonical offset and
        // neutralize all nested transforms to prevent additive displacement.
        NSMutableArray<NSNumber *> *positionDepths = [NSMutableArray arrayWithCapacity:positions.count];
        for (NSUInteger i = 0; i < positions.count; i++) {
            id cursor = positions[i];
            NSUInteger depth = 0;
            while (cursor && depth < 64) {
                cursor = [cursor respondsToSelector:NSSelectorFromString(@"parent")]
                    ? ((id (*)(id, SEL))objc_msgSend)(cursor, NSSelectorFromString(@"parent")) : nil;
                if (cursor) depth++;
            }
            [positionDepths addObject:@(depth)];
        }
        NSUInteger canonical = SpliceKitCaption_canonicalPositionIndex(positionDepths);
        if (canonical == NSNotFound) return NO;
        BOOL changed = NO;
        id notifyChannel = nil;
        for (NSUInteger i = 0; i < positions.count; i++) {
            id position = positions[i];
            id yChannel = SpliceKitCaption_subChannel(position, @"y");
            id xChannel = SpliceKitCaption_subChannel(position, @"x");
            CGFloat value = (i == canonical) ? yOffset : 0.0;
            BOOL nodeChanged = NO;
            nodeChanged |= SpliceKitCaption_setChannelDouble(xChannel, 0.0);
            nodeChanged |= SpliceKitCaption_setChannelDouble(yChannel, value);
            changed |= nodeChanged;
            if (i == canonical) notifyChannel = yChannel ?: xChannel;
            (void)position;
        }
        // Persist even when scalar values already match. Freshly pasted
        // generators can have correct in-memory values but no export-side
        // Position parameter until this save path runs. Save every Position
        // branch explicitly because some transforms are not published by the
        // channel-folder serialization.
        BOOL savedCanonical = SpliceKitCaption_saveChannelToEffectValues(
            effect, positions[canonical], YES);
        if (!savedCanonical) return NO;
        for (NSUInteger i = 0; i < positions.count; i++) {
            if (i == canonical) continue;
            if (!SpliceKitCaption_saveChannelToEffectValues(effect, positions[i], YES)) return NO;
        }
        if (!SpliceKitCaption_saveChannelToEffectValues(effect, channelFolder, YES)) return NO;
        if (canonical != NSNotFound) {
            SEL syncXMLSel = NSSelectorFromString(@"syncChannelStateForXMLExport");
            SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
            SEL finishedSel = NSSelectorFromString(@"finishedSettingEffectParameters");
            if ([effect respondsToSelector:syncXMLSel]) ((void (*)(id, SEL))objc_msgSend)(effect, syncXMLSel);
            if ([effect respondsToSelector:saveSel]) ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
            if ([effect respondsToSelector:finishedSel]) ((void (*)(id, SEL))objc_msgSend)(effect, finishedSel);
            if (changed && notifyChange) {
                SpliceKitCaption_notifyEffectChannelChanged(effect, notifyChannel, NO);
                SpliceKitCaption_scheduleEffectTextRefreshPulses(effect, NO);
            }
        }
        // An already-correct tree is still a successful normalization.
        return YES;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Failed to apply generator position: %@", e.reason);
    }

    return NO;
}

// Legacy-style import: generate FCPXML with all captions as connected titles
// inside a single gap (lane 1), import via FFXMLTranslationTask, then copy/paste
// the entire connected storyline onto the user's timeline in one shot.

static NSString *const kCaptionImportProjectPrefix = @"SpliceKit Caption Import";

// Enumerate all sequences in the active library. Must be called on main thread.
static NSArray *SpliceKitCaption_allSequences(void) {
    id activeLibs = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("FFLibraryDocument"), NSSelectorFromString(@"copyActiveLibraries"));
    if (!activeLibs || [(NSArray *)activeLibs count] == 0) return @[];
    id library = [(NSArray *)activeLibs objectAtIndex:0];
    id seqSet = ((id (*)(id, SEL))objc_msgSend)(library,
        NSSelectorFromString(@"_deepLoadedSequences"));
    return ((id (*)(id, SEL))objc_msgSend)(seqSet, NSSelectorFromString(@"allObjects")) ?: @[];
}

static id SpliceKitCaption_findSequenceByPrefix(NSString *prefix) {
    for (id seq in SpliceKitCaption_allSequences()) {
        NSString *seqName = ((id (*)(id, SEL))objc_msgSend)(seq,
            NSSelectorFromString(@"displayName"));
        if ([seqName hasPrefix:prefix]) return seq;
    }
    return nil;
}

static id SpliceKitCaption_currentSequence(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(tm, NSSelectorFromString(@"sequence"));
}

static void SpliceKitCaption_deleteSequence(id sequence) {
    if (!sequence) return;
    @try {
        SEL containerEventSel = NSSelectorFromString(@"containerEvent");
        SEL eventSel = NSSelectorFromString(@"event");
        id event = nil;
        if ([sequence respondsToSelector:containerEventSel])
            event = ((id (*)(id, SEL))objc_msgSend)(sequence, containerEventSel);
        else if ([sequence respondsToSelector:eventSel])
            event = ((id (*)(id, SEL))objc_msgSend)(sequence, eventSel);
        if (event) {
            SEL removeSel = NSSelectorFromString(@"removeObjectFromContainedItems:");
            if ([event respondsToSelector:removeSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(event, removeSel, sequence);
                return;
            }
        }
        SEL trashSel = NSSelectorFromString(@"moveToTrash:");
        if ([sequence respondsToSelector:trashSel])
            ((void (*)(id, SEL, id))objc_msgSend)(sequence, trashSel, nil);
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Warning: could not delete temp project: %@", e.reason);
    }
}

static BOOL SpliceKitCaption_pollMainThread(BOOL (^condition)(void), double timeoutSec, double intervalSec) {
    double elapsed = 0;
    while (elapsed < timeoutSec) {
        __block BOOL result = NO;
        SpliceKit_executeOnMainThread(^{ result = condition(); });
        if (result) return YES;
        [NSThread sleepForTimeInterval:intervalSec];
        elapsed += intervalSec;
    }
    return NO;
}

- (NSArray<NSView *> *)allSubviewsOf:(NSView *)view {
    NSMutableArray *result = [NSMutableArray array];
    for (NSView *sub in view.subviews) {
        [result addObject:sub];
        [result addObjectsFromArray:[self allSubviewsOf:sub]];
    }
    return result;
}

- (NSDictionary *)addCaptionTitlesDirectlyToTimeline {
    // Native pasteboard insertion modeled on the earlier caption workflow:
    // build a real FFAnchoredCollection storyline containing generator and gap
    // components, archive it to proFFPasteboardUTI, then pasteAnchored: it.

    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    CGFloat yOffset = [self yOffsetForStyle:s];
    // Always normalize Position, including Center: pasted Basic Title objects
    // may carry stale outer/inner transforms from an earlier generation.
    BOOL needsPosition = YES;

    // Verify a timeline is open
    __block BOOL hasTimeline = NO;
    SpliceKit_executeOnMainThread(^{
        hasTimeline = (SpliceKit_getActiveTimelineModule() != nil);
    });
    if (!hasTimeline) {
        return @{@"error": @"No active timeline — open a project first"};
    }

    __block NSData *nativePasteboardData = nil;
    __block NSData *nativeArchiveData = nil;
    __block NSDictionary *outerPasteboard = nil;
    __block NSString *buildError = nil;
    __block NSString *buildStage = @"init";
    __block int titleCount = 0;
    NSString *nativePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        @"splicekit_captions_native_container.plist"];
    NSString *archivePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        @"splicekit_captions_native_container.archive"];
    NSString *xmlDebugPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        @"splicekit_captions_native_container.xml"];
    NSString *debugPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        @"splicekit_captions_native_debug.json"];
    NSMutableArray<NSMutableDictionary *> *segmentDebug = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *expectedTitleFrameRanges = [NSMutableArray array];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    NSMutableDictionary *debugInfo = [@{
        @"mode": @"nativeStorylinePasteboard",
        @"templateMatch": kSpliceKitRuntimeCaptionTemplateMatch,
        @"timeline": @{
            @"frameDuration": [NSString stringWithFormat:@"%d/%d", fdN, fdD],
            @"frameRate": @(self.frameRate),
            @"width": @(self.videoWidth),
            @"height": @(self.videoHeight),
        },
        @"paths": @{
            @"nativePasteboardPath": nativePath,
            @"nativeArchivePath": archivePath,
            @"nativeXMLPath": xmlDebugPath,
            @"debugJSONPath": debugPath,
        },
        @"segmentCount": @(self.mutableSegments.count),
        @"segments": segmentDebug,
    } mutableCopy];
    debugInfo[@"position"] = @{
        @"yOffset": @(yOffset),
        @"needsPosition": @(needsPosition),
    };
    __block NSArray<NSDictionary *> *runtimeEntries = [self runtimeEntriesForStyle:s];
    debugInfo[@"expectedTextCount"] = @(runtimeEntries.count);
    debugInfo[@"runtimeEntryCount"] = @(runtimeEntries.count);
    debugInfo[@"runtimeMode"] = (s.wordByWordHighlight && s.highlightColor != nil) ? @"wordHighlight" : @"segment";

    SpliceKit_log(@"[Captions][Native] Starting storyline build for %lu runtime entries from %lu grouped segments using %@",
                  (unsigned long)runtimeEntries.count,
                  (unsigned long)self.mutableSegments.count,
                  kSpliceKitRuntimeCaptionTemplateMatch);

    SpliceKit_executeOnMainThread(^{
        @try {
            buildStage = @"resolveCollectionClass";
            Class collectionClass = objc_getClass("FFAnchoredCollection");
            if (!collectionClass) {
                buildError = @"FFAnchoredCollection class not found";
                return;
            }
            SpliceKit_log(@"[Captions][Native] Using collection class %@", NSStringFromClass(collectionClass));

            buildStage = @"createStoryline";
            id storyline = ((id (*)(id, SEL, id))objc_msgSend)(
                ((id (*)(id, SEL))objc_msgSend)(collectionClass, @selector(alloc)),
                NSSelectorFromString(@"initWithDisplayName:"),
                kSpliceKitCaptionStorylineName);
            if (!storyline) {
                buildError = @"Failed to create anchored collection";
                return;
            }
            SpliceKit_log(@"[Captions][Native] Storyline created: %@", SpliceKitCaption_describeObject(storyline));

            SEL setIsSpineSel = NSSelectorFromString(@"setIsSpine:");
            if ([storyline respondsToSelector:setIsSpineSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(storyline, setIsSpineSel, YES);
                SpliceKit_log(@"[Captions][Native] setIsSpine:YES");
            }
            SEL setContentCreatedSel = NSSelectorFromString(@"setContentCreated:");
            if ([storyline respondsToSelector:setContentCreatedSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, setContentCreatedSel, [NSDate date]);
                SpliceKit_log(@"[Captions][Native] setContentCreated");
            }
            SEL setAngleIDSel = NSSelectorFromString(@"setAngleID:");
            if ([storyline respondsToSelector:setAngleIDSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, setAngleIDSel, @"");
                SpliceKit_log(@"[Captions][Native] setAngleID:\"\"");
            }
            SEL setUnclippedStartSel = NSSelectorFromString(@"setUnclippedStart:");
            if ([storyline respondsToSelector:setUnclippedStartSel]) {
                SpliceKitCaption_CMTime zero = SpliceKitCaption_makeFrameAlignedCMTime(0, fdN, fdD);
                ((void (*)(id, SEL, SpliceKitCaption_CMTime))objc_msgSend)(storyline, setUnclippedStartSel, zero);
                SpliceKit_log(@"[Captions][Native] setUnclippedStart:%@", SpliceKitCaption_formatCMTime(zero));
            }

            SEL addContainedSel = NSSelectorFromString(@"addObjectToContainedItems:");
            if (![storyline respondsToSelector:addContainedSel]) {
                buildError = @"Anchored collection cannot accept contained items";
                return;
            }
            SpliceKit_log(@"[Captions][Native] Storyline responds to addObjectToContainedItems:");

            long long cursorFrames = 0;
            id previousGenerator = nil;
            long long previousStartFrames = 0;
            NSUInteger previousExpectedIndex = NSNotFound;
            NSString *nativePlanError = nil;
            NSArray<NSDictionary *> *plannedEntries = SpliceKitCaption_planRuntimeEntries(
                runtimeEntries, fdN, fdD, &nativePlanError);
            if (nativePlanError) {
                buildError = nativePlanError;
                return;
            }
            runtimeEntries = plannedEntries;
            debugInfo[@"expectedTextCount"] = @(plannedEntries.count);
            debugInfo[@"runtimeEntryCount"] = @(plannedEntries.count);

            for (NSUInteger entryOrdinal = 0; entryOrdinal < plannedEntries.count; entryOrdinal++) {
                NSDictionary *entry = plannedEntries[entryOrdinal];
                NSUInteger segIndex = [entry[@"segmentIndex"] unsignedIntegerValue];
                SpliceKitCaptionSegment *seg = (segIndex < self.mutableSegments.count) ? self.mutableSegments[segIndex] : nil;
                NSNumber *activeWordIndex = entry[@"activeWordIndex"];
                NSString *trimmed = entry[@"text"];
                double entryStart = [entry[@"startTime"] doubleValue];
                double entryEnd = [entry[@"endTime"] doubleValue];
                double entryDuration = [entry[@"duration"] doubleValue];
                NSMutableDictionary *segInfo = [@{
                    @"segmentIndex": seg ? @(seg.segmentIndex) : @(segIndex),
                    @"startTime": @(entryStart),
                    @"endTime": @(entryEnd),
                    @"duration": @(entryDuration),
                    @"textPreview": SpliceKitCaption_previewText(trimmed, 120),
                    @"mode": entry[@"mode"] ?: @"segment",
                } mutableCopy];
                if ([activeWordIndex isKindOfClass:[NSNumber class]]) {
                    segInfo[@"activeWordIndex"] = activeWordIndex;
                }
                [segmentDebug addObject:segInfo];
                if (trimmed.length == 0) {
                    segInfo[@"status"] = @"skippedEmpty";
                    SpliceKit_log(@"[Captions][Native] Runtime entry for segment %lu skipped: empty text",
                                  (unsigned long)(seg ? seg.segmentIndex : segIndex));
                    continue;
                }

                double frameDuration = (double)MAX(fdN, 1) / (double)MAX(fdD, 1);
                double resolvedEnd = entryEnd;
                if (!isfinite(resolvedEnd) || resolvedEnd <= entryStart) {
                    double fallbackDuration = (isfinite(entryDuration) && entryDuration > 0) ? entryDuration : frameDuration;
                    resolvedEnd = entryStart + fallbackDuration;
                }

                long long startFrames = SpliceKitCaption_frameCountForSeconds(entryStart, fdN, fdD, YES);
                long long endFrames = SpliceKitCaption_frameCountForSeconds(resolvedEnd, fdN, fdD, NO);
                if (endFrames <= startFrames) {
                    endFrames = startFrames + 1;
                }
                long long plannedStart = [entry[@"_startFrames"] longLongValue];
                long long plannedEnd = [entry[@"_endFrames"] longLongValue];
                startFrames = plannedStart;
                endFrames = MAX(plannedEnd, startFrames + 1);
                if (startFrames < cursorFrames) {
                    long long unclampedStartFrames = startFrames;
                    NSDictionary *collisionDecision = SpliceKitCaption_frameCollisionDecision(
                        startFrames, previousStartFrames, cursorFrames);
                    // Resolve a collision by shortening the previous title to
                    // the current requested boundary when representable. This
                    // preserves the later title's absolute start; pushing the
                    // cursor forward here was the source of cumulative drift.
                    BOOL shortenedPrevious = NO;
                    if ([collisionDecision[@"status"] isEqualToString:@"shortenPrevious"] &&
                        previousGenerator) {
                        long long previousDuration = startFrames - previousStartFrames;
                        shortenedPrevious = SpliceKitCaption_setRuntimeGeneratorDuration(
                            previousGenerator, previousDuration, fdN, fdD);
                        if (shortenedPrevious && previousExpectedIndex != NSNotFound) {
                            NSMutableDictionary *previousExpected =
                                [expectedTitleFrameRanges[previousExpectedIndex] mutableCopy];
                            previousExpected[@"endFrames"] = @(startFrames);
                            expectedTitleFrameRanges[previousExpectedIndex] = previousExpected;
                            cursorFrames = startFrames;
                        }
                    }
                    segInfo[@"unclampedStartFrames"] = @(unclampedStartFrames);
                    segInfo[@"frameCollision"] = @YES;
                    segInfo[@"previousTitleShortened"] = @(shortenedPrevious);
                    if ([collisionDecision[@"status"] isEqualToString:@"skipDuplicateFrame"]) {
                        // Two entries quantized to the same frame cannot both
                        // occupy a single FCP storyline lane. Keep the first
                        // frame owner and omit this duplicate state so later
                        // entries retain their requested boundaries.
                        segInfo[@"status"] = @"frameCollisionSkipped";
                        [warnings addObject:[NSString stringWithFormat:
                            @"Caption entry at %.6fs shared frame %lld with the previous entry and was skipped",
                            entryStart, startFrames]];
                        continue;
                    }
                    if (!shortenedPrevious) {
                        segInfo[@"status"] = @"frameCollisionUnresolved";
                        buildError = @"Caption frame collision could not be represented without shifting a later title";
                        [warnings addObject:[NSString stringWithFormat:
                            @"Caption entry at %.6fs overlaps the previous title and was rejected because its absolute frame could not be preserved",
                            entryStart]];
                        return;
                    }
                }

                long long durationFrames = MAX(endFrames - startFrames, 1);
                double rawDuration = resolvedEnd - entryStart;
                long long gapFrames = MAX(startFrames - cursorFrames, 0);
                segInfo[@"startFrames"] = @(startFrames);
                segInfo[@"endFrames"] = @(endFrames);
                segInfo[@"durationFrames"] = @(durationFrames);
                segInfo[@"gapFrames"] = @(gapFrames);
                segInfo[@"cursorFramesBefore"] = @(cursorFrames);
                segInfo[@"status"] = @"building";
                SpliceKit_log(@"[Captions][Native] Runtime entry segment=%lu word=%@ start=%.3f end=%.3f rawDur=%.3f startFrames=%lld endFrames=%lld gapFrames=%lld durationFrames=%lld text=\"%@\"",
                              (unsigned long)(seg ? seg.segmentIndex : segIndex),
                              [activeWordIndex isKindOfClass:[NSNumber class]] ? [activeWordIndex stringValue] : @"-",
                              entryStart, entryEnd, rawDuration,
                              startFrames, endFrames, gapFrames, durationFrames,
                              SpliceKitCaption_previewText(trimmed, 100));

                if (startFrames > cursorFrames) {
                    buildStage = [NSString stringWithFormat:@"createGap(segment=%lu)", (unsigned long)(seg ? seg.segmentIndex : segIndex)];
                    id gap = SpliceKitCaption_newGapComponent(
                        SpliceKitCaption_makeFrameAlignedCMTime(startFrames - cursorFrames, fdN, fdD),
                        SpliceKitCaption_makeFrameAlignedCMTime(1, fdN, fdD));
                    if (!gap) {
                        segInfo[@"status"] = @"gapCreateFailed";
                        buildError = @"Failed to create gap component";
                        return;
                    }
                    segInfo[@"gapClass"] = NSStringFromClass([gap class]) ?: @"unknown";
                    SpliceKit_log(@"[Captions][Native] Runtime entry segment=%lu gap=%@ duration=%@",
                                  (unsigned long)(seg ? seg.segmentIndex : segIndex),
                                  SpliceKitCaption_describeObject(gap),
                                  SpliceKitCaption_formatCMTime(
                                      SpliceKitCaption_makeFrameAlignedCMTime(startFrames - cursorFrames, fdN, fdD)));
                    ((void (*)(id, SEL, id))objc_msgSend)(storyline, addContainedSel, gap);
                }

                buildStage = [NSString stringWithFormat:@"createGenerator(segment=%lu)", (unsigned long)(seg ? seg.segmentIndex : segIndex)];
                id generator = SpliceKitCaption_newRuntimeCaptionGenerator(trimmed, s, fdN, fdD, durationFrames);
                if (!generator) {
                    segInfo[@"status"] = @"generatorCreateFailed";
                    buildError = [NSString stringWithFormat:@"Failed to create runtime title generator for segment %lu",
                                  (unsigned long)(seg ? seg.segmentIndex : segIndex)];
                    return;
                }
                segInfo[@"generatorClass"] = NSStringFromClass([generator class]) ?: @"unknown";
                segInfo[@"generator"] = SpliceKitCaption_describeObject(generator);
                SpliceKit_log(@"[Captions][Native] Runtime entry segment=%lu generator=%@",
                              (unsigned long)(seg ? seg.segmentIndex : segIndex),
                              SpliceKitCaption_describeObject(generator));

                if (needsPosition) {
                    BOOL preAppliedPosition = SpliceKitCaption_applyGeneratorPositionYOffset(generator, yOffset, YES);
                    segInfo[@"positionYOffset"] = @(yOffset);
                    segInfo[@"positionAppliedBeforeArchive"] = @(preAppliedPosition);
                    if (!preAppliedPosition) {
                        SpliceKit_log(@"[Captions][Native] Runtime entry segment=%lu could not apply generator position before archive",
                                      (unsigned long)(seg ? seg.segmentIndex : segIndex));
                    }
                }

                ((void (*)(id, SEL, id))objc_msgSend)(storyline, addContainedSel, generator);
                [expectedTitleFrameRanges addObject:@{
                    @"startFrames": @(startFrames),
                    @"endFrames": @(endFrames),
                }];
                // Keep the last materialized title as the collision owner.
                // A later title may shorten it to its own absolute start;
                // retaining this handle avoids moving the later title forward
                // merely because the previous title was longer.
                previousGenerator = generator;
                previousStartFrames = startFrames;
                previousExpectedIndex = expectedTitleFrameRanges.count - 1;
                cursorFrames = startFrames + durationFrames;
                segInfo[@"cursorFramesAfter"] = @(cursorFrames);
                segInfo[@"status"] = @"added";
                titleCount++;
            }

            if (titleCount == 0) {
                buildStage = @"validateTitleCount";
                buildError = @"No non-empty caption segments to insert";
                return;
            }

            buildStage = @"archiveStoryline";
            NSDictionary *archiveRoot = @{@"objects": @[storyline]};
            NSError *archiveError = nil;
            nativeArchiveData = [NSKeyedArchiver archivedDataWithRootObject:archiveRoot
                                                      requiringSecureCoding:NO
                                                                      error:&archiveError];
            if (!nativeArchiveData) {
                buildError = archiveError.localizedDescription ?: @"Failed to archive storyline payload";
                return;
            }
            SpliceKit_log(@"[Captions][Native] Archived storyline payload (%lu bytes)",
                          (unsigned long)nativeArchiveData.length);

            buildStage = @"buildPasteboardPlist";
            outerPasteboard = @{
                @"ffpasteboardcopiedtypes": @{@"pb_anchoredObject": @{@"count": @1}},
                @"ffpasteboardobject": nativeArchiveData,
                @"kffmodelobjectIDs": @[],
            };
            NSError *plistError = nil;
            nativePasteboardData = [NSPropertyListSerialization dataWithPropertyList:outerPasteboard
                                                                              format:NSPropertyListBinaryFormat_v1_0
                                                                             options:0
                                                                               error:&plistError];
            if (!nativePasteboardData) {
                buildError = plistError.localizedDescription ?: @"Failed to serialize native pasteboard payload";
                return;
            }
            SpliceKit_log(@"[Captions][Native] Serialized pasteboard plist (%lu bytes)",
                          (unsigned long)nativePasteboardData.length);
        } @catch (NSException *e) {
            buildError = [NSString stringWithFormat:@"Native caption build failed at %@: %@",
                          buildStage, e.reason];
            SpliceKit_log(@"[Captions][Native] Exception during %@: %@\n%@",
                          buildStage, e.reason, [[e callStackSymbols] componentsJoinedByString:@"\n"]);
        }
    });

    debugInfo[@"buildStage"] = buildStage ?: @"unknown";
    debugInfo[@"titleCount"] = @(titleCount);
    if (buildError) debugInfo[@"buildError"] = buildError;
    if (warnings.count > 0) debugInfo[@"warnings"] = warnings;
    if (nativeArchiveData) debugInfo[@"nativeArchiveBytes"] = @(nativeArchiveData.length);
    if (nativePasteboardData) debugInfo[@"nativePasteboardBytes"] = @(nativePasteboardData.length);

    if (nativeArchiveData) {
        SpliceKitCaption_writeDataDebugFile(nativeArchiveData, archivePath, @"native archive");
    }
    if (outerPasteboard) {
        NSError *xmlError = nil;
        NSData *xmlData = [NSPropertyListSerialization dataWithPropertyList:outerPasteboard
                                                                     format:NSPropertyListXMLFormat_v1_0
                                                                    options:0
                                                                      error:&xmlError];
        if (xmlData) {
            SpliceKitCaption_writeDataDebugFile(xmlData, xmlDebugPath, @"native pasteboard XML");
        } else {
            NSString *warning = [NSString stringWithFormat:@"Failed to write XML debug plist: %@",
                                 xmlError.localizedDescription ?: @"unknown error"];
            [warnings addObject:warning];
            SpliceKit_log(@"[Captions][Debug] %@", warning);
        }
    }
    SpliceKitCaption_writeJSONDebugFile(debugInfo, debugPath, @"native caption debug JSON");

    if (!nativePasteboardData) {
        return @{
            @"error": buildError ?: @"Could not build native caption storyline",
            @"debugPath": debugPath,
            @"nativeArchivePath": archivePath,
            @"nativePasteboardPath": nativePath,
            @"nativeXMLPath": xmlDebugPath,
        };
    }

    SpliceKitCaption_writeDataDebugFile(nativePasteboardData, nativePath, @"native pasteboard binary plist");

    __block BOOL pasteHandled = NO;
    __block NSString *pasteError = nil;
    __block NSString *pasteTarget = nil;
    __block NSArray *pasteboardTypes = nil;
    __block NSUInteger removedExistingCaptionCollections = 0;
    __block NSInteger baselineTitleCount = 0;
    __block NSArray *prePasteStorylines = nil;

    // NON-DESTRUCTIVE ORDERING: snapshot existing SpliceKit storylines BEFORE
    // pasting instead of deleting them up front. If the new paste fails we
    // leave the user's existing captions untouched; only after the new
    // storyline verifies do we remove the old ones.
    SpliceKit_executeOnMainThread(^{
        id sequence = SpliceKitCaption_currentSequence();
        if (!sequence) return;
        prePasteStorylines = SpliceKitCaption_spliceKitStorylineObjects(sequence);
        // Baseline title count so the post-paste wait can detect NEW titles
        // even when old caption storylines are already present.
        baselineTitleCount = (NSInteger)SpliceKitCaption_collectTitlesForPersistedStorylines(sequence).count;
        SpliceKit_log(@"[Captions][Native] Pre-paste: %lu existing SpliceKit storyline(s), %ld existing titles",
                      (unsigned long)prePasteStorylines.count, baselineTitleCount);
    });

    // Save the user's clipboard — generation overwrites the general pasteboard.
    __block NSArray *savedClipboard = nil;
    SpliceKit_executeOnMainThread(^{
        savedClipboard = SpliceKitCaption_savedPasteboardContents([NSPasteboard generalPasteboard]);
        if (savedClipboard.count > 0) {
            SpliceKit_log(@"[Captions][Native] Saved %lu clipboard item(s) before overwrite",
                          (unsigned long)savedClipboard.count);
        }
    });

    // Wrap every timeline mutation (paste, text/position application, old-storyline
    // removal, rollback) in ONE undo group, so a bad batch is a single Cmd+Z away.
    __block BOOL undoGroupOpened = NO;
    __block id generationUndoManager = nil;
    SpliceKit_executeOnMainThread(^{
        id um = SpliceKitCaption_undoManager();
        if (!um) return;
        SEL beginSel = NSSelectorFromString(@"beginUndoGrouping");
        if (![um respondsToSelector:beginSel]) return;
        @try {
            ((void (*)(id, SEL))objc_msgSend)(um, beginSel);
            undoGroupOpened = YES;
            generationUndoManager = um;
            SEL nameSel = NSSelectorFromString(@"setActionName:");
            if ([um respondsToSelector:nameSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(um, nameSel, @"SpliceKit Captions");
            }
            SpliceKit_log(@"[Captions][Native] Undo group opened");
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions][Native] Failed to open undo group: %@", e.reason);
        }
    });

    // Write native pasteboard data, seek to start, then paste as a connected storyline.
    SpliceKit_executeOnMainThread(^{
        NSString *snapshotError = nil;
        if (![self captionTimelineSnapshotMatchesSequence:self.generationJobSequence
                                               sequenceKey:self.generationJobSequenceKey
                                                fingerprint:self.generationJobFingerprint
                                                      error:&snapshotError]) {
            pasteError = snapshotError ?: @"The project changed immediately before caption insertion.";
            SpliceKit_log(@"[Captions][Native] Paste aborted by generation snapshot guard: %@", pasteError);
            return;
        }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setData:nativePasteboardData forType:@"com.apple.flexo.proFFPasteboardUTI"];
        pasteboardTypes = pb.types ?: @[];
        id target = [[NSApplication sharedApplication]
            targetForAction:NSSelectorFromString(@"pasteAnchored:") to:nil from:nil];
        pasteTarget = SpliceKitCaption_describeObject(target);
        SpliceKit_log(@"[Captions] Wrote %lu bytes native storyline payload to pasteboard",
                      (unsigned long)nativePasteboardData.length);
        SpliceKit_log(@"[Captions][Native] pasteboard types=%@ targetForPasteAnchored=%@",
                      pasteboardTypes, pasteTarget ?: @"(nil)");

        id tm = SpliceKit_getActiveTimelineModule();
        if (tm) {
            SpliceKitCaption_CMTime zeroTime = SpliceKitCaption_makeFrameAlignedCMTime(0, fdN, fdD);
            SEL setSel = NSSelectorFromString(@"setPlayheadTime:");
            if ([tm respondsToSelector:setSel]) {
                ((void (*)(id, SEL, SpliceKitCaption_CMTime))objc_msgSend)(tm, setSel, zeroTime);
                SpliceKit_log(@"[Captions][Native] Set playhead time to %@", SpliceKitCaption_formatCMTime(zeroTime));
            }
        }
        [[NSApplication sharedApplication] sendAction:NSSelectorFromString(@"deselectAll:")
                                                   to:nil from:nil];
    });

    // POLL-BASED INSERT: issue pasteAnchored, then poll the timeline model for
    // the new titles to appear (instead of blind fixed sleeps). Retry the paste
    // once if nothing landed; give up after the timeout window.
    const NSTimeInterval kPasteSettleTimeout = 8.0;
    const NSInteger kMaxPasteAttempts = 2;
    NSDate *pasteDeadline = [NSDate dateWithTimeIntervalSinceNow:kPasteSettleTimeout];
    NSInteger pasteAttempts = 0;
    __block NSInteger visibleTitleCount = baselineTitleCount;

    while (!pasteError) {
        [NSThread sleepForTimeInterval:0.2];

        SpliceKit_executeOnMainThread(^{
            id sequence = SpliceKitCaption_currentSequence();
            visibleTitleCount = sequence
                ? (NSInteger)SpliceKitCaption_collectTitlesForPersistedStorylines(sequence).count
                : baselineTitleCount;
        });

        if (visibleTitleCount > baselineTitleCount) break;
        if ([pasteDeadline timeIntervalSinceNow] <= 0) break;

        if (pasteAttempts < kMaxPasteAttempts) {
            pasteAttempts++;
            SpliceKit_executeOnMainThread(^{
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                if (![pb types] || [pb.types count] == 0) {
                    // Something cleared our payload between attempts
                    [pb setData:nativePasteboardData forType:@"com.apple.flexo.proFFPasteboardUTI"];
                }
                id target = [[NSApplication sharedApplication]
                    targetForAction:NSSelectorFromString(@"pasteAnchored:") to:nil from:nil];
                pasteTarget = SpliceKitCaption_describeObject(target);
                pasteHandled = [[NSApplication sharedApplication]
                    sendAction:NSSelectorFromString(@"pasteAnchored:")
                            to:nil
                        from:nil];
            });
            SpliceKit_log(@"[Captions][Native] pasteAnchored attempt %ld handled=%@ target=%@",
                          (long)pasteAttempts, pasteHandled ? @"YES" : @"NO", pasteTarget ?: @"(nil)");
        }
    }

    if (pasteError.length > 0) {
        [warnings addObject:pasteError];
        SpliceKit_log(@"[Captions][Native] Caption insertion skipped: %@", pasteError);
    }

    if (!pasteHandled && visibleTitleCount <= baselineTitleCount) {
        SpliceKit_log(@"[Captions][Native] pasteAnchored not handled after %ld attempt(s); "
                      @"pasteboard types=%@ target=%@",
                      (long)pasteAttempts, pasteboardTypes ?: @[], pasteTarget ?: @"(nil)");
    }
    __block int verifiedTitleCount = 0;
    __block int positionAppliedCount = 0;
    __block NSString *verifiedText = nil;
    __block double verifiedFontSize = 0;
    __block NSString *verifiedFontFamily = nil;
    __block NSUInteger primaryItemCount = 0;
    __block NSUInteger anchoredContainerCount = 0;
    __block NSUInteger textAppliedCount = 0;
    __block NSUInteger verifiedTimingCount = 0;
    __block NSMutableArray<NSDictionary *> *timingMismatches = [NSMutableArray array];

    BOOL titlesLanded = pasteHandled || visibleTitleCount > baselineTitleCount;

    // ESCALATION: paste reported handled (or a paste attempt was made) but no
    // new titles appeared — treat as failure, not warning.
    if (!titlesLanded && pasteAttempts > 0) {
        NSString *failure = @"No new caption titles appeared on the timeline after pasting";
        [warnings addObject:failure];
        SpliceKit_log(@"[Captions][Native] %@", failure);
        pasteHandled = NO;
    }

    if (titlesLanded) {
        // Leave FCP's main run loop free to finish the asynchronous Motion loads.
        // Keep the existing undo group and old captions until verification passes.
        __block BOOL textFieldsReady = NO;
        __block BOOL loadSequenceChanged = NO;
        NSDate *loadStarted = [NSDate date];
        // A cold Motion cache can take longer for hundreds of titles. This wait
        // is on the generation worker; FCP remains responsive throughout.
        NSDate *loadDeadline = [NSDate dateWithTimeIntervalSinceNow:45.0];
        do {
            SpliceKit_executeOnMainThread(^{
                id sequence = SpliceKitCaption_currentSequence();
                if (!sequence || sequence != self.generationJobSequence) {
                    loadSequenceChanged = YES;
                    return;
                }
                id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
                NSArray *titles = SpliceKitCaption_newTitleInfos(sequence, primary, prePasteStorylines);
                textFieldsReady = titles.count == (NSUInteger)titleCount &&
                    SpliceKitCaption_prepareGeneratedTextFields(titles, sequence);
            });
            if (textFieldsReady || loadSequenceChanged || [loadDeadline timeIntervalSinceNow] <= 0) break;
            [NSThread sleepForTimeInterval:0.1];
        } while (YES);
        SpliceKit_log(@"[Captions][Native] Motion fields ready=%@ after %.2fs for %d titles",
                      textFieldsReady ? @"YES" : @"NO", -[loadStarted timeIntervalSinceNow], titleCount);
        SpliceKit_executeOnMainThread(^{
            @try {
                id tm = SpliceKit_getActiveTimelineModule();
                if (!tm) return;
                id seq = ((id (*)(id, SEL))objc_msgSend)(tm, NSSelectorFromString(@"sequence"));
                if (!seq || seq != self.generationJobSequence) {
                    [timingMismatches addObject:@{@"reason": @"projectChangedDuringTitleLoad"}];
                    return;
                }
                id primary = ((id (*)(id, SEL))objc_msgSend)(seq, NSSelectorFromString(@"primaryObject"));
                if (!primary) return;
                NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primary, NSSelectorFromString(@"containedItems"));
                if (![items isKindOfClass:[NSArray class]]) return;
                primaryItemCount = items.count;

                SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
                for (id item in items) {
                    if (![item respondsToSelector:anchoredSel]) continue;
                    id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
                    NSArray *anchored = nil;
                    if ([anchoredRaw isKindOfClass:[NSSet class]])
                        anchored = [(NSSet *)anchoredRaw allObjects];
                    else if ([anchoredRaw isKindOfClass:[NSArray class]])
                        anchored = anchoredRaw;
                    if (anchored) anchoredContainerCount += anchored.count;
                }
                SpliceKit_log(@"[Captions][Native] Post-paste primary containedItems=%lu anchoredContainers=%lu",
                              (unsigned long)primaryItemCount, (unsigned long)anchoredContainerCount);

                // Collect NEW storyline titles only — pre-existing storylines are
                // excluded by pointer identity from the pre-paste snapshot.
                NSArray *titleInfos = SpliceKitCaption_newTitleInfos(seq, primary, prePasteStorylines);
                verifiedTitleCount = (int)titleInfos.count;
                if (!SpliceKitCaption_prepareGeneratedTextFields(titleInfos, seq)) {
                    [timingMismatches addObject:@{@"reason": @"textFieldsNotReady"}];
                    return;
                }

                double oneFrame = (double)MAX(fdN, 1) / (double)MAX(fdD, 1);
                double tolerance = oneFrame + 1e-6;
                NSUInteger expectedCount = expectedTitleFrameRanges.count;
                NSMutableArray<NSNumber *> *expectedStarts = [NSMutableArray arrayWithCapacity:expectedCount];
                NSMutableArray<NSNumber *> *expectedEnds = [NSMutableArray arrayWithCapacity:expectedCount];
                for (NSDictionary *expectedFrames in expectedTitleFrameRanges) {
                    [expectedStarts addObject:@([expectedFrames[@"startFrames"] longLongValue] * oneFrame)];
                    [expectedEnds addObject:@([expectedFrames[@"endFrames"] longLongValue] * oneFrame)];
                }

                // RANGE-BASED MATCHING: pair each expected entry with the closest
                // unmatched inserted title within tolerance. anchoredItems comes
                // from unordered NSSets, so enumeration order must never be used
                // to map titles to expectations.
                NSMutableDictionary<NSNumber *, NSNumber *> *matchForExpected = [NSMutableDictionary dictionary];
                NSMutableIndexSet *matchedActual = [NSMutableIndexSet indexSet];
                for (NSUInteger i = 0; i < expectedCount; i++) {
                    double expStart = expectedStarts[i].doubleValue;
                    double expEnd = expectedEnds[i].doubleValue;
                    double bestDist = INFINITY;
                    NSInteger bestJ = -1;
                    for (NSUInteger j = 0; j < titleInfos.count; j++) {
                        if ([matchedActual containsIndex:j]) continue;
                        double actStart = [titleInfos[j][@"start"] doubleValue];
                        double actEnd = [titleInfos[j][@"end"] doubleValue];
                        double dist = MAX(fabs(actStart - expStart), fabs(actEnd - expEnd));
                        if (dist <= tolerance && dist < bestDist) {
                            bestDist = dist;
                            bestJ = (NSInteger)j;
                        }
                    }
                    if (bestJ >= 0) {
                        [matchedActual addIndex:(NSUInteger)bestJ];
                        matchForExpected[@(i)] = @(bestJ);
                    }
                }

                // Apply text/position per matched pair; verify timing per pair.
                for (NSUInteger i = 0; i < expectedCount; i++) {
                    NSNumber *matchedNumber = matchForExpected[@(i)];
                    if (!matchedNumber) {
                        [timingMismatches addObject:@{
                            @"reason": @"missingTitle",
                            @"index": @(i),
                            @"expectedStart": expectedStarts[i],
                            @"expectedEnd": expectedEnds[i],
                        }];
                        continue;
                    }
                    NSUInteger j = matchedNumber.unsignedIntegerValue;
                    id title = titleInfos[j][@"title"];
                    double actualStart = [titleInfos[j][@"start"] doubleValue];
                    double actualEnd = [titleInfos[j][@"end"] doubleValue];

                    NSDictionary *entry = (i < runtimeEntries.count) ? runtimeEntries[i] : nil;
                    NSString *expectedText = entry[@"text"];
                    NSNumber *activeWordIndex = entry[@"activeWordIndex"];
                    NSArray *displayWords = [entry[@"words"] isKindOfClass:[NSArray class]] ? entry[@"words"] : nil;

                    if (expectedText.length > 0) {
                        @try {
                            BOOL didApplyText = NO;
                            if ([activeWordIndex isKindOfClass:[NSNumber class]] && displayWords.count > 0) {
                                NSAttributedString *highlighted =
                                    SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(
                                        displayWords, [activeWordIndex unsignedIntegerValue], s);
                                // Freshly pasted Motion titles can still be
                                // wiring their text channel. Use the same
                                // effect-value commit path as relaunch repair;
                                // the subsequent Position notification
                                // refreshes the rendered channel state.
                                didApplyText = SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(
                                    title, highlighted);
                            } else {
                                didApplyText = SpliceKitCaption_setGeneratorChannelText(title, expectedText, s);
                            }
                            if (didApplyText) {
                                textAppliedCount++;
                            } else {
                                // A setter returning normally is insufficient:
                                // Motion can silently retain its default
                                // placeholder while reporting the title object
                                // as valid. Reject the batch so generation never
                                // claims success with unverified caption text.
                                [timingMismatches addObject:@{
                                    @"reason": @"textMismatch",
                                    @"index": @(i),
                                    @"expectedText": expectedText ?: @"",
                                }];
                            }
                        } @catch (NSException *e) {
                            SpliceKit_log(@"[Captions][Native] Failed to apply text to %@: %@",
                                          SpliceKitCaption_describeObject(title), e.reason);
                        }
                    }

                    // Set position via Motion template channel hierarchy
                    if (needsPosition) {
                        if (SpliceKitCaption_applyGeneratorPositionYOffset(title, yOffset, YES)) {
                            positionAppliedCount++;
                        }
                    }

                    double expectedStart = expectedStarts[i].doubleValue;
                    double expectedEnd = expectedEnds[i].doubleValue;
                    double startError = fabs(actualStart - expectedStart);
                    double endError = fabs(actualEnd - expectedEnd);
                    if (startError > tolerance || endError > tolerance) {
                        [timingMismatches addObject:@{
                            @"reason": @"rangeMismatch",
                            @"index": @(i),
                            @"expectedStart": @(expectedStart),
                            @"actualStart": @(actualStart),
                            @"expectedEnd": @(expectedEnd),
                            @"actualEnd": @(actualEnd),
                            @"startErrorFrames": @(startError / oneFrame),
                            @"endErrorFrames": @(endError / oneFrame),
                        }];
                    } else {
                        verifiedTimingCount++;
                    }

                    // Verify first processed title's rendered text/font
                    if (!verifiedText) {
                        @try {
                            SEL effectSel = NSSelectorFromString(@"effect");
                            id genEffect = [title respondsToSelector:effectSel]
                                ? ((id (*)(id, SEL))objc_msgSend)(title, effectSel) : nil;
                            id cf = genEffect ? ((id (*)(id, SEL))objc_msgSend)(genEffect,
                                NSSelectorFromString(@"channelFolder")) : nil;
                            if (cf) {
                                Class chTextClass = objc_getClass("CHChannelText");
                                NSMutableArray *stack = [NSMutableArray arrayWithObject:cf];
                                while (stack.count > 0 && !verifiedText) {
                                    id node = stack.lastObject;
                                    [stack removeLastObject];
                                    if (chTextClass && [node isKindOfClass:chTextClass]) {
                                        SEL strSel = NSSelectorFromString(@"string");
                                        if ([node respondsToSelector:strSel]) {
                                            id str = ((id (*)(id, SEL))objc_msgSend)(node, strSel);
                                            if (str) verifiedText = [str description];
                                        }
                                        SEL asSel = NSSelectorFromString(@"attributedString");
                                        if ([node respondsToSelector:asSel]) {
                                            NSAttributedString *attrStr = ((id (*)(id, SEL))objc_msgSend)(node, asSel);
                                            if (attrStr && attrStr.length > 0) {
                                                NSDictionary *attrs = [attrStr attributesAtIndex:0 effectiveRange:NULL];
                                                NSFont *font = attrs[NSFontAttributeName];
                                                if (font) {
                                                    verifiedFontSize = font.pointSize;
                                                    verifiedFontFamily = font.familyName;
                                                }
                                            }
                                        }
                                    }
                                    SEL childSel = NSSelectorFromString(@"children");
                                    if ([node respondsToSelector:childSel]) {
                                        NSArray *ch = ((id (*)(id, SEL))objc_msgSend)(node, childSel);
                                        if ([ch isKindOfClass:[NSArray class]])
                                            [stack addObjectsFromArray:ch];
                                    }
                                }
                            }
                        } @catch (NSException *e) {}
                    }
                }

                // Inserted titles we could not account for
                for (NSUInteger j = 0; j < titleInfos.count; j++) {
                    if ([matchedActual containsIndex:j]) continue;
                    [timingMismatches addObject:@{
                        @"reason": @"unexpectedTitle",
                        @"actualStart": titleInfos[j][@"start"],
                        @"actualEnd": titleInfos[j][@"end"],
                    }];
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"[Captions] Post-process exception: %@\n%@",
                              e.reason, [[e callStackSymbols] componentsJoinedByString:@"\n"]);
            }
        });
    }
    BOOL timingVerificationFailed = pasteHandled && timingMismatches.count > 0;
    BOOL insertFailed = !pasteHandled || timingVerificationFailed;

    // TARGETED CLEANUP — pointer-based diffing means we only ever remove
    // objects we can positively attribute to this generation run.
    if (!insertFailed) {
        // SUCCESS: only now is it safe to remove superseded caption storylines.
        SpliceKit_executeOnMainThread(^{
            id sequence = SpliceKitCaption_currentSequence();
            if (!sequence || sequence != self.generationJobSequence) return;
            removedExistingCaptionCollections =
                SpliceKitCaption_removeSpecificStorylines(sequence, prePasteStorylines ?: @[]);
            if (removedExistingCaptionCollections > 0) {
                SpliceKit_log(@"[Captions][Native] Removed %lu superseded caption storyline(s) after successful paste",
                              (unsigned long)removedExistingCaptionCollections);
            }
        });
    } else {
        if (timingVerificationFailed) {
            SpliceKit_log(@"[Captions][Timing] Rejecting inserted captions: %@", timingMismatches);
        }
        // ROLLBACK: remove ONLY newly inserted storylines (anything not in the
        // pre-paste snapshot). The user's previous captions stay untouched.
        __block NSUInteger rolledBackStorylines = 0;
        SpliceKit_executeOnMainThread(^{
            id sequence = SpliceKitCaption_currentSequence();
            if (!sequence || sequence != self.generationJobSequence) return;
            NSArray *nowCollections = SpliceKitCaption_allAnchoredCollections(sequence);
            NSMutableArray *newCollections = [NSMutableArray array];
            for (id collection in nowCollections) {
                if (!SpliceKitCaption_arrayContainsPointer(prePasteStorylines ?: @[], collection)) {
                    [newCollections addObject:collection];
                }
            }
            rolledBackStorylines = SpliceKitCaption_removeSpecificStorylines(sequence, newCollections);
            if (rolledBackStorylines > 0) {
                SpliceKit_log(@"[Captions][Native] Rollback removed %lu newly inserted storyline(s)",
                              (unsigned long)rolledBackStorylines);
            }
        });
        debugInfo[@"rolledBackStorylineCount"] = @(rolledBackStorylines);
        pasteHandled = NO;
    }

    // Close the undo group (insertion + verification edits + old-caption removal
    // all collapse into a single undoable "SpliceKit Captions" action).
    if (undoGroupOpened) {
        SpliceKit_executeOnMainThread(^{
            id um = generationUndoManager;
            SEL endSel = NSSelectorFromString(@"endUndoGrouping");
            if (!um || ![um respondsToSelector:endSel]) return;
            @try {
                ((void (*)(id, SEL))objc_msgSend)(um, endSel);
                SpliceKit_log(@"[Captions][Native] Undo group closed");
            } @catch (NSException *e) {
                SpliceKit_log(@"[Captions][Native] Failed to close undo group: %@", e.reason);
            }
        });
    }

    // RESTORE CLIPBOARD — generation is finished with the pasteboard payload.
    if (savedClipboard.count > 0) {
        SpliceKit_executeOnMainThread(^{
            SpliceKitCaption_restorePasteboardContents([NSPasteboard generalPasteboard], savedClipboard);
        });
    }

    SpliceKit_log(@"[Captions] Verified: %d connected titles (%d built), text='%@', fontSize=%.1f, position=%d, timing=%lu",
                  verifiedTitleCount, titleCount, verifiedText ?: @"(none)", verifiedFontSize,
                  positionAppliedCount, (unsigned long)verifiedTimingCount);
    debugInfo[@"pasteHandled"] = @(pasteHandled);
    debugInfo[@"pasteTarget"] = pasteTarget ?: @"(nil)";
    debugInfo[@"pasteAttempts"] = @(pasteAttempts);
    if (pasteboardTypes) debugInfo[@"pasteboardTypes"] = pasteboardTypes;
    debugInfo[@"postPastePrimaryItemCount"] = @(primaryItemCount);
    debugInfo[@"postPasteAnchoredContainerCount"] = @(anchoredContainerCount);
    debugInfo[@"prePasteExistingStorylines"] = @((prePasteStorylines).count);
    debugInfo[@"removedExistingCaptionCollections"] = @(removedExistingCaptionCollections);
    debugInfo[@"verifiedTitleCount"] = @(verifiedTitleCount);
    debugInfo[@"textAppliedCount"] = @(textAppliedCount);
    debugInfo[@"positionAppliedCount"] = @(positionAppliedCount);
    debugInfo[@"verifiedTimingCount"] = @(verifiedTimingCount);
    if (timingMismatches.count > 0) debugInfo[@"timingMismatches"] = timingMismatches;
    if (verifiedText) {
        debugInfo[@"verification"] = @{
            @"text": verifiedText,
            @"fontSize": @(verifiedFontSize),
            @"fontFamily": verifiedFontFamily ?: @"unknown",
        };
    }
    if (warnings.count > 0) debugInfo[@"warnings"] = warnings;
    SpliceKitCaption_writeJSONDebugFile(debugInfo, debugPath, @"native caption debug JSON");

    BOOL wordHighlightMode = (s.wordByWordHighlight && s.highlightColor != nil);

    NSMutableDictionary *result = [@{
        @"status": pasteHandled ? @"ok" : @"error",
        // Verified counts — what actually landed and processed on the timeline.
        @"insertedCount": @(verifiedTitleCount),
        @"builtTitleCount": @(titleCount),
        @"expectedEntryCount": @(titleCount),
        @"wordHighlight": @(wordHighlightMode),
        @"pasteHandled": @(pasteHandled),
        @"message": [NSString stringWithFormat:@"Added %d captions to timeline", verifiedTitleCount],
        @"importMethod": @"nativeStorylinePasteboard",
        @"nativePasteboardPath": nativePath,
        @"nativeArchivePath": archivePath,
        @"nativeXMLPath": xmlDebugPath,
        @"debugPath": debugPath,
    } mutableCopy];

    if (!pasteHandled) {
        result[@"error"] = timingVerificationFailed
            ? @"Caption verification failed; the incorrect caption storyline was removed. Previous captions were preserved."
            : @"pasteAnchored did not land any captions on the timeline. Previous captions were preserved.";
    }
    if (warnings.count > 0) {
        result[@"warnings"] = [warnings copy];
    }
    if (removedExistingCaptionCollections > 0) {
        result[@"removedExistingCaptionCollections"] = @(removedExistingCaptionCollections);
    }
    if (textAppliedCount > 0) {
        result[@"textAppliedCount"] = @(textAppliedCount);
    } else if (verifiedTitleCount > 0) {
        result[@"warning"] = @"Captions landed but text application failed for every title";
        SpliceKit_log(@"[Captions][Native] WARNING: %@",
                      result[@"warning"]);
    }
    if (needsPosition && positionAppliedCount > 0) {
        result[@"positionApplied"] = @(positionAppliedCount);
        result[@"positionY"] = @(yOffset);
    }
    if (verifiedText) {
        result[@"verification"] = @{
            @"text": verifiedText,
            @"fontSize": @(verifiedFontSize),
            @"fontFamily": verifiedFontFamily ?: @"unknown",
            @"connectedTitleCount": @(verifiedTitleCount),
        };
    }

    return result;
}

- (NSString *)textStyleXMLWithID:(NSString *)tsID color:(NSColor *)color isHighlight:(BOOL)highlight {
    SpliceKitCaptionStyle *s = self.style;
    NSMutableString *xml = [NSMutableString string];
    [xml appendFormat:@"<text-style-def id=\"%@\"><text-style", tsID];

    // FCPXML requires font FAMILY names (e.g. "Futura"), not PostScript names ("Futura-Bold").
    // Using PostScript names causes FCP to fall back to Helvetica 6.0 defaults.
    // Resolve the family name from NSFont.
    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    // Strip any face suffix that might remain (e.g. "Futura-Bold" → "Futura")
    if ([familyName containsString:@"-"]) {
        familyName = [familyName componentsSeparatedByString:@"-"].firstObject;
    }

    [xml appendFormat:@" font=\"%@\"", SpliceKitCaption_escapeXML(familyName)];
    [xml appendFormat:@" fontSize=\"%.0f\"", s.fontSize];
    [xml appendFormat:@" fontColor=\"%@\"", SpliceKitCaption_colorToFCPXML(color)];
    if (s.outlineColor && s.outlineWidth > 0) {
        [xml appendFormat:@" strokeColor=\"%@\" strokeWidth=\"%.2f\"",
            SpliceKitCaption_colorToFCPXML(s.outlineColor), s.outlineWidth];
    }
    [xml appendString:@" alignment=\"center\""];
    [xml appendString:@"/></text-style-def>"];
    return xml;
}

- (CGFloat)yOffsetForPosition {
    return [self yOffsetForStyle:self.style];
}

// Content Position Y for the FCPXML <param> element (Motion template coordinate space).
// This is different from yOffsetForPosition which uses FFCutawayEffects transform space.
// The Basic Title template uses a fixed Motion reference coordinate for bottom.
- (CGFloat)contentPositionYForFCPXML {
    switch (self.style.position) {
        case SpliceKitCaptionPositionBottom: return -236.0;
        case SpliceKitCaptionPositionCenter: return 0;
        case SpliceKitCaptionPositionTop: return 345.6;
        case SpliceKitCaptionPositionCustom:
            return SpliceKitCaption_clampedPositionY(self.style.customYOffset, self.videoHeight);
    }
    return -236.0;
}

// Returns FCPXML <param> string for Content Position, or empty string for center.
- (NSString *)contentPositionParamXML {
    CGFloat y = [self contentPositionYForFCPXML];
    if (fabs(y) < 1.0) return @""; // center — no param needed
    return [NSString stringWithFormat:
        @"<param name=\"Content Position\" key=\"9999/10003/1/100/101\" value=\"0 %.0f\"/>\n", y];
}

- (NSString *)animationXMLForSegmentDuration:(double)segDur isFirstWord:(BOOL)isFirst isLastWord:(BOOL)isLast {
    return @"";
}

#pragma mark - Word-Progress Caption Generation

// Compute Custom Speed keyframe XML for a segment's words.
// Progress = (i+1)/N, capped at 0.999. Hold keyframes during inter-word gaps.
- (NSString *)wordProgressKeyframesForSegment:(SpliceKitCaptionSegment *)seg {
    NSUInteger N = seg.words.count;
    if (N == 0) return @"";
    int fdN = self.fdNum, fdD = self.fdDen;
    NSMutableString *kf = [NSMutableString string];
    [kf appendString:@"<keyframeAnimation>\n"];

    // Initial keyframe at segment start
    [kf appendFormat:@"                                            "
        @"<keyframe time=\"%@\" value=\"0\" curve=\"linear\"/>\n",
        SpliceKitCaption_durRational(seg.startTime, fdN, fdD)];

    for (NSUInteger i = 0; i < N; i++) {
        SpliceKitTranscriptWord *w = seg.words[i];
        double progress = (i == N - 1) ? 0.999
            : MIN(floor((double)(i + 1) / (double)N * 1000.0) / 1000.0, 0.999);

        // Jump to this word's progress at word start
        [kf appendFormat:@"                                            "
            @"<keyframe time=\"%@\" value=\"%.3f\" curve=\"linear\"/>\n",
            SpliceKitCaption_durRational(w.startTime, fdN, fdD), progress];

        // Hold during silence gap before next word
        if (i < N - 1 && seg.words[i + 1].startTime - w.endTime > 0.01) {
            [kf appendFormat:@"                                            "
                @"<keyframe time=\"%@\" value=\"%.3f\" curve=\"linear\"/>\n",
                SpliceKitCaption_durRational(w.endTime, fdN, fdD), progress];
        }
    }
    [kf appendString:@"                                        </keyframeAnimation>"];
    return kf;
}

// Build a base64 JSON blob with per-word timing data for the legacy re-edit payload.
- (NSString *)wordProgressBase64ForSegment:(SpliceKitCaptionSegment *)seg {
    SpliceKitCaptionStyle *s = self.style;
    NSUInteger N = seg.words.count;
    if (N == 0) return @"";
    int fdN = self.fdNum, fdD = self.fdDen;

    NSMutableArray *wordDicts = [NSMutableArray arrayWithCapacity:N];
    for (NSUInteger i = 0; i < N; i++) {
        SpliceKitTranscriptWord *w = seg.words[i];
        double pct = (i == N - 1) ? 0.999
            : MIN(floor((double)(i + 1) / (double)N * 1000.0) / 1000.0, 0.999);
        [wordDicts addObject:@{
            @"Text": w.text ?: @"",
            @"StartTime": SpliceKitCaption_durRational(w.startTime, fdN, fdD),
            @"EndTime": SpliceKitCaption_durRational(w.endTime, fdN, fdD),
            @"RawStartTime": [NSString stringWithFormat:@"%d/100s", (int)round(w.startTime * 100)],
            @"RawEndTime": [NSString stringWithFormat:@"%d/100s", (int)round(w.endTime * 100)],
            @"Percent": [NSString stringWithFormat:@"%.6f", pct],
            @"Data": @{@"DashedWord": @"0", @"LastWordInSentence": @"0"},
        }];
    }

    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *f = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *family = f ? f.familyName : fontName;
    if ([family containsString:@"-"]) family = [family componentsSeparatedByString:@"-"].firstObject;

    NSDictionary *blob = @{
        @"Version": @1, @"Type": @"1", @"Language": @"english",
        @"StartTime": SpliceKitCaption_durRational(seg.startTime, fdN, fdD),
        @"Words": wordDicts,
        @"Style": @{
            @"TextSize": @((int)s.fontSize), @"FontFamily": family,
            @"FontName": fontName, @"FontFace": s.fontFace ?: @"Regular",
            @"FillColor": SpliceKitCaption_colorToFCPXML(s.textColor),
            @"StrokeColor": s.outlineColor ? SpliceKitCaption_colorToFCPXML(s.outlineColor) : @"",
            @"WordByWord": @YES, @"TemplateName": @"Basic Title",
            @"PositionY": @(-35), @"LineCount": @1, @"TextWidth": @0.6,
            @"Uppercase": @(s.allCaps), @"Lowercase": @NO,
            @"AnimationIn": @YES, @"AnimationOut": @YES, @"HidePunctuation": @NO,
        },
        @"Id": [NSString stringWithFormat:@"%.0f.%u",
                [[NSDate date] timeIntervalSince1970] * 1000, arc4random() % 1000],
    };

    NSData *json = [NSJSONSerialization dataWithJSONObject:blob
                                                  options:NSJSONWritingSortedKeys | NSJSONWritingPrettyPrinted
                                                    error:nil];
    return json ? [json base64EncodedStringWithOptions:0] : @"";
}

// Generate one <title> XML element with word-progress params.
// Only emits the 3 params used by the legacy word-progress title format
// (Position, Opacity, Custom Speed).
// All other behavior params (Animate=Word, highlight colors, etc.) are template defaults.
- (NSString *)wordProgressTitleXMLForSegment:(SpliceKitCaptionSegment *)seg
                                   tsCounter:(int *)tsCounter
                                      indent:(NSString *)indent
                                        lane:(NSString *)lane {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    double segDur = MAX(seg.duration, 0.1);
    NSString *text = s.allCaps ? [seg.text uppercaseString] : seg.text;
    NSString *offsetStr = SpliceKitCaption_durRational(seg.startTime, fdN, fdD);
    NSString *durStr = SpliceKitCaption_durRational(segDur, fdN, fdD);

    // Position Y from the legacy moti height mapping (motiHeight * posY / 100)
    CGFloat posY = -236;  // default lower-third position matching the caption panel
    if (self.style.position == SpliceKitCaptionPositionCenter) posY = 0;
    else if (self.style.position == SpliceKitCaptionPositionTop) posY = 756;
    else if (self.style.position == SpliceKitCaptionPositionCustom) posY = self.style.customYOffset;

    // Resolve font
    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    if ([familyName containsString:@"-"]) familyName = [familyName componentsSeparatedByString:@"-"].firstObject;
    NSString *fontFace = s.fontFace ?: @"Regular";
    NSString *fontColorStr = SpliceKitCaption_colorToFCPXML(s.textColor);

    // Highlight color for strokeColor (template uses it for the glow effect)
    NSColor *hilite = s.highlightColor ?: [NSColor yellowColor];
    NSString *hiliteStr = SpliceKitCaption_colorToFCPXML(hilite);

    // Text style IDs
    int base = (*tsCounter);
    NSString *tsVis = [NSString stringWithFormat:@"ts%d", base];
    NSString *tsPunct = [NSString stringWithFormat:@"ts%d", base + 1];
    NSString *tsHidden = [NSString stringWithFormat:@"ts%d", base + 2];
    *tsCounter = base + 3;

    // Split trailing punctuation
    NSString *mainText = text, *punctText = @"";
    if (text.length > 1) {
        unichar last = [text characterAtIndex:text.length - 1];
        if (last == '.' || last == ',' || last == '!' || last == '?' || last == ';' || last == ':') {
            mainText = [text substringToIndex:text.length - 1];
            punctText = [text substringFromIndex:text.length - 1];
        }
    }

    // Keyframes and blob
    NSString *kfXML = [self wordProgressKeyframesForSegment:seg];
    NSString *b64 = [self wordProgressBase64ForSegment:seg];

    // Fade-out times
    double fadeStart = MAX(seg.endTime - kWP_FadeOutDuration, seg.startTime);
    NSString *fadeStartStr = SpliceKitCaption_durRational(fadeStart, fdN, fdD);
    NSString *fadeEndStr = SpliceKitCaption_durRational(seg.endTime, fdN, fdD);

    NSMutableString *xml = [NSMutableString string];
    NSString *laneAttr = lane ? [NSString stringWithFormat:@" lane=\"%@\"", lane] : @"";

    // <title> — use start="3600s" (FCP standard for Motion titles)
    [xml appendFormat:@"%@<title ref=\"r2\"%@ offset=\"%@\" name=\"%@\" duration=\"%@\" start=\"3600s\">\n",
        indent, laneAttr, offsetStr, SpliceKitCaption_escapeXML(text), durStr];

    // Param 1: Content Position (in Motion template coordinate space)
    [xml appendFormat:@"%@    <param name=\"Content Position\" key=\"%@\" value=\"0 %.0f\"/>\n",
        indent, kWP_ContentPositionKey, posY];

    // Param 2: Content Opacity (fade-out at end)
    [xml appendFormat:@"%@    <param name=\"Content Opacity\" key=\"%@\">\n", indent, kWP_ContentOpacityKey];
    [xml appendFormat:@"%@        <keyframeAnimation>\n", indent];
    [xml appendFormat:@"%@            <keyframe time=\"%@\" value=\"1\" curve=\"linear\"/>\n", indent, fadeStartStr];
    [xml appendFormat:@"%@            <keyframe time=\"%@\" value=\"0\" curve=\"linear\"/>\n", indent, fadeEndStr];
    [xml appendFormat:@"%@        </keyframeAnimation>\n", indent];
    [xml appendFormat:@"%@    </param>\n", indent];

    // Param 3: Custom Speed (word-progress keyframes)
    [xml appendFormat:@"%@    <param name=\"Custom Speed\" key=\"%@\">\n", indent, kWP_CustomSpeedKey];
    [xml appendFormat:@"%@        %@\n", indent, kfXML];
    [xml appendFormat:@"%@    </param>\n", indent];

    // Visible text
    [xml appendFormat:@"%@    <text>\n", indent];
    [xml appendFormat:@"%@        <text-style ref=\"%@\">%@</text-style>\n",
        indent, tsVis, SpliceKitCaption_escapeXML(mainText)];
    if (punctText.length > 0) {
        [xml appendFormat:@"%@        <text-style ref=\"%@\">%@</text-style>\n",
            indent, tsPunct, SpliceKitCaption_escapeXML(punctText)];
    }
    [xml appendFormat:@"%@    </text>\n", indent];

    // Hidden text (base64 JSON blob for re-editing)
    if (b64.length > 0) {
        [xml appendFormat:@"%@    <text>\n", indent];
        [xml appendFormat:@"%@        <text-style ref=\"%@\">%@</text-style>\n", indent, tsHidden, b64];
        [xml appendFormat:@"%@    </text>\n", indent];
    }

    // Text style definitions
    [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsVis];
    [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" fontFace=\"%@\" "
        @"fontColor=\"%@\" strokeColor=\"%@\" strokeWidth=\"0\" "
        @"shadowColor=\"0 0 0 0.1947\" kerning=\"-3.2\" alignment=\"center\">\n",
        indent, SpliceKitCaption_escapeXML(familyName), s.fontSize, fontFace, fontColorStr, hiliteStr];
    [xml appendFormat:@"%@            <param name=\"MotionSimpleValues\" key=\"MotionTextStyle:SimpleValues\">\n", indent];
    [xml appendFormat:@"%@                <param name=\"motionTextTracking\" key=\"tracking\" value=\"-3.2\"/>\n", indent];
    [xml appendFormat:@"%@            </param>\n", indent];
    [xml appendFormat:@"%@        </text-style>\n", indent];
    [xml appendFormat:@"%@    </text-style-def>\n", indent];
    if (punctText.length > 0) {
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsPunct];
        [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" fontFace=\"%@\" "
            @"fontColor=\"%@\" strokeColor=\"%@\" strokeWidth=\"0\" "
            @"shadowColor=\"0 0 0 0.1947\" alignment=\"center\"/>\n",
            indent, SpliceKitCaption_escapeXML(familyName), s.fontSize, fontFace, fontColorStr, hiliteStr];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];
    }
    if (b64.length > 0) {
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsHidden];
        [xml appendFormat:@"%@        <text-style font=\"Saira\" fontSize=\"6\" fontFace=\"Regular\" "
            @"fontColor=\"0.946308 0.946308 1 1\" alignment=\"center\"/>\n", indent];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];
    }

    [xml appendFormat:@"%@</title>\n", indent];
    return xml;
}

// Generate a single segment-level title with an explicit offset in the spine.
// This avoids spacer gaps and produces the same kind of compact connected
// storyline structure that FCP serializes for dragged/pasted title storylines.
- (NSString *)segmentTitleXMLForSegment:(SpliceKitCaptionSegment *)seg
                              tsCounter:(int *)tsCounter
                                 indent:(NSString *)indent
                                   lane:(NSString *)lane {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    double segDur = MAX(seg.duration, 0.1);
    NSString *text = s.allCaps ? [seg.text uppercaseString] : seg.text;
    NSString *offsetStr = SpliceKitCaption_durRational(seg.startTime, fdN, fdD);
    NSString *durStr = SpliceKitCaption_durRational(segDur, fdN, fdD);
    NSString *tsID = [NSString stringWithFormat:@"ts%d", (*tsCounter)++];
    NSString *tsDef = [self textStyleXMLWithID:tsID color:s.textColor isHighlight:NO];
    NSString *laneAttr = lane ? [NSString stringWithFormat:@" lane=\"%@\"", lane] : @"";

    NSMutableString *xml = [NSMutableString string];
    [xml appendFormat:@"%@<title ref=\"r2\"%@ offset=\"%@\" name=\"Cap%03lu\" duration=\"%@\" start=\"3600s\">\n",
        indent, laneAttr, offsetStr, (unsigned long)seg.segmentIndex + 1, durStr];
    NSString *posParam = [self contentPositionParamXML];
    if (posParam.length > 0) [xml appendFormat:@"%@    %@", indent, posParam];
    [xml appendFormat:@"%@    <text><text-style ref=\"%@\">%@</text-style></text>\n",
        indent, tsID, SpliceKitCaption_escapeXML(text)];
    [xml appendFormat:@"%@    %@\n", indent, tsDef];
    [xml appendFormat:@"%@</title>\n", indent];
    return xml;
}

// Generate per-word highlight titles for a segment using Basic Title.
// One <title> per word timing — all words visible, active word highlighted.
- (NSString *)wordHighlightTitlesForSegment:(SpliceKitCaptionSegment *)seg
                                  tsCounter:(int *)tsCounter
                                     indent:(NSString *)indent
                                       lane:(NSString *)lane {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    NSArray<SpliceKitTranscriptWord *> *words = seg.words;
    if (words.count == 0) return @"";

    // Resolve font family (FCPXML needs family name, not PostScript name)
    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    if ([familyName containsString:@"-"])
        familyName = [familyName componentsSeparatedByString:@"-"].firstObject;

    // Basic Title's coordinate system renders text larger than the custom template.
    // Scale to ~2/3 for equivalent visual size at 1080p.
    CGFloat fontSize = round(s.fontSize * 0.67);

    NSColor *hilite = s.highlightColor ?: [NSColor yellowColor];
    NSString *highlightColorStr = SpliceKitCaption_colorToFCPXML(hilite);
    NSString *baseColorStr = SpliceKitCaption_colorToFCPXML(s.textColor);

    NSMutableString *xml = [NSMutableString string];
    NSString *laneAttr = lane ? [NSString stringWithFormat:@" lane=\"%@\"", lane] : @"";

    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];

        // Title starts when this word starts, ends when next word starts (or segment ends)
        double titleStart = word.startTime;
        double titleEnd = (i + 1 < words.count)
            ? SpliceKitCaption_wordDisplayEnd(word.endTime, words[i + 1].startTime, 0.45) : seg.endTime;
        if (!isfinite(titleEnd) || titleEnd <= titleStart) {
            titleEnd = titleStart + ((double)MAX(fdN, 1) / (double)MAX(fdD, 1));
        }
        long long startFrames = SpliceKitCaption_frameCountForSeconds(titleStart, fdN, fdD, YES);
        long long endFrames = SpliceKitCaption_frameCountForSeconds(titleEnd, fdN, fdD, NO);
        if (endFrames <= startFrames) endFrames = startFrames + 1;
        long long durationFrames = MAX(endFrames - startFrames, 1);

        NSString *offsetStr = SpliceKitCaption_frameRational(startFrames, fdN, fdD);
        NSString *durStr = SpliceKitCaption_frameRational(durationFrames, fdN, fdD);

        int tsBase = (*tsCounter);
        NSString *tsH = [NSString stringWithFormat:@"ts%d", tsBase];
        NSString *tsB = [NSString stringWithFormat:@"ts%d", tsBase + 1];
        *tsCounter = tsBase + 2;

        [xml appendFormat:@"%@<title ref=\"r2\"%@ offset=\"%@\" name=\"Cap%03lu-%lu\" "
            @"duration=\"%@\" start=\"3600s\">\n",
            indent, laneAttr, offsetStr,
            (unsigned long)seg.segmentIndex + 1, (unsigned long)i + 1, durStr];

        // Emit one canonical Position parameter. The old hardcoded legacy key
        // made FCP export an outer and inner transform, which could move every
        // title offscreen.
        NSString *posParam = [self contentPositionParamXML];
        if (posParam.length > 0) [xml appendFormat:@"%@    %@", indent, posParam];

        // Text with per-word highlighting: only the active word gets the
        // highlight color; all other words stay at the base color.
        [xml appendFormat:@"%@    <text>\n", indent];
        for (NSUInteger j = 0; j < words.count; j++) {
            NSString *w = s.allCaps ? [words[j].text uppercaseString] : words[j].text;
            NSString *ref = (j == i) ? tsH : tsB;
            NSString *space = (j > 0) ? @" " : @"";
            [xml appendFormat:@"%@        <text-style ref=\"%@\">%@%@</text-style>\n",
                indent, ref, space, SpliceKitCaption_escapeXML(w)];
        }
        [xml appendFormat:@"%@    </text>\n", indent];

        // Drop shadow: black, 70% opacity, blur 2.43, distance 5, angle 315°
        // Shadow offset from polar: 5*cos(315°)=3.54, 5*sin(315°)=-3.54
        NSString *shadowAttrs = @" shadowColor=\"0 0 0 0.7\" shadowOffset=\"3.54 -3.54\" shadowBlurRadius=\"2.43\"";

        // Highlight text-style
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsH];
        [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
            @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
            indent, SpliceKitCaption_escapeXML(familyName), fontSize, highlightColorStr, shadowAttrs];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];

        // Base text-style
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsB];
        [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
            @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
            indent, SpliceKitCaption_escapeXML(familyName), fontSize, baseColorStr, shadowAttrs];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];

        [xml appendFormat:@"%@</title>\n", indent];
    }

    return xml;
}

// Generate a single title for one word position in a segment (spine-only format, no lane).
- (NSString *)wordHighlightTitleForSegment:(SpliceKitCaptionSegment *)seg
                                 wordIndex:(NSUInteger)i
                                 tsCounter:(int *)tsCounter
                                    indent:(NSString *)indent
                                  duration:(double)titleDur {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    NSArray<SpliceKitTranscriptWord *> *words = seg.words;
    if (i >= words.count) return @"";

    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    if ([familyName containsString:@"-"])
        familyName = [familyName componentsSeparatedByString:@"-"].firstObject;

    CGFloat fontSize = round(s.fontSize * 0.67);
    NSColor *hilite = s.highlightColor ?: [NSColor yellowColor];
    NSString *highlightColorStr = SpliceKitCaption_colorToFCPXML(hilite);
    NSString *baseColorStr = SpliceKitCaption_colorToFCPXML(s.textColor);
    NSString *durStr = SpliceKitCaption_durRational(titleDur, fdN, fdD);
    NSString *shadowAttrs = @" shadowColor=\"0 0 0 0.7\" shadowOffset=\"3.54 -3.54\" shadowBlurRadius=\"2.43\"";

    int tsBase = (*tsCounter);
    NSString *tsH = [NSString stringWithFormat:@"ts%d", tsBase];
    NSString *tsB = [NSString stringWithFormat:@"ts%d", tsBase + 1];
    *tsCounter = tsBase + 2;

    NSMutableString *xml = [NSMutableString string];

    [xml appendFormat:@"%@<title ref=\"r2\" name=\"Cap%03lu-%lu\" duration=\"%@\" start=\"3600s\">\n",
        indent, (unsigned long)seg.segmentIndex + 1, (unsigned long)i + 1, durStr];

    // Content Position param — baked into FCPXML so every title gets it
    NSString *posParam = [self contentPositionParamXML];
    if (posParam.length > 0) [xml appendFormat:@"%@    %@", indent, posParam];
    // NOTE: Do NOT add <adjust-transform> here — it crashes FCP's FCPXML parser
    // when combined with multiple <text-style ref> elements (word-highlight mode).
    // Content Position param handles positioning for word-highlight titles.

    // Text with per-word highlighting
    [xml appendFormat:@"%@    <text>\n", indent];
    for (NSUInteger j = 0; j < words.count; j++) {
        NSString *w = s.allCaps ? [words[j].text uppercaseString] : words[j].text;
        NSString *ref = (j == i) ? tsH : tsB;
        NSString *space = (j > 0) ? @" " : @"";
        [xml appendFormat:@"%@        <text-style ref=\"%@\">%@%@</text-style>\n",
            indent, ref, space, SpliceKitCaption_escapeXML(w)];
    }
    [xml appendFormat:@"%@    </text>\n", indent];

    // Text style defs with drop shadow
    [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsH];
    [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
        @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
        indent, SpliceKitCaption_escapeXML(familyName), fontSize, highlightColorStr, shadowAttrs];
    [xml appendFormat:@"%@    </text-style-def>\n", indent];
    [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsB];
    [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
        @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
        indent, SpliceKitCaption_escapeXML(familyName), fontSize, baseColorStr, shadowAttrs];
    [xml appendFormat:@"%@    </text-style-def>\n", indent];

    [xml appendFormat:@"%@</title>\n", indent];
    return xml;
}

#pragma mark - FCPXML Builder Helpers

// Build the FCPXML document skeleton (resources + opening tags).
// Returns the gap anchor's duration string for use in closing tags.
- (NSMutableString *)buildFCPXMLHeader:(NSString *)projectName
                          totalDuration:(double)totalDuration
                              titleCount:(int *)outTitleCount
                              tsCounter:(int *)outTsCounter {
    int fdN = self.fdNum, fdD = self.fdDen;
    NSString *fmtId = @"r1";
    NSString *totalDurStr = SpliceKitCaption_durRational(totalDuration, fdN, fdD);
    NSString *titleEffectId = @"r2";

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.11\">\n"];
    // Drag-compatible FCPXML: <spine> at root level, no library/event/project wrapper.
    // This format is accepted by FCP's proFFPasteboardUTI drag handler and
    // anchorWithPasteboard:, inserting directly as a connected storyline.
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat%dx%dp%d\" "
        @"frameDuration=\"%d/%ds\" width=\"%d\" height=\"%d\"/>\n",
        fmtId, self.videoWidth, self.videoHeight, (int)round(self.frameRate),
        fdN, fdD, self.videoWidth, self.videoHeight];
    // Use FCP's built-in Basic Title — available on all installations.
    [xml appendString:@"        <effect id=\"r2\" name=\"Basic Title\" "
        @"uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n"];
    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <spine>\n"];

    *outTitleCount = 0;
    *outTsCounter = 1;
    return xml;
}

- (void)appendFCPXMLFooter:(NSMutableString *)xml {
    // Close spine + fcpxml (drag format — no library/event/project wrapper)
    [xml appendString:@"    </spine>\n"];
    [xml appendString:@"</fcpxml>\n"];
}

// Build word-level FCPXML using the legacy word-progress approach:
// one title per segment with Custom Speed keyframes for word-by-word animation.
// Saved to /tmp for manual import / debugging.
- (NSString *)buildWordLevelFCPXML {
    double totalDuration = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        if (seg.endTime > totalDuration) totalDuration = seg.endTime;
    }
    totalDuration += 1.0;

    int fdN = self.fdNum, fdD = self.fdDen;
    NSString *totalDurStr = SpliceKitCaption_durRational(totalDuration, fdN, fdD);

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.14\">\n"];
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"r1\" name=\"FFVideoFormat%dx%dp%d\" "
        @"frameDuration=\"%d/%ds\" width=\"%d\" height=\"%d\"/>\n",
        self.videoWidth, self.videoHeight, (int)round(self.frameRate),
        fdN, fdD, self.videoWidth, self.videoHeight];
    [xml appendString:@"        <effect id=\"r2\" name=\"Basic Title\" "
        @"uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n"];
    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <spine>\n"];

    int tsCounter = 1, titleCount = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        [xml appendString:[self wordProgressTitleXMLForSegment:seg
                                                    tsCounter:&tsCounter
                                                       indent:@"        "
                                                         lane:nil]];
        titleCount++;
    }

    [xml appendString:@"    </spine>\n"];
    [xml appendString:@"</fcpxml>\n"];

    SpliceKit_log(@"[Captions] Built word-progress FCPXML: %d titles, %lu bytes",
                  titleCount, (unsigned long)xml.length);
    return xml;
}

#pragma mark - Import Pipeline (polling-based)

// Poll a condition on the main thread. Blocks the calling (background) thread.
// Returns YES if condition became true before timeout, NO on timeout.
- (NSDictionary *)generateCaptions {
    // Load persisted words before reserving the generation slot. The worker
    // later sets status=generating, and ensurePersistedStateLoaded deliberately
    // refuses to mutate state during an active job.
    [self ensurePersistedStateLoaded];
    // Re-entrancy guard: two concurrent generates interleave remove/paste on
    // FCP's timeline; generating while a transcription is in flight races on
    // mutableWords. Reject with an explicit busy status instead.
    @synchronized (self) {
        if (self.generationInFlight) {
            SpliceKit_log(@"[Captions] generateCaptions rejected — generation already in flight");
            return @{@"status": @"busy",
                     @"error": @"Caption generation already in progress — poll captions.getState until it finishes"};
        }
        if (self.transcriptionInFlight || self.status == SpliceKitCaptionStatusTranscribing) {
            SpliceKit_log(@"[Captions] generateCaptions rejected — transcription in flight");
            return @{@"status": @"busy",
                     @"error": @"Transcription is still in progress — poll captions.getState until status becomes ready"};
        }
    }

    // Snapshot capture and PCM validation can wait for FCP's main run loop;
    // never hold the panel monitor while doing either operation.
    NSDictionary *snapshot = [self captureCaptionTimelineSnapshot];
    if (!snapshot[@"sequence"]) {
        return [self recordGenerationOutcome:@{@"status": @"error",
                 @"error": @"No active timeline. Open a project first."}];
    }
    if ([snapshot[@"fingerprint"] length] == 0) {
        return [self recordGenerationOutcome:@{@"status": @"error",
                 @"error": @"Could not capture an immutable timeline fingerprint. Caption generation was not started."}];
    }
    BOOL needsAudioValidation = (self.mutableWords.count > 0);
    NSString *storedAudioFingerprint = self.transcribedAudioFingerprint;
    if (needsAudioValidation && storedAudioFingerprint.length == 0) {
        return [self recordGenerationOutcome:@{@"status": @"error",
                 @"error": @"This transcript predates audio identity tracking. Transcribe once to validate it before generating captions."}];
    }

    // Reserve the generation slot before validation so style/engine changes
    // are rejected for the whole validation and generation lifetime.
    @synchronized (self) {
        if (self.generationInFlight || self.transcriptionInFlight ||
            self.status == SpliceKitCaptionStatusTranscribing) {
            return @{@"status": @"busy",
                     @"error": @"Caption processing started while the timeline snapshot was being captured"};
        }
        self.generationJobSequence = snapshot[@"sequence"];
        self.generationJobSequenceKey = snapshot[@"sequenceKey"];
        self.generationJobFingerprint = snapshot[@"fingerprint"];
        self.generationInFlight = YES;
        self.status = SpliceKitCaptionStatusGenerating;
    }

    NSDictionary *result = nil;
    @try {
        if (needsAudioValidation) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.stringValue = @"Validating cached timeline audio...";
            });
            // The FCP exporter fingerprint includes visual/title graph state.
            // Validate the cached transcript against the rendered PCM mix so a
            // style-only regeneration can reuse words while real audio edits
            // still require a new transcription. This render performs no ASR.
            double validationDuration = 0;
            double validationRate = 0;
            int64_t validationSamples = 0;
            NSString *currentAudioFingerprint = nil;
            NSString *validationError = nil;
            NSURL *validationURL = [self renderActiveTimelineAudioMixWithDuration:&validationDuration
                                                                         sampleRate:&validationRate
                                                                        sampleCount:&validationSamples
                                                                  audioFingerprint:&currentAudioFingerprint
                                                                              error:&validationError];
            if (validationURL) {
                [[NSFileManager defaultManager] removeItemAtURL:validationURL.URLByDeletingLastPathComponent error:nil];
            }
            if (!validationURL || currentAudioFingerprint.length == 0) {
                result = @{@"status": @"error",
                           @"error": validationError ?: @"Could not validate the cached transcript against the current timeline audio."};
            } else if (![storedAudioFingerprint isEqualToString:currentAudioFingerprint]) {
                result = @{@"status": @"error",
                           @"error": @"The timeline audio changed since transcription. Re-transcribe before generating captions."};
            } else {
                SpliceKit_log(@"[Captions] Cached transcript audio identity validated (%@)",
                              currentAudioFingerprint);
                // Keep the diagnostic graph fingerprint current after proving that the
                // audio identity is unchanged. This prevents a later draft-state save
                // from carrying the pre-style graph fingerprint forward.
                self.transcriptionJobFingerprint = snapshot[@"fingerprint"];
            }
        }
        if (!result) result = [self generateCaptionsInner];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] generateCaptions exception: %@\n%@",
                      e.reason, [[e callStackSymbols] componentsJoinedByString:@"\n"]);
        result = @{@"status": @"error",
                   @"error": [NSString stringWithFormat:@"Caption generation failed: %@",
                              e.reason ?: (NSString *)e.name]};
    } @finally {
        self.generationInFlight = NO;
        self.generationJobSequence = nil;
        self.generationJobSequenceKey = nil;
        self.generationJobFingerprint = nil;
    }
    return [self recordGenerationOutcome:result ?: @{@"status": @"error", @"error": @"Caption generation returned no result"}];
}

// All asynchronous generation paths, including PCM validation failures, must
// be observable through getState. Busy responses are deliberately excluded: a
// rejected concurrent request must not overwrite the result or error belonging
// to the active job.
- (NSDictionary *)recordGenerationOutcome:(NSDictionary *)outcome {
    if (!outcome) outcome = @{@"status": @"error", @"error": @"Caption generation returned no result"};
    if ([outcome[@"status"] isEqualToString:@"busy"]) return outcome;

    NSMutableDictionary *normalized = [outcome mutableCopy];
    NSString *error = [normalized[@"error"] isKindOfClass:[NSString class]] ? normalized[@"error"] : nil;
    BOOL failed = (error.length > 0 || [normalized[@"status"] isEqualToString:@"error"]);
    if (failed) {
        if (error.length == 0) error = @"Caption generation failed.";
        normalized[@"status"] = @"error";
        normalized[@"error"] = error;
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = error;
    }
    self.lastGenerateResult = [normalized copy];
    return [normalized copy];
}

- (NSDictionary *)generateCaptionsInner {
    [self ensurePersistedStateLoaded];
    NSDictionary *editorApplyResult = nil;
    self.applyingTranscriptEditInternally = YES;
    @try {
        editorApplyResult = [self applyTranscriptEditorTextIfNeeded];
    } @finally {
        self.applyingTranscriptEditInternally = NO;
    }
    if (editorApplyResult[@"error"]) return editorApplyResult;

    SpliceKit_log(@"[Captions] generateCaptions called. Words: %lu, Segments: %lu",
                  (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count);

    // Auto-transcribe if no words yet
    if (self.mutableWords.count == 0) {
        SpliceKit_log(@"[Captions] Auto-transcribing timeline...");
        // Honest status so concurrent getState callers see the real state
        self.status = SpliceKitCaptionStatusTranscribing;
        if (self.panel) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.spinner.hidden = NO;
                [self.spinner startAnimation:nil];
                self.transcribeButton.enabled = NO;
                self.statusLabel.stringValue = @"Transcribing timeline...";
            });
        }

        // Run transcription synchronously (we're already off main thread)
        [self performCaptionTranscription];

        // Check if transcription produced results
        if (self.status == SpliceKitCaptionStatusError) {
            return @{@"error": self.errorMessage ?: @"Transcription failed"};
        }
    }

    if (self.mutableWords.count == 0) {
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = @"No words — transcription produced no results";
        self.lastGenerateResult = @{@"status": @"error", @"error": self.errorMessage};
        return @{@"error": @"No words — transcription produced no results"};
    }

    self.status = SpliceKitCaptionStatusGenerating;
    self.errorMessage = nil;
    self.lastGenerateResult = nil;
    if (self.panel) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusLabel.stringValue = @"Generating captions...";
            self.generateButton.enabled = NO;
        });
    }

    // Forced regroup: we're the generation in flight, so the public guard
    // would bounce this call.
    [self regroupSegmentsForcing:YES];
    if (self.mutableSegments.count == 0) {
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = @"No segments after grouping — check word timings";
        self.lastGenerateResult = @{@"status": @"error", @"error": self.errorMessage};
        return @{@"error": @"No segments after grouping — check word timings"};
    }
    NSString *timelinePropertyError = nil;
    if (![self detectTimelinePropertiesWithError:&timelinePropertyError]) {
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = timelinePropertyError;
        self.lastGenerateResult = @{@"status": @"error", @"error": timelinePropertyError};
        return @{@"error": timelinePropertyError};
    }

    NSString *generationSnapshotError = nil;
    if (![self captionTimelineSnapshotMatchesSequence:self.generationJobSequence
                                           sequenceKey:self.generationJobSequenceKey
                                            fingerprint:self.generationJobFingerprint
                                                  error:&generationSnapshotError]) {
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = generationSnapshotError ?: @"The project changed while captions were being generated.";
        self.lastGenerateResult = @{@"status": @"error", @"error": self.errorMessage};
        return @{@"error": self.errorMessage};
    }

    SpliceKitCaptionStyle *s = self.style;
    double totalDuration = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        if (seg.endTime > totalDuration) totalDuration = seg.endTime;
    }
    totalDuration += 1.0;

    // ---------------------------------------------------------------
    // Generate SEGMENT-LEVEL FCPXML for export/debug (one title per segment).
    // Timeline insertion uses anchorWithPasteboard, not FCPXML import.
    // ---------------------------------------------------------------
    int titleCount = 0, tsCounter = 1;
    NSMutableString *xml = [self buildFCPXMLHeader:@"SpliceKit Captions"
                                     totalDuration:totalDuration
                                        titleCount:&titleCount
                                         tsCounter:&tsCounter];

    // Flat spine with absolute title offsets.
    // No gap containers, no spacer clips, no lanes — just titles directly in the spine.
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        [xml appendString:[self segmentTitleXMLForSegment:seg
                                                tsCounter:&tsCounter
                                                   indent:@"        "
                                                     lane:nil]];
        titleCount++;
    }

    [self appendFCPXMLFooter:xml];

    // Save segment-level FCPXML
    NSString *xmlPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_captions.fcpxml"];
    [xml writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    SpliceKit_log(@"[Captions] Generated segment-level FCPXML: %d titles → %@", titleCount, xmlPath);

    // Also save word-level FCPXML to disk if highlight mode is on (for future use / manual import)
    NSString *wordLevelPath = nil;
    if (s.wordByWordHighlight && s.highlightColor) {
        wordLevelPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_captions_wordlevel.fcpxml"];
        NSString *wordXml = [self buildWordLevelFCPXML];
        if (wordXml) {
            [wordXml writeToFile:wordLevelPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            SpliceKit_log(@"[Captions] Word-level FCPXML saved to %@", wordLevelPath);
        }
    }

    // Store segment-level FCPXML for export/debug
    self.generatedFCPXML = xml;

    NSDictionary *directResult = [self addCaptionTitlesDirectlyToTimeline];
    BOOL directOK = (directResult[@"error"] == nil);
    // insertedCount is the VERIFIED count of titles that actually landed and
    // were processed — not the built count.
    NSUInteger insertedCount = directResult[@"insertedCount"]
        ? [directResult[@"insertedCount"] unsignedIntegerValue]
        : 0;
    NSUInteger removedExistingCaptionCollections = directResult[@"removedExistingCaptionCollections"]
        ? [directResult[@"removedExistingCaptionCollections"] unsignedIntegerValue]
        : 0;
    BOOL generatedWordLevelTitles = directResult[@"wordHighlight"]
        ? [directResult[@"wordHighlight"] boolValue]
        : NO;
    NSUInteger expectedEntries = directResult[@"expectedEntryCount"]
        ? [directResult[@"expectedEntryCount"] unsignedIntegerValue]
        : (generatedWordLevelTitles ? self.mutableWords.count : (NSUInteger)titleCount);
    NSString *successMsg = nil;
    if (insertedCount == expectedEntries) {
        successMsg = generatedWordLevelTitles
            ? [NSString stringWithFormat:@"Added %lu word-level captions from %d grouped segments",
                (unsigned long)insertedCount, titleCount]
            : [NSString stringWithFormat:@"Added %lu captions to timeline",
                (unsigned long)insertedCount];
    } else {
        successMsg = [NSString stringWithFormat:@"Added %lu of %lu expected captions to timeline",
            (unsigned long)insertedCount, (unsigned long)expectedEntries];
    }
    if (directOK && insertedCount == 0) {
        successMsg = @"No captions could be added — see error for details";
    }
    if (removedExistingCaptionCollections > 0 && directOK) {
        successMsg = [NSString stringWithFormat:@"Replaced previous captions; %@",
            successMsg];
    }
    NSString *statusMsg = directOK
        ? successMsg
        : [NSString stringWithFormat:@"Caption insert failed — %@",
            directResult[@"error"] ?: [NSString stringWithFormat:@"FCPXML exported to %@", xmlPath]];
    self.status = directOK ? SpliceKitCaptionStatusReady : SpliceKitCaptionStatusError;
    self.errorMessage = directOK ? nil : (directResult[@"error"] ?: @"Caption insert failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateUIAfterGenerate:directOK message:statusMsg];
    });

    SpliceKit_log(@"[Captions] Direct insert result: %@", directResult);

    [[NSNotificationCenter defaultCenter] postNotificationName:SpliceKitCaptionDidGenerateNotification object:self];

    NSMutableDictionary *result = [@{
        @"status": directOK ? @"ok" : @"error",
        @"titleCount": @(titleCount),
        @"segmentCount": @(self.mutableSegments.count),
        @"wordCount": @(self.mutableWords.count),
        @"fcpxmlPath": xmlPath,
        @"message": statusMsg,
        @"importMethod": directOK ? @"directRuntime" : @"fcpxmlFallback",
    } mutableCopy];
    NSUInteger estimatedTimingCount = 0;
    NSUInteger overlapTimingCount = 0;
    for (SpliceKitTranscriptWord *word in self.mutableWords) {
        if (word.timingEstimated) estimatedTimingCount++;
        if (word.timingOverlaps) overlapTimingCount++;
    }
    if (estimatedTimingCount > 0) {
        result[@"timingEstimatedWordCount"] = @(estimatedTimingCount);
        result[@"timingQualityWarning"] = @"Some edited words use estimated local interpolation; acoustic alignment is required before word-level timing can be treated as exact.";
    }
    if (overlapTimingCount > 0) {
        result[@"timingOverlapWordCount"] = @(overlapTimingCount);
        result[@"timingQualityWarning"] = result[@"timingQualityWarning"] ?: @"Some caption word ranges overlap; original transcript timings are preserved while overlapping display ranges are fitted without moving later starts.";
    }
    if (wordLevelPath) result[@"wordLevelFcpxmlPath"] = wordLevelPath;
    if (directResult[@"insertedCount"]) result[@"insertedCount"] = directResult[@"insertedCount"];
    if (directResult[@"warnings"]) result[@"warnings"] = directResult[@"warnings"];
    if (directResult[@"warning"]) result[@"warning"] = directResult[@"warning"];
    if (directResult[@"verification"]) result[@"verification"] = directResult[@"verification"];
    if (directResult[@"verificationWarning"]) result[@"verificationWarning"] = directResult[@"verificationWarning"];
    if (directResult[@"pasteHandled"]) result[@"pasteHandled"] = directResult[@"pasteHandled"];
    if (directResult[@"removedExistingCaptionCollections"]) {
        result[@"removedExistingCaptionCollections"] = directResult[@"removedExistingCaptionCollections"];
    }
    if (directResult[@"textAppliedCount"]) result[@"textAppliedCount"] = directResult[@"textAppliedCount"];
    if (directResult[@"positionApplied"]) result[@"positionApplied"] = directResult[@"positionApplied"];
    if (directResult[@"positionY"]) result[@"positionY"] = directResult[@"positionY"];
    if (directResult[@"debugPath"]) result[@"debugPath"] = directResult[@"debugPath"];
    if (!directOK && directResult[@"error"]) result[@"error"] = directResult[@"error"];
    self.lastGenerateResult = [result copy];
    if (directOK && insertedCount > 0) {
        // The insertion itself can legitimately change FCP's selection
        // fingerprint (connected title objects are part of the sequence
        // graph). Persist the verified post-insert snapshot so relaunch does
        // not reject the transcript created for this exact project state.
        NSDictionary *postInsertSnapshot = [self captureCaptionTimelineSnapshot];
        if ([postInsertSnapshot[@"sequence"] isEqual:self.generationJobSequence] &&
            [postInsertSnapshot[@"fingerprint"] length] > 0) {
            self.transcriptionJobFingerprint = postInsertSnapshot[@"fingerprint"];
        }
        NSArray *persistEntries = [self runtimeEntriesForStyle:s];
        NSString *persistPlanError = nil;
        NSArray *materializedEntries = SpliceKitCaption_planRuntimeEntries(
            persistEntries, self.fdNum, self.fdDen, &persistPlanError);
        [self persistGeneratedCaptionStateWithRuntimeEntries:
            (materializedEntries.count > 0 ? materializedEntries : persistEntries) style:s];
    }
    return result;
}

- (void)updateUIAfterGenerate:(BOOL)success message:(NSString *)message {
    if (!self.panel) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.generateButton.enabled = YES;
        self.statusLabel.stringValue = message ?: @"Done";
    });
}

#pragma mark - Timing Adjustment

// Affine correction of every word timestamp: t' = t * scale + offset.
// Use ONE anchor observation to fix drift: if a word spoken at real time R
// currently sits at whisper time W (with another known-good point near 0),
// scale ≈ R / W and offset trims the residual. Applied times are re-normalized
// so overlaps/ordering stay valid, regrouped, and persisted.
- (NSDictionary *)adjustWordTimingWithScale:(double)scale offsetSeconds:(double)offsetSeconds {
    if (self.generationInFlight || self.transcriptionInFlight) {
        return @{@"error": @"Generation or transcription in progress — try again after it finishes"};
    }
    @synchronized (self.mutableWords) {
        if (self.mutableWords.count == 0) {
            return @{@"error": @"No words loaded — transcribe first"};
        }
    }
    if (!isfinite(scale) || scale <= 0.5 || scale > 2.0) {
        return @{@"error": @"scale must be between 0.5 and 2.0"};
    }
    if (!isfinite(offsetSeconds) || fabs(offsetSeconds) > 30.0) {
        return @{@"error": @"offsetSeconds must be within ±30"};
    }
    if (fabs(scale - 1.0) < 1e-9 && fabs(offsetSeconds) < 1e-9) {
        return @{@"status": @"ok", @"message": @"No-op adjustment (scale=1, offset=0)", @"wordCount": @(self.mutableWords.count)};
    }

    NSUInteger adjusted = 0;
    double minDuration = MAX([self captionFrameDurationSeconds], 0.001);
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *w in self.mutableWords) {
            double newStart = w.startTime * scale + offsetSeconds;
            double newEnd = w.endTime * scale + offsetSeconds;
            if (newStart < 0) {
                newEnd -= newStart;   // preserve duration when clamping at zero
                newStart = 0;
            }
            w.startTime = newStart;
            w.endTime = MAX(newEnd, newStart + minDuration);
            adjusted++;
        }
    }

    // Re-normalize ordering/overlaps, then regroup + persist + refresh UI.
    NSArray<SpliceKitTranscriptWord *> *normalized =
        [self normalizedCaptionWordsFromWords:[self.mutableWords copy]
                                      context:@"Timing adjustment"];
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.mutableWords addObjectsFromArray:normalized ?: @[]];
    }
    self.status = SpliceKitCaptionStatusReady;
    [self regroupSegmentsForcing:YES];
    [self persistCaptionDraftStateForCurrentSequence];
    [self updateTranscriptEditorFromWords];

    SpliceKitTranscriptWord *first = self.mutableWords.firstObject;
    SpliceKitTranscriptWord *last = self.mutableWords.lastObject;
    SpliceKit_log(@"[Captions] Timing adjusted: scale=%.6f offset=%+.3fs over %lu words "
                  "(now %.3f–%.3f)",
                  scale, offsetSeconds, (unsigned long)adjusted,
                  first.startTime, last.endTime);
    return @{
        @"status": @"ok",
        @"scale": @(scale),
        @"offsetSeconds": @(offsetSeconds),
        @"wordCount": @(adjusted),
        @"segmentCount": @(self.mutableSegments.count),
        @"firstWordStart": @(first.startTime),
        @"lastWordEnd": @(last.endTime),
        @"message": [NSString stringWithFormat:
            @"Adjusted %lu words (t' = t × %.4f %+.3f s). Regenerate captions to reposition titles.",
            adjusted, scale, offsetSeconds],
    };
}

#pragma mark - Native Caption Generation (FFAnchoredCaption)

// Generates FCPXML with <caption> elements (FCP's native subtitle objects)
// and imports it via FFXMLTranslationTask. The importer's addCaption:toObject:
// creates FFAnchoredCaption objects, anchors them, and resolves lanes.
// This matches the path FCP uses for File > Import > Captions (SRT/ITT).

- (NSDictionary *)generateNativeCaptions:(NSString *)language format:(NSString *)format {
    [self ensurePersistedStateLoaded];
    NSDictionary *editorApplyResult = [self applyTranscriptEditorTextIfNeeded];
    if (editorApplyResult[@"error"]) return editorApplyResult;

    SpliceKit_log(@"[NativeCaptions] generateNativeCaptions called. Words: %lu, Segments: %lu, lang=%@, fmt=%@",
                  (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count,
                  language, format);

    if (self.mutableWords.count == 0) {
        return @{@"error": @"No words — transcribe the timeline first"};
    }

    [self regroupSegments];
    if (self.mutableSegments.count == 0) {
        return @{@"error": @"No segments after grouping — check word timings"};
    }
    NSString *timelinePropertyError = nil;
    if (![self detectTimelinePropertiesWithError:&timelinePropertyError]) {
        return @{@"error": timelinePropertyError ?: @"Could not detect timeline properties"};
    }

    NSString *lang = language ?: @"en";
    NSString *fmt = format ?: @"ITT";
    int fdN = self.fdNum, fdD = self.fdDen;

    // Build FCPXML with <caption> elements — FCP's native subtitle format.
    // The FFXMLImporter.addCaption:toObject: handler creates FFAnchoredCaption
    // objects, sets up roles, anchors to the timeline, and resolves lanes.
    // We import via FFXMLTranslationTask (same as the existing title caption path).

    double totalDuration = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        if (seg.endTime > totalDuration) totalDuration = seg.endTime;
    }
    totalDuration += 1.0;

    NSString *totalDurStr = SpliceKitCaption_durRational(totalDuration, fdN, fdD);
    NSString *tempName = [NSString stringWithFormat:@"%@ %u",
        kCaptionImportProjectPrefix, (unsigned)(arc4random() % 10000)];

    // Caption role string: "ITT.en" format
    NSString *captionRole = [NSString stringWithFormat:@"ITT.%@", lang];

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.11\">\n"];
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"r1\" name=\"FFVideoFormat%dx%dp%d\" "
        @"frameDuration=\"%d/%ds\" width=\"%d\" height=\"%d\"/>\n",
        self.videoWidth, self.videoHeight, (int)round(self.frameRate),
        fdN, fdD, self.videoWidth, self.videoHeight];
    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <library>\n"];
    [xml appendFormat:@"        <event name=\"SpliceKit Captions\">\n"];
    [xml appendFormat:@"            <project name=\"%@\">\n", tempName];
    [xml appendFormat:@"                <sequence format=\"r1\" duration=\"%@\" "
        @"tcStart=\"0s\" tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">\n", totalDurStr];
    [xml appendString:@"                    <spine>\n"];
    [xml appendFormat:@"                        <gap name=\"placeholder\" duration=\"%@\" start=\"0s\">\n",
        totalDurStr];

    NSUInteger captionCount = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        NSString *text = self.style.allCaps ? [seg.text uppercaseString] : seg.text;
        if (text.length == 0) continue;

        NSString *offsetStr = SpliceKitCaption_durRational(seg.startTime, fdN, fdD);
        NSString *durStr = SpliceKitCaption_durRational(MAX(seg.duration, 0.04), fdN, fdD);

        // <caption> uses offset (position in parent), duration, and lane.
        // The role uses "ITT.lang" format. No start= needed (defaults to 0s).
        // Text is plain (no text-style ref needed for simple captions).
        [xml appendFormat:@"                            <caption lane=\"1\" offset=\"%@\" "
            @"name=\"%@\" duration=\"%@\" role=\"%@\">\n",
            offsetStr,
            SpliceKitCaption_escapeXML(text),
            durStr, captionRole];
        [xml appendFormat:@"                                <text>%@</text>\n",
            SpliceKitCaption_escapeXML(text)];
        [xml appendString:@"                            </caption>\n"];
        captionCount++;
    }

    [xml appendString:@"                        </gap>\n"];
    [xml appendString:@"                    </spine>\n"];
    [xml appendString:@"                </sequence>\n"];
    [xml appendString:@"            </project>\n"];
    [xml appendString:@"        </event>\n"];
    [xml appendString:@"    </library>\n"];
    [xml appendString:@"</fcpxml>\n"];

    SpliceKit_log(@"[NativeCaptions] Built FCPXML with %lu <caption> elements, %lu bytes",
                  (unsigned long)captionCount, (unsigned long)xml.length);

    NSString *xmlPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_native_captions.fcpxml"];
    [xml writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    // Import via FFXMLTranslationTask (same path as title captions)
    NSDictionary *importResult = SpliceKit_handlePasteboardImportXML(@{@"xml": xml});
    if (importResult[@"error"]) {
        return @{@"error": [NSString stringWithFormat:@"FCPXML import failed: %@", importResult[@"error"]],
                 @"fcpxmlPath": xmlPath};
    }

    SpliceKit_log(@"[NativeCaptions] Import OK — waiting for temp project");

    // Wait for temp project
    BOOL foundTemp = SpliceKitCaption_pollMainThread(^{
        return (BOOL)(SpliceKitCaption_findSequenceByPrefix(tempName) != nil);
    }, 5.0, 0.3);

    if (!foundTemp) {
        return @{@"error": @"Temp caption project not found after import",
                 @"fcpxmlPath": xmlPath,
                 @"captionCount": @(captionCount)};
    }

    // ---------------------------------------------------------------
    // Load temp project → select all → copy → switch back → paste
    // Same copy/paste approach as the title caption system.
    // ---------------------------------------------------------------
    __block id userSequence = nil;
    __block NSString *userSequenceName = nil;
    SpliceKit_executeOnMainThread(^{
        userSequence = SpliceKitCaption_currentSequence();
        if (userSequence) {
            userSequenceName = ((id (*)(id, SEL))objc_msgSend)(userSequence,
                NSSelectorFromString(@"displayName"));
        }
    });

    __block id tempSeq = nil;
    SpliceKit_executeOnMainThread(^{
        tempSeq = SpliceKitCaption_findSequenceByPrefix(tempName);
        if (!tempSeq) return;

        id appDelegate = [NSApp delegate];
        id editorContainer = ((id (*)(id, SEL))objc_msgSend)(appDelegate,
            NSSelectorFromString(@"activeEditorContainer"));
        if (!editorContainer) return;

        SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
        if ([editorContainer respondsToSelector:loadSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(editorContainer, loadSel, tempSeq);
        }
    });

    // Wait for temp timeline to load
    BOOL tempReady = SpliceKitCaption_pollMainThread(^{
        id seq = SpliceKitCaption_currentSequence();
        if (!seq) return NO;
        NSString *name = ((id (*)(id, SEL))objc_msgSend)(seq, NSSelectorFromString(@"displayName"));
        return [name hasPrefix:tempName];
    }, 5.0, 0.3);

    if (!tempReady) {
        SpliceKitCaption_deleteSequence(tempSeq);
        return @{@"error": @"Failed to load temp caption project",
                 @"fcpxmlPath": xmlPath};
    }

    [NSThread sleepForTimeInterval:0.5];

    // Select all + copy
    SpliceKit_executeOnMainThread(^{
        [NSApp sendAction:NSSelectorFromString(@"selectAll:") to:nil from:nil];
    });
    [NSThread sleepForTimeInterval:0.3];
    SpliceKit_executeOnMainThread(^{
        [NSApp sendAction:NSSelectorFromString(@"copy:") to:nil from:nil];
    });
    [NSThread sleepForTimeInterval:0.3];

    // Switch back to user's project
    SpliceKit_executeOnMainThread(^{
        // Re-verify userSequence is still valid
        if (userSequenceName) {
            for (id seq in SpliceKitCaption_allSequences()) {
                NSString *name = ((id (*)(id, SEL))objc_msgSend)(seq,
                    NSSelectorFromString(@"displayName"));
                if ([name isEqualToString:userSequenceName]) {
                    userSequence = seq;
                    break;
                }
            }
        }

        id appDelegate = [NSApp delegate];
        id editorContainer = ((id (*)(id, SEL))objc_msgSend)(appDelegate,
            NSSelectorFromString(@"activeEditorContainer"));
        if (editorContainer && userSequence) {
            SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
            if ([editorContainer respondsToSelector:loadSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(editorContainer, loadSel, userSequence);
            }
        }
    });

    // Wait for user's project to be active
    SpliceKitCaption_pollMainThread(^{
        id seq = SpliceKitCaption_currentSequence();
        if (!seq) return NO;
        NSString *name = ((id (*)(id, SEL))objc_msgSend)(seq, NSSelectorFromString(@"displayName"));
        return (BOOL)(userSequenceName && [name isEqualToString:userSequenceName]);
    }, 5.0, 0.3);

    [NSThread sleepForTimeInterval:0.5];

    // Paste captions onto user's timeline
    SpliceKit_executeOnMainThread(^{
        [NSApp sendAction:NSSelectorFromString(@"deselectAll:") to:nil from:nil];
    });
    [NSThread sleepForTimeInterval:0.2];
    SpliceKit_executeOnMainThread(^{
        [NSApp sendAction:NSSelectorFromString(@"paste:") to:nil from:nil];
    });
    [NSThread sleepForTimeInterval:0.5];

    // Clean up temp project
    SpliceKit_executeOnMainThread(^{
        id tempToDelete = SpliceKitCaption_findSequenceByPrefix(tempName);
        if (tempToDelete) SpliceKitCaption_deleteSequence(tempToDelete);
    });

    SpliceKit_log(@"[NativeCaptions] Done: %lu captions via FCPXML import+paste", (unsigned long)captionCount);

    return @{
        @"status": @"ok",
        @"captionCount": @(captionCount),
        @"segmentCount": @(self.mutableSegments.count),
        @"wordCount": @(self.mutableWords.count),
        @"language": lang,
        @"format": fmt,
        @"grouping": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
        @"fcpxmlPath": xmlPath,
        @"method": @"fcpxml_import_paste",
    };
}

#pragma mark - SRT / TXT Export

- (NSDictionary *)exportSRT:(NSString *)outputPath {
    [self ensurePersistedStateLoaded];
    NSDictionary *editorApplyResult = [self applyTranscriptEditorTextIfNeeded];
    if (editorApplyResult[@"error"]) return editorApplyResult;

    if (self.mutableSegments.count == 0) {
        return @{@"error": @"No segments to export — transcribe first"};
    }

    NSMutableString *srt = [NSMutableString string];
    NSUInteger srtIndex = 1;
    for (NSUInteger i = 0; i < self.mutableSegments.count; i++) {
        SpliceKitCaptionSegment *seg = self.mutableSegments[i];
        NSString *text = self.style.allCaps ? [seg.text uppercaseString] : seg.text;
        // Skip empty segments
        NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;
        [srt appendFormat:@"%lu\n", (unsigned long)srtIndex++];
        [srt appendFormat:@"%@ --> %@\n", [self srtTimestamp:seg.startTime], [self srtTimestamp:seg.endTime]];
        [srt appendFormat:@"%@\n\n", trimmed];
    }

    NSError *err = nil;
    [srt writeToFile:outputPath atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (err) {
        return @{@"error": [NSString stringWithFormat:@"Write failed: %@", err.localizedDescription]};
    }

    return @{@"status": @"ok", @"path": outputPath, @"segmentCount": @(self.mutableSegments.count)};
}

- (NSDictionary *)exportTXT:(NSString *)outputPath {
    [self ensurePersistedStateLoaded];
    NSDictionary *editorApplyResult = [self applyTranscriptEditorTextIfNeeded];
    if (editorApplyResult[@"error"]) return editorApplyResult;

    if (self.mutableSegments.count == 0) {
        return @{@"error": @"No segments to export — transcribe first"};
    }

    NSMutableString *txt = [NSMutableString string];
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        NSString *text = self.style.allCaps ? [seg.text uppercaseString] : seg.text;
        [txt appendFormat:@"%@\n", text];
    }

    NSError *err = nil;
    [txt writeToFile:outputPath atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (err) {
        return @{@"error": [NSString stringWithFormat:@"Write failed: %@", err.localizedDescription]};
    }

    return @{@"status": @"ok", @"path": outputPath, @"segmentCount": @(self.mutableSegments.count)};
}

- (NSString *)srtTimestamp:(double)seconds {
    int h = (int)(seconds / 3600);
    int m = (int)(fmod(seconds, 3600) / 60);
    int s = (int)fmod(seconds, 60);
    int ms = (int)((seconds - floor(seconds)) * 1000);
    return [NSString stringWithFormat:@"%02d:%02d:%02d,%03d", h, m, s, ms];
}

#pragma mark - Persistence Restore

- (void)restorePersistedStateForCurrentSequenceIfNeeded {
    if (self.generationInFlight || self.transcriptionInFlight) {
        SpliceKit_log(@"[Captions] Persisted caption repair deferred while caption job is active");
        return;
    }
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self restorePersistedStateForCurrentSequenceIfNeeded];
        });
        return;
    }

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) return;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *captions = [state[@"captions"] isKindOfClass:[NSDictionary class]] ? state[@"captions"] : nil;
    NSDictionary *transcript = [state[@"transcript"] isKindOfClass:[NSDictionary class]] ? state[@"transcript"] : nil;
    NSString *sequenceKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
        ? state[@"sequenceIdentity"][@"cacheKey"] : nil;
    if (sequenceKey.length == 0) {
        NSDictionary *identity = SpliceKit_sequenceIdentity(sequence);
        sequenceKey = [identity[@"cacheKey"] isKindOfClass:[NSString class]]
            ? identity[@"cacheKey"] : nil;
    }
    if (!captions && !transcript) {
        // Remember the empty restore attempt too. Otherwise every control
        // action on a new sequence re-enters restore and can replace the
        // value just entered with the previous sequence's draft style.
        self.lastRestoredSequenceKey = sequenceKey;
        return;
    }
    BOOL restoreTranscript = YES;
    NSString *storedFingerprint = [transcript[@"timelineFingerprint"] isKindOfClass:[NSString class]]
        ? transcript[@"timelineFingerprint"] : nil;
    NSString *storedAudioFingerprint = [transcript[@"audioFingerprint"] isKindOfClass:[NSString class]]
        ? transcript[@"audioFingerprint"] : nil;
    // A cache without a rendered-PCM identity cannot distinguish a real audio
    // edit from a title/style edit. Migrate it through one fresh transcription.
    if (transcript && storedAudioFingerprint.length == 0) {
        SpliceKit_log(@"[Captions] Ignoring legacy transcript cache without an audio fingerprint");
        restoreTranscript = NO;
    }
    if (sequenceKey.length > 0 &&
        [self.lastRestoredSequenceKey isEqualToString:sequenceKey]) {
        return;
    }

    self.suppressPersistenceWrites = YES;

    NSDictionary *draftStyle = [captions[@"draftStyle"] isKindOfClass:[NSDictionary class]] ? captions[@"draftStyle"] : nil;
    if (draftStyle) {
        _style = [SpliceKitCaptionStyle fromDictionary:draftStyle];
        if (_style.position == SpliceKitCaptionPositionCustom) {
            int restoreWidth = 0, restoreHeight = 0;
            if (SpliceKitCaption_resolutionFromSequence(sequence, &restoreWidth, &restoreHeight,
                                                        NULL)) {
                _style.customYOffset = SpliceKitCaption_clampedPositionY(
                    _style.customYOffset, restoreHeight);
            }
        }
    }

    NSDictionary *draftGrouping = [captions[@"draftGrouping"] isKindOfClass:[NSDictionary class]] ? captions[@"draftGrouping"] : nil;
    if (draftGrouping) {
        NSString *mode = draftGrouping[@"mode"];
        if ([mode isEqualToString:@"sentence"]) self.groupingMode = SpliceKitCaptionGroupingBySentence;
        else if ([mode isEqualToString:@"time"]) self.groupingMode = SpliceKitCaptionGroupingByTime;
        else if ([mode isEqualToString:@"chars"]) self.groupingMode = SpliceKitCaptionGroupingByCharCount;
        else if ([mode isEqualToString:@"social"]) self.groupingMode = SpliceKitCaptionGroupingSocial;
        else self.groupingMode = SpliceKitCaptionGroupingByWordCount;

        if (draftGrouping[@"maxWords"]) self.maxWordsPerSegment = [draftGrouping[@"maxWords"] unsignedIntegerValue];
        if (draftGrouping[@"maxChars"]) self.maxCharsPerSegment = [draftGrouping[@"maxChars"] unsignedIntegerValue];
        if (draftGrouping[@"maxSeconds"]) self.maxSecondsPerSegment = [draftGrouping[@"maxSeconds"] doubleValue];
    }

    NSArray *wordDicts = restoreTranscript &&
        [transcript[@"words"] isKindOfClass:[NSArray class]] ? transcript[@"words"] : nil;
    if (wordDicts.count > 0) {
        NSMutableArray<SpliceKitTranscriptWord *> *restoredWords = [NSMutableArray arrayWithCapacity:wordDicts.count];
        for (NSDictionary *wordDict in wordDicts) {
            SpliceKitTranscriptWord *word = SpliceKitCaption_transcriptWordFromDictionary(wordDict);
            if (word) [restoredWords addObject:word];
        }
        NSArray<SpliceKitTranscriptWord *> *normalizedWords =
            [self normalizedCaptionWordsFromWords:restoredWords context:@"Restored caption words"];
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
            [self.mutableWords addObjectsFromArray:normalizedWords];
        }
        self.status = SpliceKitCaptionStatusReady;
        self.errorMessage = nil;
        // Restore provenance with the words.  A restored transcript must carry
        // the same immutable target metadata as a freshly completed job so a
        // later generation check cannot accidentally validate it against a
        // different project's mutable panel state.
        self.transcriptionEngineUsed = [transcript[@"engine"] isKindOfClass:[NSString class]]
            ? transcript[@"engine"] : nil;
        self.transcribedAtISO = [transcript[@"transcribedAt"] isKindOfClass:[NSString class]]
            ? transcript[@"transcribedAt"] : nil;
        self.transcribedAudioDuration = [transcript[@"audioDuration"] doubleValue];
        self.transcribedAudioSampleRate = [transcript[@"audioSampleRate"] doubleValue];
        self.transcribedAudioFingerprint = storedAudioFingerprint;
        self.transcriptionJobSequence = sequence;
        self.transcriptionJobSequenceKey = sequenceKey;
        self.transcriptionJobFingerprint = storedFingerprint;
        if (transcript[@"frameRate"]) self.frameRate = [transcript[@"frameRate"] doubleValue];
        [self regroupSegments];
        [self updateTranscriptEditorFromWords];
    }

    self.lastRestoredSequenceKey = sequenceKey;
    if (self.panel) {
        [self syncUIFromStyle];
        if (self.mutableWords.count > 0) {
            self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu words, %lu segments (restored)",
                (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count];
        }
    }

    self.suppressPersistenceWrites = NO;
}

// Inspect the installed module graph without loading views or changing selection.
// Motion's inspector retains style-preview objects even between time updates;
// an idle playhead alone does not make replacing their text channels safe.
static BOOL SpliceKitCaption_moduleTreeHasBoundMotionInspector(id timeline) {
    Class inspectorClass = NSClassFromString(@"FFMotionInspector");
    if (!inspectorClass) return NO;

    NSHashTable *visited = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    id root = timeline;
    SEL parentSel = NSSelectorFromString(@"supermodule");
    while (root && ![visited containsObject:root]) {
        [visited addObject:root];
        id parent = [root respondsToSelector:parentSel]
            ? ((id (*)(id, SEL))objc_msgSend)(root, parentSel) : nil;
        if (!parent) break;
        if ([visited containsObject:parent]) return YES;
        root = parent;
    }

    [visited removeAllObjects];
    NSMutableArray *pending = [NSMutableArray array];
    if (root) [pending addObject:root];
    while (pending.count > 0) {
        id module = pending.lastObject;
        [pending removeLastObject];
        if ([visited containsObject:module]) continue;
        [visited addObject:module];
        if ([module isKindOfClass:inspectorClass]) {
            SEL effectSel = NSSelectorFromString(@"motionEffect");
            if ([module respondsToSelector:effectSel] &&
                ((id (*)(id, SEL))objc_msgSend)(module, effectSel)) return YES;
            SEL effectsSel = NSSelectorFromString(@"motionEffects");
            id effects = [module respondsToSelector:effectsSel]
                ? ((id (*)(id, SEL))objc_msgSend)(module, effectsSel) : nil;
            if ([effects respondsToSelector:@selector(count)] && [effects count] > 0) return YES;
        }
        SEL childrenSel = NSSelectorFromString(@"submodules");
        id children = [module respondsToSelector:childrenSel]
            ? ((id (*)(id, SEL))objc_msgSend)(module, childrenSel) : nil;
        if ([children isKindOfClass:[NSArray class]]) [pending addObjectsFromArray:children];
        else if ([children isKindOfClass:[NSSet class]]) [pending addObjectsFromArray:[children allObjects]];
    }
    return NO;
}

static BOOL SpliceKitCaption_repairInteractionUnsafe(id timeline) {
    if (!timeline) return YES;
    @try {
        if (SpliceKit_timelineIsSkimming(timeline)) return YES;
        SEL playingSel = NSSelectorFromString(@"isPlaying");
        if ([timeline respondsToSelector:playingSel] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(timeline, playingSel)) return YES;
        return SpliceKitCaption_moduleTreeHasBoundMotionInspector(timeline);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[Captions] Deferring repair: interaction state unavailable: %@", exception.reason);
        return YES;
    }
}

- (void)scheduleDeferredCaptionRepair {
    NSNumber *generation = @(self.automaticRestoreGeneration);
    if ([self.deferredRepairGeneration isEqual:generation]) return;
    self.deferredRepairGeneration = generation;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf.deferredRepairGeneration isEqual:generation]) return;
        strongSelf.deferredRepairGeneration = nil;
        if (strongSelf.automaticRestoreGeneration != generation.unsignedIntegerValue) return;
        // Resolve the current sequence again; never retain an old project's titles.
        [strongSelf repairPersistedCaptionsOnCurrentSequenceIfNeeded];
    });
}

- (void)repairPersistedCaptionsOnCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self repairPersistedCaptionsOnCurrentSequenceIfNeeded];
        });
        return;
    }

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) {
        SpliceKit_log(@"[Captions] Persisted caption repair skipped: no active sequence");
        return;
    }

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *captions = [state[@"captions"] isKindOfClass:[NSDictionary class]] ? state[@"captions"] : nil;
    NSArray *runtimeEntries = [captions[@"generatedRuntimeEntries"] isKindOfClass:[NSArray class]]
        ? captions[@"generatedRuntimeEntries"] : nil;
    NSDictionary *styleDict = [captions[@"generatedStyle"] isKindOfClass:[NSDictionary class]]
        ? captions[@"generatedStyle"] : nil;
    NSString *sequenceKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
        ? state[@"sequenceIdentity"][@"cacheKey"] : nil;
    BOOL panelVisible = (self.panel && self.panel.isVisible);
    SpliceKit_log(@"[Captions] Persisted caption repair begin: sequenceKey=%@ panelVisible=%@ runtimeEntries=%lu",
                  sequenceKey ?: @"<nil>",
                  panelVisible ? @"YES" : @"NO",
                  (unsigned long)runtimeEntries.count);
    // Do NOT gate on panel visibility here: the Motion generator's position/scale
    // channel values don't persist into the FCP project XML, so on cold relaunch
    // titles render at the template's default (center) until something re-applies
    // them. We run the repair headlessly so captions snap back to their correct
    // lower-third position without requiring the user to open the panel.
    if (runtimeEntries.count == 0 || !styleDict) {
        SpliceKit_log(@"[Captions] Persisted caption repair skipped: runtime entries or style missing");
        return;
    }
    if (panelVisible) {
        if (sequenceKey.length > 0 && [self.lastHealedSequenceKey isEqualToString:sequenceKey]) {
            SpliceKit_log(@"[Captions] Persisted caption repair skipped: panel-visible restore already completed for %@", sequenceKey);
            return;
        }
    } else {
        if (sequenceKey.length > 0 && [self.lastHeadlessRestoredSequenceKey isEqualToString:sequenceKey]) {
            SpliceKit_log(@"[Captions] Persisted caption repair skipped: headless restore already completed for %@", sequenceKey);
            return;
        }
    }

    if (self.generationInFlight || self.transcriptionInFlight) {
        [self scheduleDeferredCaptionRepair];
        return;
    }
    if (SpliceKitCaption_repairInteractionUnsafe(SpliceKit_getActiveTimelineModule())) {
        if (self.lastUnsafeRepairTime == 0) {
            SpliceKit_log(@"[Captions] Persisted caption repair deferred until playback/skimming stops and the Motion inspector releases its effects");
        }
        self.lastUnsafeRepairTime = CACurrentMediaTime();
        [self scheduleDeferredCaptionRepair];
        return;
    }
    if (self.lastUnsafeRepairTime > 0 && CACurrentMediaTime() - self.lastUnsafeRepairTime < 0.5) {
        [self scheduleDeferredCaptionRepair];
        return;
    }
    self.lastUnsafeRepairTime = 0;

    SpliceKitCaptionStyle *generatedStyle = [SpliceKitCaptionStyle fromDictionary:styleDict];
    CGFloat yOffset = [self yOffsetForStyle:generatedStyle];
    // Center must also clear legacy transforms left on persisted titles.
    BOOL needsPosition = YES;

    __block NSUInteger textRestoredCount = 0;
    __block NSUInteger styledAppliedCount = 0;
    __block NSUInteger styledExpectedCount = 0;
    __block NSUInteger titleCount = 0;
    __block NSUInteger positionAppliedCount = 0;
    __block BOOL deferredForActiveJob = NO;
    SpliceKit_executeOnMainThread(^{
        if (self.generationInFlight || self.transcriptionInFlight) {
            deferredForActiveJob = YES;
            return;
        }
        NSArray *titles = SpliceKitCaption_collectTitlesForPersistedStorylines(sequence);
        titleCount = titles.count;
        NSUInteger count = MIN(titles.count, runtimeEntries.count);

        for (NSUInteger i = 0; i < count; i++) {
            if (self.generationInFlight || self.transcriptionInFlight) {
                deferredForActiveJob = YES;
                break;
            }
            id title = titles[i];
            NSDictionary *entry = runtimeEntries[i];
            NSString *text = [entry[@"text"] isKindOfClass:[NSString class]] ? entry[@"text"] : @"";
            NSArray *displayWords = [entry[@"words"] isKindOfClass:[NSArray class]] ? entry[@"words"] : nil;
            NSNumber *activeWordIndex = entry[@"activeWordIndex"];
            BOOL didRestoreTextForTitle = NO;

            if (!SpliceKitCaption_generatorTextFieldsLoaded(title)) {
                // Motion is still loading this title. Do not enter the
                // attributed setter's long zero-field retry loop; the restore
                // completion path will schedule another bounded pass.
                continue;
            }

            @try {
                BOOL isHighlightEntry = ([activeWordIndex isKindOfClass:[NSNumber class]] &&
                                         displayWords.count > 0);
                if (isHighlightEntry) {
                    styledExpectedCount++;
                    NSAttributedString *highlighted =
                        SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(
                            displayWords, [activeWordIndex unsignedIntegerValue], generatedStyle);
                    if (SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(title, highlighted)) {
                        styledAppliedCount++;
                        textRestoredCount++;
                        didRestoreTextForTitle = YES;
                    }
                }

                if (!didRestoreTextForTitle && text.length > 0) {
                    NSAttributedString *styledText =
                        SpliceKitCaption_makeGeneratorAttributedString(text, generatedStyle);
                    if (SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(title, styledText)) {
                        styledAppliedCount++;
                        textRestoredCount++;
                        didRestoreTextForTitle = YES;
                    }
                    // Leave a failed styled repair for the next scheduled pass.
                    // A plain-string fallback would mutate the field again and
                    // could mark the sequence healed with its styling lost.
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"[Captions] Failed to repair persisted title text: %@", e.reason);
            }

            if (needsPosition) {
                if (SpliceKitCaption_applyGeneratorPositionYOffset(title, yOffset, NO)) {
                    positionAppliedCount++;
                }
            }
        }
    });
    if (deferredForActiveJob) {
        SpliceKit_log(@"[Captions] Persisted caption repair deferred during active caption job");
        return;
    }

    if (textRestoredCount > 0) {
        SpliceKit_log(@"[Captions] Verified/repaired text for %lu/%lu persisted caption titles (styled=%lu/%lu)%@",
                      (unsigned long)textRestoredCount,
                      (unsigned long)titleCount,
                      (unsigned long)styledAppliedCount,
                      (unsigned long)styledExpectedCount,
                      panelVisible ? @" while panel was visible" : @" during relaunch");
    }

    NSUInteger expectedCount = MIN(titleCount, runtimeEntries.count);
    BOOL fullyRestoredText = (expectedCount > 0 &&
                              expectedCount == runtimeEntries.count &&
                              textRestoredCount == expectedCount);
    BOOL fullyRestoredStyled = (styledExpectedCount == 0 ||
                                styledAppliedCount == styledExpectedCount);
    BOOL fullyRestoredPosition = (!needsPosition ||
                                  (expectedCount > 0 && positionAppliedCount == expectedCount));

    if (!fullyRestoredText && expectedCount > 0) {
        SpliceKit_log(@"[Captions] Persisted caption restore incomplete (text=%lu expected=%lu panelVisible=%@); keeping automatic retries active",
                      (unsigned long)textRestoredCount,
                      (unsigned long)expectedCount,
                      panelVisible ? @"YES" : @"NO");
    }
    if (!fullyRestoredStyled && styledExpectedCount > 0) {
        SpliceKit_log(@"[Captions] Persisted caption styled restore incomplete (styled=%lu expected=%lu); keeping automatic retries active",
                      (unsigned long)styledAppliedCount,
                      (unsigned long)styledExpectedCount);
    }
    if (!fullyRestoredPosition && needsPosition && expectedCount > 0) {
        SpliceKit_log(@"[Captions] Persisted caption position restore incomplete (position=%lu expected=%lu panelVisible=%@); keeping automatic retries active",
                      (unsigned long)positionAppliedCount,
                      (unsigned long)expectedCount,
                      panelVisible ? @"YES" : @"NO");
    }

    if (panelVisible) {
        if (fullyRestoredText && fullyRestoredStyled && fullyRestoredPosition) {
            self.lastHealedSequenceKey = sequenceKey;
        }
    } else if (fullyRestoredText && fullyRestoredStyled && fullyRestoredPosition) {
        self.lastHeadlessRestoredSequenceKey = sequenceKey;
    }
}

#pragma mark - State

- (NSDictionary *)getState {
    [self ensurePersistedStateLoaded];

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    switch (self.status) {
        case SpliceKitCaptionStatusIdle: state[@"status"] = @"idle"; break;
        case SpliceKitCaptionStatusTranscribing: state[@"status"] = @"transcribing"; break;
        case SpliceKitCaptionStatusReady: state[@"status"] = @"ready"; break;
        case SpliceKitCaptionStatusGenerating: state[@"status"] = @"generating"; break;
        case SpliceKitCaptionStatusError: state[@"status"] = @"error"; break;
    }

    state[@"wordCount"] = @(self.mutableWords.count);
    state[@"segmentCount"] = @(self.mutableSegments.count);
    NSUInteger estimatedTimingWordCount = 0;
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (word.timingEstimated) estimatedTimingWordCount++;
        }
    }
    state[@"estimatedTimingWordCount"] = @(estimatedTimingWordCount);
    state[@"engine"] = [self currentEngineID];
    state[@"style"] = [self.style toDictionary];
    state[@"transcriptText"] = [self editableTranscriptText];

    // NOTE: deliberately NOT named "error" — the RPC layer converts any result
    // containing a top-level "error" key into a JSON-RPC error envelope, which
    // would make getState unreadable whenever a stale errorMessage exists.
    if (self.errorMessage) state[@"lastError"] = self.errorMessage;
    if (self.lastGenerateResult) state[@"lastGenerateResult"] = self.lastGenerateResult;

    // Transcription provenance (mirrors what gets persisted per-sequence)
    if (self.transcriptionEngineUsed.length > 0 || self.transcribedAtISO.length > 0 ||
        self.transcribedAudioFingerprint.length > 0) {
        NSMutableDictionary *prov = [NSMutableDictionary dictionary];
        if (self.transcriptionEngineUsed.length > 0) prov[@"engine"] = self.transcriptionEngineUsed;
        if (self.transcribedAtISO.length > 0) prov[@"transcribedAt"] = self.transcribedAtISO;
        if (self.transcribedAudioDuration > 0) prov[@"audioDuration"] = @(self.transcribedAudioDuration);
        if (self.transcribedAudioSampleRate > 0) prov[@"audioSampleRate"] = @(self.transcribedAudioSampleRate);
        if (self.transcribedAudioFingerprint.length > 0) prov[@"audioFingerprint"] = self.transcribedAudioFingerprint;
        if (self.transcriptionJobSequenceKey.length > 0) prov[@"sequenceKey"] = self.transcriptionJobSequenceKey;
        if (self.transcriptionJobFingerprint.length > 0) prov[@"timelineFingerprint"] = self.transcriptionJobFingerprint;
        state[@"transcriptProvenance"] = prov;
    }

    // Segments
    NSMutableArray *segDicts = [NSMutableArray array];
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        [segDicts addObject:[seg toDictionary]];
    }
    state[@"segments"] = segDicts;

    // Grouping
    state[@"grouping"] = @{
        @"mode": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
        @"maxWords": @(self.maxWordsPerSegment),
        @"maxChars": @(self.maxCharsPerSegment),
        @"maxSeconds": @(self.maxSecondsPerSegment),
    };

    return state;
}

@end
