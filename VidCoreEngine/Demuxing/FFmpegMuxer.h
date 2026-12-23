// Writes MP4, QuickTime and Matroska files for export: encoded VideoToolbox video and copied streams.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FFmpegMuxerVideoCodec) {
  FFmpegMuxerVideoCodecHEVC = 0,
  FFmpegMuxerVideoCodecH264 = 1,
  FFmpegMuxerVideoCodecProRes422HQ = 2,
};

/// Colour values are H.273 / AVCOL_* codes.
@interface FFmpegMuxerVideoFormat : NSObject
@property(nonatomic, assign) FFmpegMuxerVideoCodec codec;
@property(nonatomic, assign) int width;
@property(nonatomic, assign) int height;
/// `hvcC` or `avcC` record body; nil for ProRes.
@property(nonatomic, copy, nullable) NSData *extradata;
/// Packet timestamps are in units of 1 / timescale seconds.
@property(nonatomic, assign) int32_t timescale;
@property(nonatomic, assign) int32_t frameRateNumerator;
@property(nonatomic, assign) int32_t frameRateDenominator;
@property(nonatomic, assign) int colorPrimaries;
@property(nonatomic, assign) int colorTransfer;
@property(nonatomic, assign) int colorSpace;
@property(nonatomic, assign) BOOL fullRange;
/// AVChromaLocation; 0 leaves it unspecified.
@property(nonatomic, assign) int chromaLocation;
@property(nonatomic, assign) int bitDepth;
/// A 24-byte Dolby Vision configuration record body, written as `dvcC`/`dvvC`.
@property(nonatomic, copy, nullable) NSData *dolbyVisionConfiguration;
/// HDR10 static metadata. Zero luminance leaves the mastering display out.
@property(nonatomic, assign) double masteringDisplayMaxLuminance;
@property(nonatomic, assign) double masteringDisplayMinLuminance;
@property(nonatomic, assign) unsigned int maxContentLightLevel;
@property(nonatomic, assign) unsigned int maxFrameAverageLightLevel;
@end

typedef NS_ENUM(NSInteger, FFmpegMuxerAudioCodec) {
  FFmpegMuxerAudioCodecAAC = 0,
};

@interface FFmpegMuxerAudioFormat : NSObject
@property(nonatomic, assign) FFmpegMuxerAudioCodec codec;
@property(nonatomic, assign) int sampleRate;
@property(nonatomic, assign) int channelCount;
@property(nonatomic, assign) int bitrate;
/// Packet timestamps are in units of 1 / timescale seconds.
@property(nonatomic, assign) int32_t timescale;
/// AAC AudioSpecificConfig bytes (for `esds`).
@property(nonatomic, copy, nullable) NSData *extradata;
@end

/// Not thread-safe. Export uses one muxer from one actor.
@interface FFmpegMuxer : NSObject

/// `formatName` is an FFmpeg muxer name: "mp4", "mov" or "matroska".
- (nullable instancetype)initWithURL:(NSURL *)url
                          formatName:(NSString *)formatName
                               error:(NSError **)error;
/// In-memory fragmented MP4 (CMAF) for HLS.
- (nullable instancetype)initFragmentedMP4WithError:(NSError **)error;
+ (nullable instancetype)fragmentedMP4WithError:(NSError **)error NS_SWIFT_NAME(fragmentedMP4());
- (instancetype)init NS_UNAVAILABLE;

/// Call before `writeHeader`.
- (BOOL)addVideoStream:(FFmpegMuxerVideoFormat *)format error:(NSError **)error;

/// Call before `writeHeader`.
- (BOOL)addAudioStream:(FFmpegMuxerAudioFormat *)format error:(NSError **)error;

/// Extra rotation/flip (row-vector 2×2) composed onto copied video display matrix; call before `addCopiedStreams`.
- (void)setCopiedVideoOrientationA:(double)a b:(double)b c:(double)c d:(double)d
    NS_SWIFT_NAME(setCopiedVideoOrientation(a:b:c:d:));

/// Copies source streams over [startTime, endTime); alignToKeyframe needs video and moves output zero to
/// keyframe (see copyOrigin). Call before writeHeader.
- (BOOL)addCopiedStreamsFromURL:(NSURL *)url
                  streamIndices:(NSArray<NSNumber *> *)streamIndices
                      startTime:(double)startTime
                        endTime:(double)endTime
                alignToKeyframe:(BOOL)alignToKeyframe
                          error:(NSError **)error
    NS_SWIFT_NAME(addCopiedStreams(from:streamIndices:startTime:endTime:alignToKeyframe:));

/// The source elapsed time written as output time zero by copied streams.
@property(nonatomic, readonly) double copyOrigin;

/// Output time of last copied packet, for stream-copy progress.
@property(nonatomic, readonly) double copiedTime;

@property(nonatomic, readonly) BOOL copyFinished;

- (BOOL)writeHeaderWithError:(NSError **)error;

/// Writes one encoded video access unit (length-prefixed NAL units, or a ProRes frame).
- (BOOL)writeVideoPacket:(NSData *)data
                     pts:(int64_t)pts
                     dts:(int64_t)dts
                duration:(int64_t)duration
                keyframe:(BOOL)keyframe
                   error:(NSError **)error
    NS_SWIFT_NAME(writeVideoPacket(_:pts:dts:duration:keyframe:));

- (BOOL)writeAudioPacket:(NSData *)data
                     pts:(int64_t)pts
                     dts:(int64_t)dts
                duration:(int64_t)duration
                   error:(NSError **)error
    NS_SWIFT_NAME(writeAudioPacket(_:pts:dts:duration:));

/// Fragmented stream-copy: copied packets keep source timestamps relative to `inputOrigin` (tfdt reflects VOD).
@property(nonatomic, assign) BOOL preserveCopiedTimestamps;

/// With preserveCopiedTimestamps: source seconds subtracted from copied timestamps to align encoded tracks; default 0.
@property(nonatomic, assign) double copiedTimeOrigin;

/// Writes only first copied video keyframe per range for HLS I-frame playlists; set before `addCopiedStreams`.
@property(nonatomic, assign) BOOL copiesKeyframesOnly;

/// Tags DoVi HEVC hvc1 (not dvh1) keeping dvcC/dvvC, as HLS needs; copied/encoded video, set before adding streams.
@property(nonatomic, assign) BOOL tagsDolbyVisionAsHEVC;

/// Seconds added to each track's tfdt when flushing fragments, carrying VOD timeline offset.
@property(nonatomic, assign) double fragmentBaseTimeOffset;

/// Flushes and returns ftyp + moov init segment in fragmented mode.
- (nullable NSData *)drainInitSegmentWithError:(NSError **)error;

/// Flushes current moof + mdat media fragment.
- (nullable NSData *)flushFragmentWithError:(NSError **)error;

/// Advances endTime for sequential fragmented copy segments without reopening input.
- (void)advanceCopyEndTo:(double)endTime;

/// Copies source packets whose output time is at or before `seconds`; INFINITY copies the rest.
- (BOOL)copyPacketsThroughTime:(double)seconds error:(NSError **)error
    NS_SWIFT_NAME(copyPackets(through:));

- (BOOL)finishWithError:(NSError **)error;

/// Closes without a trailer and removes the partial file.
- (void)abort;

@end

@interface FFmpegMuxer (TextSubtitles)

/// tx3g in MP4/MOV, SubRip in Matroska; language is ISO 639-2. Call before writeHeader; returns stream index.
- (nullable NSNumber *)addTextSubtitleStreamWithLanguage:(nullable NSString *)language
                                                   title:(nullable NSString *)title
                                                   error:(NSError **)error
    NS_SWIFT_NAME(addTextSubtitleStream(language:title:));

/// Cues of one stream must be in start order, interleaved by time with other streams' packets.
- (BOOL)writeTextSubtitle:(NSString *)text
                    start:(double)start
                 duration:(double)duration
                   stream:(NSInteger)streamIndex
                    error:(NSError **)error
    NS_SWIFT_NAME(writeTextSubtitle(_:start:duration:stream:));

@end

@interface FFmpegMuxer (Probing)

/// codecName is an FFmpeg codec name.
+ (BOOL)format:(NSString *)formatName supportsCodecNamed:(NSString *)codecName
    NS_SWIFT_NAME(format(_:supportsCodecNamed:));

/// Indexed keyframe timestamps (elapsed seconds) without scanning; empty if unindexed.
+ (NSArray<NSNumber *> *)keyframeTimestampsForURL:(NSURL *)url streamIndex:(int)streamIndex;

/// Indexed keyframes as [seconds, byteOffset, videoBytes]: offset of cluster/sample (-1 unknown), bytes to next
/// keyframe (-1 unless every sample indexed, as MP4/MOV); deltas give muxed sizes without scanning.
+ (NSArray<NSArray<NSNumber *> *> *)keyframeIndexForURL:(NSURL *)url streamIndex:(int)streamIndex;

/// Outcome of sampling indexed keyframes for HLS random-access points.
typedef NS_ENUM(NSInteger, FFmpegRandomAccessEvidence) {
  FFmpegRandomAccessEvidenceVerified,
  FFmpegRandomAccessEvidenceRejected,
  FFmpegRandomAccessEvidenceInconclusive,
  FFmpegRandomAccessEvidenceNotApplicable,
} NS_SWIFT_NAME(FFmpegRandomAccessEvidence);

/// Samples indexed keyframes; each must match index and be a RAP (H.264 IDR/recovery; HEVC IRAP incl. RASL as
/// x265); heuristic.
+ (FFmpegRandomAccessEvidence)randomAccessEvidenceForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                                 samples:(int)samples
    NS_SWIFT_NAME(randomAccessEvidence(for:streamIndex:samples:));

/// Declared bit rate in bits per second (container or codec headers), or 0 when unknown.
+ (int64_t)declaredBitRateForURL:(NSURL *)url streamIndex:(int)streamIndex;

/// Seconds from container start to first packet at/after startTime, within limit; -1 if none.
+ (double)firstPacketTimeForURL:(NSURL *)url
                    streamIndex:(int)streamIndex
                      startTime:(double)startTime
                          limit:(double)limit
    NS_SWIFT_NAME(firstPacketTime(for:streamIndex:startTime:limit:));

/// Earliest presentation time from each keyframe to first picture shown after it (open-GOP leading pictures);
/// keyframe time if unreadable.
+ (NSArray<NSNumber *> *)earliestPresentationTimesForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                           keyframeTimes:(NSArray<NSNumber *> *)keyframeTimes
    NS_SWIFT_NAME(earliestPresentationTimes(for:streamIndex:keyframeTimes:));

/// As keyframeIndexForURL:streamIndex:, also other A/V streams' summed declared bit rate (-1 if unknown).
+ (NSArray<NSArray<NSNumber *> *> *)keyframeIndexForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                     otherStreamsBitRate:(int64_t *_Nullable)otherStreamsBitRate;

@end

NS_ASSUME_NONNULL_END
