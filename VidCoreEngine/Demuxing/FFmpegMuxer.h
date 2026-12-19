// Writes MP4, QuickTime and Matroska files for export: encoded VideoToolbox video and copied streams.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FFmpegMuxerVideoCodec) {
  FFmpegMuxerVideoCodecHEVC = 0,
  FFmpegMuxerVideoCodecH264 = 1,
  FFmpegMuxerVideoCodecProRes422HQ = 2,
};

/// The encoded video stream's parameters. Colour values are H.273 / AVCOL_* codes.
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
/// In-memory fragmented MP4 (CMAF) muxer for HLS streaming.
- (nullable instancetype)initFragmentedMP4WithError:(NSError **)error;
+ (nullable instancetype)fragmentedMP4WithError:(NSError **)error NS_SWIFT_NAME(fragmentedMP4());
- (instancetype)init NS_UNAVAILABLE;

/// Adds the encoded video stream. Call before `writeHeader`.
- (BOOL)addVideoStream:(FFmpegMuxerVideoFormat *)format error:(NSError **)error;

/// Adds an encoded audio stream. Call before `writeHeader`.
- (BOOL)addAudioStream:(FFmpegMuxerAudioFormat *)format error:(NSError **)error;

/// Turns copied video by this rotation/flip (row-vector 2×2 matrix as `CGAffineTransform`)
/// on top of the source's display matrix; copying rewrites the matrix players use, never the
/// pictures. Call before `addCopiedStreams`.
- (void)setCopiedVideoOrientationA:(double)a b:(double)b c:(double)c d:(double)d
    NS_SWIFT_NAME(setCopiedVideoOrientation(a:b:c:d:));

/// Opens `url` and adds source `streamIndices` for copy over `[startTime, endTime)`. With
/// `alignToKeyframe`, source video must be included and output zero moves back to its keyframe
/// at/before `startTime` (read `copyOrigin`). Call once before `writeHeader`.
- (BOOL)addCopiedStreamsFromURL:(NSURL *)url
                  streamIndices:(NSArray<NSNumber *> *)streamIndices
                      startTime:(double)startTime
                        endTime:(double)endTime
                alignToKeyframe:(BOOL)alignToKeyframe
                          error:(NSError **)error
    NS_SWIFT_NAME(addCopiedStreams(from:streamIndices:startTime:endTime:alignToKeyframe:));

/// The source elapsed time written as output time zero by copied streams.
@property(nonatomic, readonly) double copyOrigin;

/// Output time of the last copied packet, for progress in stream-copy exports.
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

/// Writes one encoded audio access unit.
- (BOOL)writeAudioPacket:(NSData *)data
                     pts:(int64_t)pts
                     dts:(int64_t)dts
                duration:(int64_t)duration
                   error:(NSError **)error
    NS_SWIFT_NAME(writeAudioPacket(_:pts:dts:duration:));

/// When YES in fragmented stream-copy mode, copied packets keep their source timestamps
/// relative to `inputOrigin` (so `tfdt` reflects the VOD timeline position).
@property(nonatomic, assign) BOOL preserveCopiedTimestamps;

/// Seconds of source elapsed time subtracted from copied timestamps when
/// `preserveCopiedTimestamps` is YES, so copied tracks share a timeline starting at a trim's
/// start with encoded tracks. Default 0.
@property(nonatomic, assign) double copiedTimeOrigin;

/// Writes only the first copied video keyframe in each range (`addCopiedStreams` and each
/// `advanceCopyEndTo:`), for HLS I-frame playlists. Set before `addCopiedStreams`.
@property(nonatomic, assign) BOOL copiesKeyframesOnly;

/// Tags Dolby Vision HEVC `hvc1` rather than `dvh1`, keeping its `dvcC`/`dvvC` box, as HLS
/// signals backward-compatible Profile 8 with `SUPPLEMENTAL-CODECS`. Applies to copied and
/// encoded video; set before adding streams.
@property(nonatomic, assign) BOOL tagsDolbyVisionAsHEVC;

/// Base media time offset (in seconds) added to each track's `tfdt` box when flushing
/// fragments in fragmented MP4 mode, so seeked segments carry their VOD timeline offset.
@property(nonatomic, assign) double fragmentBaseTimeOffset;

/// Flushes and returns the `ftyp` + `moov` initialization segment in fragmented MP4 mode.
- (nullable NSData *)drainInitSegmentWithError:(NSError **)error;

/// Flushes the current `moof` + `mdat` media fragment in fragmented MP4 mode.
- (nullable NSData *)flushFragmentWithError:(NSError **)error;

/// Advances `endTime` for sequential fragmented stream-copy segments without reopening the input.
- (void)advanceCopyEndTo:(double)endTime;

/// Copies source packets whose output time is at or before `seconds`; INFINITY copies all
/// left in the range.
- (BOOL)copyPacketsThroughTime:(double)seconds error:(NSError **)error
    NS_SWIFT_NAME(copyPackets(through:));

/// Writes the trailer and closes the file.
- (BOOL)finishWithError:(NSError **)error;

/// Closes without a trailer and removes the partial file.
- (void)abort;

@end

@interface FFmpegMuxer (TextSubtitles)

/// Adds a text subtitle stream: 3GPP timed text (`tx3g`) in MP4 and QuickTime, SubRip in
/// Matroska. `language` is ISO 639-2 ("eng"). Call before `writeHeader`; returns the stream's
/// index for `writeTextSubtitle`, or nil with `error`.
- (nullable NSNumber *)addTextSubtitleStreamWithLanguage:(nullable NSString *)language
                                                   title:(nullable NSString *)title
                                                   error:(NSError **)error
    NS_SWIFT_NAME(addTextSubtitleStream(language:title:));

/// Writes one cue shown from `start` for `duration` seconds of output time. Cues of one stream
/// must come in start order, interleaved by time with the other streams' packets.
- (BOOL)writeTextSubtitle:(NSString *)text
                    start:(double)start
                 duration:(double)duration
                   stream:(NSInteger)streamIndex
                    error:(NSError **)error
    NS_SWIFT_NAME(writeTextSubtitle(_:start:duration:stream:));

@end

@interface FFmpegMuxer (Probing)

/// Whether `formatName` can store a stream of `codecName` (an FFmpeg codec name).
+ (BOOL)format:(NSString *)formatName supportsCodecNamed:(NSString *)codecName
    NS_SWIFT_NAME(format(_:supportsCodecNamed:));

/// Returns indexed keyframe timestamps (in elapsed seconds) for `streamIndex` in `url`
/// without scanning packets, or an empty array if the container has no keyframe index.
+ (NSArray<NSNumber *> *)keyframeTimestampsForURL:(NSURL *)url streamIndex:(int)streamIndex;

/// Indexed keyframes for `streamIndex` as `[seconds, byteOffset, videoBytes]`: offset is
/// container position of keyframe cluster/sample (-1 unknown); bytes runs to next keyframe
/// (-1 unless index lists every sample, as MP4/MOV). Deltas give muxed sizes without scanning.
+ (NSArray<NSArray<NSNumber *> *> *)keyframeIndexForURL:(NSURL *)url streamIndex:(int)streamIndex;

/// The outcome of sampling a video stream's indexed keyframes for random access points
/// an HLS segment can start on.
typedef NS_ENUM(NSInteger, FFmpegRandomAccessEvidence) {
  /// Every sampled keyframe was read and starts independently.
  FFmpegRandomAccessEvidenceVerified,
  /// A sampled keyframe was read and can't start a segment.
  FFmpegRandomAccessEvidenceRejected,
  /// The file, its index or a sampled keyframe couldn't be read.
  FFmpegRandomAccessEvidenceInconclusive,
  /// The codec has no check here.
  FFmpegRandomAccessEvidenceNotApplicable,
} NS_SWIFT_NAME(FFmpegRandomAccessEvidence);

/// Samples up to `samples` indexed keyframes spread through the file; each read packet must
/// match its index entry and be a random access point: H.264 IDR (recovery-point too), HEVC
/// IRAP (IDR/CRA/BLA; RASL accepted like x265 open GOPs, dropped at join). Bounded heuristic, not proof.
+ (FFmpegRandomAccessEvidence)randomAccessEvidenceForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                                 samples:(int)samples
    NS_SWIFT_NAME(randomAccessEvidence(for:streamIndex:samples:));

/// The stream's declared bit rate in bits per second (from the container or codec headers),
/// or 0 when it declares none.
+ (int64_t)declaredBitRateForURL:(NSURL *)url streamIndex:(int)streamIndex;

/// Seconds from container start to `streamIndex`'s first packet at/after `startTime`, reading
/// no further than `limit` seconds past it; -1 if none found. A stream starting late or with a
/// gap at the start can't be copied: its first segments would hold no samples.
+ (double)firstPacketTimeForURL:(NSURL *)url
                    streamIndex:(int)streamIndex
                      startTime:(double)startTime
                          limit:(double)limit
    NS_SWIFT_NAME(firstPacketTime(for:streamIndex:startTime:limit:));

/// For each `keyframeTimes` (seconds from container start), the earliest presentation time of
/// pictures from that keyframe to the first shown after it: an open GOP's leading pictures show
/// before their keyframe, so a segment cut there starts earlier. Keyframe's own time if unreadable.
+ (NSArray<NSNumber *> *)earliestPresentationTimesForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                           keyframeTimes:(NSArray<NSNumber *> *)keyframeTimes
    NS_SWIFT_NAME(earliestPresentationTimes(for:streamIndex:keyframeTimes:));

/// As `keyframeIndexForURL:streamIndex:`, also giving the summed declared bit rate of other
/// audio/video streams, or -1 when one declares none.
+ (NSArray<NSArray<NSNumber *> *> *)keyframeIndexForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                     otherStreamsBitRate:(int64_t *_Nullable)otherStreamsBitRate;

@end

NS_ASSUME_NONNULL_END
