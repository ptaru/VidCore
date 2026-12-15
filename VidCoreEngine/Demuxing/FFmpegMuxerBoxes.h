#pragma once

#import <Foundation/Foundation.h>
#include <cstdint>
#include <vector>

struct AVFormatContext;
struct AVPacket;

/// Adds each track's first packet DTS (or `fallbackOffsetSeconds`) to every tfdt in the
/// fragments of `buffer`.
void adjustFragmentTFDT(NSMutableData *buffer, AVFormatContext *fmt,
                        const std::vector<int64_t> &firstPacketDTS, double fallbackOffsetSeconds);
bool hasTopLevelBox(NSData *data, const char fourCC[4]);
/// Moves the boxes ahead of the first moof (a delayed moov, say) from `buffer` to `initOut`.
void extractInitBoxesBeforeMoof(NSMutableData *buffer, NSMutableData *initOut);
/// VPS, SPS and PPS from a length-prefixed HEVC packet as hvcC NAL unit arrays; empty unless
/// all three are present.
std::vector<uint8_t> hevcParameterSets(const AVPacket *packet, int lengthSize);
