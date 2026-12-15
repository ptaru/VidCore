// 3D LUTs in .cube format from the LUTs folder, sampled before output encoding: the SDR
// LUT on gamma-encoded R'G'B' in source primaries, the HDR LUT on PQ BT.2020.

import Foundation
@preconcurrency import Metal
import os

public enum CalibrationLUTLibrary {
    private static let logger = Logger(subsystem: "VidCore", category: "LUTs")

    public static var directory: URL {
        SupportDirectory.root.appendingPathComponent("LUTs", isDirectory: true)
    }

    /// Creates the LUT folder and installs the bundled format reference.
    public static func prepareDirectory(in directory: URL = directory) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try ProcessingReference.install("VidCoreLUTGuide", replacing: [
                "d24c2f2a31ec1bc30dbb8119584710cef18f0cb4934dc1f11b8930b10cdec5cb",
            ], in: directory)
        } catch {
            logger.error("Could not prepare the LUTs folder: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The .cube files in the folder, sorted by name.
    public static func availableLUTs() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "cube" }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    struct Cube {
        let size: Int
        /// RGB triples, red fastest.
        let values: [Float]
    }

    enum ParseError: LocalizedError {
        case missingSize
        case unsupported(String)
        case wrongCount(expected: Int, found: Int)

        var errorDescription: String? {
            switch self {
            case .missingSize: "No LUT_3D_SIZE line."
            case .unsupported(let what): "Unsupported: \(what)."
            case .wrongCount(let expected, let found): "Expected \(expected) entries, found \(found)."
            }
        }
    }

    static func parse(_ text: String) throws -> Cube {
        var size = 0
        var values: [Float] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.prefix(while: { $0 != "#" }).trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = fields.first else { continue }
            if let number = Float(first) {
                guard fields.count == 3, let g = Float(fields[1]), let b = Float(fields[2]),
                      Float16(number).isFinite, Float16(g).isFinite, Float16(b).isFinite
                else { throw ParseError.unsupported("an invalid RGB entry") }
                values.append(contentsOf: [number, g, b])
                continue
            }
            switch first.uppercased() {
            case "LUT_3D_SIZE":
                size = fields.count > 1 ? Int(fields[1]) ?? 0 : 0
                guard (2...129).contains(size) else { throw ParseError.unsupported("LUT size \(size)") }
                values.reserveCapacity(size * size * size * 3)
            case "LUT_1D_SIZE":
                throw ParseError.unsupported("1D LUTs")
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let expected: Float = first.uppercased() == "DOMAIN_MIN" ? 0 : 1
                let bounds = fields.dropFirst().compactMap { Float($0) }
                guard fields.count == 4, bounds.count == 3,
                      bounds.allSatisfy({ abs($0 - expected) < 1e-4 })
                else {
                    throw ParseError.unsupported("a domain other than 0 to 1")
                }
            default:
                continue
            }
        }
        guard size > 0 else { throw ParseError.missingSize }
        let expected = size * size * size * 3
        guard values.count == expected else { throw ParseError.wrongCount(expected: expected / 3, found: values.count / 3) }
        return Cube(size: size, values: values)
    }

    /// Reads and parses `name`, returning the LUT or the reason it can't be used.
    static func load(_ url: URL) -> Result<Cube, Error> {
        Result {
            try parse(String(contentsOf: url, encoding: .utf8))
        }
    }
}

/// Loaded LUT textures for one rendering engine; parses in the background and serves only
/// ready LUTs so the draw never waits on a file. Sendable: loaded/loading LUTs live in
/// `state`; parsing runs off the render thread.
final class CalibrationLUTCache: @unchecked Sendable {
    struct LUT {
        let texture: MTLTexture
        let size: Int
    }

    private enum Entry {
        case loading(Date?)
        case ready(LUT, Date?)
        case failed(String, Date?)

        var modified: Date? {
            switch self {
            case .loading(let date), .ready(_, let date), .failed(_, let date): date
            }
        }
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var lastChecked: [String: Date] = [:]
        var loadHandler: (@Sendable (String) -> Void)?
    }

    private let device: MTLDevice
    private let directory: URL
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(device: MTLDevice, directory: URL = CalibrationLUTLibrary.directory) {
        self.device = device
        self.directory = directory
    }

    func setLoadHandler(_ handler: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.loadHandler = handler }
    }

    /// The LUT named `name` if it is loaded; starts loading it if it is new or changed.
    func lut(named name: String?) -> LUT? {
        guard let name, !name.isEmpty else { return nil }
        let url = directory.appendingPathComponent(name)
        let now = Date()
        let (ready, load) = state.withLock { state -> (LUT?, Date??) in
            var load: Date??
            let entry = state.entries[name]
            if entry == nil || now.timeIntervalSince(state.lastChecked[name] ?? .distantPast) > 2 {
                state.lastChecked[name] = now
                let modified = Self.modificationDate(of: url)
                let isLoading = if case .loading = entry { true } else { false }
                if entry == nil || (entry?.modified != modified && !isLoading) {
                    state.entries[name] = .loading(modified)
                    load = .some(modified)
                }
            }
            if case .ready(let lut, _) = state.entries[name] { return (lut, load) }
            return (nil, load)
        }
        if case .some(let modified) = load {
            Task.detached { [self] in store(name, url: url, modified: modified) }
        }
        return ready
    }

    /// Loads `name` and waits, for offline rendering which can't draw without it. Returns
    /// why it can't be used, or nil when ready.
    func prepare(named name: String) async -> String? {
        let url = directory.appendingPathComponent(name)
        let modified = Self.modificationDate(of: url)
        let isReady = state.withLock { state in
            if case .ready(_, let date) = state.entries[name], date == modified { return true }
            return false
        }
        if !isReady { await load(name, url: url, modified: modified) }
        return state.withLock { state in
            switch state.entries[name] {
            case .ready: nil
            case .failed(let message, _): message
            default: "It did not load."
            }
        }
    }

    /// `store` off the caller's actor: parsing a large LUT takes a while.
    @concurrent private func load(_ name: String, url: URL, modified: Date?) async {
        store(name, url: url, modified: modified)
    }

    private func store(_ name: String, url: URL, modified: Date?) {
        let result = CalibrationLUTLibrary.load(url).flatMap { cube in
            Result { try Self.makeTexture(cube, device: device) }
        }
        let handler = state.withLock { state in
            state.lastChecked[name] = Date()
            switch result {
            case .success(let lut): state.entries[name] = .ready(lut, modified)
            case .failure(let error): state.entries[name] = .failed(error.localizedDescription, modified)
            }
            return state.loadHandler
        }
        handler?(name)
    }

    /// When the file last changed; nil when it can't be read, which also counts as a change.
    private static func modificationDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func failure(for name: String?) -> String? {
        guard let name else { return nil }
        return state.withLock { state in
            if case .failed(let message, _) = state.entries[name] { return message }
            return nil
        }
    }

    private struct TextureError: Error {}

    private static func makeTexture(_ cube: CalibrationLUTLibrary.Cube, device: MTLDevice) throws -> LUT {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = cube.size
        descriptor.height = cube.size
        descriptor.depth = cube.size
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw TextureError() }
        texture.label = "Calibration LUT"
        let count = cube.size * cube.size * cube.size
        var texels = [Float16](repeating: 1, count: count * 4)
        for index in 0..<count {
            texels[index * 4] = Float16(cube.values[index * 3])
            texels[index * 4 + 1] = Float16(cube.values[index * 3 + 1])
            texels[index * 4 + 2] = Float16(cube.values[index * 3 + 2])
        }
        let rowBytes = cube.size * 4 * MemoryLayout<Float16>.stride
        texels.withUnsafeBytes {
            texture.replace(
                region: MTLRegionMake3D(0, 0, 0, cube.size, cube.size, cube.size), mipmapLevel: 0, slice: 0,
                withBytes: $0.baseAddress!, bytesPerRow: rowBytes, bytesPerImage: rowBytes * cube.size)
        }
        return LUT(texture: texture, size: cube.size)
    }
}
