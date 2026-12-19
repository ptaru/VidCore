import MediaCore

extension VideoPresentationTarget {
    struct NativeSample {
        let frame: VideoFrame
        /// The picture to present, or `nil` to present `frame` as decoded.
        let preparation: Task<VideoFrame?, Never>?
        let request: VideoPictureRequest?
        let immediately: Bool

        func cancelPreparation() {
            request?.cancel()
            preparation?.cancel()
        }
    }

    /// Direct samples need no task; prepared samples own a cancellable request shared with
    /// any other consumer of this frame's reconstruction.
    func nativeSample(
        _ frame: VideoFrame, immediately: Bool, orientation: VideoPixelOrientation?,
        pip: PictureInPictureSnapshot?
    ) -> NativeSample {
        var preparation: Task<VideoFrame?, Never>?
        var pictureRequest: VideoPictureRequest?
        let pictureValues = picture.shaderValues
        let processing = picture.processing
        if let pip {
            let request = VideoPictureRequest()
            pictureRequest = request
            preparation = pictureInPicturePreparationTask(for: frame, snapshot: pip, request: request)
        } else if let orientation {
            if usesDirectVideo || standbyTakesRawFrames || DolbyVisionSample.presentsProfile5Natively(
                frame, orientation: orientation, pictureValues: pictureValues, processing: processing
            ) {
                // Preserve the decoded pixels and colour attachments. The system reshapes P5.
            } else if frame.doviProfile == 5 || frame.reconstruction != nil
                || DolbyVisionSample.needsPixelPreparation(
                    frame, orientation: orientation, pictureValues: pictureValues, processing: processing
                ) {
                let reconstructor = metal.reconstructor
                let request = VideoPictureRequest()
                pictureRequest = request
                let requireComposite = isSystemScrub && frame.enhancement != nil
                preparation = Task.detached(priority: .userInitiated) {
                    await DolbyVisionSample.prepare(
                        frame, orientation: orientation, pictureValues: pictureValues,
                        processing: processing, using: reconstructor, request: request,
                        allowBaseLayerFallback: !requireComposite
                    )
                }
            }
        }
        return NativeSample(frame: frame, preparation: preparation, request: pictureRequest, immediately: immediately)
    }
}
