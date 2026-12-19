#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Data Structures

@interface FFmpegDemuxerVideoInfo : NSObject
@property(nonatomic, assign) BOOL networkSeekable;
@property(nonatomic, assign) int32_t width;
@property(nonatomic, assign) int32_t height;
@property(nonatomic, assign) double frameRate;
@property(nonatomic, assign) CGAffineTransform displayTransform;
@property(nonatomic, assign) double duration;
@property(nonatomic, copy) NSString *formatName;
@property(nonatomic, copy) NSString *codecName;
@property(nonatomic, assign) int colorPrimaries;
@property(nonatomic, assign) int colorTransfer;
@property(nonatomic, assign) int colorSpace;
@property(nonatomic, assign) int colorRange;
/// Chroma sample location (AVCHROMA_LOC_*: 0=unspecified, 1=left, 3=top left).
@property(nonatomic, assign) int chromaLocation;
@property(nonatomic, assign) int bitsPerComponent;
@property(nonatomic, assign) BOOL isHDR;
@property(nonatomic, assign) BOOL isDolbyVision;
@property(nonatomic, assign) uint8_t doviProfile;
@property(nonatomic, assign) uint8_t doviCompatibilityID;
/// The stream declares interlaced coding (container or probed field order); NO when progressive or unknown.
@property(nonatomic, assign) BOOL isInterlaced;
@property(nonatomic, assign) uint16_t maxContentLightLevel;
@property(nonatomic, assign) uint16_t maxFrameAverageLightLevel;
@property(nonatomic, assign) double masteringDisplayMaxLuminance;
@property(nonatomic, assign) double masteringDisplayMinLuminance;
/// Nominal bitrates in bits per second from the container headers; 0 when unknown.
@property(nonatomic, assign) int64_t videoBitRate;
@property(nonatomic, assign) int64_t audioBitRate;
@property(nonatomic, assign) int64_t containerBitRate;

@property(nonatomic, copy, nullable) NSString *audioCodecName;
@property(nonatomic, assign) int audioSampleRate;
@property(nonatomic, assign) int audioChannels;
@property(nonatomic, assign) int32_t sampleAspectRatioNum;
@property(nonatomic, assign) int32_t sampleAspectRatioDen;
@end

@interface FFmpegVideoTrackInfo : NSObject
@property(nonatomic, assign) uint8_t doviProfile;
@property(nonatomic, assign) uint8_t doviCompatibilityID;
@property(nonatomic, assign) int streamIndex;
@property(nonatomic, copy, nullable) NSString *title;
@property(nonatomic, copy) NSString *codecName;
@property(nonatomic, assign) int width;
@property(nonatomic, assign) int height;
@end

@interface FFmpegAudioTrackInfo : NSObject
@property(nonatomic, assign) int streamIndex;
@property(nonatomic, copy, nullable) NSString *language;
@property(nonatomic, copy, nullable) NSString *title;
@property(nonatomic, copy) NSString *codecName;
@property(nonatomic, assign) int sampleRate;
@property(nonatomic, assign) int channels;
@property(nonatomic, assign) BOOL isDefault;
/// E-AC-3 carrying Dolby Atmos (joint object coding).
@property(nonatomic, assign) BOOL hasJointObjectCoding;
/// AAC only: the container's AudioSpecificConfig, nil when it has none (ADTS).
@property(nonatomic, copy, nullable) NSData *audioSpecificConfig;
/// AAC only: profile found by probing the first frames (FF_PROFILE_AAC_*, object type minus
/// one), or -1 when unknown or not probed (as by the native Matroska demuxer).
@property(nonatomic, assign) int probedAACProfile;
@end

@interface FFmpegSubtitleTrackInfo : NSObject
@property(nonatomic, assign) int streamIndex;
@property(nonatomic, copy, nullable) NSString *language;
@property(nonatomic, copy, nullable) NSString *title;
@property(nonatomic, copy) NSString *codecName;
@property(nonatomic, assign) BOOL isDefault;
@property(nonatomic, assign) BOOL isBitmap;
/// The container flags the track as forced (foreign dialogue only).
@property(nonatomic, assign) BOOL isForced;
/// The container flags the track for the deaf and hard of hearing (SDH).
@property(nonatomic, assign) BOOL isHearingImpaired;
@end

/// Chapter metadata on the elapsed playback timeline.
@interface FFmpegChapterInfo : NSObject
@property(nonatomic, assign) int64_t chapterID;
@property(nonatomic, assign) double startTime;
@property(nonatomic, copy, nullable) NSString *title;
@end

@interface FFmpegDemuxerPacket : NSObject
@property(nonatomic, assign, readonly) int streamIndex;
/// Elapsed presentation time, or NAN if the packet has no PTS.
@property(nonatomic, assign) double presentationTime;
@property(nonatomic, assign) double durationSeconds;
@property(nonatomic, strong) NSData *data;
@property(nonatomic, assign) int64_t size;
@property(nonatomic, assign) int64_t pts;
@property(nonatomic, assign) int64_t dts;
@property(nonatomic, assign) int64_t duration;
@property(nonatomic, assign) BOOL isVideo;
@property(nonatomic, assign) BOOL isAudio;
@property(nonatomic, assign) BOOL isSubtitle;
@property(nonatomic, assign) BOOL isKeyframe;

/// A packet whose `size`-byte payload the caller writes in place through `mutablePayload`
/// (followed by libavcodec's input padding). Set the timing and type properties too:
/// `copyToAVPacket:` takes them from the properties.
- (nullable instancetype)initWithStreamIndex:(int)streamIndex payloadSize:(int)size;

/// Retains immutable video bytes directly. Set timing and type before publication.
- (instancetype)initWithStreamIndex:(int)streamIndex videoPayload:(NSData *)payload;

/// The writable payload of a packet made with `initWithStreamIndex:payloadSize:`, else NULL.
@property(nonatomic, readonly, nullable) void *mutablePayload NS_RETURNS_INNER_POINTER;

/// Creates a CMBlockBuffer referencing this packet's memory without copying; it retains the
/// bytes' owner until release.
- (nullable CMBlockBufferRef)createCMBlockBuffer CF_RETURNS_RETAINED;

/// References an existing AVPacket or copies native video into padded FFmpeg storage.
/// `outPacket` must be a valid AVPacket pointer.
- (BOOL)copyToAVPacket:(void *)outPacket;

/// Attaches HDR10+ from an ITU-T T.35 payload (Matroska BlockAddID 4) as
/// `AV_PKT_DATA_DYNAMIC_HDR10_PLUS`, as libavformat does; other providers/apps ignored.
/// Native Matroska packets only.
- (BOOL)attachHDR10PlusFromITUT35:(NSData *)payload;

/// HDR10+ window-0 luminance from the packet's `AV_PKT_DATA_DYNAMIC_HDR10_PLUS`, if any.
- (BOOL)getHDR10PlusPeakNits:(double *)peakNits averageNits:(double *)averageNits;

@end

#pragma mark - FFmpegDemuxer

typedef NS_ENUM(NSInteger, FFmpegDemuxReadStatus) {
  FFmpegDemuxReadStatusPacket,
  FFmpegDemuxReadStatusEndOfFile,
  FFmpegDemuxReadStatusRetry,
  FFmpegDemuxReadStatusSkipped,
  FFmpegDemuxReadStatusInterrupted,
  FFmpegDemuxReadStatusFailed,
};

@interface FFmpegFontAttachment : NSObject
@property(nonatomic, copy, readonly) NSString *filename;
@property(nonatomic, copy, readonly) NSData *data;
- (instancetype)initWithFilename:(NSString *)filename data:(NSData *)data NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@class DiscTitleDescriptor;

/// Demuxing only; decoding is FFmpegDecoder's job.
@interface FFmpegDemuxer : NSObject
/// Safe during reads and close. The source snapshots its counters under its cache lock.
@property(nonatomic, readonly, nullable) NSDictionary<NSString *, NSNumber *> *httpStatistics;

#pragma mark - Initialization

- (nullable instancetype)initWithURL:(NSURL *)url error:(NSError **)error;
- (nullable instancetype)initWithSubtitleFileURL:(NSURL *)url
                                        frameRate:(double)frameRate
                                        companion:(nullable NSURL *)companion
                                            error:(NSError **)error;
- (nullable instancetype)initWithURL:(NSURL *)url
                   videoStreamIndex:(int)streamIndex
                              error:(NSError **)error;

- (nullable instancetype)initWithURL:(NSURL *)url
                   videoStreamIndex:(int)streamIndex
                         titleID:(nullable NSString *)titleID
                              error:(NSError **)error;
@property(nonatomic, readonly) NSArray<DiscTitleDescriptor *> *discTitles;
@property(nonatomic, readonly, nullable) NSString *selectedTitleID;
@property(nonatomic, readonly) BOOL supportsDiscMenu;

@property(nonatomic, assign, readonly) int videoStreamIndex;
- (NSArray<FFmpegVideoTrackInfo *> *)getVideoTracks;
- (NSDictionary<NSNumber *, NSNumber *> *)streamIndicesByTransportPID;

#pragma mark - I/O Control

/// Request any in-flight I/O to abort (best-effort, used for scrub cancellation).
- (void)requestAbortIO;

- (void)clearAbortIO;

#pragma mark - Metadata

- (nullable FFmpegDemuxerVideoInfo *)getVideoInfo;

- (NSArray<FFmpegChapterInfo *> *)getChapters;

/// Embedded TrueType/OpenType fonts for ASS subtitle rendering.
- (NSArray<FFmpegFontAttachment *> *)getFontAttachments;

/// Full configuration for FFmpegDecoder decode-only mode, without a URL. Keys: codecId,
/// width, height, extradata, timeBaseNum, timeBaseDen, audioCodecId, audioExtradata,
/// audioSampleRate, audioChannels, etc.
- (nullable NSDictionary<NSString *, id> *)getDecoderConfig;

/// Keys: audioCodecId, audioSampleRate, audioChannels, audioTimeBaseNum/Den, audioExtradata,
/// audioStreamIndex.
- (nullable NSDictionary<NSString *, id> *)getAudioDecoderConfigForStream:
    (int)streamIndex;

/// Keys: subtitleCodecId, subtitleTimeBaseNum/Den, subtitleExtradata, subtitleStreamIndex.
- (nullable NSDictionary<NSString *, id> *)getSubtitleDecoderConfigForStream:
    (int)streamIndex;

@property(nonatomic, readonly) int videoCodecId;

@property(nonatomic, readonly) int32_t timeBaseNum;

@property(nonatomic, readonly) int32_t timeBaseDen;

#pragma mark - Demuxing

/// Reads a selected packet or reports why none is available. Video-only reads discard audio
/// and subtitles before wrapping; skipping audio keeps selected video/subtitle packets; a
/// finite audioEndFloor discards audio ending before that elapsed time.
- (nullable FFmpegDemuxerPacket *)readPacketWithStatus:(FFmpegDemuxReadStatus *)status
                                                 code:(int *)code
                                            videoOnly:(BOOL)videoOnly
                                            skipAudio:(BOOL)skipAudio
                                         audioEndFloor:(double)audioEndFloor
    NS_SWIFT_NAME(readPacket(status:code:videoOnly:skipAudio:audioEndFloor:));

#pragma mark - Seeking

/// Collect selected subtitle packets around a seek target. Moves the demux position.
- (NSArray<FFmpegDemuxerPacket *> *)subtitlePrerollForTime:(double)seconds lookback:(double)lookback;

/// Whether the container index lists subtitle stream `streamIndex`'s blocks for range reads
/// without scanning from the start. Loads Matroska cues first, moving the demux position.
- (BOOL)isSubtitleStreamIndexed:(int)streamIndex;

/// Selected subtitle packets starting before `end` that can still show at `start`: indexed
/// tracks start just before the latest blocks at `start`, others `lookback` seconds earlier.
/// Reads until video passes `end`; moves the demux position.
- (NSArray<FFmpegDemuxerPacket *> *)subtitlePacketsFrom:(double)start
                                                     to:(double)end
                                               lookback:(double)lookback
    NS_SWIFT_NAME(subtitlePackets(from:to:lookback:));

/// Reads every packet of `streamIndex` from the start of the file. Moves the demux position.
- (NSArray<FFmpegDemuxerPacket *> *)allSubtitlePacketsForStream:(int)streamIndex
    NS_SWIFT_NAME(allSubtitlePackets(forStream:));

/// Position the demuxer using elapsed playback time. Returns a libavformat status.
- (int)seekToTime:(double)seconds NS_SWIFT_NAME(seek(to:));

/// Returns the elapsed timestamp of the first indexed video keyframe strictly after `seconds`, or NAN if unavailable.
- (double)nextKeyframeTimeAfter:(double)seconds NS_SWIFT_NAME(nextKeyframeTime(after:));

/// Bound I/O for a seek. Pass zero to remove the deadline.
- (void)setSeekTimeout:(double)seconds;
- (double)audioSeekPreroll;
+ (NSString *)messageForErrorCode:(int)code NS_SWIFT_NAME(message(forErrorCode:));

#pragma mark - Utilities

/// Cover image data (JPEG/PNG), or nil if not found.
- (nullable NSData *)extractCoverImage;

/// The format context's metadata keyed by upper-cased name (libavformat merges Matroska Info
/// Title and movie-level Tags here). Empty for discs.
- (NSDictionary<NSString *, NSString *> *)getContainerMetadata;

/// Audio track info, or nil if none.
- (nullable NSArray<FFmpegAudioTrackInfo *> *)getAudioTracks;

/// Selects `streamIndex` (from getAudioTracks), or -1 for no audio; NO if invalid.
- (BOOL)selectAudioStream:(int)streamIndex;

/// Selected stream index, or -1 if no audio.
- (int)selectedAudioStreamIndex;

- (nullable NSArray<FFmpegSubtitleTrackInfo *> *)getSubtitleTracks;

/// Selects `streamIndex`, or -1 to disable subtitles.
- (BOOL)selectSubtitleStream:(int)streamIndex;

/// Selected stream index, or -1 if none.
- (int)selectedSubtitleStreamIndex;
- (BOOL)selectSubtitleStream:(int)streamIndex secondaryStream:(int)secondaryIndex;

- (void)close;

/// Whether extradata was manually synthesized due to missing headers.
@property(nonatomic, readonly) BOOL didSynthesizeExtradata;

@end

NS_ASSUME_NONNULL_END
