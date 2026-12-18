import Combine
import DiskArbitration
import Foundation

struct NTFSVolumeInfo: Identifiable, Hashable {
    let id: String // BSD name, e.g. disk4s1
    let volumeName: String
    let fsType: String
    let mountPath: String?
    let isMounted: Bool
    let mediaSize: Int64
}

@MainActor
final class DiskMonitor: ObservableObject {
    @Published private(set) var volumes: [NTFSVolumeInfo] = []

    private var session: DASession?
    private let queue = DispatchQueue(label: "com.ntfsdrive.diskmonitor")

    init() {
        startMonitoring()
    }

    deinit {
        if let session {
            DASessionSetDispatchQueue(session, nil)
        }
    }

    func startMonitoring() {
        guard session == nil, let daSession = DASessionCreate(kCFAllocatorDefault) else { return }
        session = daSession

        let context = Unmanaged.passUnretained(self).toOpaque()

        let appearedCallback: DADiskAppearedCallback = { disk, ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<DiskMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleDiskEvent(disk)
        }

        let disappearedCallback: DADiskDisappearedCallback = { disk, ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<DiskMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleDiskDisappeared(disk)
        }

        let changedCallback: DADiskDescriptionChangedCallback = { disk, _, ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<DiskMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleDiskEvent(disk)
        }

        DARegisterDiskAppearedCallback(daSession, nil, appearedCallback, context)
        DARegisterDiskDisappearedCallback(daSession, nil, disappearedCallback, context)
        DARegisterDiskDescriptionChangedCallback(daSession, nil, nil, changedCallback, context)
        DASessionSetDispatchQueue(daSession, queue)
    }

    nonisolated private func handleDiskEvent(_ disk: DADisk) {
        guard let bsdPtr = DADiskGetBSDName(disk) else { return }
        let bsdName = String(cString: bsdPtr)
        guard let desc = DADiskCopyDescription(disk) as? [String: Any] else { return }

        let kind = (desc[kDADiskDescriptionVolumeKindKey as String] as? String) ?? ""
        let content = (desc[kDADiskDescriptionMediaContentKey as String] as? String) ?? ""
        let isNTFS = kind.localizedCaseInsensitiveContains("ntfs")
            || content.localizedCaseInsensitiveContains("Windows_NTFS")

        guard isNTFS else {
            Task { @MainActor in
                self.volumes.removeAll { $0.id == bsdName }
            }
            return
        }

        let name = (desc[kDADiskDescriptionVolumeNameKey as String] as? String) ?? "NTFS Volume"
        let mountURL = desc[kDADiskDescriptionVolumePathKey as String] as? URL
        let mediaSize = (desc[kDADiskDescriptionMediaSizeKey as String] as? Int64) ?? 0

        let info = NTFSVolumeInfo(
            id: bsdName,
            volumeName: name,
            fsType: kind.isEmpty ? "ntfs" : kind,
            mountPath: mountURL?.path,
            isMounted: mountURL != nil,
            mediaSize: mediaSize
        )

        Task { @MainActor in
            if let idx = self.volumes.firstIndex(where: { $0.id == bsdName }) {
                self.volumes[idx] = info
            } else {
                self.volumes.append(info)
            }
        }
    }

    nonisolated private func handleDiskDisappeared(_ disk: DADisk) {
        guard let bsdPtr = DADiskGetBSDName(disk) else { return }
        let bsdName = String(cString: bsdPtr)
        Task { @MainActor in
            self.volumes.removeAll { $0.id == bsdName }
        }
    }
}
