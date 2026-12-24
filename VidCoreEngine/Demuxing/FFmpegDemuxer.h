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
/// AAC only: probed profile (object type minus one), or -1 when unknown/not probed.
@property(nonatomic, assign) int probedAACProfile;
@end

@interface FFmpegSubtitleTrackInfo : NSObject
@property(nonatomic, assign) int streamIndex;
@property(nonatomic, copy, nullable) NSString *language;
@property(nonatomic, copy, nullable) NSString *title;
@property(nonatomic, copy) NSString *codecName;
@property(nonatomic, assign) BOOL isDefault;
@property(nonatomic, assign) BOOL isBitmap;
/// Container-forced track (foreign dialogue only).
@property(nonatomic, assign) BOOL isForced;
/// Container flags the track for the deaf and hard of hearing (SDH).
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
/// Native packets outside the edit range: decoded (`AV_PKT_FLAG_DISCARD`) but not presented.
@property(nonatomic, assign) BOOL isDiscarded;
/// Native audio packets: samples the decoder drops from the start and end.
@property(nonatomic, assign) int leadingTrimSamples;
@property(nonatomic, assign) int trailingTrimSamples;

/// Packet with writable `size`-byte payload (plus libavcodec padding); set timing/type before `copyToAVPacket:`.
- (nullable instancetype)initWithStreamIndex:(int)streamIndex payloadSize:(int)size;

/// Retains immutable video bytes; set timing/type before publication.
- (instancetype)initWithStreamIndex:(int)streamIndex videoPayload:(NSData *)payload;

/// Writable payload of a `payloadSize:` packet, else NULL.
@property(nonatomic, readonly, nullable) void *mutablePayload NS_RETURNS_INNER_POINTER;

/// Zero-copy CMBlockBuffer retaining the bytes' owner until release.
- (nullable CMBlockBufferRef)createCMBlockBuffer CF_RETURNS_RETAINED;

/// References existing AVPacket or copies native video into padded FFmpeg storage; `outPacket` must be valid.
- (BOOL)copyToAVPacket:(void *)outPacket;

/// Attaches ITU-T T.35 (Matroska BlockAddID 4) HDR10+ as libavformat does; native Matroska packets only.
- (BOOL)attachHDR10PlusFromITUT35:(NSData *)payload;

/// Window-0 HDR10+ luminance from AV_PKT_DATA_DYNAMIC_HDR10_PLUS, if present.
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

/// Best-effort abort of in-flight I/O (scrub cancellation).
- (void)requestAbortIO;

- (void)clearAbortIO;

#pragma mark - Metadata

- (nullable FFmpegDemuxerVideoInfo *)getVideoInfo;

- (NSArray<FFmpegChapterInfo *> *)getChapters;

/// Embedded TrueType/OpenType fonts for ASS rendering.
- (NSArray<FFmpegFontAttachment *> *)getFontAttachments;

/// Decoder-only config (no URL): codecId, width, height, extradata, timebases, audioCodecId, audioExtradata,
/// sample rate/channels, etc.
- (nullable NSDictionary<NSString *, id> *)getDecoderConfig;

/// Keys: audioCodecId, audioSampleRate, audioChannels, audioTimeBaseNum/Den, audioExtradata, audioStreamIndex.
- (nullable NSDictionary<NSString *, id> *)getAudioDecoderConfigForStream:
    (int)streamIndex;

/// Keys: subtitleCodecId, subtitleTimeBaseNum/Den, subtitleExtradata, subtitleStreamIndex.
- (nullable NSDictionary<NSString *, id> *)getSubtitleDecoderConfigForStream:
    (int)streamIndex;

@property(nonatomic, readonly) int videoCodecId;

@property(nonatomic, readonly) int32_t timeBaseNum;

@property(nonatomic, readonly) int32_t timeBaseDen;

#pragma mark - Demuxing

/// Reads one selected packet; videoOnly discards audio/subtitles, skipAudio drops audio, audioEndFloor drops
/// audio ending earlier.
- (nullable FFmpegDemuxerPacket *)readPacketWithStatus:(FFmpegDemuxReadStatus *)status
                                                 code:(int *)code
                                            videoOnly:(BOOL)videoOnly
                                            skipAudio:(BOOL)skipAudio
                                         audioEndFloor:(double)audioEndFloor
    NS_SWIFT_NAME(readPacket(status:code:videoOnly:skipAudio:audioEndFloor:));

#pragma mark - Seeking

/// Moves the demux position.
- (NSArray<FFmpegDemuxerPacket *> *)subtitlePrerollForTime:(double)seconds lookback:(double)lookback;

/// Whether index lists stream's blocks for range reads; loads Matroska cues (moves demux position).
- (BOOL)isSubtitleStreamIndexed:(int)streamIndex;

/// Subtitle packets that can show at `start`: indexed tracks start at latest blocks, others `lookback`
/// earlier; reads until video passes `end`; moves position.
- (NSArray<FFmpegDemuxerPacket *> *)subtitlePacketsFrom:(double)start
                                                     to:(double)end
                                               lookback:(double)lookback
    NS_SWIFT_NAME(subtitlePackets(from:to:lookback:));

/// Reads from the start of the file; moves the demux position. Fails when interrupted or when the file
/// can't be read to its end; damaged data ends the list instead, as it would on every read.
- (nullable NSArray<FFmpegDemuxerPacket *> *)allSubtitlePacketsForStream:(int)streamIndex
                                                                    error:(NSError **)error
    NS_SWIFT_NAME(allSubtitlePackets(forStream:));

/// Seeks by elapsed playback time; returns a libavformat status.
- (int)seekToTime:(double)seconds NS_SWIFT_NAME(seek(to:));

/// First indexed video keyframe timestamp strictly after `seconds`, or NAN.
- (double)nextKeyframeTimeAfter:(double)seconds NS_SWIFT_NAME(nextKeyframeTime(after:));

/// Bound I/O for a seek. Pass zero to remove the deadline.
- (void)setSeekTimeout:(double)seconds;
- (double)audioSeekPreroll;
+ (NSString *)messageForErrorCode:(int)code NS_SWIFT_NAME(message(forErrorCode:));

#pragma mark - Utilities

- (nullable NSData *)extractCoverImage;

/// Metadata keyed by upper-cased name; empty for discs.
- (NSDictionary<NSString *, NSString *> *)getContainerMetadata;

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

@property(nonatomic, readonly) BOOL didSynthesizeExtradata;

@end

NS_ASSUME_NONNULL_END
