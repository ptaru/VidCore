import AVFoundation
import Foundation
import MediaCore
import XCTest
@testable import VidCoreEngine

final class StemExporterTests: XCTestCase {
    private func model(stems: [String], residual: String?) -> StemModelInfo {
        let manifest = StemModelManifest(
            title: "Test", version: "1", sampleRate: 44_100, channels: 2,
            chunk: .init(samples: 44_100, overlap: 0.1), input: .init(name: "mix", domain: .waveform), stft: nil,
            outputs: [.init(name: "out", kind: .waveform, stems: stems)], residual: residual, computeUnits: nil)
        let url = URL(fileURLWithPath: "/nonexistent/Test.mlpackage")
        return StemModelInfo(name: "Test", url: url, manifestURL: url, manifest: manifest, problem: nil)
    }

    func testPartsAddUpToTheMix() {
        let mix: [Float] = [0.5, -0.25, 1], vocals: [Float] = [0.25, 0.25, 0.5]
        XCTAssertEqual(StemExporter.samples(.vocals, mix: mix, vocals: vocals), vocals)
        XCTAssertEqual(StemExporter.samples(.instrumental, mix: mix, vocals: vocals), [0.25, -0.5, 0.5])
        // A channel the model leaves out (LFE, surrounds) is all instrumental.
        XCTAssertEqual(StemExporter.samples(.vocals, mix: mix, vocals: nil), [0, 0, 0])
        XCTAssertEqual(StemExporter.samples(.instrumental, mix: mix, vocals: nil), mix)
    }

    func testFindsVocalsAmongOtherStems() {
        XCTAssertEqual(StemExporter.vocalStem(of: model(stems: ["drums", "Vocals"], residual: "other")), "Vocals")
        XCTAssertNil(StemExporter.vocalStem(of: model(stems: ["drums"], residual: "other")))
    }

    func testTagsAndArtworkReachTheFileWithoutChangingItsAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.appendingPathComponent("plain.m4a"), tagged = folder.appendingPathComponent("tagged.m4a")
        try writeTone(to: plain)
        let bundle = Bundle(for: Self.self)
        let song = try XCTUnwrap(bundle.url(forResource: "audio-cover", withExtension: "mp3")
            ?? bundle.url(forResource: "audio-cover", withExtension: "mp3", subdirectory: "Fixtures"))

        var metadata = try await StemExporter.metadata(of: song, part: .instrumental)
        metadata += StemExporter.metadata(
            tags: ["TRACK": "3/12", "DISC": "2", "LYRICS-ENG": "[00:02]Timed"], cover: nil, part: .instrumental)
        try await StemExporter.write(metadata, copying: plain, to: tagged)

        XCTAssertEqual(try samples(of: tagged), try samples(of: plain))
        let decoder = try MediaDecoder(url: tagged, videoStreamIndex: -1, hardware: nil)
        defer { decoder.close() }
        XCTAssertEqual(decoder.audioTags["TITLE"], "Night Train (Instrumental)")
        XCTAssertEqual(decoder.audioTags["ARTIST"], "Studio Quartet")
        XCTAssertEqual(decoder.audioTags["ALBUM"], "After Hours")
        XCTAssertEqual(decoder.audioTags["TRACK"], "3/12")
        XCTAssertEqual(decoder.audioTags["DISC"], "2")
        XCTAssertEqual(decoder.audioTags["LYRICS"], "[00:02]Timed")
        let original = try MediaDecoder(url: song, videoStreamIndex: -1, hardware: nil)
        defer { original.close() }
        let cover = await original.extractCoverImage(), copy = await decoder.extractCoverImage()
        XCTAssertNotNil(cover)
        XCTAssertEqual(copy, cover)
    }

    private func writeTone(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 24,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 50_000))
        buffer.frameLength = 50_000
        for channel in 0..<2 {
            for i in 0..<50_000 { buffer.floatChannelData![channel][i] = 0.5 * sin(Float(i) * 0.05) }
        }
        try file.write(from: buffer)
    }

    private func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        XCTAssertEqual(buffer.frameLength, 50_000)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    func testRefusesToReplaceItsSource() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("source".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let exporter = StemExporter(
            source: .init(url: url, streamIndex: 0, channels: 2, duration: 1), part: .vocals,
            model: model(stems: ["vocals"], residual: nil), preference: .cpu)
        do {
            try await exporter.run(to: url) { _ in }
            XCTFail("Exported over the source")
        } catch ExportError.outputIsSource {}
        XCTAssertEqual(try Data(contentsOf: url), Data("source".utf8))
    }
}
