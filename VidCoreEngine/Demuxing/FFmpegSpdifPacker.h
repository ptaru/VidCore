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

/// Packs AC-3, E-AC-3 and TrueHD packets for HDMI bitstreaming. AC-3 bursts suit a 48 kHz
/// two-channel link, E-AC-3 192 kHz, TrueHD in 61440-byte MAT frames carried as a 768 kHz
/// two-channel stream; 16-bit little-endian words. Reset when packets stop being contiguous.
@interface FFmpegSpdifPacker : NSObject

/// Keys: `audioCodecId`, `audioSampleRate`, `audioChannels`, `audioTimeBaseNum/Den`, `audioExtradata`.
- (nullable instancetype)initWithAudioConfig:(NSDictionary<NSString *, id> *)config
                                       error:(NSError **)error;

/// Packs a packet. Returns the bursts it completed, which may be none while TrueHD fills a MAT frame.
- (nullable FFmpegSpdifBurst *)packPacket:(FFmpegDemuxerPacket *)packet;

/// Drops buffered state so the next packet can start a new, discontinuous run.
- (BOOL)reset;

@end

NS_ASSUME_NONNULL_END
