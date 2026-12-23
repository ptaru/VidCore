import Foundation
import MediaCore
import VidCoreEngine

/// `--stem-test <seconds>`: mutes first stem, seeks halfway, prints readiness/separation/model JSON
/// (`-stemSeparationModel`).
@MainActor
enum StemSeparationTest {
    static func run(_ viewModel: PlayerViewModel, seconds: Double) async {
        let player = viewModel.player
        player.setStemModel(StemPreferences.resolve(in: await StemPreferences.scan()))
        var report: [String: Any] = ["seconds": seconds]
        guard let manifest = player.stemModel?.manifest, let first = manifest.outputs.first?.stems.first else {
            report["error"] = player.stemUnavailableReason ?? "No separation model."
            print(json(report))
            return
        }
        if let toggles = await toggle(viewModel, stem: first) { report["toggles"] = toggles }
        let clock = ContinuousClock()
        let start = clock.now
        player.setStemLevels(StemLevels(gains: [first: 0]))

        var firstReady: Double?
        var seekTarget: Double?
        var seekAt: ContinuousClock.Instant?
        var readyAfterSeek: Double?
        while elapsed(since: start) < seconds {
            try? await Task.sleep(for: .milliseconds(20))
            if player.stemError != nil { break }
            let now = player.currentTime
            if firstReady == nil, player.stemsReady(at: now) { firstReady = elapsed(since: start) }
            if seekTarget == nil, elapsed(since: start) >= seconds / 2 {
                let target = (viewModel.duration / 2).rounded()
                seekTarget = target
                seekAt = clock.now
                await player.seek(to: target)
            }
            if let target = seekTarget, let seekAt, readyAfterSeek == nil, player.stemsReady(at: target) {
                readyAfterSeek = elapsed(since: seekAt)
            }
        }
        let timings = await player.stemChunkTimings()
        let progress = player.stemProgress
        report["modelLoadSeconds"] = await player.stemModelLoadSeconds()
        report["modelStillLoading"] = progress?.phase == .loading
        report["model"] = manifest.title
        report["muted"] = first
        report["computeUnits"] = progress?.computeUnits
        report["realtimeFactor"] = progress?.realtimeFactor
        report["chunks"] = timings.count
        report["chunkSeconds"] = StemChunkGrid(
            samples: manifest.chunk.samples, sampleRate: manifest.sampleRate, overlap: manifest.chunk.overlap
        ).duration
        if !timings.isEmpty {
            let separate = timings.map(\.separate).sorted()
            report["separateMedian"] = separate[separate.count / 2]
            report["separateMax"] = separate.last
            report["readMedian"] = timings.map(\.read).sorted()[timings.count / 2]
            report["encodeMedian"] = timings.map(\.encode).sorted()[timings.count / 2]
            report["predictMedian"] = timings.map(\.predict).sorted()[timings.count / 2]
            report["decodeMedian"] = timings.map(\.decode).sorted()[timings.count / 2]
        }
        if let firstReady { report["firstStemsSeconds"] = firstReady }
        if let readyAfterSeek { report["stemsAfterSeekSeconds"] = readyAfterSeek }
        if let error = player.stemError { report["error"] = error }
        player.setStemLevels(StemLevels())
        print(json(report))
        fflush(stdout)
    }

    /// Toggles karaoke like its button; reports stem readiness, fade start and max clock lag.
    private static func toggle(_ viewModel: PlayerViewModel, stem: String) async -> [[String: Double]]? {
        let player = viewModel.player
        try? await Task.sleep(for: .seconds(2))
        guard player.isPlaying, viewModel.duration > 20 else { return nil }
        var results: [[String: Double]] = []
        for _ in 0..<3 {
            var result: [String: Double] = [:]
            let start = ContinuousClock.now
            var lead = -Double.infinity
            func watch(_ key: String, for seconds: Double, _ body: () -> Void = {}) async {
                let began = elapsed(since: start)
                while elapsed(since: start) - began < seconds {
                    try? await Task.sleep(for: .milliseconds(4))
                    // Clock slip from best real-time alignment so far.
                    let now = player.clockTime - elapsed(since: start)
                    lead = max(lead, now)
                    result[key] = max(result[key] ?? 0, (lead - now) * 1000)
                    body()
                }
            }
            player.setStemLevels(StemLevels(gains: [stem: 0.064]), fadingIn: stem)
            await watch("onGapMs", for: 4) {
                let time = elapsed(since: start)
                if result["stemsReady"] == nil, player.stemsReady(at: player.clockTime) { result["stemsReady"] = time }
                if result["fadeStarts"] == nil, let gain = player.presentedStemGain(stem), gain < 1 { result["fadeStarts"] = time }
            }
            // Missing while model still loading (e.g. Core ML recompiling).
            result["modelLoad"] = await player.stemModelLoadSeconds()
            player.restoreStem(stem)
            await watch("offGapMs", for: 2.5)
            results.append(result)
        }
        return results
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
