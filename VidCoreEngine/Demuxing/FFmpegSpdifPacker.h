#import <Foundation/Foundation.h>

@class FFmpegDemuxerPacket;

NS_ASSUME_NONNULL_BEGIN

/// One or more IEC 61937 bursts, ready to write to a bitstream output.
@interface FFmpegSpdifBurst : NSObject
@property(nonatomic, readonly) NSData *data;
/// Presentation time of the first audio the burst carries.
@property(nonatomic, readonly) double presentationTime;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Packs AC-3/E-AC-3/TrueHD for HDMI bitstreaming: 48 kHz stereo AC-3, 192 kHz E-AC-3, 768 kHz stereo TrueHD
/// in 61440-byte MAT frames, 16-bit LE.
@interface FFmpegSpdifPacker : NSObject

/// Keys: `audioCodecId`, `audioSampleRate`, `audioChannels`, `audioTimeBaseNum/Den`, `audioExtradata`.
- (nullable instancetype)initWithAudioConfig:(NSDictionary<NSString *, id> *)config
                                       error:(NSError **)error;

/// Packs one packet; nil while TrueHD is still filling a MAT frame.
- (nullable FFmpegSpdifBurst *)packPacket:(FFmpegDemuxerPacket *)packet;

/// Drops buffered state for a new, discontinuous run.
- (BOOL)reset;

@end

NS_ASSUME_NONNULL_END
