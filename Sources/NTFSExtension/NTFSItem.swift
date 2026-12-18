import Foundation
import FSKit
import NTFSBridge

@available(macOS 15.4, *)
final class NTFSItem: FSItem, @unchecked Sendable {
    let mftNo: UInt64
    let itemID: FSItem.Identifier
    let parentID: FSItem.Identifier

    init(mftNo: UInt64, parentID: FSItem.Identifier) {
        self.mftNo = mftNo
        self.itemID = NTFSItem.fsItemID(forMFT: mftNo)
        self.parentID = parentID
        super.init()
    }

    static func fsItemID(forMFT mftNo: UInt64) -> FSItem.Identifier {
        if mftNo == NTFS_ROOT_MFT_NO {
            return .rootDirectory
        }
        return FSItem.Identifier(rawValue: mftNo + 16) ?? .invalid
    }

    static func mftNo(forItemID itemID: FSItem.Identifier) -> UInt64 {
        if itemID == .rootDirectory {
            return NTFS_ROOT_MFT_NO
        }
        return itemID.rawValue >= 16 ? (itemID.rawValue - 16) : NTFS_ROOT_MFT_NO
    }

    static func fsItemType(from ntfsType: NTFSItemType) -> FSItem.ItemType {
        switch ntfsType {
        case NTFS_ITEM_FILE:
            return .file
        case NTFS_ITEM_DIRECTORY:
            return .directory
        case NTFS_ITEM_SYMLINK:
            return .symlink
        case NTFS_ITEM_FIFO:
            return .fifo
        case NTFS_ITEM_CHAR_DEVICE:
            return .charDevice
        case NTFS_ITEM_BLOCK_DEVICE:
            return .blockDevice
        case NTFS_ITEM_SOCKET:
            return .socket
        default:
            return .unknown
        }
    }

    static func makeAttributes(
        from info: NTFSItemInfo,
        parentID: FSItem.Identifier,
        requested: FSItem.GetAttributesRequest?
    ) -> FSItem.Attributes {
        let attrs = FSItem.Attributes()
        let wantAll = (requested == nil)

        if wantAll || requested!.isAttributeWanted(.type) {
            attrs.type = fsItemType(from: info.item_type)
        }
        if wantAll || requested!.isAttributeWanted(.mode) {
            attrs.mode = info.mode
        }
        if wantAll || requested!.isAttributeWanted(.linkCount) {
            attrs.linkCount = info.link_count
        }
        if wantAll || requested!.isAttributeWanted(.uid) {
            attrs.uid = 0
        }
        if wantAll || requested!.isAttributeWanted(.gid) {
            attrs.gid = 0
        }
        if wantAll || requested!.isAttributeWanted(.flags) {
            attrs.flags = info.is_hidden ? UInt32(UF_HIDDEN) : 0
        }
        if wantAll || requested!.isAttributeWanted(.size) {
            attrs.size = info.size
        }
        if wantAll || requested!.isAttributeWanted(.allocSize) {
            attrs.allocSize = info.alloc_size
        }
        if wantAll || requested!.isAttributeWanted(.fileID) {
            attrs.fileID = fsItemID(forMFT: info.mft_no)
        }
        if wantAll || requested!.isAttributeWanted(.parentID) {
            attrs.parentID = parentID
        }
        if wantAll || requested!.isAttributeWanted(.accessTime) {
            attrs.accessTime = timespec(tv_sec: Int(info.atime_sec), tv_nsec: Int(info.atime_nsec))
        }
        if wantAll || requested!.isAttributeWanted(.modifyTime) {
            attrs.modifyTime = timespec(tv_sec: Int(info.mtime_sec), tv_nsec: Int(info.mtime_nsec))
        }
        if wantAll || requested!.isAttributeWanted(.changeTime) {
            attrs.changeTime = timespec(tv_sec: Int(info.ctime_sec), tv_nsec: Int(info.ctime_nsec))
        }
        if wantAll || requested!.isAttributeWanted(.birthTime) {
            attrs.birthTime = timespec(tv_sec: Int(info.btime_sec), tv_nsec: Int(info.btime_nsec))
        }
        if wantAll || requested!.isAttributeWanted(.inhibitKernelOffloadedIO) {
            attrs.inhibitKernelOffloadedIO = true
        }
        return attrs
    }
}
