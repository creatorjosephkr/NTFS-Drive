import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum FileViewMode: String, CaseIterable {
    case list = "list"
    case icon = "icon"
}

@main
struct NTFSDriveApp: App {
    @StateObject private var diskMonitor = DiskMonitor()
    @StateObject private var store = NTFSStore()
    @StateObject private var updateChecker = UpdateChecker()

    var body: some Scene {
        WindowGroup("NTFS Drive") {
            MainExplorerView(diskMonitor: diskMonitor, store: store, updateChecker: updateChecker)
                .frame(minWidth: 1080, minHeight: 600)
        }
        .defaultSize(width: 1180, height: 680)

        MenuBarExtra("NTFS Drive", systemImage: "externaldrive.fill") {
            if diskMonitor.volumes.isEmpty {
                Text("연결된 NTFS 볼륨 없음")
            } else {
                ForEach(diskMonitor.volumes) { vol in
                    Button("\(vol.volumeName) (/dev/\(vol.id)) 열기") {
                        NSApp.activate(ignoringOtherApps: true)
                        store.openPartition(bsdName: vol.id, readOnly: false)
                    }
                }
            }
            Divider()
            Button("업데이트 확인 (v\(updateChecker.currentVersion))") {
                NSApp.activate(ignoringOtherApps: true)
                updateChecker.checkForUpdates(manual: true)
            }
            Button("앱 창 보기") {
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("종료") {
                store.closeVolume()
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

struct MainExplorerView: View {
    @ObservedObject var diskMonitor: DiskMonitor
    @ObservedObject var store: NTFSStore
    @ObservedObject var updateChecker: UpdateChecker

    @AppStorage("ntfs.viewMode") private var viewModeRaw: String = FileViewMode.list.rawValue
    @AppStorage("ntfs.iconSize") private var iconSize: Double = 64

    @State private var selectedEntryID: UInt64? = nil
    @State private var isDropTargeted = false

    @State private var showFullDiskAccessSheet = false
    @State private var didCheckFDAAtLaunch = false
    @State private var showSponsorSheet = false

    @State private var showNewFolderSheet = false
    @State private var newFolderName = ""

    @State private var renamingEntry: NTFSEntry? = nil
    @State private var renameText = ""

    @State private var deletingEntry: NTFSEntry? = nil
    @State private var keyMonitor: Any? = nil

    private var viewMode: FileViewMode {
        get { FileViewMode(rawValue: viewModeRaw) ?? .list }
        nonmutating set { viewModeRaw = newValue.rawValue }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 320)
        } detail: {
            detailPane
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showSponsorSheet = true
                } label: {
                    Image("spon")
                        .resizable()
                        .renderingMode(.template)
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                }
                .help("개발자 후원하기")
            }
        }
        .sheet(isPresented: $showSponsorSheet) {
            SponsorModalView(isPresented: $showSponsorSheet)
        }
        .onAppear {
            if !didCheckFDAAtLaunch {
                didCheckFDAAtLaunch = true
                store.checkFullDiskAccess()
                if !store.hasFullDiskAccess {
                    showFullDiskAccessSheet = true
                }
                updateChecker.checkForUpdates(manual: false)
            }
            installSpacebarMonitor()
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
            QuickLookController.shared.close()
        }
        .onChange(of: selectedEntryID) { _, newID in
            if let newID,
               let entry = store.filteredEntries.first(where: { $0.id == newID }),
               !entry.isDirectory {
                store.quickLookFile(entry, updateOnlyIfVisible: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.checkFullDiskAccess()
            if store.hasFullDiskAccess {
                showFullDiskAccessSheet = false
            }
        }
        .sheet(isPresented: $showFullDiskAccessSheet) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("전체 디스크 접근 권한 필요")
                            .font(.headline)
                        Text("외장 NTFS 드라이브를 읽고 쓰려면 macOS 시스템 설정에서 NTFSDrive에 전체 디스크 접근 권한을 허용해야 합니다.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("macOS 보안 정책상 앱이 목록에 자동 등록되지 않습니다.")
                        .font(.caption.bold())
                    Text("1. '설정 열기'와 '앱 위치 열기'를 눌러 두 창을 엽니다.")
                    Text("2. Finder에 선택된 NTFSDrive.app을 시스템 설정 목록으로 드래그(또는 '+' 버튼으로 추가)하고 켭니다.")
                    Text("3. 앱을 다시 실행하면 바로 사용할 수 있습니다.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack {
                    Button("나중에") {
                        showFullDiskAccessSheet = false
                    }
                    Spacer()
                    Button("Finder에서 앱 위치 열기") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    Button("권한 설정 열기") {
                        openFullDiskAccessSettings()
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 440)
        }
        .sheet(isPresented: $showNewFolderSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("새 폴더 만들기")
                    .font(.headline)
                TextField("폴더 이름", text: $newFolderName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitNewFolder() }
                HStack {
                    Spacer()
                    Button("취소") { showNewFolderSheet = false }
                    Button("생성") { commitNewFolder() }
                        .buttonStyle(.borderedProminent)
                        .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()
            .frame(width: 320)
        }
        .sheet(item: $renamingEntry) { entry in
            VStack(alignment: .leading, spacing: 14) {
                Text("이름 변경")
                    .font(.headline)
                TextField("새 이름", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitRename(entry) }
                HStack {
                    Spacer()
                    Button("취소") { renamingEntry = nil }
                    Button("변경") { commitRename(entry) }
                        .buttonStyle(.borderedProminent)
                        .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()
            .frame(width: 340)
        }
        .alert("새 업데이트 알림", isPresented: $updateChecker.showUpdateAlert) {
            Button("다운로드 / 릴리즈 열기") {
                updateChecker.openDownloadPage()
            }
            Button("나중에", role: .cancel) {}
        } message: {
            Text("새 버전 v\(updateChecker.availableVersion ?? "")이(가) 출시되었습니다. (현재 v\(updateChecker.currentVersion))")
        }
        .alert("항목 삭제", isPresented: Binding(
            get: { deletingEntry != nil },
            set: { if !$0 { deletingEntry = nil } }
        ), presenting: deletingEntry) { entry in
            Button("삭제", role: .destructive) {
                store.deleteEntry(entry)
                deletingEntry = nil
            }
            Button("취소", role: .cancel) {
                deletingEntry = nil
            }
        } message: { entry in
            Text("'\(entry.name)'을(를) 영구적으로 삭제합니다. 이 작업은 되돌릴 수 없습니다.")
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List {
            if !store.hasFullDiskAccess {
                Section("권한 설정") {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("전체 디스크 접근 권한 없음", systemImage: "exclamationmark.shield.fill")
                            .font(.caption.bold())
                            .foregroundStyle(.orange)
                        Button("권한 설정 열기") {
                            openFullDiskAccessSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("연결된 NTFS 파티션") {
                if diskMonitor.volumes.isEmpty {
                    Text("감지된 NTFS 디스크 없음")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(diskMonitor.volumes) { vol in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.fill")
                                    .foregroundStyle(.blue)
                                Text(vol.volumeName)
                                    .font(.headline)
                                    .lineLimit(1)
                            }
                            Text("/dev/\(vol.id) · \(ByteCountFormatter.string(fromByteCount: vol.mediaSize, countStyle: .file))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Button("읽기/쓰기") {
                                    store.openPartition(bsdName: vol.id, readOnly: false)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("읽기 전용") {
                                    store.openPartition(bsdName: vol.id, readOnly: true)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            if store.isOpen {
                Section("현재 열린 볼륨") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(store.volumeName)
                                .font(.headline)
                            Spacer()
                            Text(store.isReadOnly ? "RO" : "R/W")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(store.isReadOnly ? Color.orange.opacity(0.2) : Color.green.opacity(0.2))
                                .foregroundStyle(store.isReadOnly ? .orange : .green)
                                .clipShape(Capsule())
                        }
                        if store.totalBytes > 0 {
                            let used = store.totalBytes >= store.freeBytes ? (store.totalBytes - store.freeBytes) : 0
                            ProgressView(value: Double(used), total: Double(store.totalBytes))
                            Text("여유 \(ByteCountFormatter.string(fromByteCount: Int64(store.freeBytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(store.totalBytes), countStyle: .file))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if store.isHibernated {
                            Label("Windows 절전 감지", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        if store.isDirty {
                            Label("Dirty 볼륨 감지", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        HStack(spacing: 6) {
                            Button("닫기") {
                                store.closeVolume(remountInFinder: true)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if store.openedBSDName != nil {
                                Button("디스크 추출", role: .destructive) {
                                    store.ejectVolume()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            Section("앱 정보") {
                HStack {
                    Text("버전 v\(updateChecker.currentVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(updateChecker.isChecking ? "확인 중..." : "업데이트 확인") {
                        updateChecker.checkForUpdates(manual: true)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(updateChecker.isChecking)
                }
                if let latest = updateChecker.availableVersion {
                    Button {
                        updateChecker.openDownloadPage()
                    } label: {
                        Label("v\(latest) 업데이트 가능", systemImage: "arrow.down.circle.fill")
                            .font(.caption.bold())
                            .foregroundStyle(.blue)
                    }
                    .buttonStyle(.plain)
                } else if let msg = updateChecker.lastCheckMessage {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
    }

    // MARK: - Detail Pane

    private var detailPane: some View {
        VStack(spacing: 0) {
            if let err = store.errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.caption)
                    Spacer()
                    if store.needsFullDiskAccess {
                        Button("전체 디스크 접근 권한 설정 열기") {
                            openFullDiskAccessSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button("닫기") {
                        store.errorMessage = nil
                        store.needsFullDiskAccess = false
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.12))
                Divider()
            }

            if !store.isOpen {
                emptyState
            } else {
                topBar
                Divider()

                Group {
                    if viewMode == .list {
                        fileListView
                    } else {
                        fileIconGridView
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor, lineWidth: isDropTargeted ? 3 : 0)
                        .padding(4)
                )
                .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleDrop(providers: providers)
                }

                Divider()
                bottomStatusBar
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            if store.isBusy {
                ProgressView()
                    .controlSize(.large)
                Text(store.statusMessage.isEmpty ? "볼륨 여는 중..." : store.statusMessage)
                    .font(.headline)
            } else {
                Image(systemName: "externaldrive.badge.checkmark")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("NTFS 드라이브를 선택하세요")
                    .font(.title3.bold())
                Text("왼쪽 목록에서 연결된 Windows NTFS 파티션의 '읽기/쓰기' 또는 '읽기 전용' 버튼을 누르면 이 영역에 파일 목록이 표시됩니다.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    store.navigateUp()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(store.breadcrumbs.count <= 1)
                .help("상위 폴더")

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(store.breadcrumbs.enumerated()), id: \.element.id) { idx, crumb in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Button(crumb.name) {
                                store.navigateToBreadcrumb(index: idx)
                            }
                            .buttonStyle(.plain)
                            .font(idx == store.breadcrumbs.count - 1 ? .headline : .subheadline)
                            .foregroundStyle(idx == store.breadcrumbs.count - 1 ? .primary : .secondary)
                        }
                    }
                }

                Spacer()

                Picker("보기 방식", selection: $viewModeRaw) {
                    Image(systemName: "list.bullet").tag(FileViewMode.list.rawValue)
                    Image(systemName: "square.grid.2x2").tag(FileViewMode.icon.rawValue)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 76)
                .help("목록 / 아이콘 보기 전환")

                TextField("검색", text: $store.searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
            }

            HStack(spacing: 8) {
                Button {
                    newFolderName = ""
                    showNewFolderSheet = true
                } label: {
                    Label("새 폴더", systemImage: "folder.badge.plus")
                }
                .fixedSize()
                .disabled(store.isReadOnly || store.isBusy)

                Button {
                    pickFilesToImport()
                } label: {
                    Label("가져오기", systemImage: "square.and.arrow.down")
                }
                .fixedSize()
                .disabled(store.isReadOnly || store.isBusy)
                .help("Mac에서 NTFS로 파일/폴더 복사")

                Button {
                    if let sel = store.filteredEntries.first(where: { $0.id == selectedEntryID }) {
                        pickDestinationAndExport(sel)
                    }
                } label: {
                    Label("내보내기", systemImage: "square.and.arrow.up")
                }
                .fixedSize()
                .disabled(selectedEntryID == nil || store.isBusy)
                .help("NTFS에서 Mac으로 내보내기")

                Spacer(minLength: 8)

                if viewMode == .icon {
                    HStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $iconSize, in: 44...104, step: 4)
                            .frame(width: 84)
                            .help("아이콘 크기 조절")

                        Picker("정렬", selection: $store.sortOrder) {
                            ForEach(NTFSSortOrder.allCases) { order in
                                Text(order.rawValue).tag(order)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 96)

                        Button {
                            store.sortAscending.toggle()
                        } label: {
                            Image(systemName: store.sortAscending ? "arrow.up" : "arrow.down")
                        }
                        .help(store.sortAscending ? "오름차순" : "내림차순")
                    }
                    .fixedSize()
                }

                Toggle("숨김 파일", isOn: $store.showHiddenFiles)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()

                Button {
                    store.refresh(clearThumbnails: true)
                } label: {
                    Label("새로고침", systemImage: "arrow.clockwise")
                }
                .fixedSize()
                .disabled(store.isBusy)
                .keyboardShortcut("r", modifiers: .command)
                .help("목록 및 썸네일 새로고침 (⌘R)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - List View

    private var fileListView: some View {
        List(selection: $selectedEntryID) {
            if store.filteredEntries.isEmpty {
                emptyFolderPlaceholder
            } else {
                ForEach(store.filteredEntries) { entry in
                    HStack(spacing: 10) {
                        if let thumb = store.thumbnails[entry.id] {
                            Image(nsImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 22, height: 22)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        } else {
                            Image(systemName: symbolName(for: entry))
                                .foregroundStyle(symbolColor(for: entry))
                                .frame(width: 22)
                        }

                        Text(entry.name)
                            .lineLimit(1)
                            .opacity(entry.isHidden ? 0.55 : 1.0)

                        Spacer()

                        Text(entry.isDirectory ? "--" : ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 80, alignment: .trailing)

                        Text(entry.modifiedDate, format: .dateTime.year().month().day().hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                    .onAppear { store.requestThumbnail(for: entry) }
                    .onTapGesture(count: 2) { openEntry(entry) }
                    .contextMenu { entryContextMenu(entry) }
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    // MARK: - Icon Grid View

    private var fileIconGridView: some View {
        ScrollView {
            if store.filteredEntries.isEmpty {
                emptyFolderPlaceholder
                    .padding(.top, 40)
            } else {
                let cellWidth = max(iconSize + 36, 92)
                let columns = [GridItem(.adaptive(minimum: cellWidth, maximum: cellWidth + 24), spacing: 12, alignment: .top)]

                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(store.filteredEntries) { entry in
                        let isSelected = (selectedEntryID == entry.id)
                        VStack(spacing: 6) {
                            if let thumb = store.thumbnails[entry.id] {
                                Image(nsImage: thumb)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: iconSize, height: iconSize)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                                    .opacity(entry.isHidden ? 0.55 : 1.0)
                            } else {
                                Image(systemName: symbolName(for: entry))
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: iconSize, height: iconSize)
                                    .foregroundStyle(symbolColor(for: entry))
                                    .opacity(entry.isHidden ? 0.55 : 1.0)
                            }

                            Text(entry.name)
                                .font(.caption)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(isSelected ? .white : .primary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(isSelected ? Color.accentColor : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity)
                        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                        .onAppear { store.requestThumbnail(for: entry) }
                        .onTapGesture(count: 2) {
                            selectedEntryID = entry.id
                            openEntry(entry)
                        }
                        .onTapGesture(count: 1) {
                            selectedEntryID = entry.id
                        }
                        .contextMenu { entryContextMenu(entry) }
                    }
                }
                .padding(16)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var emptyFolderPlaceholder: some View {
        VStack(spacing: 8) {
            Text("폴더가 비어 있습니다")
                .foregroundStyle(.secondary)
            if !store.isReadOnly {
                Text("Finder에서 파일이나 폴더를 여기로 드래그하여 복사할 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    @ViewBuilder
    private func entryContextMenu(_ entry: NTFSEntry) -> some View {
        if entry.isDirectory {
            Button("폴더 열기") { store.navigateInto(entry) }
        } else {
            Button("빠른 보기 (Space)") { store.quickLookFile(entry) }
            Button("기본 앱으로 열기") { store.previewFile(entry) }
        }
        Button("Mac으로 내보내기...") {
            pickDestinationAndExport(entry)
        }
        Divider()
        Button("이름 변경...") {
            renameText = entry.name
            renamingEntry = entry
        }
        .disabled(store.isReadOnly)

        Button("삭제...", role: .destructive) {
            deletingEntry = entry
        }
        .disabled(store.isReadOnly)
    }

    private func symbolName(for entry: NTFSEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        if entry.isSymlink { return "link" }
        switch entry.fileExtension {
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "bmp":
            return "photo.fill"
        case "mp4", "mov", "mkv", "avi":
            return "film.fill"
        case "mp3", "wav", "flac", "aac", "m4a":
            return "music.note"
        case "pdf":
            return "doc.richtext.fill"
        case "zip", "tar", "gz", "7z", "rar":
            return "doc.zipper"
        case "txt", "md", "log", "json", "xml", "csv":
            return "doc.text.fill"
        default:
            return "doc.fill"
        }
    }

    private func symbolColor(for entry: NTFSEntry) -> Color {
        if entry.isDirectory { return .blue }
        switch entry.fileExtension {
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "bmp":
            return .purple
        case "mp4", "mov", "mkv", "avi":
            return .pink
        case "mp3", "wav", "flac", "aac", "m4a":
            return .orange
        case "pdf":
            return .red
        default:
            return .secondary
        }
    }

    private func openEntry(_ entry: NTFSEntry) {
        if entry.isDirectory {
            selectedEntryID = nil
            store.navigateInto(entry)
        } else {
            store.previewFile(entry)
        }
    }

    private var bottomStatusBar: some View {
        HStack {
            if store.isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            Text(store.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(store.filteredEntries.count)개 항목")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - Actions & Panels

    private func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    private func installSpacebarMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Spacebar (keyCode 49) without modifiers
            guard event.keyCode == 49,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            else {
                return event
            }
            // Don't hijack Spacebar while typing in a text field or sheet
            if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
                return event
            }
            if showNewFolderSheet || renamingEntry != nil || showFullDiskAccessSheet || showSponsorSheet {
                return event
            }
            if QuickLookController.shared.isVisible {
                QuickLookController.shared.close()
                return nil
            }
            if let selID = selectedEntryID,
               let entry = store.filteredEntries.first(where: { $0.id == selID }),
               !entry.isDirectory {
                store.quickLookFile(entry)
                return nil
            }
            return event
        }
    }

    private func commitNewFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        showNewFolderSheet = false
        store.createFolder(name: name)
    }

    private func commitRename(_ entry: NTFSEntry) {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        renamingEntry = nil
        store.renameEntry(entry, to: name)
    }

    private func pickFilesToImport() {
        let panel = NSOpenPanel()
        panel.title = "NTFS로 복사할 파일/폴더 선택"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            store.importURLs(panel.urls)
        }
    }

    private func pickDestinationAndExport(_ entry: NTFSEntry) {
        let panel = NSSavePanel()
        panel.title = "Mac으로 내보내기"
        panel.nameFieldStringValue = entry.name
        if panel.runModal() == .OK, let url = panel.url {
            store.exportEntry(entry, to: url)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard store.isOpen, !store.isReadOnly else { return false }
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                } else if let url = item as? URL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            if !urls.isEmpty {
                store.importURLs(urls)
            }
        }
        return true
    }
}

struct SponsorModalView: View {
    @Binding var isPresented: Bool
    private let paypalURL = URL(string: "https://www.paypal.com/paypalme/tech1010?locale.x=ko_KR&country.x=KR")!

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                Image("spon")
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
                    .frame(width: 26, height: 26)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("NTFS Drive 후원하기")
                        .font(.title3.bold())
                    Text("앱 개발과 유지보수에 큰 힘이 됩니다. 감사합니다!")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(alignment: .top, spacing: 18) {
                // Left: KakaoBank QR
                VStack(spacing: 10) {
                    Text("카카오뱅크 후원")
                        .font(.headline)

                    Image("kakaobank")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 180, height: 180)
                        .padding(10)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )

                    Text("모바일로 QR 코드를 스캔하세요")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(Color.secondary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                // Right: PayPal
                VStack(spacing: 10) {
                    Text("PayPal 후원")
                        .font(.headline)

                    Button {
                        NSWorkspace.shared.open(paypalURL)
                    } label: {
                        Image("paypal")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 140, height: 140)
                            .padding(30)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            NSCursor.pointingHand.push()
                        } else {
                            NSCursor.pop()
                        }
                    }

                    Button {
                        NSWorkspace.shared.open(paypalURL)
                    } label: {
                        Label("PayPal로 후원하기", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(Color.secondary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }

            HStack {
                Spacer()
                Button("닫기") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}
