import Foundation
import MediaExtension

final class MKVFormatReaderFactory: NSObject, MEFormatReaderExtension {
    func formatReader(with byteSource: MEByteSource, options: MEFormatReaderInstantiationOptions?) throws -> any MEFormatReader {
        if byteSource.fileName.hasSuffix(".vcconfig") {
            return MKVReaderConfiguration(source: byteSource)
        }
        return MKVFormatReader(byteSource: byteSource)
    }
}
