// User shader hooks: runtime-compiled MSL files from the Shaders folder. LUMA/CHROMA run on
// decoded planes before conversion; MAIN/SCALED on R'G'B' before and after scaling.
// Installed README contract: Resources/VidCoreShaderGuide.txt.

import CryptoKit
import Foundation
@preconcurrency import Metal
import os

public enum UserShaderHook: String, Sendable {
    /// The luma plane (Y in .r), as normalized code values, before conversion.
    case luma = "LUMA"
    /// The chroma planes (Cb, Cr in .rg), as normalized code values, before conversion.
    case chroma = "CHROMA"
    /// After conversion to R'G'B', at source resolution (or `SCALE` times it).
    case main = "MAIN"
    /// After scaling, at the size the picture is drawn.
    case scaled = "SCALED"
}

/// Stack-based RPN expression evaluator for `//!WIDTH`, `//!HEIGHT`, and `//!WHEN` directives
/// (compatible with mpv/libplacebo shader expressions, plus friendly shorthands).
struct UserShaderExpression: Hashable, Sendable {
    let raw: String

    struct Variables: Sendable {
        let hooked: SIMD2<Int>
        let output: SIMD2<Int>
        let luma: SIMD2<Int>
    }

    /// Evaluates the expression to a finite `Double`, or `nil` if invalid.
    func evaluate(with vars: Variables) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let compact = trimmed.uppercased().replacingOccurrences(of: " ", with: "")
        switch compact {
        case "UPSCALING":
            return (vars.output.x > vars.hooked.x || vars.output.y > vars.hooked.y) ? 1 : 0
        case "DOWNSCALING":
            return (vars.output.x < vars.hooked.x || vars.output.y < vars.hooked.y) ? 1 : 0
        case "OUTPUT.W>HOOKED.W":
            return vars.output.x > vars.hooked.x ? 1 : 0
        case "OUTPUT.H>HOOKED.H":
            return vars.output.y > vars.hooked.y ? 1 : 0
        case "OUTPUT.W<HOOKED.W":
            return vars.output.x < vars.hooked.x ? 1 : 0
        case "OUTPUT.H<HOOKED.H":
            return vars.output.y < vars.hooked.y ? 1 : 0
        default:
            break
        }

        var stack: [Double] = []
        for token in trimmed.split(whereSeparator: \.isWhitespace) {
            let t = token.uppercased()
            switch t {
            case "HOOKED.W", "MAIN.W": stack.append(Double(vars.hooked.x))
            case "HOOKED.H", "MAIN.H": stack.append(Double(vars.hooked.y))
            case "OUTPUT.W": stack.append(Double(vars.output.x))
            case "OUTPUT.H": stack.append(Double(vars.output.y))
            case "LUMA.W": stack.append(Double(vars.luma.x))
            case "LUMA.H": stack.append(Double(vars.luma.y))
            case "!":
                guard let a = stack.popLast() else { return nil }
                stack.append(a == 0 ? 1 : 0)
            case "FLOOR":
                guard let a = stack.popLast() else { return nil }
                stack.append(floor(a))
            case "CEIL":
                guard let a = stack.popLast() else { return nil }
                stack.append(ceil(a))
            case "ROUND":
                guard let a = stack.popLast() else { return nil }
                stack.append(a.rounded())
            case "+", "-", "*", "/", ">", "<", ">=", "<=", "=", "==", "!=", "&&", "&", "||", "|", "MIN", "MAX":
                guard let b = stack.popLast(), let a = stack.popLast() else { return nil }
                switch t {
                case "+": stack.append(a + b)
                case "-": stack.append(a - b)
                case "*": stack.append(a * b)
                case "/": stack.append(b == 0 ? 0 : a / b)
                case ">": stack.append(a > b ? 1 : 0)
                case "<": stack.append(a < b ? 1 : 0)
                case ">=": stack.append(a >= b ? 1 : 0)
                case "<=": stack.append(a <= b ? 1 : 0)
                case "=", "==": stack.append(a == b ? 1 : 0)
                case "!=": stack.append(a != b ? 1 : 0)
                case "&&", "&": stack.append((a != 0 && b != 0) ? 1 : 0)
                case "||", "|": stack.append((a != 0 || b != 0) ? 1 : 0)
                case "MIN": stack.append(min(a, b))
                case "MAX": stack.append(max(a, b))
                default: return nil
                }
            default:
                guard let number = Double(t), number.isFinite else { return nil }
                stack.append(number)
            }
        }
        guard let result = stack.last, result.isFinite else { return nil }
        return result
    }

    func matches(with vars: Variables) -> Bool {
        (evaluate(with: vars) ?? 0) != 0
    }
}

/// Threadgroup dispatch geometry for a `//!COMPUTE <bw> <bh> [<tw> <th]` pass.
struct UserShaderComputeDispatch: Hashable, Sendable {
    /// Output pixels covered per threadgroup.
    let blockWidth: Int
    let blockHeight: Int
    let threadsWidth: Int
    let threadsHeight: Int

    static func parse(_ raw: String) -> UserShaderComputeDispatch? {
        let nums = raw.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard nums.count >= 2, nums[0] > 0, nums[1] > 0 else { return nil }
        let bw = min(nums[0], 256)
        let bh = min(nums[1], 256)
        let tw = nums.count >= 4 && nums[2] > 0 ? min(nums[2], 256) : bw
        let th = nums.count >= 4 && nums[3] > 0 ? min(nums[3], 256) : bh
        return UserShaderComputeDispatch(blockWidth: bw, blockHeight: bh, threadsWidth: tw, threadsHeight: th)
    }
}

/// A named flat FP16 `MTLBuffer` bound to a `//!COMPUTE` pass via `//!BUFFER <name> <channels>`.
struct UserShaderBufferBinding: Hashable, Sendable {
    let name: String
    let channels: Int
}

private func clampedShaderDimension(_ value: Double) -> Int {
    guard value.isFinite else { return 1 }
    return Int(min(max(1.0, value.rounded()), 16384.0))
}

private enum UserShaderCompileError: LocalizedError {
    case threadgroupTooLarge(pass: String, requested: Int, maximum: Int)

    var errorDescription: String? {
        switch self {
        case let .threadgroupTooLarge(pass, requested, maximum):
            "Pass '\(pass)' requested \(requested) threads per threadgroup, which exceeds the device maximum of \(maximum)."
        }
    }
}

struct UserShaderPassInfo: Hashable, Sendable {
    /// MSL function name to invoke (e.g. `"hook"` for single-pass shaders, or the name after `//!PASS`).
    let functionName: String
    /// Optional named intermediate textures to write into. Empty writes to the hook's output.
    let saves: [String]
    /// Named intermediate textures to bind as extra `texture2d<float>` arguments, in order.
    let binds: [String]
    /// Named flat FP16 buffers bound at `[[buffer(1 + i)]]` for `//!COMPUTE` passes.
    let buffers: [UserShaderBufferBinding]
    /// Output scale multiplier relative to the hook's input texture (used when `width`/`height` are nil).
    let scale: Double
    /// Optional RPN width expression (overrides `scale` for X).
    let width: UserShaderExpression?
    /// Optional RPN height expression (overrides `scale` for Y).
    let height: UserShaderExpression?
    /// Optional per-pass `//!WHEN` condition.
    let condition: UserShaderExpression?
    /// Optional `//!COMPUTE` dispatch; when set, `functionName` is a direct `kernel void`.
    let compute: UserShaderComputeDispatch?
    /// Channel count for `save` intermediate textures (1 = r16Float, 2 = rg16Float, 4 = rgba16Float).
    let components: Int

    var pixelFormat: MTLPixelFormat {
        switch components {
        case 1: .r16Float
        case 2: .rg16Float
        default: .rgba16Float
        }
    }

    func outputSize(for vars: UserShaderExpression.Variables, forceInputSize: Bool = false) -> SIMD2<Int> {
        if forceInputSize { return vars.hooked }
        let w = width?.evaluate(with: vars).map(clampedShaderDimension)
            ?? clampedShaderDimension(Double(vars.hooked.x) * scale)
        let h = height?.evaluate(with: vars).map(clampedShaderDimension)
            ?? clampedShaderDimension(Double(vars.hooked.y) * scale)
        return SIMD2(w, h)
    }
}

/// A shader file's directives.
public struct UserShaderInfo: Identifiable, Hashable, Sendable {
    public let name: String
    public let hook: UserShaderHook
    public let description: String
    public let scale: Double
    let width: UserShaderExpression?
    let height: UserShaderExpression?
    let condition: UserShaderExpression?
    let passes: [UserShaderPassInfo]

    public var id: String { name }

    public var isPlaneHook: Bool { hook == .luma || hook == .chroma }

    public var isMultiPass: Bool { passes.count > 1 }

    func outputSize(for vars: UserShaderExpression.Variables) -> SIMD2<Int> {
        if hook == .scaled { return vars.hooked }
        if let finalPass = passes.last(where: { $0.saves.isEmpty }) {
            return finalPass.outputSize(for: vars)
        }
        let w = width?.evaluate(with: vars).map(clampedShaderDimension)
            ?? clampedShaderDimension(Double(vars.hooked.x) * scale)
        let h = height?.evaluate(with: vars).map(clampedShaderDimension)
            ?? clampedShaderDimension(Double(vars.hooked.y) * scale)
        return SIMD2(w, h)
    }
}

public enum UserShaderLibrary {
    private static let logger = Logger(subsystem: "VidCore", category: "UserShaders")

    /// The folder user shaders are read from, created with an example on first use.
    public static var directory: URL {
        SupportDirectory.root.appendingPathComponent("Shaders", isDirectory: true)
    }

    /// Starter shaders installed (and kept up to date when unedited) in the shaders folder.
    private static let starterShaderNames = [
        "KrigBilateral.metal", "FineSharp.metal", "ArtCNN_C4F16.metal", "ArtCNN_C4F32.metal",
    ]

    /// Every shader VidCore ships: the starter shaders plus the sample installed once into
    /// a new shaders folder.
    public static let bundledShaderNames: Set<String> = Set(starterShaderNames + ["Sharpen.metal"])

    /// Installs the bundled guide and fills in missing starter shaders.
    public static func prepareDirectory(in directory: URL = directory) {
        let fileManager = FileManager.default
        do {
            if !fileManager.fileExists(atPath: directory.path) {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                installBundledShader(named: "Sharpen.metal", overwrite: false, in: directory)
            }
            // Stock READMEs from the original RGB-only, plane-hook, and single-pass versions.
            try ProcessingReference.install("VidCoreShaderGuide", replacing: [
                "32a8b72b752214dab12247c136ae572f9fa8404f28ddedbe99aee4b3035203ba",
                "be66a87696ff2629a3ed34da85b9ee932a2fb02fc540593c6d8b8aa0d6d521b0",
                "4feeb0e98746608cf812237e72f3eba7974eaea20514e045a2e90c944dbe2018",
            ], in: directory)
        } catch {
            logger.error("Could not prepare the shaders folder: \(error.localizedDescription, privacy: .public)")
        }
        installStarterShaders(in: directory)
    }

    /// Writes bundled starter shaders (KrigBilateral chroma, FineSharp, ArtCNN neural luma
    /// doublers) into the folder without overwriting existing files unless requested.
    public static func installStarterShaders(overwrite: Bool = false, in directory: URL = directory) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in starterShaderNames {
            installBundledShader(named: name, overwrite: overwrite, in: directory)
        }
    }

    /// Digests of starter shaders shipped before VidCore recorded what it installed, so
    /// unedited copies of them are updated too.
    private static let legacyStarterDigests: [String: Set<String>] = [
        "ArtCNN_C4F16.metal": [
            "1bd7f521190be49e1f7398845b6b84557d3cfd5b31677b7c5c1115ed29278e4e",
            "29821c249efa12070511e0c89ebf3d1f5d5a7a623cf29692f085349b5b11ea47",
        ],
        "ArtCNN_C4F32.metal": [
            "9a51f576ed5a8cd882e7d273ad0a9b7a5a78cc11b9ee630b31e4390a2a6e9aba",
            "d643e245151b8303efc43c4ab5cb1b17ebc36913ad825d3466caa67856aa82d7",
        ],
    ]

    /// Where the digest of each starter shader as installed is kept, beside the shaders.
    private static func installedDigestsURL(in directory: URL) -> URL {
        directory.appendingPathComponent(".starter-shaders.json")
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Writes a bundled shader into the folder; an existing copy is replaced when `overwrite`
    /// is set or it is unedited (matches an installed or shipped version). Edited copies stay.
    private static func installBundledShader(named name: String, overwrite: Bool, in directory: URL) {
        let fileManager = FileManager.default
        let destination = directory.appendingPathComponent(name)
        let bundle = Bundle(for: UserShaderCache.self)
        guard let sourceURL = bundle.url(forResource: name, withExtension: "txt")
            ?? bundle.url(forResource: name, withExtension: "txt", subdirectory: "StarterShaders"),
            let bundled = try? Data(contentsOf: sourceURL)
        else {
            logger.error("Bundled starter shader missing: \(name, privacy: .public)")
            return
        }
        let digestsURL = installedDigestsURL(in: directory)
        var installed = (try? Data(contentsOf: digestsURL))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        let bundledDigest = digest(bundled)

        if !overwrite, let existing = try? Data(contentsOf: destination) {
            let existingDigest = digest(existing)
            let unedited = existingDigest == installed[name]
                || legacyStarterDigests[name, default: []].contains(existingDigest)
            if existingDigest == bundledDigest, installed[name] != bundledDigest {
                // Current already: record it, so the next update recognises it as unedited.
                installed[name] = bundledDigest
                try? JSONEncoder().encode(installed).write(to: digestsURL, options: .atomic)
            }
            guard existingDigest != bundledDigest, unedited else { return }
            logger.info("Updating starter shader \(name, privacy: .public)")
        } else if !overwrite, fileManager.fileExists(atPath: destination.path) {
            return
        }
        guard (try? bundled.write(to: destination, options: .atomic)) != nil else { return }
        installed[name] = bundledDigest
        try? JSONEncoder().encode(installed).write(to: digestsURL, options: .atomic)
    }

    public static func availableShaders() -> [UserShaderInfo] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension == "metal" }
            .compactMap { url in
                guard let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return parse(name: url.lastPathComponent, source: source)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func parse(name: String, source: String) -> UserShaderInfo {
        var hook = UserShaderHook.main
        var description = ""
        var fileScale: Double?
        var fileWidth: UserShaderExpression?
        var fileHeight: UserShaderExpression?
        var fileCondition: UserShaderExpression?
        var fileCompute: UserShaderComputeDispatch?

        struct PassBuilder {
            let functionName: String
            var saves: [String] = []
            var binds: [String] = []
            var buffers: [UserShaderBufferBinding] = []
            var scale: Double = 1
            var width: UserShaderExpression?
            var height: UserShaderExpression?
            var condition: UserShaderExpression?
            var compute: UserShaderComputeDispatch?
            var components: Int = 4
        }

        var passes: [PassBuilder] = []
        var inHeader = true
        var inPassDirectives = false

        func clampScale(_ value: String) -> Double {
            let parsed = Double(value) ?? 1
            return parsed.isFinite ? min(max(parsed, 0.25), 4) : 1
        }

        for line in source.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//!") {
                let directive = trimmed.dropFirst(3)
                let parts = directive.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                let key = parts.first?.uppercased() ?? ""
                let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""

                if key == "PASS" {
                    inHeader = false
                    inPassDirectives = true
                    let fnName = value.isEmpty ? "hook" : value
                    passes.append(PassBuilder(functionName: fnName))
                    continue
                }

                if inPassDirectives, !passes.isEmpty {
                    let idx = passes.count - 1
                    switch key {
                    case "SAVE":
                        if !value.isEmpty { passes[idx].saves.append(value) }
                    case "BIND":
                        if !value.isEmpty { passes[idx].binds.append(value) }
                    case "BUFFER":
                        let bParts = value.split(whereSeparator: \.isWhitespace)
                        if bParts.count >= 2, let ch = Int(bParts[1]), ch > 0, ch <= 128 {
                            passes[idx].buffers.append(UserShaderBufferBinding(name: String(bParts[0]), channels: ch))
                        }
                    case "SCALE":
                        passes[idx].scale = clampScale(value)
                    case "WIDTH":
                        if !value.isEmpty { passes[idx].width = UserShaderExpression(raw: value) }
                    case "HEIGHT":
                        if !value.isEmpty { passes[idx].height = UserShaderExpression(raw: value) }
                    case "WHEN":
                        if !value.isEmpty { passes[idx].condition = UserShaderExpression(raw: value) }
                    case "COMPUTE":
                        passes[idx].compute = UserShaderComputeDispatch.parse(value)
                    case "COMPONENTS":
                        let c = Int(value) ?? 4
                        passes[idx].components = (c == 1 || c == 2 || c == 4) ? c : 4
                    default: break
                    }
                } else if inHeader {
                    switch key {
                    case "HOOK": hook = UserShaderHook(rawValue: value.uppercased()) ?? .main
                    case "DESC": description = value
                    case "SCALE": fileScale = clampScale(value)
                    case "WIDTH":
                        if !value.isEmpty { fileWidth = UserShaderExpression(raw: value) }
                    case "HEIGHT":
                        if !value.isEmpty { fileHeight = UserShaderExpression(raw: value) }
                    case "WHEN":
                        if !value.isEmpty { fileCondition = UserShaderExpression(raw: value) }
                    case "COMPUTE":
                        fileCompute = UserShaderComputeDispatch.parse(value)
                    default: break
                    }
                }
            } else if !trimmed.isEmpty {
                inHeader = false
                inPassDirectives = false
            }
        }

        let resolvedPasses: [UserShaderPassInfo]
        let overallScale: Double
        if passes.isEmpty {
            let s = hook == .scaled ? 1 : (fileScale ?? 1)
            overallScale = s
            resolvedPasses = [
                UserShaderPassInfo(
                    functionName: "hook", saves: [], binds: [], buffers: [], scale: s,
                    width: hook == .scaled ? nil : fileWidth,
                    height: hook == .scaled ? nil : fileHeight,
                    condition: nil, compute: fileCompute, components: 4)
            ]
        } else {
            resolvedPasses = passes.map { p in
                let isFinal = p.saves.isEmpty
                let s = (hook == .scaled && isFinal) ? 1 : p.scale
                return UserShaderPassInfo(
                    functionName: p.functionName, saves: p.saves, binds: p.binds, buffers: p.buffers, scale: s,
                    width: (hook == .scaled && isFinal) ? nil : p.width,
                    height: (hook == .scaled && isFinal) ? nil : p.height,
                    condition: p.condition, compute: p.compute, components: p.components)
            }
            let finalScale = fileScale ?? resolvedPasses.last(where: { $0.saves.isEmpty })?.scale ?? 1
            overallScale = hook == .scaled ? 1 : finalScale
        }

        return UserShaderInfo(
            name: name, hook: hook, description: description, scale: overallScale,
            width: hook == .scaled ? nil : fileWidth,
            height: hook == .scaled ? nil : fileHeight,
            condition: fileCondition, passes: resolvedPasses)
    }

    /// The complete kernel source for a user shader (single-pass or multi-pass).
    static func kernelSource(for source: String, info: UserShaderInfo) -> String {
        let name = info.name.replacingOccurrences(of: "\"", with: "")
        var kernels = ""
        for (index, pass) in info.passes.enumerated() {
            // `//!COMPUTE` passes define their own `kernel void <functionName>(...)`.
            if pass.compute != nil { continue }
            var extraParams = ""
            var extraArgs = ""
            for (bindIndex, _) in pass.binds.enumerated() {
                let texIndex = 3 + bindIndex
                extraParams += "\n            texture2d<float> BIND_\(bindIndex) [[texture(\(texIndex))]],"
                extraArgs += ", BIND_\(bindIndex)"
            }
            let baseArgs = info.isPlaneHook ? "HOOKED, LUMA" : "HOOKED"
            let call = "\(pass.functionName)(\(baseArgs)\(extraArgs), smp, pos, ctx)"
            kernels += """

            kernel void vidcorePass_\(index)(
                texture2d<float> HOOKED [[texture(0)]],
                texture2d<float, access::write> OUTPUT [[texture(1)]],
                texture2d<float> LUMA [[texture(2)]],\(extraParams)
                constant VideoHookContext &ctx [[buffer(0)]],
                uint2 gid [[thread_position_in_grid]]
            ) {
                if (gid.x >= OUTPUT.get_width() || gid.y >= OUTPUT.get_height()) {
                    return;
                }
                constexpr sampler smp(filter::linear, address::clamp_to_edge);
                float2 pos = (float2(gid) + 0.5) / ctx.outputSize;
                OUTPUT.write(\(call), gid);
            }
            """
        }

        return """
        #include <metal_stdlib>
        using namespace metal;

        struct VideoHookContext {
            float2 inputSize;
            float2 outputSize;
            uint frameIndex;
            uint transfer;
            float2 padding;
        };
        #define VIDEO_TRANSFER_GAMMA 0
        #define VIDEO_TRANSFER_PQ 1
        #define VIDEO_TRANSFER_HLG 2

        #line 1 "\(name)"
        \(source)
        \(kernels)
        """
    }

    /// Compiles a shader file, returning its pipelines or the compiler's message.
    static func compile(
        url: URL, device: MTLDevice
    ) async -> Result<(UserShaderInfo, [MTLComputePipelineState]), Error> {
        do {
            let source = try String(contentsOf: url, encoding: .utf8)
            let info = parse(name: url.lastPathComponent, source: source)
            let options = MTLCompileOptions()
            if #available(macOS 15.0, *) {
                options.mathMode = .fast
            }
            let library = try await device.makeLibrary(
                source: kernelSource(for: source, info: info), options: options)
            var pipelines: [MTLComputePipelineState] = []
            pipelines.reserveCapacity(info.passes.count)
            for (index, pass) in info.passes.enumerated() {
                let kernelName = pass.compute != nil ? pass.functionName : "vidcorePass_\(index)"
                guard let function = library.makeFunction(name: kernelName) else {
                    throw CocoaError(.featureUnsupported)
                }
                let pipeline = try await device.makeComputePipelineState(function: function)
                if let compute = pass.compute {
                    let requested = compute.threadsWidth * compute.threadsHeight
                    if requested > pipeline.maxTotalThreadsPerThreadgroup {
                        throw UserShaderCompileError.threadgroupTooLarge(
                            pass: pass.functionName,
                            requested: requested,
                            maximum: pipeline.maxTotalThreadsPerThreadgroup
                        )
                    }
                }
                pipelines.append(pipeline)
            }
            return .success((info, pipelines))
        } catch {
            return .failure(error)
        }
    }

    public static func validate(_ url: URL) async -> String? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        if case .failure(let error) = await compile(url: url, device: device) {
            return error.localizedDescription
        }
        return nil
    }
}

/// Compiled user shaders for one rendering engine; compiles in the background and serves only
/// ready shaders so the chain never waits on the compiler. Sendable: shaders and compiles in
/// progress live in `state`.
final class UserShaderCache: @unchecked Sendable {
    struct Shader {
        let info: UserShaderInfo
        let pipelines: [MTLComputePipelineState]
    }

    private enum Entry {
        case compiling(Date?)
        case ready(Shader, Date?)
        case failed(String, Date?)

        var modified: Date? {
            switch self {
            case .compiling(let date), .ready(_, let date), .failed(_, let date): date
            }
        }
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var lastChecked: [String: Date] = [:]
        var compilationHandler: (@Sendable (String) -> Void)?
    }

    private let device: MTLDevice
    private let directory: URL
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(device: MTLDevice, directory: URL = UserShaderLibrary.directory) {
        self.device = device
        self.directory = directory
    }

    /// Called off the render thread after a pipeline or compiler error is available.
    func setCompilationHandler(_ handler: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.compilationHandler = handler }
    }

    /// Ready shaders among `names`, in order. Starts compiling new or changed files.
    func shaders(named names: [String]) -> [Shader] {
        resolve(names.map { ($0, directory.appendingPathComponent($0)) })
    }

    /// Ready shader at an arbitrary `url` (e.g. a neural model's sidecar `.metal` file).
    func shader(at url: URL) -> Shader? {
        resolve([(url.standardizedFileURL.path, url)]).first
    }

    private func resolve(_ items: [(name: String, url: URL)]) -> [Shader] {
        guard !items.isEmpty else { return [] }
        let now = Date()
        let (ready, toCompile) = state.withLock { state -> ([Shader], [(String, URL, Date?)]) in
            var result: [Shader] = []
            var toCompile: [(String, URL, Date?)] = []
            for (name, url) in items {
                let entry = state.entries[name]
                // Look at the file at most every two seconds.
                if entry == nil || now.timeIntervalSince(state.lastChecked[name] ?? .distantPast) > 2 {
                    state.lastChecked[name] = now
                    let modified = Self.modificationDate(of: url)
                    let isCompiling = if case .compiling = entry { true } else { false }
                    if entry == nil || (entry?.modified != modified && !isCompiling) {
                        state.entries[name] = .compiling(modified)
                        toCompile.append((name, url, modified))
                    }
                }
                if case .ready(let shader, _) = state.entries[name] {
                    result.append(shader)
                }
            }
            return (result, toCompile)
        }
        for (name, url, modified) in toCompile {
            Task.detached { [device, state] in
                let result = await UserShaderLibrary.compile(url: url, device: device)
                let handler = state.withLock { state in
                    switch result {
                    case .success(let (info, pipelines)):
                        state.entries[name] = .ready(Shader(info: info, pipelines: pipelines), modified)
                    case .failure(let error):
                        state.entries[name] = .failed(error.localizedDescription, modified)
                    }
                    return state.compilationHandler
                }
                handler?(name)
            }
        }
        return ready
    }

    /// Compiles any of `names` not ready and waits, for offline rendering which can't skip a
    /// shader while it compiles. Returns failures by shader name.
    @discardableResult
    func prepare(named names: [String]) async -> [String: String] {
        await prepare(names.map { ($0, directory.appendingPathComponent($0)) })
    }

    /// Compiles the shader at `url` (e.g. a neural model's companion) if needed and waits;
    /// returns why it can't be used, or nil when ready.
    @discardableResult
    func prepare(at url: URL) async -> String? {
        await prepare([(url.standardizedFileURL.path, url)]).values.first
    }

    private func prepare(_ items: [(name: String, url: URL)]) async -> [String: String] {
        for (name, url) in items {
            let modified = Self.modificationDate(of: url)
            let isReady = state.withLock { state in
                if case .ready(_, let date) = state.entries[name], date == modified { return true }
                return false
            }
            guard !isReady else { continue }
            // A background compile may also finish; both store the same result.
            let result = await UserShaderLibrary.compile(url: url, device: device)
            let handler = state.withLock { state in
                state.lastChecked[name] = Date()
                switch result {
                case .success(let (info, pipelines)):
                    state.entries[name] = .ready(Shader(info: info, pipelines: pipelines), modified)
                case .failure(let error):
                    state.entries[name] = .failed(error.localizedDescription, modified)
                }
                return state.compilationHandler
            }
            handler?(name)
        }
        return state.withLock { state in
            items.reduce(into: [String: String]()) { failures, item in
                switch state.entries[item.name] {
                case .ready: break
                case .failed(let message, _): failures[item.name] = message
                default: failures[item.name] = "It did not compile."
                }
            }
        }
    }

    /// When the file last changed; nil when it can't be read, which also counts as a change.
    private static func modificationDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func failures(among names: [String]) -> [String] {
        state.withLock { state in
            names.filter { if case .failed = state.entries[$0] { true } else { false } }
        }
    }
}
