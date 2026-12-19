import Foundation
import MediaExtension
import MKV
import OSLog

extension MKVFormatReader {
    func mapIndexingError(_ error: Error) -> Error {
        if let seekError = error as? SeekError {
            switch seekError {
            case .cancelled:
                return NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSUserCancelledError,
                    userInfo: [NSLocalizedDescriptionKey: "Seek cancelled"]
                )
            case .insufficientCoverage:
                return MEError(.noSamples)
            case .ioBudgetExceeded:
                return MEError(.noSamples)
            case .noAnchor:
                return MEError(.noSamples)
            case .decodeOrderConflict:
                return MEError(.parsingFailure)
            case .internalFailure:
                return MEError(.internalFailure)
            @unknown default:
                return MEError(.internalFailure)
            }
        }
        if let providerError = error as? MKVProviderError,
           case .cancelled = providerError {
            if diagnosticsMode == .detailed { MKVIndexingLog.concurrency.debug(
                "cancellation surfaced to caller error=\("NSUserCancelledError", privacy: .public)"
            ) }
            return NSError(
                domain: NSCocoaErrorDomain,
                code: NSUserCancelledError,
                userInfo: [NSLocalizedDescriptionKey: "Indexing cancelled"]
            )
        }
        if error is CancellationError {
            return NSError(
                domain: NSCocoaErrorDomain,
                code: NSUserCancelledError,
                userInfo: [NSLocalizedDescriptionKey: "Indexing cancelled"]
            )
        }
        if (error as NSError).code == NSUserCancelledError {
            return error
        }
        if let meError = error as? MEError {
            return meError
        }
        return MEError(.parsingFailure)
    }
}
