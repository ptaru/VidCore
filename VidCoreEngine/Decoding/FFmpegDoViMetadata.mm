// Avoid AVMediaType collision between AVFoundation and FFmpeg.
#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "FFmpegDoViMetadata.h"
#import "VideoShaderTypes.h"

// Hunt-Pointer-Estevez LMS to RGB with IPT crosstalk (row-major).
static const float kLMSToRGB[3][3] = {
    {3.06441879f, -2.16597676f, 0.10155818f},
    {-0.65612108f, 1.78554118f, -0.12943749f},
    {0.01736321f, -0.04725154f, 1.03004253f},
};

static simd_float3x3 MatrixFromRows(const float rows[3][3]) {
  simd_float3x3 matrix;
  for (int column = 0; column < 3; column++) {
    matrix.columns[column] =
        simd_make_float3(rows[0][column], rows[1][column], rows[2][column]);
  }
  return matrix;
}

@implementation FFmpegDoViMetadata

- (instancetype)initWithColorParams:(NSData *)colorParams
                  reshapeComponents:(NSData *)reshapeComponents
                        sourceMinPQ:(float)sourceMinPQ
                        sourceMaxPQ:(float)sourceMaxPQ
                         sceneMaxPQ:(float)sceneMaxPQ {
  self = [super init];
  if (self) {
    _colorParams = colorParams;
    _reshapeComponents = reshapeComponents;
    _sourceMinPQ = sourceMinPQ;
    _sourceMaxPQ = sourceMaxPQ;
    _sceneMaxPQ = sceneMaxPQ;
  }
  return self;
}

+ (nullable instancetype)metadataFromFrame:(AVFrame *)frame {
  return [self metadataFromFrame:frame enhancement:NO];
}

+ (nullable instancetype)enhancementMetadataFromFrame:(AVFrame *)frame {
  return [self metadataFromFrame:frame enhancement:YES];
}

+ (nullable instancetype)metadataFromDoVi:(const AVDOVIMetadata *)metadata {
  return [self metadataFromDoVi:metadata enhancement:NO];
}

+ (nullable instancetype)enhancementMetadataFromDoVi:(const AVDOVIMetadata *)metadata {
  return [self metadataFromDoVi:metadata enhancement:YES];
}

+ (nullable instancetype)metadataFromFrame:(AVFrame *)frame enhancement:(BOOL)enhancement {
  AVFrameSideData *sideData =
      av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA);
  if (!sideData) {
    return nil;
  }
  return [self metadataFromDoVi:(const AVDOVIMetadata *)sideData->data enhancement:enhancement];
}

+ (nullable instancetype)metadataFromDoVi:(const AVDOVIMetadata *)metadata
                              enhancement:(BOOL)enhancement {
  const AVDOVIRpuDataHeader *header = av_dovi_get_header(metadata);

  // Profile 5 metadata drives IPTPQc2 conversion; FEL uses the same curve representation
  // for reconstruction before display management.
  if (enhancement
      ? (header->disable_residual_flag || header->bl_bit_depth != 10 ||
         header->el_bit_depth != 10 || header->vdr_bit_depth != 12 ||
         header->coef_log2_denom > 30)
      : (!header->disable_residual_flag || !header->bl_video_full_range_flag)) {
    return nil;
  }

  const AVDOVIDataMapping *mapping = av_dovi_get_mapping(metadata);
  const AVDOVIColorMetadata *color = av_dovi_get_color(metadata);

  if (enhancement && mapping->nlq_method_idc != AV_DOVI_NLQ_LINEAR_DZ) return nil;

  float nonlinear[3][3];
  float rgbToLMS[3][3];
  for (int row = 0; row < 3; row++) {
    for (int column = 0; column < 3; column++) {
      nonlinear[row][column] = (float)av_q2d(color->ycc_to_rgb_matrix[row * 3 + column]);
      rgbToLMS[row][column] = (float)av_q2d(color->rgb_to_lms_matrix[row * 3 + column]);
    }
  }
  float lmsToRGB[3][3];
  for (int row = 0; row < 3; row++) {
    for (int column = 0; column < 3; column++) {
      float sum = 0;
      for (int k = 0; k < 3; k++) {
        sum += kLMSToRGB[row][k] * rgbToLMS[k][column];
      }
      lmsToRGB[row][column] = sum;
    }
  }

  DoViColorParams params = {};
  params.nonlinearMatrix = MatrixFromRows(nonlinear);
  params.lms2rgbMatrix = MatrixFromRows(lmsToRGB);
  params.nonlinearOffset = simd_make_float4(
      (float)av_q2d(color->ycc_to_rgb_offset[0]),
      (float)av_q2d(color->ycc_to_rgb_offset[1]),
      (float)av_q2d(color->ycc_to_rgb_offset[2]), 0);

  // Reshaping curves for I, P and T.
  DoViReshapeComponent components[3] = {};
  const float pivotScale = 1.0f / (float)((1 << header->bl_bit_depth) - (enhancement ? 0 : 1));
  const float coefScale = 1.0f / (float)(1LL << header->coef_log2_denom);

  for (int c = 0; c < 3; c++) {
    const AVDOVIReshapingCurve *curve = &mapping->curves[c];
    DoViReshapeComponent *component = &components[c];
    const int numPivots = MIN((int)curve->num_pivots, AV_DOVI_MAX_PIECES + 1);
    component->numPivots = (unsigned int)numPivots;
    for (int i = 0; i < numPivots; i++) {
      component->pivots[i] = pivotScale * curve->pivots[i];
    }

    int mmrIndex = 0;
    for (int i = 0; i < numPivots - 1; i++) {
      if (curve->mapping_idc[i] == AV_DOVI_MAPPING_POLYNOMIAL) {
        float coeffs[3];
        for (int k = 0; k < 3; k++) {
          coeffs[k] = k <= curve->poly_order[i] ? coefScale * curve->poly_coef[i][k] : 0;
        }
        component->coeffs[i] = simd_make_float4(coeffs[0], coeffs[1], coeffs[2], 0);
        continue;
      }

      const int order = MIN((int)curve->mmr_order[i], 3);
      component->coeffs[i] = simd_make_float4(
          coefScale * curve->mmr_constant[i], (float)mmrIndex, 0, (float)order);
      for (int j = 0; j < order && mmrIndex + 2 <= 48; j++) {
        const int64_t *k = curve->mmr_coef[i][j];
        component->mmr[mmrIndex] = simd_make_float4(
            coefScale * k[0], coefScale * k[1], coefScale * k[2], 0);
        component->mmr[mmrIndex + 1] = simd_make_float4(
            coefScale * k[3], coefScale * k[4], coefScale * k[5], coefScale * k[6]);
        mmrIndex += 2;
      }
    }
  }

  // Level 1 scene peak informs the renderer's tone mapping.
  float sceneMaxPQ = -1;
  for (int i = 0; i < metadata->num_ext_blocks; i++) {
    const AVDOVIDmData *block = av_dovi_get_ext(metadata, i);
    if (block->level == 1) {
      sceneMaxPQ = block->l1.max_pq / 4095.0f;
      break;
    }
  }

  FFmpegDoViMetadata *result = [[FFmpegDoViMetadata alloc]
      initWithColorParams:[NSData dataWithBytes:&params length:sizeof(params)]
        reshapeComponents:[NSData dataWithBytes:components length:sizeof(components)]
              sourceMinPQ:color->source_min_pq / 4095.0f
              sourceMaxPQ:color->source_max_pq / 4095.0f
               sceneMaxPQ:sceneMaxPQ];
  if (enhancement) {
    DoViFELParameters parameters = {};
    for (int c = 0; c < 3; ++c) {
      const AVDOVINLQParams &nlq = mapping->nlq[c];
      parameters.nlq[c] = simd_make_float4(
          nlq.nlq_offset, nlq.linear_deadzone_slope * coefScale,
          nlq.linear_deadzone_threshold * coefScale, nlq.vdr_in_max * coefScale);
    }
    result->_enhancementParameters = [NSData dataWithBytes:&parameters length:sizeof(parameters)];
  }
  return result;
}

@end
