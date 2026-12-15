// Buffer layouts shared by VideoShaders.metal, the Swift rendering engine and the Obj-C++ Dolby Vision metadata extractor.

#ifndef VideoShaderTypes_h
#define VideoShaderTypes_h

#include <simd/simd.h>

/// Function constant indices for `videoFragment`.
#define VIDEO_FC_PLANE_LAYOUT 0
#define VIDEO_FC_SIGNAL 1
#define VIDEO_FC_OUTPUT_MODE 2
/// Function constant indices for the picture-processing kernels and the draw.
#define VIDEO_FC_CHROMA_FILTER 3
#define VIDEO_FC_DEBAND 4
#define VIDEO_FC_DITHER 5
#define VIDEO_FC_SCALE_TRANSFER 6
#define VIDEO_FC_SCALE_LINEAR_IN 7
#define VIDEO_FC_SCALE_LINEAR_OUT 8
#define VIDEO_FC_DEBLOCK 9
/// `videoFragment` samples a 3D LUT (texture 3) on the signal before output encoding.
#define VIDEO_FC_LUT 10
#define VIDEO_FC_CONSTANT_LUMINANCE 11

/// Values for `VIDEO_FC_OUTPUT_MODE`.
#define VIDEO_OUTPUT_SDR 0             // Gamma-encoded SDR (or system color-managed SDR layer)
#define VIDEO_OUTPUT_EXTENDED_LINEAR 1 // Extended linear Display P3 (1.0 = 100 nits)
#define VIDEO_OUTPUT_PQ 2              // ITU-R BT.2100 PQ (ST 2084, BT.2020)
#define VIDEO_OUTPUT_HLG 3             // ITU-R BT.2100 HLG (BT.2020)

/// Values for `VIDEO_FC_PLANE_LAYOUT`.
#define VIDEO_LAYOUT_BIPLANAR 0  // Y + interleaved CbCr (NV12, P010, x422, ...)
#define VIDEO_LAYOUT_TRIPLANAR 1 // Y, Cb, Cr (I420)
#define VIDEO_LAYOUT_PACKED 2    // RGB already in the output color space
#define VIDEO_LAYOUT_RGB 3       // R'G'B' signal from the processing chain (float16)

/// Values for `VIDEO_FC_CHROMA_FILTER`.
#define VIDEO_CHROMA_BILINEAR 0
#define VIDEO_CHROMA_BICUBIC 1 // Catmull-Rom, 4x4 taps
#define VIDEO_CHROMA_LANCZOS 2 // Lanczos3, 6x6 taps with anti-ringing
#define VIDEO_CHROMA_GUIDED 3  // Joint bilateral, 4x4 taps weighted by luma similarity

/// Values for `VIDEO_FC_DITHER`.
#define VIDEO_DITHER_OFF 0
#define VIDEO_DITHER_ORDERED 1    // Static 8x8 Bayer
#define VIDEO_DITHER_NOISE 2      // Interleaved gradient noise, new pattern every frame
#define VIDEO_DITHER_BLUE_NOISE 3 // 64x64 tileable blue noise with temporal R2 shift

/// Values for `VIDEO_FC_SCALE_TRANSFER`: how the scaler linearizes for linear-light scaling.
#define VIDEO_TRANSFER_GAMMA 0 // SDR, BT.1886 gamma 2.4
#define VIDEO_TRANSFER_PQ 1
#define VIDEO_TRANSFER_HLG 2

/// Values for `VIDEO_FC_SIGNAL`.
#define VIDEO_SIGNAL_SDR 0  // Gamma-encoded SDR
#define VIDEO_SIGNAL_PQ 1   // SMPTE ST 2084 (HDR10, Dolby Vision 7/8.1 base layer)
#define VIDEO_SIGNAL_HLG 2  // ARIB STD-B67
#define VIDEO_SIGNAL_DOVI 3 // Dolby Vision Profile 5 (IPTPQc2)

/// Display transform and translation. 48 bytes.
typedef struct {
  simd_float4 transform;
  simd_float2 offset;
  simd_float2 padding;
  /// Normalized source rectangle the quad shows (x, y, width, height), for cropping.
  simd_float4 sourceRect;
} VideoVertexUniforms;

/// Per-draw parameters. 176 bytes.
typedef struct {
  /// Normalized texture samples to R'G'B' (raw IPT for Dolby Vision), with range expansion;
  /// constant luminance expands ranges only, before the shader's nonlinear conversion.
  simd_float3x3 yuvToRgb;
  /// Linear source primaries to linear Display P3 for extended-linear output.
  simd_float3x3 toDisplayP3;
  simd_float3 yuvOffset;
  /// Tone-mapping source peak in nits (content peak, or HLG reference peak).
  float inputPeakNits;
  /// Target peak in nits for tone mapping and Dolby Vision trim selection.
  float outputPeakNits;
  /// Output code levels to dither to (255, 1023), or 0 for no dithering.
  float ditherLevels;
  /// Frame counter that varies temporal dither.
  unsigned int frameIndex;
  /// Brightness, contrast, saturation, gamma.
  simd_float4 picture;
  /// Normalized Level 5 active-area bounds (minU, minV, maxU, maxV).
  simd_float4 activeArea;
  /// Normalized shift from luma coordinates to the reconstructed chroma samples.
  simd_float2 chromaOffset;
  /// Edge length of the 3D LUT, for texel-centre addressing.
  float lutSize;
  /// Nonzero desaturates out-of-gamut colors toward their luminance instead of clipping.
  unsigned int gamutCompression;
  /// Highlight/midtone contrast recovery (0..1) during HDR tone mapping.
  float hdrContrastRecovery;
  /// Smooth highlight desaturation (0..1) near target peak during HDR tone mapping.
  float hdrHighlightDesaturation;
  simd_float2 hdrPadding;
} VideoUniforms;

/// Dolby Vision reshaping curve for one IPT component. 944 bytes.
typedef struct {
  /// Per piece: polynomial (c0, c1, c2, 0), or MMR (constant, first mmr index, 0, order).
  simd_float4 coeffs[8];
  /// MMR coefficients, two vectors per order per piece.
  simd_float4 mmr[48];
  /// Pivots normalized to the base layer bit depth.
  float pivots[9];
  unsigned int numPivots;
  float padding[2];
} DoViReshapeComponent;

/// NLQ offset, slope, threshold and maximum for each FEL component.
typedef struct {
  simd_float4 nlq[3];
} DoViFELParameters;

/// Dolby Vision color transform for one frame. 112 bytes.
typedef struct {
  /// IPT to PQ-encoded LMS ("ycc_to_rgb").
  simd_float3x3 nonlinearMatrix;
  /// Linear LMS to linear BT.2020 (HPE inverse x "rgb_to_lms").
  simd_float3x3 lms2rgbMatrix;
  /// Subtracted from the reshaped IPT before the nonlinear matrix.
  simd_float4 nonlinearOffset;
} DoViColorParams;

/// Planes to R'G'B' signal conversion for the processing chain. 112 bytes.
typedef struct {
  /// As `VideoUniforms.yuvToRgb` and `yuvOffset`.
  simd_float3x3 yuvToRgb;
  simd_float3 yuvOffset;
  /// Normalized shift from luma coordinates to the chroma samples.
  simd_float2 chromaOffset;
  simd_float2 padding0;
  /// Deband: per-iteration threshold and grain in normalized code values, radius in luma pixels.
  float debandThreshold;
  float debandRadius;
  float debandGrain;
  unsigned int debandIterations;
  unsigned int frameIndex;
  /// Deblock: largest step across an 8x8 block edge treated as blocking, and the
  /// most a boundary sample moves, in normalized code values.
  float deblockThreshold;
  float deblockLimit;
  /// Converts low-aligned texture samples to normalised plane values.
  float sampleScale;
} VideoConvertParameters;

/// One separable resampling pass. 16 bytes.
typedef struct {
  /// Taps per output sample in the weight table.
  unsigned int taps;
  /// 0 resamples rows (width), 1 resamples columns (height).
  unsigned int vertical;
  /// Clamps upscaled samples to their two nearest source samples.
  unsigned int antiRinging;
  unsigned int padding;
} VideoScaleParameters;

/// Runtime user-shader hook context. 32 bytes.
typedef struct {
  simd_float2 inputSize;
  simd_float2 outputSize;
  unsigned int frameIndex;
  /// `VIDEO_TRANSFER_*` of the R'G'B' signal the hook sees.
  unsigned int transfer;
  simd_float2 padding;
} VideoHookContext;

/// Contrast-adaptive sharpening. 16 bytes.
typedef struct {
  /// 0 to 1.
  float amount;
  float padding[3];
} VideoSharpenParameters;

/// Black-bar detection over the luma plane. 16 bytes.
typedef struct {
  /// Normalized luma above which a sample is picture rather than bar.
  float threshold;
  /// Samples skipped along each row and column.
  unsigned int stride;
  float padding[2];
} VideoBarParameters;

/// Translucent watermark removal over a single ROI. 32 bytes.
typedef struct {
  /// Top-left pixel origin of the ROI in the source-resolution picture.
  simd_uint2 origin;
  /// Size in pixels of the ROI (matches the matte texture dimensions).
  simd_uint2 size;
  /// Watermark colour (.xyz) and working-space gamma (.w: 2.2 linear or 1.0 signal).
  simd_float4 colorAndGamma;
} VideoDelogoParameters;

/// Bins in the dynamic peak-detection histogram, over PQ signal [0, 1].
#define VIDEO_PEAK_HISTOGRAM_BINS 256

/// Export: R'G'B' to bi-planar Y'CbCr. 80 bytes.
typedef struct {
  /// R'G'B' to Y' [0, 1] and Cb, Cr [-0.5, 0.5].
  simd_float3x3 rgbToYCbCr;
  /// 2^(bit depth - 8): video-range codes are 16, 219 and 224 times this.
  float codeScale;
  float maxCode;
  /// Normalized texture value per code (1/255, or 64/65535 for 10 bits in 16).
  float storageScale;
  /// Power applied to the R'G'B' before conversion (BT.1886 re-encoding).
  float transferExponent;
  /// 1 for 4:2:2 chroma, 0 for 4:2:0.
  unsigned int chroma422;
  /// 1 adds triangular noise of one code before rounding.
  unsigned int dither;
  unsigned int frameIndex;
  /// 1 sites 4:2:0 chroma top left (on the even rows); 0 sites it left (between them).
  unsigned int chromaTopLeft;
} ExportConvertParameters;

/// Export: GIF palette mapping. 16 bytes.
typedef struct {
  unsigned int paletteSize;
  /// Ordered-dither amplitude in signal units; 0 maps to the nearest colour.
  float ditherAmplitude;
  unsigned int frameIndex;
  unsigned int padding;
} ExportPaletteParameters;

/// Bits per channel of the GIF colour histogram (32768 bins).
#define EXPORT_HISTOGRAM_BITS 5

#endif /* VideoShaderTypes_h */
