import Foundation

extension EBMLTrackParser {
    /// The pose of a Projection element; nil when every angle is zero.
    func parseProjectionPose(data: Data) throws -> MKVProjectionPose? {
        var reader = Reader(data: data)
        var pose = MKVProjectionPose()
        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Projection")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "Projection")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("Projection element overran bounds") }
            switch idVINT.rawID {
            case ID.projectionPoseYaw.rawValue: pose.yaw = try reader.readFloat(size: size)
            case ID.projectionPosePitch.rawValue: pose.pitch = try reader.readFloat(size: size)
            case ID.projectionPoseRoll.rawValue: pose.roll = try reader.readFloat(size: size)
            default: reader.seek(to: dataEnd)
            }
        }
        return pose == MKVProjectionPose() ? nil : pose
    }

    func applyMatroskaInterlaceFlag(_ value: Int, metadata: inout MKVVideoBitstreamMetadata) {
        switch value {
        case 1:
            if metadata.interlaced == nil {
                metadata.interlaced = true
            }
        case 2:
            metadata.interlaced = false
            metadata.topFieldFirst = nil
        default:
            break
        }
    }

    func applyMatroskaFieldOrder(_ value: Int, metadata: inout MKVVideoBitstreamMetadata) {
        switch value {
        case 0:
            metadata.interlaced = false
            metadata.topFieldFirst = nil
        case 1:
            metadata.interlaced = true
            metadata.topFieldFirst = true
        case 2:
            metadata.interlaced = true
            metadata.topFieldFirst = nil
        case 6:
            metadata.interlaced = true
            metadata.topFieldFirst = false
        case 9: // Top field first, interleaved in storage.
            metadata.interlaced = true
            metadata.topFieldFirst = true
        case 14: // Bottom field first, interleaved in storage.
            metadata.interlaced = true
            metadata.topFieldFirst = false
        default:
            break
        }
    }
}
