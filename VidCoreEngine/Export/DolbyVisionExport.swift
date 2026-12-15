import Foundation
import MediaCore

/// Profile 8.1 metadata for exported pictures: the per-picture RPU NAL and configuration record.
enum DolbyVisionExport {
    /// HEVC NAL header of an RPU: type 62 (UNSPEC62), layer 0, temporal ID 1.
    static let rpuNALHeader: [UInt8] = [0x7C, 0x01]

    /// Appends `rpu` (escaped, starting with its 0x19 prefix) as the last NAL unit of four-byte length-prefixed `accessUnit`.
    static func appendingRPU(_ rpu: Data, to accessUnit: Data) -> Data {
        var output = accessUnit
        let length = UInt32(rpuNALHeader.count + rpu.count)
        output.append(contentsOf: withUnsafeBytes(of: length.bigEndian, Array.init))
        output.append(contentsOf: rpuNALHeader)
        output.append(rpu)
        return output
    }

    /// Rewrites Level 5 offsets for orientation, then resize from oriented `sourceSize` to `outputSize`.
    static func outputRPU(
        _ rpu: Data, orientation: VideoPixelOrientation?, sourceSize: SIMD2<Int>, outputSize: SIMD2<Int>
    ) -> Data? {
        var rpu = rpu
        var size = sourceSize
        if let orientation, !orientation.isIdentity {
            let edges = orientation.sourceEdges
            guard let oriented = OrientDolbyVisionRPU(rpu, edges.x, edges.y, edges.z, edges.w) else { return nil }
            rpu = oriented
            if orientation.swapsAxes { size = SIMD2(size.y, size.x) }
        }
        guard size.x > 0, size.y > 0 else { return nil }
        let scale = SIMD2<Double>(outputSize) / SIMD2<Double>(size)
        if abs(scale.x - 1) > 1e-6 || abs(scale.y - 1) > 1e-6 {
            guard let scaled = ScaleDolbyVisionRPUActiveArea(rpu, scale.x, scale.y) else { return nil }
            rpu = scaled
        }
        return rpu
    }

    static func configuration(width: Int, height: Int, frameRate: Double) -> DolbyVisionConfiguration {
        DolbyVisionConfiguration(
            profile: 8,
            level: DolbyVisionConfiguration.level(width: width, height: height, frameRate: frameRate) ?? 13,
            compatibilityID: 1)
    }
}
