import SwiftUI
import VidCoreEngine

struct TimelinePreview: View {
    let viewModel: PlayerViewModel
    let time: Double
    /// Decode the exact frame at `time` instead of the nearest preceding keyframe.
    let accurate: Bool
    let label: String
    let x: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reveal: CGFloat = 0
    @State private var image: CGImage?
    @State private var requests: AsyncStream<FrameRequest>.Continuation?

    private struct FrameRequest: Sendable {
        let time: Double
        let accurate: Bool
    }

    private var request: FrameRequest { FrameRequest(time: time, accurate: accurate) }
    @State private var spring = PreviewSpring()

    var body: some View {
        ZStack {
            if let image {
                card(image)
            }
        }
        .onChange(of: time) { requests?.yield(request) }
        .onChange(of: accurate) { requests?.yield(request) }
        .task { await loadFrames() }
    }

    private func card(_ image: CGImage) -> some View {
        let aspect = CGFloat(image.width) / CGFloat(image.height)
        let width = min(168, 144 * aspect)
        let stretch = reduceMotion ? 1 : 1 + 0.2 * spring.displacement
        return VStack(spacing: 4) {
            Image(decorative: image, scale: 1)
                .allowedDynamicRange(.high)
                .resizable()
                .frame(width: width, height: width / aspect)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(label)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .frame(height: 18)
        }
        .padding([.horizontal, .top], 4)
        .padding(.bottom, 5)
        .playbackControlBackground(in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.17), radius: 14, y: 3)
        .scaleEffect(x: stretch, y: 1 / stretch, anchor: .bottom)
        .scaleEffect(reduceMotion ? 1 : 0.35 + 0.65 * reveal, anchor: .bottom)
        .opacity(reveal)
        .onAppear {
            withAnimation(.linear(duration: 0.12)) { reveal = 1 }
        }
        .task(id: x) {
            guard !reduceMotion else { return }
            spring.move(to: x)
            withAnimation(.easeOut(duration: 0.04)) {
                spring.displacement = min(0.11, max(-0.09, spring.velocity / 60))
            }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(.interpolatingSpring(mass: 1, stiffness: 143, damping: 10.5)) {
                spring.displacement = 0
            }
        }
    }

    private func loadFrames() async {
        guard viewModel.videoInfo?.videoTracks.isEmpty == false, let decoder = viewModel.player.decoder else { return }
        // Keep one decoder for this hover. Drop intermediate positions during a seek.
        let (times, output) = AsyncStream.makeStream(of: FrameRequest.self, bufferingPolicy: .bufferingNewest(1))
        requests = output
        output.yield(request)
        defer { output.finish() }
        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
        await Self.decode(url: viewModel.url, stream: decoder.selectedVideoStreamIndex,
                          title: viewModel.selectedTitleID, times: times) { result in
            if !Task.isCancelled, let result { image = result }
        }
    }

    @concurrent
    private static func decode(
        url: URL, stream: Int, title: String?, times: AsyncStream<FrameRequest>,
        display: @MainActor @Sendable (CGImage?) -> Void
    ) async {
        await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: stream, titleID: title, allowHDR: true) { decoder, capture in
            for await request in times {
                guard !Task.isCancelled else { return }
                let frame = await TimelineThumbnails.thumbnailFrame(decoder, at: request.time, accurate: request.accurate)
                guard !Task.isCancelled else { return }
                await display(frame.flatMap(capture))
            }
        }
    }
}

private struct PreviewSpring {
    var displacement = 0.0
    var velocity = 0.0
    private var pointerVelocity = 0.0
    private var lastX: CGFloat?
    private var lastMove = 0.0

    mutating func move(to x: CGFloat) {
        let now = CACurrentMediaTime()
        let dt = now - lastMove
        guard dt > 0.001 else { return }
        if let lastX {
            let speed = (x - lastX) / dt
            velocity = 0.00512 * (speed - pointerVelocity)
            pointerVelocity = speed
        }
        lastX = x
        lastMove = now
    }
}
