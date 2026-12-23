#import "VTExtensionProperties.h"
#import <VideoToolbox/VideoToolbox.h>

const OSStatus VCExtensionPropertiesExceptionErr = -17999;

OSStatus VCCopyVideoDecoderExtensionProperties(CMFormatDescriptionRef format,
                                               CFDictionaryRef _Nullable *propertiesOut) {
    *propertiesOut = NULL;
    @try {
        return VTCopyVideoDecoderExtensionProperties(format, propertiesOut);
    } @catch (NSException *exception) {
        NSLog(@"VTCopyVideoDecoderExtensionProperties threw %@: %@", exception.name, exception.reason);
        if (*propertiesOut) {
            CFRelease(*propertiesOut);
            *propertiesOut = NULL;
        }
        return VCExtensionPropertiesExceptionErr;
    }
}
