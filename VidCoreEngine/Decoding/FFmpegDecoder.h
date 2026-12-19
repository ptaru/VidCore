#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

@class AVAudioPCMBuffer;
@class FFmpegDemuxerPacket;
@class FFmpegDoViMetadata;

NS_ASSUME_NONNULL_BEGIN

@interface FFmpegVideoInfo : NSObject
@property(nonatomic, assign) int width;
@property(nonatomic, assign) int height;
@property(nonatomic, assign) double frameRate;
@property(nonatomic, assign) double duration;
@property(nonatomic, copy) NSString *codecName;
/// False for VideoToolbox's software MPEG-2 decoder on Apple silicon.
@property(nonatomic, assign) BOOL isHardwareAccelerated;
/// Decoder used (e.g. "videotoolbox", "h264").
@property(nonatomic, copy) NSString *decoderName;
@property(nonatomic, copy) NSString *decoderDescription;
/// Color primaries (AVCOL_PRI_*: 1=BT.709, 9=BT.2020).
@property(nonatomic, assign) int colorPrimaries;
/// Transfer characteristics (AVCOL_TRC_*: 1=BT.709, 16=PQ/SMPTE2084, 18=HLG).
@property(nonatomic, assign) int colorTransfer;
/// Color space/matrix (AVCOL_SPC_*: 1=BT.709, 9=BT.2020nc).
@property(nonatomic, assign) int colorSpace;
/// Color range (AVCOL_RANGE_*: 1=video/limited, 2=full).
@property(nonatomic, assign) int colorRange;
/// Bits per color component (8, 10, 12).
@property(nonatomic, assign) int bitsPerComponent;
/// Whether the content is HDR (PQ or HLG transfer function).
@property(nonatomic, readonly) BOOL isHDR;
/// MaxCLL in cd/m², 0 if absent.
@property(nonatomic, assign) unsigned int maxContentLightLevel;
/// MaxFALL in cd/m², 0 if absent.
@property(nonatomic, assign) unsigned int maxFrameAverageLightLevel;
/// Mastering display maximum luminance in cd/m², 0 if absent.
@property(nonatomic, assign) float masteringDisplayMaxLuminance;
/// Mastering display minimum luminance in cd/m², 0 if absent.
@property(nonatomic, assign) float masteringDisplayMinLuminance;
@property(nonatomic, assign) BOOL isDolbyVision;
/// Dolby Vision Profile ID (e.g. 5, 7, 8), 0 if absent.
@property(nonatomic, assign) int doviProfile;
/// Audio codec (e.g. "aac"), nil if no audio stream.
@property(nonatomic, copy, nullable) NSString *audioCodecName;
/// Audio sample rate in Hz, 0 if no audio.
@property(nonatomic, assign) int audioSampleRate;
/// Number of audio channels, 0 if no audio.
@property(nonatomic, assign) int audioChannels;
@end

/// How a Dolby Vision Profile 7 enhancement layer can start decoding at an access unit.
typedef NS_ENUM(NSInteger, FFmpegEnhancementLayerEntry) {
  /// The access unit carries no enhancement layer picture.
  FFmpegEnhancementLayerEntryNone,
  /// Its enhancement layer picture is an IRAP picture.
  FFmpegEnhancementLayerEntryRandomAccess,
  /// Its enhancement layer picture needs earlier pictures.
  FFmpegEnhancementLayerEntryDependent,
};

@interface FFmpegFrame : NSObject
/// Presentation timestamp in seconds.
@property(nonatomic, assign) double presentationTime;
@end

@interface FFmpegVideoFrame : FFmpegFrame
/// Private playback layout with low-aligned 10-bit Y, Cb and Cr planes.
@property(class, nonatomic, readonly) OSType planar10Format;
/// Zero for system formats; private layouts are sampled as three independent planes.
+ (int)privatePlanarDepth:(OSType)type;
+ (BOOL)privatePlanarFullRange:(OSType)type;
+ (nullable CVPixelBufferRef)copyStandardFromPlanar:(CVPixelBufferRef)pixels CF_RETURNS_RETAINED
    NS_SWIFT_NAME(copyStandard(from:));
/// Compatibility entry point for the original VC10 layout.
+ (nullable CVPixelBufferRef)copyP010FromPlanar:(CVPixelBufferRef)pixels CF_RETURNS_RETAINED
    NS_SWIFT_NAME(copyP010(from:));
@property(nonatomic, assign) CVPixelBufferRef pixelBuffer;
@property(nonatomic, assign) BOOL interlaced;
/// When interlaced, whether the top field is temporally first.
@property(nonatomic, assign) BOOL topFieldFirst;
/// Whether the picture repeats its first field, as soft-telecined film does.
@property(nonatomic, assign) BOOL repeatsFirstField;
/// Dolby Vision Profile ID (e.g. 5, 8), 0 if absent.
@property(nonatomic, assign) int doviProfile;
/// In-band Profile 8 base-layer compatibility, when identified from decoded VUI.
@property(nonatomic, assign) int inferredDolbyVisionCompatibilityID;
@property(nonatomic, assign) float hdr10PlusPeakNits;
@property(nonatomic, assign) BOOL isHDR10Plus;
/// Dolby Vision Profile 5 reshaping metadata, nil for other content.
@property(nonatomic, strong, nullable) FFmpegDoViMetadata *doviMetadata;
/// Duration in seconds, or zero when the decoder has no duration.
@property(nonatomic, assign) double sourceDuration;
/// YES for confirmed FEL mapping, NO for confirmed MEL, nil if unknown.
@property(nonatomic, strong, nullable) NSNumber *dolbyVisionFEL;
/// The P7 enhancement layer picture shown with this base layer picture.
@property(nonatomic, assign, nullable) CVPixelBufferRef enhancementPixelBuffer;
/// Reshaping and residual parameters for composing the enhancement layer.
@property(nonatomic, strong, nullable) FFmpegDoViMetadata *enhancementMetadata;
/// P8.1 RPU for the composed picture: this frame's display metadata with identity mapping.
@property(nonatomic, strong, nullable) NSData *enhancementRPU;
/// Identity of the access unit the picture was decoded from.
@property(nonatomic, assign) int64_t pictureID;
/// HEVC RPU payload without the NAL header. P7 carries a rewritten P8.1 payload keeping the
/// source mapping, for presenting the base layer on its own.
@property(nonatomic, strong, nullable) NSData *dolbyVisionRPU;
/// RPU as received, before any rewriting.
@property(nonatomic, strong, nullable) NSData *originalDolbyVisionRPU;
/// Level 5 active-area offsets in pixels (left, right, top, bottom).
@property(nonatomic, assign) uint16_t activeAreaLeft;
@property(nonatomic, assign) uint16_t activeAreaRight;
@property(nonatomic, assign) uint16_t activeAreaTop;
@property(nonatomic, assign) uint16_t activeAreaBottom;
/// Per-frame Ambient Viewing Environment metadata.
@property(nonatomic, strong, nullable) NSData *ambientLightMetadata;
@end

@interface FFmpegAudioFrame : FFmpegFrame
@property(nonatomic, strong) AVAudioPCMBuffer *pcmBuffer;
@end

@interface FFmpegSubtitleBitmap : NSObject
@property(nonatomic, strong) NSData *data;
@property(nonatomic, assign) int width;
@property(nonatomic, assign) int height;
@property(nonatomic, assign) double normalizedX;
@property(nonatomic, assign) double normalizedY;
@property(nonatomic, assign) double normalizedWidth;
@property(nonatomic, assign) double normalizedHeight;
@end

@interface FFmpegSubtitleFrame : FFmpegFrame
@property(nonatomic, assign) double startTime;
/// End time of the subtitle (or -1 if unknown/duration-based).
@property(nonatomic, assign) double endTime;
/// Text content (if text-based).
@property(nonatomic, copy, nullable) NSString *text;

@property(nonatomic, copy, nullable) NSArray<FFmpegSubtitleBitmap *> *bitmaps;

@property(nonatomic, assign) BOOL isASS;
@end

/// Why a software picture was converted instead of decoded into a direct IOSurface.
/// Raw values are stable: they index `SoftwareDecodeCounters.fallbackFrames`.
typedef NS_ENUM(NSInteger, SoftwareFallbackReason) {
  /// Direct pictures were turned off (`directSoftwarePictures` = NO in the config).
  SoftwareFallbackReasonDisabled,
  /// The decoder cannot write into caller-supplied buffers (no `AV_CODEC_CAP_DR1`).
  SoftwareFallbackReasonNoDirectRendering,
  /// The pixel format has no planar IOSurface layout, such as monochrome or packed RGB.
  SoftwareFallbackReasonUnsupportedFormat,
  /// The consumer requires a standard Core Video format (export, AirPlay, Dolby Vision).
  SoftwareFallbackReasonStandardFormatRequired,
  /// Dimensions are not a multiple of the chroma subsampling.
  SoftwareFallbackReasonOddDimensions,
  /// The pool, IOSurface or its plane geometry could not satisfy the decoder.
  SoftwareFallbackReasonAllocationFailed,
};
static const NSInteger SoftwareFallbackReasonCount = 6;

/// Monotonic counts for one decoder; bytes are those written by CPU copies or conversions.
typedef struct {
  NSInteger fallbackFrames[6];
  /// Bytes written converting fallback pictures to Core Video formats.
  int64_t convertedBytes;
  /// Bytes written packing direct planar pictures for standard-format consumers.
  int64_t packedBytes;
  /// Bytes of pictures whose film grain dav1d synthesised on the CPU.
  int64_t cpuGrainBytes;
  /// Direct pictures allocated, and how many required a new IOSurface.
  NSInteger poolAllocations;
  NSInteger poolSurfacesCreated;
  /// Pools created, including those recreated by a format or size change.
  NSInteger poolsCreated;
  /// Direct pictures held by decoder or presentation now, and the most at once.
  NSInteger poolLive;
  NSInteger poolPeakLive;
} SoftwareDecodeCounters;

/// Shared by a decoder, its picture pool and leased pictures. All members are lock-free
/// atomics, so any thread may update/read them; a snapshot is not one instant across fields.
NS_SWIFT_SENDABLE
@interface SoftwareDecodeStatistics : NSObject
- (SoftwareDecodeCounters)snapshot;
@end

@interface FFmpegDecoder : NSObject

/// Starts one-time GPU setup for software playback (AV1 grain kernel) in the background;
/// playback never waits for it, `wait` is for tests.
+ (void)prepareSoftwareDecodingWaiting:(BOOL)wait NS_SWIFT_NAME(prepareSoftwareDecoding(waiting:));

- (nullable instancetype)initWithDemuxerConfig:
                             (NSDictionary<NSString *, id> *)config
                                         error:(NSError **)error;

- (NSString *)activeDecodePath;
- (nullable FFmpegVideoInfo *)getVideoInfo;

/// Software picture counters for this decoder's lifetime.
@property(nonatomic, readonly) SoftwareDecodeStatistics *softwareStatistics;

/// Stops once the stream proves to carry a minimal enhancement layer.
@property(nonatomic, readonly) BOOL decodesEnhancementLayer;
/// Low-latency software decoding for scrubbing; applied at the next codec flush.
@property(nonatomic) BOOL prefersLowLatency;

- (FFmpegEnhancementLayerEntry)enhancementLayerEntryForPacket:(FFmpegDemuxerPacket *)packet;

/// Whether a seek may skip this video packet: unreferenced and its parameter sets repeat ones
/// in `knownParameterSets`. HEVC (hvcC, highest temporal layer), H.264 (avcC) and AV1 qualify.
/// Call every decoded packet in order: kept ones add sets; AV1 sequence headers update state.
- (BOOL)isUnreferencedVideoPacket:(FFmpegDemuxerPacket *)packet
               knownParameterSets:(NSMutableSet<NSData *> *)knownParameterSets;

/// With multi-threaded decoding, a single packet may produce multiple frames.
- (nullable NSArray<FFmpegVideoFrame *> *)decodeVideoPacketWithAllFrames:
    (FFmpegDemuxerPacket *)packetData;

- (nullable NSArray<FFmpegVideoFrame *> *)decodeVideoPackets:
    (NSArray<FFmpegDemuxerPacket *> *)packets;

/// Drains any hardware-decoded frames held in the VideoToolbox reorder window without resetting
/// the codec state. Returns `nil` on software decoders.
- (nullable NSArray<FFmpegVideoFrame *> *)drainVideoReorderWindow;

/// With codecs like TrueHD, a single packet may produce multiple frames.
- (nullable NSArray<FFmpegAudioFrame *> *)decodeAudioPacketWithAllFrames:
    (FFmpegDemuxerPacket *)packetData;

- (nullable NSArray<FFmpegAudioFrame *> *)decodeAudioPackets:
    (NSArray<FFmpegDemuxerPacket *> *)packets;

- (nullable FFmpegSubtitleFrame *)decodeSubtitlePacket:
    (FFmpegDemuxerPacket *)packetData;

/// Flushes the decoder to signal end of stream; call before draining remaining frames.
- (void)flushMediaDecoder;

/// Drains remaining buffered frames; call repeatedly after flushing until nil.
- (nullable FFmpegVideoFrame *)drainVideoFrame;

/// Flushes the audio decoder to signal end of stream; call before draining audio frames.
- (void)flushAudioDecoder;

/// Drains remaining buffered audio frames; call repeatedly after flushing until nil.
- (nullable FFmpegAudioFrame *)drainAudioFrame;

/// Resets decoder state when seeking.
- (void)flushCodecBuffers;

/// Reinitialises the audio codec context and resampler for the new format; required when
/// switching audio tracks with different codecs (e.g. AAC to EAC3).
- (BOOL)switchAudioStream:(NSDictionary<NSString *, id> *)config;

- (nullable NSString *)subtitleHeader;

- (BOOL)switchSubtitleStream:(NSDictionary<NSString *, id> *)config;

- (void)close;

@end

NS_ASSUME_NONNULL_END
