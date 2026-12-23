import Foundation
import MediaExtension

final class MKVFormatReaderFactory: NSObject, MEFormatReaderExtension {
    func formatReader(with byteSource: MEByteSource, options: MEFormatReaderInstantiationOptions?) throws -> any MEFormatReader {
        let fileName = byteSource.fileName.lowercased()
        if fileName.hasSuffix(".vcconfig") {
            return ReaderConfiguration(source: byteSource)
        }
        if fileName.hasSuffix(".mp4vc") {
            return ISOFormatReader(byteSource: byteSource)
        }
        return MKVFormatReader(byteSource: byteSource)
    }
}
