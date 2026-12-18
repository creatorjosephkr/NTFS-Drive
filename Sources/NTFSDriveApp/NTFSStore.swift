import AppKit
import Combine
import Foundation
import ImageIO
import NTFSBridge
import QuickLookThumbnailing

enum NTFSSortOrder: String, CaseIterable, Identifiable {
    case name = "이름순"
    case date = "수정일순"
    case size = "크기순"
    case kind = "종류순"

    var id: String { rawValue }
}

struct NTFSEntry: Identifiable, Hashable {
    let id: UInt64 // mftNo
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool
    let isHidden: Bool
    let size: UInt64
    let modifiedDate: Date

    var fileExtension: String {
        isDirectory ? "" : (name as NSString).pathExtension.lowercased()
    }
}

struct BreadcrumbItem: Identifiable, Hashable {
    let id: UInt64 // mftNo
    let name: String
}

@MainActor
final class NTFSStore: ObservableObject {
    @Published var isOpen = false
    @Published var isBusy = false
    @Published var sourcePath: String = ""
    @Published var openedBSDName: String? = nil
    @Published var volumeName: String = ""
    @Published var isReadOnly = true
    @Published var isDirty = false
    @Published var isHibernated = false
    @Published var totalBytes: UInt64 = 0
    @Published var freeBytes: UInt64 = 0

    @Published var breadcrumbs: [BreadcrumbItem] = []
    @Published var entries: [NTFSEntry] = []
    @Published var thumbnails: [UInt64: NSImage] = [:]
    @Published var searchText: String = ""
    @Published var showHiddenFiles: Bool = false
    @Published var sortOrder: NTFSSortOrder = .name
    @Published var sortAscending: Bool = true
    @Published var statusMessage: String = ""
    @Published var errorMessage: String? = nil
    @Published var needsFullDiskAccess: Bool = false
    @Published var hasFullDiskAccess: Bool = true

    private var handle: OpaquePointer?
    private let ioQueue = DispatchQueue(label: "com.ntfsdrive.io", qos: .userInitiated)
    private var inFlightThumbnails: Set<UInt64> = []

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff", "ico", "icns", "dng", "cr2", "nef", "arw", "psd"
    ]
    private static let qlExtensions: Set<String> = [
        "pdf", "mp4", "mov", "m4v", "mkv", "avi", "webm", "svg", "docx", "xlsx", "pptx", "pages", "numbers", "key", "rtf"
    ]

    init() {
        checkFullDiskAccess()
    }

    func checkFullDiskAccess() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "\(home)/Library/Safari/Bookmarks.plist"
        ]
        var granted = false
        for path in candidates {
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                close(fd)
                granted = true
                break
            }
        }
        hasFullDiskAccess = granted
        if granted {
            needsFullDiskAccess = false
        }
    }

    var currentDirMFT: UInt64 {
        breadcrumbs.last?.id ?? NTFS_ROOT_MFT_NO
    }

    var filteredEntries: [NTFSEntry] {
        let base = entries.filter { entry in
            if !showHiddenFiles && entry.isHidden {
                return false
            }
            if searchText.isEmpty {
                return true
            }
            return entry.name.localizedCaseInsensitiveContains(searchText)
        }

        return base.sorted { lhs, rhs in
            // Always keep folders grouped before files for name/kind, or respect sort order
            if sortOrder == .name || sortOrder == .kind {
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
            }
            let ordered: Bool
            switch sortOrder {
            case .name:
                ordered = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .date:
                if lhs.modifiedDate == rhs.modifiedDate {
                    ordered = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                } else {
                    ordered = lhs.modifiedDate < rhs.modifiedDate
                }
            case .size:
                if lhs.size == rhs.size {
                    ordered = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                } else {
                    ordered = lhs.size < rhs.size
                }
            case .kind:
                if lhs.fileExtension == rhs.fileExtension {
                    ordered = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                } else {
                    ordered = lhs.fileExtension.localizedStandardCompare(rhs.fileExtension) == .orderedAscending
                }
            }
            return sortAscending ? ordered : !ordered
        }
    }

    deinit {
        if let h = handle {
            _ = ntfs_bridge_sync(h)
            _ = ntfs_bridge_unmount(h)
        }
    }

    // MARK: - Open / Close

    func openImageOrDevice(path: String, readOnly: Bool, bsdName: String? = nil) {
        closeVolume()
        isBusy = true
        errorMessage = nil
        statusMessage = "볼륨 여는 중..."

        ioQueue.async { [weak self] in
            var errCode: Int32 = 0
            let h = path.withCString { cPath in
                ntfs_bridge_open_path(cPath, readOnly, &errCode)
            }

            guard let h else {
                let msg = String(cString: strerror(errCode))
                if let bsdName {
                    Self.runDiskutil(args: ["mount", "/dev/\(bsdName)"])
                }
                Task { @MainActor [weak self] in
                    self?.isBusy = false
                    self?.statusMessage = ""
                    self?.errorMessage = "볼륨을 열 수 없습니다 (\(msg), errno=\(errCode))."
                }
                return
            }

            var stat = NTFSStatFS()
            _ = ntfs_bridge_statfs(h, &stat)
            let volName = withUnsafePointer(to: stat.volume_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            let bs = UInt64(max(stat.block_size, 512))
            let total = stat.total_blocks &* bs
            let free = stat.free_blocks &* bs
            let loaded = Self.readDirectoryEntries(handle: h, dirMFT: NTFS_ROOT_MFT_NO)

            Task { @MainActor [weak self] in
                guard let self else {
                    _ = ntfs_bridge_unmount(h)
                    return
                }
                self.handle = h
                self.isOpen = true
                self.isBusy = false
                self.sourcePath = path
                self.openedBSDName = bsdName
                self.volumeName = volName.isEmpty ? "NTFS" : volName
                self.isReadOnly = stat.is_read_only
                self.isDirty = stat.is_dirty
                self.isHibernated = stat.is_hibernated
                self.totalBytes = total
                self.freeBytes = free
                self.breadcrumbs = [BreadcrumbItem(id: NTFS_ROOT_MFT_NO, name: self.volumeName)]
                self.entries = loaded
                self.prefetchThumbnails()
                self.statusMessage = self.isReadOnly
                    ? (self.isHibernated ? "Windows 절전 모드 감지 — 안전을 위해 읽기 전용으로 열렸습니다."
                       : (self.isDirty ? "볼륨 Dirty 상태 감지 — 안전을 위해 읽기 전용으로 열렸습니다." : "읽기 전용 모드로 열림"))
                    : "읽기/쓰기 모드로 열림"
            }
        }
    }

    func openPartition(bsdName: String, readOnly: Bool) {
        // Strict validation: only allow diskNsM
        let pattern = #"^disk[0-9]+s[0-9]+$"#
        guard bsdName.range(of: pattern, options: .regularExpression) != nil else {
            errorMessage = "잘못된 디스크 이름입니다: \(bsdName)"
            return
        }

        guard let helperURL = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("ntfs-fd-helper"),
            FileManager.default.isExecutableFile(atPath: helperURL.path)
        else {
            errorMessage = "내부 헬퍼(ntfs-fd-helper)를 찾을 수 없습니다."
            return
        }

        closeVolume(remountInFinder: false)
        isBusy = true
        errorMessage = nil
        needsFullDiskAccess = false
        statusMessage = "관리자 권한으로 디스크 여는 중..."

        let sockPath = "/tmp/ntfsdrive-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let modeArg = readOnly ? "ro" : "rw"
        let helperPath = helperURL.path

        ioQueue.async { [weak self] in
            let listenSock = sockPath.withCString { ntfs_bridge_create_fd_socket($0) }
            guard listenSock >= 0 else {
                Task { @MainActor [weak self] in
                    self?.isBusy = false
                    self?.statusMessage = ""
                    self?.errorMessage = "소켓 생성 실패 (errno=\(errno))."
                }
                return
            }

            var receivedFD: Int32 = -1
            let acceptGroup = DispatchGroup()
            acceptGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                receivedFD = ntfs_bridge_accept_fd(listenSock, 120_000)
                acceptGroup.leave()
            }

            let escapedHelper = helperPath.replacingOccurrences(of: "'", with: "'\\''")
            let cmd = "'\(escapedHelper)' \(bsdName) \(modeArg) '\(sockPath)'"
            let script = "do shell script \"\(cmd)\" with administrator privileges"

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            let errPipe = Pipe()
            proc.standardError = errPipe

            var helperExit: Int32 = -1
            var errStr = ""
            do {
                try proc.run()
                proc.waitUntilExit()
                helperExit = proc.terminationStatus
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {
                errStr = error.localizedDescription
            }

            // Close listen socket so accept unblocks immediately if helper failed
            close(listenSock)
            unlink(sockPath)
            acceptGroup.wait()

            if helperExit != 0 || receivedFD < 0 {
                if receivedFD >= 0 { close(receivedFD) }
                let isPermDenied = errStr.contains("ERR:1:") || errStr.localizedCaseInsensitiveContains("Operation not permitted")
                Task { @MainActor [weak self] in
                    self?.isBusy = false
                    self?.statusMessage = ""
                    self?.needsFullDiskAccess = isPermDenied
                    if isPermDenied {
                        self?.errorMessage = "macOS 보안 정책으로 디스크 접근이 차단되었습니다. 시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한에 NTFSDrive를 추가한 뒤 앱을 다시 실행하세요."
                    } else if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("User canceled") {
                        self?.errorMessage = "관리자 권한 인증이 취소되었습니다."
                    } else {
                        self?.errorMessage = "디스크 열기 실패: \(errStr.isEmpty ? "알 수 없는 오류" : errStr)"
                    }
                }
                return
            }

            var errCode: Int32 = 0
            guard let h = ntfs_bridge_open_fd(receivedFD, readOnly, &errCode) else {
                close(receivedFD)
                Self.runDiskutil(args: ["mount", "/dev/\(bsdName)"])
                let msg = String(cString: strerror(errCode))
                Task { @MainActor [weak self] in
                    self?.isBusy = false
                    self?.statusMessage = ""
                    self?.errorMessage = "NTFS 마운트 실패 (\(msg), errno=\(errCode))."
                }
                return
            }

            var stat = NTFSStatFS()
            _ = ntfs_bridge_statfs(h, &stat)
            let volName = withUnsafePointer(to: stat.volume_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            let bs = UInt64(max(stat.block_size, 512))
            let total = stat.total_blocks &* bs
            let free = stat.free_blocks &* bs
            let loaded = Self.readDirectoryEntries(handle: h, dirMFT: NTFS_ROOT_MFT_NO)

            Task { @MainActor [weak self] in
                guard let self else {
                    _ = ntfs_bridge_unmount(h)
                    return
                }
                self.handle = h
                self.isOpen = true
                self.isBusy = false
                self.sourcePath = "/dev/r\(bsdName)"
                self.openedBSDName = bsdName
                self.volumeName = volName.isEmpty ? "NTFS" : volName
                self.isReadOnly = stat.is_read_only
                self.isDirty = stat.is_dirty
                self.isHibernated = stat.is_hibernated
                self.totalBytes = total
                self.freeBytes = free
                self.breadcrumbs = [BreadcrumbItem(id: NTFS_ROOT_MFT_NO, name: self.volumeName)]
                self.entries = loaded
                self.prefetchThumbnails()
                self.statusMessage = self.isReadOnly
                    ? (self.isHibernated ? "Windows 절전 모드 감지 — 안전을 위해 읽기 전용으로 열렸습니다."
                       : (self.isDirty ? "볼륨 Dirty 상태 감지 — 안전을 위해 읽기 전용으로 열렸습니다." : "읽기 전용 모드로 열림"))
                    : "읽기/쓰기 모드로 열림"
            }
        }
    }

    func closeVolume(remountInFinder: Bool = true) {
        guard let h = handle else { return }
        let bsdToRemount = remountInFinder ? openedBSDName : nil
        handle = nil
        isOpen = false
        entries = []
        thumbnails = [:]
        inFlightThumbnails.removeAll()
        breadcrumbs = []
        sourcePath = ""
        openedBSDName = nil
        volumeName = ""
        statusMessage = "안전하게 닫힘"
        errorMessage = nil

        ioQueue.async {
            _ = ntfs_bridge_sync(h)
            _ = ntfs_bridge_unmount(h)
            if let bsd = bsdToRemount {
                Self.runDiskutil(args: ["mount", "/dev/\(bsd)"])
            }
        }
    }

    func ejectVolume() {
        let bsd = openedBSDName
        closeVolume(remountInFinder: false)
        if let bsd {
            statusMessage = "디스크 추출 중..."
            ioQueue.async { [weak self] in
                Self.runDiskutil(args: ["eject", "/dev/\(bsd)"])
                Task { @MainActor [weak self] in
                    self?.statusMessage = "디스크가 안전하게 추출되었습니다."
                }
            }
        }
    }

    nonisolated private static func runDiskutil(args: [String]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    // MARK: - Navigation

    func refresh(clearThumbnails: Bool = false) {
        guard let h = handle else { return }
        let dirMFT = currentDirMFT
        if clearThumbnails {
            thumbnails.removeAll()
            inFlightThumbnails.removeAll()
        }
        isBusy = true
        ioQueue.async { [weak self] in
            var stat = NTFSStatFS()
            _ = ntfs_bridge_statfs(h, &stat)
            let bs = UInt64(max(stat.block_size, 512))
            let free = stat.free_blocks &* bs
            let loaded = Self.readDirectoryEntries(handle: h, dirMFT: dirMFT)
            Task { @MainActor [weak self] in
                self?.entries = loaded
                self?.freeBytes = free
                self?.isBusy = false
                self?.prefetchThumbnails()
            }
        }
    }

    func navigateInto(_ entry: NTFSEntry) {
        guard entry.isDirectory else { return }
        breadcrumbs.append(BreadcrumbItem(id: entry.id, name: entry.name))
        searchText = ""
        refresh()
    }

    func navigateUp() {
        guard breadcrumbs.count > 1 else { return }
        breadcrumbs.removeLast()
        searchText = ""
        refresh()
    }

    func navigateToBreadcrumb(index: Int) {
        guard index >= 0 && index < breadcrumbs.count else { return }
        breadcrumbs = Array(breadcrumbs.prefix(index + 1))
        searchText = ""
        refresh()
    }

    // MARK: - File Operations

    func createFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let h = handle else { return }
        let parentMFT = currentDirMFT
        isBusy = true
        errorMessage = nil

        ioQueue.async { [weak self] in
            let rc = trimmed.withCString { cName in
                ntfs_bridge_create_dir(h, parentMFT, cName, nil)
            }
            _ = ntfs_bridge_sync(h)
            Task { @MainActor [weak self] in
                if rc != 0 {
                    self?.errorMessage = "폴더 생성 실패: \(String(cString: strerror(rc)))"
                    self?.isBusy = false
                } else {
                    self?.statusMessage = "폴더 '\(trimmed)' 생성됨"
                    self?.refresh()
                }
            }
        }
    }

    func renameEntry(_ entry: NTFSEntry, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name, let h = handle else { return }
        let parentMFT = currentDirMFT
        isBusy = true
        errorMessage = nil

        ioQueue.async { [weak self] in
            let rc = entry.name.withCString { cOld in
                trimmed.withCString { cNew in
                    ntfs_bridge_rename(h, parentMFT, cOld, parentMFT, cNew)
                }
            }
            _ = ntfs_bridge_sync(h)
            Task { @MainActor [weak self] in
                if rc != 0 {
                    self?.errorMessage = "이름 변경 실패: \(String(cString: strerror(rc)))"
                    self?.isBusy = false
                } else {
                    self?.statusMessage = "이름 변경 완료: \(trimmed)"
                    self?.refresh()
                }
            }
        }
    }

    func deleteEntry(_ entry: NTFSEntry) {
        guard let h = handle else { return }
        let parentMFT = currentDirMFT
        isBusy = true
        errorMessage = nil

        ioQueue.async { [weak self] in
            let rc = Self.deleteRecursively(handle: h, parentMFT: parentMFT, entry: entry)
            _ = ntfs_bridge_sync(h)
            Task { @MainActor [weak self] in
                if rc != 0 {
                    self?.errorMessage = "삭제 실패: \(String(cString: strerror(rc)))"
                    self?.isBusy = false
                } else {
                    self?.statusMessage = "'\(entry.name)' 삭제됨"
                    self?.refresh()
                }
            }
        }
    }

    func importURLs(_ urls: [URL]) {
        guard !urls.isEmpty, let h = handle else { return }
        if isReadOnly {
            errorMessage = "읽기 전용 모드에서는 파일을 복사할 수 없습니다."
            return
        }
        let parentMFT = currentDirMFT
        isBusy = true
        errorMessage = nil
        statusMessage = "\(urls.count)개 항목 복사 중..."

        ioQueue.async { [weak self] in
            var firstErr: Int32 = 0
            for url in urls {
                let rc = Self.importURLRecursively(handle: h, parentMFT: parentMFT, url: url)
                if rc != 0 && firstErr == 0 {
                    firstErr = rc
                }
            }
            _ = ntfs_bridge_sync(h)
            Task { @MainActor [weak self] in
                if firstErr != 0 {
                    self?.errorMessage = "일부 항목 복사 실패: \(String(cString: strerror(firstErr)))"
                    self?.isBusy = false
                } else {
                    self?.statusMessage = "\(urls.count)개 항목 복사 완료"
                    self?.refresh()
                }
            }
        }
    }

    func exportEntry(_ entry: NTFSEntry, to destinationURL: URL) {
        guard let h = handle else { return }
        isBusy = true
        errorMessage = nil
        statusMessage = "'\(entry.name)' 내보내는 중..."

        ioQueue.async { [weak self] in
            let rc = Self.exportEntryRecursively(handle: h, entry: entry, destinationURL: destinationURL)
            Task { @MainActor [weak self] in
                self?.isBusy = false
                if rc != 0 {
                    self?.errorMessage = "내보내기 실패: \(String(cString: strerror(rc)))"
                } else {
                    self?.statusMessage = "내보내기 완료: \(destinationURL.lastPathComponent)"
                }
            }
        }
    }

    func previewFile(_ entry: NTFSEntry) {
        guard !entry.isDirectory, let h = handle else { return }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("NTFSDrivePreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dstURL = tempDir.appendingPathComponent(entry.name)

        isBusy = true
        ioQueue.async { [weak self] in
            let rc = dstURL.path.withCString { cPath in
                ntfs_bridge_export_file(h, entry.id, cPath)
            }
            Task { @MainActor [weak self] in
                self?.isBusy = false
                if rc == 0 {
                    NSWorkspace.shared.open(dstURL)
                } else {
                    self?.errorMessage = "파일 열기 실패: \(String(cString: strerror(rc)))"
                }
            }
        }
    }

    func quickLookFile(_ entry: NTFSEntry, updateOnlyIfVisible: Bool = false) {
        guard !entry.isDirectory, let h = handle else { return }
        if updateOnlyIfVisible && !QuickLookController.shared.isVisible {
            return
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("NTFSDriveQuickLook", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dstURL = tempDir.appendingPathComponent("\(entry.id)_\(entry.name)")

        // Reuse cached file if size matches so repeat Spacebar is instant
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dstURL.path),
           let cachedSize = attrs[.size] as? UInt64,
           cachedSize == entry.size {
            if updateOnlyIfVisible {
                QuickLookController.shared.updateIfVisible(for: dstURL)
            } else {
                QuickLookController.shared.togglePreview(for: dstURL)
            }
            return
        }

        isBusy = true
        statusMessage = "미리보기 준비 중: \(entry.name)"
        let mftNo = entry.id
        ioQueue.async { [weak self] in
            let rc = dstURL.path.withCString { cPath in
                ntfs_bridge_export_file(h, mftNo, cPath)
            }
            Task { @MainActor [weak self] in
                self?.isBusy = false
                self?.statusMessage = ""
                if rc == 0 {
                    if updateOnlyIfVisible {
                        QuickLookController.shared.updateIfVisible(for: dstURL)
                    } else {
                        QuickLookController.shared.togglePreview(for: dstURL)
                    }
                } else {
                    self?.errorMessage = "미리보기 실패: \(String(cString: strerror(rc)))"
                }
            }
        }
    }

    func prefetchThumbnails(limit: Int = 40) {
        for entry in filteredEntries.prefix(limit) {
            requestThumbnail(for: entry)
        }
    }

    func requestThumbnail(for entry: NTFSEntry) {
        guard !entry.isDirectory, entry.size > 0, let h = handle else { return }
        if thumbnails[entry.id] != nil || inFlightThumbnails.contains(entry.id) {
            return
        }
        let ext = entry.fileExtension
        let isImage = Self.imageExtensions.contains(ext)
        let isQL = Self.qlExtensions.contains(ext)
        guard isImage || isQL else { return }

        // Skip huge files to keep browsing snappy
        let maxBytes: UInt64 = isImage ? 100 * 1024 * 1024 : 500 * 1024 * 1024
        guard entry.size <= maxBytes else { return }

        inFlightThumbnails.insert(entry.id)
        let mftNo = entry.id
        let fileSize = Int(entry.size)
        let fileName = entry.name

        if isImage {
            ioQueue.async { [weak self] in
                var data = Data(count: fileSize)
                var totalRead = 0
                let rc: Int32 = data.withUnsafeMutableBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return EINVAL }
                    var outRead = 0
                    let r = ntfs_bridge_read(h, mftNo, 0, base, fileSize, &outRead)
                    totalRead = outRead
                    return r
                }
                guard rc == 0, totalRead > 0 else {
                    Task { @MainActor [weak self] in
                        self?.inFlightThumbnails.remove(mftNo)
                    }
                    return
                }
                if totalRead < fileSize {
                    data.count = totalRead
                }
                let thumb = Self.makeImageThumbnail(from: data, maxPixelSize: 256) ?? NSImage(data: data)
                Task { @MainActor [weak self] in
                    self?.inFlightThumbnails.remove(mftNo)
                    if let thumb {
                        self?.thumbnails[mftNo] = thumb
                    }
                }
            }
        } else {
            ioQueue.async { [weak self] in
                let thumbDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("NTFSDriveThumbs", isDirectory: true)
                try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
                let tmpURL = thumbDir.appendingPathComponent("\(mftNo)_\(fileName)")
                let rc = tmpURL.path.withCString { cPath in
                    ntfs_bridge_export_file(h, mftNo, cPath)
                }
                guard rc == 0 else {
                    Task { @MainActor [weak self] in
                        self?.inFlightThumbnails.remove(mftNo)
                    }
                    return
                }
                let req = QLThumbnailGenerator.Request(
                    fileAt: tmpURL,
                    size: CGSize(width: 256, height: 256),
                    scale: 2.0,
                    representationTypes: .all
                )
                QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
                    try? FileManager.default.removeItem(at: tmpURL)
                    let img = rep?.nsImage
                    Task { @MainActor [weak self] in
                        self?.inFlightThumbnails.remove(mftNo)
                        if let img {
                            self?.thumbnails[mftNo] = img
                        }
                    }
                }
            }
        }
    }

    nonisolated private static func makeImageThumbnail(from data: Data, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: - C Bridge Helpers (nonisolated)

    nonisolated private static func readDirectoryEntries(handle: OpaquePointer, dirMFT: UInt64) -> [NTFSEntry] {
        final class Collector {
            let handle: OpaquePointer
            var items: [NTFSEntry] = []
            init(handle: OpaquePointer) { self.handle = handle }
        }

        let collector = Collector(handle: handle)
        var pos: Int64 = 0
        withExtendedLifetime(collector) {
            let ctxPtr = Unmanaged.passUnretained(collector).toOpaque()
            _ = ntfs_bridge_readdir(handle, dirMFT, &pos, { rawCtx, nameCStr, mftNo, itemType, _ in
                guard let rawCtx else { return 1 }
                let c = Unmanaged<Collector>.fromOpaque(rawCtx).takeUnretainedValue()
                let name = String(cString: nameCStr)
                var info = NTFSItemInfo()
                let hasInfo = (ntfs_bridge_get_info(c.handle, mftNo, &info) == 0)
                let entry = NTFSEntry(
                    id: mftNo,
                    name: name,
                    isDirectory: itemType == NTFS_ITEM_DIRECTORY,
                    isSymlink: itemType == NTFS_ITEM_SYMLINK,
                    isHidden: hasInfo ? info.is_hidden : false,
                    size: hasInfo ? info.size : 0,
                    modifiedDate: hasInfo ? Date(timeIntervalSince1970: TimeInterval(info.mtime_sec)) : Date.distantPast
                )
                c.items.append(entry)
                return 0
            }, ctxPtr)
        }

        return collector.items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    nonisolated private static func deleteRecursively(handle: OpaquePointer, parentMFT: UInt64, entry: NTFSEntry) -> Int32 {
        if entry.isDirectory {
            let children = readDirectoryEntries(handle: handle, dirMFT: entry.id)
            for child in children {
                let rc = deleteRecursively(handle: handle, parentMFT: entry.id, entry: child)
                if rc != 0 { return rc }
            }
        }
        return entry.name.withCString { cName in
            ntfs_bridge_delete(handle, parentMFT, cName)
        }
    }

    nonisolated private static func importURLRecursively(handle: OpaquePointer, parentMFT: UInt64, url: URL) -> Int32 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return ENOENT
        }
        let name = url.lastPathComponent
        if isDir.boolValue {
            var dirInfo = NTFSItemInfo()
            var rc = name.withCString { cName in
                ntfs_bridge_lookup(handle, parentMFT, cName, &dirInfo, nil, 0)
            }
            if rc == ENOENT {
                rc = name.withCString { cName in
                    ntfs_bridge_create_dir(handle, parentMFT, cName, &dirInfo)
                }
            }
            if rc != 0 { return rc }

            guard let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else {
                return 0
            }
            for childURL in contents {
                let childRC = importURLRecursively(handle: handle, parentMFT: dirInfo.mft_no, url: childURL)
                if childRC != 0 { return childRC }
            }
            return 0
        } else {
            return name.withCString { cName in
                url.path.withCString { cSrc in
                    ntfs_bridge_import_file(handle, parentMFT, cName, cSrc, nil)
                }
            }
        }
    }

    nonisolated private static func exportEntryRecursively(handle: OpaquePointer, entry: NTFSEntry, destinationURL: URL) -> Int32 {
        if entry.isDirectory {
            do {
                try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
            } catch {
                return EIO
            }
            let children = readDirectoryEntries(handle: handle, dirMFT: entry.id)
            for child in children {
                let childDst = destinationURL.appendingPathComponent(child.name)
                let rc = exportEntryRecursively(handle: handle, entry: child, destinationURL: childDst)
                if rc != 0 { return rc }
            }
            return 0
        } else {
            return destinationURL.path.withCString { cDst in
                ntfs_bridge_export_file(handle, entry.id, cDst)
            }
        }
    }
}
