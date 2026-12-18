import Foundation
import FSKit
import NTFSBridge
import os

@available(macOS 15.4, *)
enum NTFSBlockIO {
    static func makeCallbacks(for device: FSBlockDeviceResource, writable: Bool) -> NTFSIOCallbacks {
        NTFSIOCallbacks(
            context: Unmanaged.passUnretained(device).toOpaque(),
            block_size: device.blockSize,
            block_count: device.blockCount,
            is_writable: writable && device.isWritable,
            pread: { ctx, buf, count, offset in
                guard let ctx else { return -Int64(EINVAL) }
                let dev = Unmanaged<FSBlockDeviceResource>.fromOpaque(ctx).takeUnretainedValue()
                let buffer = UnsafeMutableRawBufferPointer(start: buf, count: Int(count))
                do {
                    let readBytes = try dev.read(into: buffer, startingAt: off_t(offset), length: Int(count))
                    return Int64(readBytes)
                } catch let err as POSIXError {
                    return -Int64(err.code.rawValue)
                } catch {
                    return -Int64(EIO)
                }
            },
            pwrite: nil,
            sync: { ctx in
                guard let ctx else { return EINVAL }
                let dev = Unmanaged<FSBlockDeviceResource>.fromOpaque(ctx).takeUnretainedValue()
                do {
                    try dev.metadataFlush()
                    return 0
                } catch let err as POSIXError {
                    return Int32(err.code.rawValue)
                } catch {
                    return EIO
                }
            }
        )
    }

    static func uuid(fromVolumeSerial serial: UInt64) -> UUID {
        var bytes: [UInt8] = [
            0x4E, 0x54, 0x46, 0x53, // "NTFS"
            0x44, 0x52, 0x49, 0x56, // "DRIV"
            UInt8((serial >> 56) & 0xFF),
            UInt8((serial >> 48) & 0xFF),
            UInt8((serial >> 40) & 0xFF),
            UInt8((serial >> 32) & 0xFF),
            UInt8((serial >> 24) & 0xFF),
            UInt8((serial >> 16) & 0xFF),
            UInt8((serial >> 8) & 0xFF),
            UInt8(serial & 0xFF),
        ]
        // Set RFC 4122 version 4 / variant bits
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    static func string(fromCArray ptr: UnsafeRawPointer, maxLength: Int) -> String {
        let cstr = ptr.assumingMemoryBound(to: CChar.self)
        let len = strnlen(cstr, maxLength)
        let data = Data(bytes: cstr, count: len)
        return String(data: data, encoding: .utf8) ?? "Untitled"
    }
}

@available(macOS 15.4, *)
final class NTFSFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    private let logger = Logger(subsystem: "com.ntfsdrive.extension", category: "NTFSFileSystem")

    override init() {
        super.init()
    }

    func probeResource(
        resource: FSResource,
        replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void
    ) {
        guard let blockDevice = resource as? FSBlockDeviceResource else {
            replyHandler(.notRecognized, nil)
            return
        }

        var io = NTFSBlockIO.makeCallbacks(for: blockDevice, writable: false)
        var probeInfo = NTFSProbeInfo()
        let rc = ntfs_bridge_probe(&io, &probeInfo)
        if rc != 0 {
            logger.error("ntfs_bridge_probe failed with errno=\(rc)")
            replyHandler(nil, POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO))
            return
        }

        guard probeInfo.recognized else {
            replyHandler(.notRecognized, nil)
            return
        }

        let volumeName = withUnsafePointer(to: probeInfo.volume_name) {
            NTFSBlockIO.string(fromCArray: $0, maxLength: 256)
        }
        let containerID = FSContainerIdentifier(uuid: NTFSBlockIO.uuid(fromVolumeSerial: probeInfo.volume_serial))
        logger.info("Probed NTFS volume '\(volumeName)' serial=\(probeInfo.volume_serial, format: .hex) dirty=\(probeInfo.is_dirty) hibernated=\(probeInfo.is_hibernated)")

        if probeInfo.is_dirty || probeInfo.is_hibernated {
            replyHandler(.usableButLimited(name: volumeName, containerID: containerID), nil)
        } else {
            replyHandler(.usable(name: volumeName, containerID: containerID), nil)
        }
    }

    func loadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler: @escaping (FSVolume?, (any Error)?) -> Void
    ) {
        guard let blockDevice = resource as? FSBlockDeviceResource else {
            replyHandler(nil, NSError(domain: FSKitErrorDomain, code: FSError.Code.resourceUnusable.rawValue))
            return
        }

        var io = NTFSBlockIO.makeCallbacks(for: blockDevice, writable: false)
        var probeInfo = NTFSProbeInfo()
        let rc = ntfs_bridge_probe(&io, &probeInfo)
        guard rc == 0, probeInfo.recognized else {
            replyHandler(nil, NSError(domain: FSKitErrorDomain, code: FSError.Code.resourceUnrecognized.rawValue))
            return
        }

        let volumeName = withUnsafePointer(to: probeInfo.volume_name) {
            NTFSBlockIO.string(fromCArray: $0, maxLength: 256)
        }
        let volumeID = FSVolume.Identifier(uuid: NTFSBlockIO.uuid(fromVolumeSerial: probeInfo.volume_serial))
        let volume = NTFSVolume(
            resource: blockDevice,
            volumeID: volumeID,
            volumeName: FSFileName(string: volumeName)
        )
        containerStatus = .ready
        replyHandler(volume, nil)
    }

    func unloadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        logger.info("NTFSFileSystem unloadResource")
        replyHandler(nil)
    }

    func didFinishLoading() {
        logger.info("NTFSFileSystem didFinishLoading")
    }
}
