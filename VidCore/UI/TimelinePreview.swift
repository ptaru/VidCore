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
        // Advance independently of the insertion transaction, even if AppKit batches mouse events.
        .scaleEffect(reduceMotion ? 1 : 0.35 + 0.65 * reveal, anchor: .bottom)
        .opacity(reveal)
        .task {
            let start = CACurrentMediaTime()
            while !Task.isCancelled && reveal < 1 {
                do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
                reveal = min(1, (CACurrentMediaTime() - start) / 0.12)
            }
        }
        .task(id: x) {
            guard !reduceMotion else { return }
            spring.move(to: x)
            while !Task.isCancelled && spring.step() {
                try? await Task.sleep(for: .milliseconds(8))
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
                          playlist: viewModel.selectedPlaylistID, times: times) { result in
            if !Task.isCancelled, let result { image = result }
        }
    }

    @concurrent
    private static func decode(
        url: URL, stream: Int, playlist: String?, times: AsyncStream<FrameRequest>,
        display: @MainActor @Sendable (CGImage?) -> Void
    ) async {
        await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: stream, playlistID: playlist, allowHDR: true) { decoder, capture in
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
    private var velocity = 0.0
    private var pointerVelocity = 0.0
    private var lastX: CGFloat?
    private var lastMove = 0.0
    private var lastStep = 0.0

    mutating func move(to x: CGFloat) {
        let now = CACurrentMediaTime()
        let dt = now - lastMove
        guard dt > 0.001 else { return }
        if let lastX {
            let speed = (x - lastX) / dt
            velocity += 0.00512 * (speed - pointerVelocity)
            pointerVelocity = speed
        }
        lastX = x
        lastMove = now
    }

    mutating func step() -> Bool {
        let now = CACurrentMediaTime()
        let dt = min(now - lastStep, 1.0 / 30)
        lastStep = now
        let omega = 11.94
        velocity -= (2 * 0.44 * omega * velocity + omega * omega * displacement) * dt
        displacement = min(0.11, max(-0.09, displacement + velocity * dt))
        return abs(displacement) > 0.0005 || abs(velocity) > 0.0005
    }
}
