import Foundation
import MediaExtension

final class MKVFormatReaderFactory: NSObject, MEFormatReaderExtension {
    func formatReader(with byteSource: MEByteSource, options: MEFormatReaderInstantiationOptions?) throws -> any MEFormatReader {
        _ = options
        return MKVFormatReader(byteSource: byteSource)
    }
}
