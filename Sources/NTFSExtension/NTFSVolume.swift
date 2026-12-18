import Foundation
import FSKit
import NTFSBridge
import os

@available(macOS 15.4, *)
final class NTFSVolume: FSVolume,
    FSVolume.Operations,
    FSVolume.ReadWriteOperations,
    FSVolume.OpenCloseOperations,
    @unchecked Sendable
{
    private let resource: FSBlockDeviceResource
    private let logger = Logger(subsystem: "com.ntfsdrive.extension", category: "NTFSVolume")
    private let stateLock = NSLock()
    private var handle: OpaquePointer?
    private var itemsByMFT: [UInt64: NTFSItem] = [:]

    init(
        resource: FSBlockDeviceResource,
        volumeID: FSVolume.Identifier,
        volumeName: FSFileName
    ) {
        self.resource = resource
        super.init(volumeID: volumeID, volumeName: volumeName)
    }

    deinit {
        stateLock.lock()
        let h = handle
        handle = nil
        itemsByMFT.removeAll()
        stateLock.unlock()
        if let h {
            _ = ntfs_bridge_unmount(h)
        }
    }

    private func currentHandle() -> OpaquePointer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return handle
    }

    private func cachedOrCreateItem(mftNo: UInt64, parentID: FSItem.Identifier) -> NTFSItem {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = itemsByMFT[mftNo] {
            return existing
        }
        let item = NTFSItem(mftNo: mftNo, parentID: parentID)
        itemsByMFT[mftNo] = item
        return item
    }

    private func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    // MARK: - FSVolume.PathConfOperations

    var maximumLinkCount: Int { 1024 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }

    // MARK: - FSVolume.CommonOperations

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsPersistentObjectIDs = true
        caps.supportsSymbolicLinks = true
        caps.supportsHardLinks = true
        caps.supportsJournal = false
        caps.supportsActiveJournal = false
        caps.supportsSparseFiles = true
        caps.supportsZeroRuns = true
        caps.supportsFastStatFS = true
        caps.supports2TBFiles = true
        caps.supportsHiddenFiles = true
        caps.supports64BitObjectIDs = true
        caps.doesNotSupportSettingFilePermissions = true
        caps.doesNotSupportImmutableFiles = true
        caps.caseFormat = .insensitiveCasePreserving
        return caps
    }

    var volumeStatistics: FSStatFSResult {
        let result = FSStatFSResult(fileSystemTypeName: "ntfsdrive")
        guard let h = currentHandle() else {
            return result
        }
        var stat = NTFSStatFS()
        if ntfs_bridge_statfs(h, &stat) == 0 {
            let bs = UInt64(max(stat.block_size, 512))
            result.blockSize = Int(bs)
            result.ioSize = Int(max(bs, 65536))
            result.totalBlocks = stat.total_blocks
            result.freeBlocks = stat.free_blocks
            result.availableBlocks = stat.free_blocks
            result.usedBlocks = stat.total_blocks >= stat.free_blocks ? (stat.total_blocks - stat.free_blocks) : 0
            result.totalBytes = stat.total_blocks &* bs
            result.freeBytes = stat.free_blocks &* bs
            result.availableBytes = stat.free_blocks &* bs
            result.usedBytes = result.usedBlocks &* bs
            result.totalFiles = stat.total_files
            result.freeFiles = stat.free_files
        }
        return result
    }

    func mount(
        options: FSTaskOptions,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        logger.info("NTFSVolume mount called")
        replyHandler(nil)
    }

    func unmount(replyHandler: @escaping () -> Void) {
        logger.info("NTFSVolume unmount called")
        replyHandler()
    }

    func synchronize(
        flags: FSSyncFlags,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let h = currentHandle() else {
            replyHandler(nil)
            return
        }
        let rc = ntfs_bridge_sync(h)
        replyHandler(rc == 0 ? nil : posixError(rc))
    }

    func reclaimItem(
        _ item: FSItem,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        if let ntfsItem = item as? NTFSItem, ntfsItem.mftNo != NTFS_ROOT_MFT_NO {
            stateLock.lock()
            itemsByMFT.removeValue(forKey: ntfsItem.mftNo)
            stateLock.unlock()
        }
        replyHandler(nil)
    }

    // MARK: - FSVolume.Operations

    func activate(
        options: FSTaskOptions,
        replyHandler: @escaping (FSItem?, (any Error)?) -> Void
    ) {
        var io = NTFSBlockIO.makeCallbacks(for: resource, writable: false)
        var errCode: Int32 = 0
        guard let h = ntfs_bridge_mount(&io, true, &errCode) else {
            logger.error("ntfs_bridge_mount failed errno=\(errCode)")
            replyHandler(nil, posixError(errCode))
            return
        }

        stateLock.lock()
        self.handle = h
        self.itemsByMFT.removeAll()
        let rootItem = NTFSItem(mftNo: NTFS_ROOT_MFT_NO, parentID: .parentOfRoot)
        self.itemsByMFT[NTFS_ROOT_MFT_NO] = rootItem
        stateLock.unlock()

        logger.info("Activated read-only NTFS volume")
        replyHandler(rootItem, nil)
    }

    func deactivate(
        options: FSDeactivateOptions,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        stateLock.lock()
        let h = handle
        handle = nil
        itemsByMFT.removeAll()
        stateLock.unlock()

        if let h {
            let rc = ntfs_bridge_unmount(h)
            if rc != 0 {
                replyHandler(posixError(rc))
                return
            }
        }
        logger.info("Deactivated NTFS volume")
        replyHandler(nil)
    }

    func lookupItem(
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        guard let h = currentHandle(), let dirItem = directory as? NTFSItem else {
            replyHandler(nil, nil, POSIXError(.EINVAL))
            return
        }
        guard let nameStr = name.string else {
            replyHandler(nil, nil, POSIXError(.EINVAL))
            return
        }

        var info = NTFSItemInfo()
        var actualNameBuf = [CChar](repeating: 0, count: 1024)
        let rc = nameStr.withCString { cName in
            ntfs_bridge_lookup(h, dirItem.mftNo, cName, &info, &actualNameBuf, actualNameBuf.count)
        }
        guard rc == 0 else {
            replyHandler(nil, nil, posixError(rc))
            return
        }

        let item = cachedOrCreateItem(mftNo: info.mft_no, parentID: dirItem.itemID)
        let actualName = String(cString: actualNameBuf)
        replyHandler(item, FSFileName(string: actualName), nil)
    }

    func getAttributes(
        _ desiredAttributes: FSItem.GetAttributesRequest,
        of item: FSItem,
        replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        guard let h = currentHandle(), let ntfsItem = item as? NTFSItem else {
            replyHandler(nil, POSIXError(.EINVAL))
            return
        }

        var info = NTFSItemInfo()
        let rc = ntfs_bridge_get_info(h, ntfsItem.mftNo, &info)
        guard rc == 0 else {
            replyHandler(nil, posixError(rc))
            return
        }

        let attrs = NTFSItem.makeAttributes(
            from: info,
            parentID: ntfsItem.parentID,
            requested: desiredAttributes
        )
        replyHandler(attrs, nil)
    }

    func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler: @escaping (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        guard let h = currentHandle(), let dirItem = directory as? NTFSItem else {
            replyHandler(verifier, POSIXError(.EINVAL))
            return
        }

        final class EnumContext {
            let handle: OpaquePointer
            let parentID: FSItem.Identifier
            let attributes: FSItem.GetAttributesRequest?
            let packer: FSDirectoryEntryPacker

            init(
                handle: OpaquePointer,
                parentID: FSItem.Identifier,
                attributes: FSItem.GetAttributesRequest?,
                packer: FSDirectoryEntryPacker
            ) {
                self.handle = handle
                self.parentID = parentID
                self.attributes = attributes
                self.packer = packer
            }
        }

        let enumCtx = EnumContext(
            handle: h,
            parentID: dirItem.itemID,
            attributes: attributes,
            packer: packer
        )

        var pos: Int64 = (cookie == .initial) ? 0 : Int64(bitPattern: cookie.rawValue)
        let rc = withExtendedLifetime(enumCtx) {
            let ctxPtr = Unmanaged.passUnretained(enumCtx).toOpaque()
            return ntfs_bridge_readdir(h, dirItem.mftNo, &pos, { rawCtx, nameCStr, mftNo, itemType, nextPos in
                guard let rawCtx else { return 1 }
                let ctx = Unmanaged<EnumContext>.fromOpaque(rawCtx).takeUnretainedValue()
                let entryName = FSFileName(string: String(cString: nameCStr))
                let fsType = NTFSItem.fsItemType(from: itemType)
                let fsID = NTFSItem.fsItemID(forMFT: mftNo)

                var entryAttrs: FSItem.Attributes? = nil
                if let wanted = ctx.attributes {
                    var info = NTFSItemInfo()
                    if ntfs_bridge_get_info(ctx.handle, mftNo, &info) == 0 {
                        entryAttrs = NTFSItem.makeAttributes(
                            from: info,
                            parentID: ctx.parentID,
                            requested: wanted
                        )
                    }
                }

                let packed = ctx.packer.packEntry(
                    name: entryName,
                    itemType: fsType,
                    itemID: fsID,
                    nextCookie: FSDirectoryCookie(rawValue: UInt64(bitPattern: nextPos)),
                    attributes: entryAttrs
                )
                return packed ? 0 : 1
            }, ctxPtr)
        }

        if rc != 0 {
            replyHandler(verifier, posixError(rc))
        } else {
            replyHandler(FSDirectoryVerifier(rawValue: 1), nil)
        }
    }

    func readSymbolicLink(
        _ item: FSItem,
        replyHandler: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        guard let h = currentHandle(), let ntfsItem = item as? NTFSItem else {
            replyHandler(nil, POSIXError(.EINVAL))
            return
        }

        var buf = [CChar](repeating: 0, count: 4096)
        var outLen: Int = 0
        let rc = ntfs_bridge_readlink(h, ntfsItem.mftNo, &buf, buf.count, &outLen)
        guard rc == 0 else {
            replyHandler(nil, posixError(rc))
            return
        }
        replyHandler(FSFileName(string: String(cString: buf)), nil)
    }

    // MARK: - Read-only mutating stubs (Phase 1)

    func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        replyHandler(nil, nil, POSIXError(.EROFS))
    }

    func createSymbolicLink(
        named name: FSFileName,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        replyHandler(nil, nil, POSIXError(.EROFS))
    }

    func createLink(
        to item: FSItem,
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        replyHandler: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        replyHandler(POSIXError(.EROFS))
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem,
        replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    // MARK: - FSVolume.ReadWriteOperations

    func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer,
        replyHandler: @escaping (Int, (any Error)?) -> Void
    ) {
        guard let h = currentHandle(), let ntfsItem = item as? NTFSItem else {
            replyHandler(0, POSIXError(.EINVAL))
            return
        }

        let toRead = min(length, buffer.length)
        if toRead <= 0 {
            replyHandler(0, nil)
            return
        }

        var actuallyRead: Int = 0
        let rc: Int32 = buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return EINVAL }
            return ntfs_bridge_read(h, ntfsItem.mftNo, Int64(offset), base, toRead, &actuallyRead)
        }

        if rc != 0 {
            replyHandler(0, posixError(rc))
        } else {
            replyHandler(actuallyRead, nil)
        }
    }

    func write(
        contents: Data,
        to item: FSItem,
        at offset: off_t,
        replyHandler: @escaping (Int, (any Error)?) -> Void
    ) {
        replyHandler(0, POSIXError(.EROFS))
    }

    // MARK: - FSVolume.OpenCloseOperations

    func openItem(
        _ item: FSItem,
        modes: FSVolume.OpenModes,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        if modes.contains(.write) {
            replyHandler(POSIXError(.EROFS))
            return
        }
        replyHandler(nil)
    }

    func closeItem(
        _ item: FSItem,
        modes: FSVolume.OpenModes,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        replyHandler(nil)
    }
}
