#import <CoreMedia/CoreMedia.h>

CF_IMPLICIT_BRIDGING_ENABLED
NS_ASSUME_NONNULL_BEGIN

/// Returned when VideoToolbox throws instead of returning an error.
extern const OSStatus VCExtensionPropertiesExceptionErr;

/// Calls VTCopyVideoDecoderExtensionProperties; catches Obj-C exceptions (e.g. incomplete/stale
/// extension record) and returns VCExtensionPropertiesExceptionErr. Thread-safe.
OSStatus VCCopyVideoDecoderExtensionProperties(CMFormatDescriptionRef format,
                                               CF_RETURNS_RETAINED CFDictionaryRef _Nullable * _Nonnull propertiesOut)
    API_AVAILABLE(macos(15.0));

NS_ASSUME_NONNULL_END
CF_IMPLICIT_BRIDGING_DISABLED
