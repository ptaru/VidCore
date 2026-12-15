#pragma once

// AV1 section 7.18: serially generated templates and scaling curves shared by every 32x32 block.
struct AV1GrainTables {
  int depth, shift, overlap, columns;
  int fromLuma, restricted, identity;
  int subX, subY; // log2 of each chroma subsampling factor
  int enabled[3], mult[2], lumaMult[2], offset[2];
  unsigned char scale[3][4096];
  short noise[3][73][82];
};
