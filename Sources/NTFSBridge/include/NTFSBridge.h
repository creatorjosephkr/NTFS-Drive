#ifndef NTFS_BRIDGE_H
#define NTFS_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NTFSVolumeHandle NTFSVolumeHandle;

typedef int64_t (*NTFSIOPreadFn)(void * _Nullable ctx, void * _Nonnull buf, int64_t count, int64_t offset);
typedef int64_t (*NTFSIOPwriteFn)(void * _Nullable ctx, const void * _Nonnull buf, int64_t count, int64_t offset);
typedef int (*NTFSIOFlushFn)(void * _Nullable ctx);

typedef struct {
    void * _Nullable context;
    uint64_t block_size;
    uint64_t block_count;
    bool is_writable;
    NTFSIOPreadFn _Nonnull pread;
    NTFSIOPwriteFn _Nullable pwrite;
    NTFSIOFlushFn _Nullable sync;
} NTFSIOCallbacks;

typedef struct {
    bool recognized;
    bool is_dirty;
    bool is_hibernated;
    uint64_t volume_serial;
    char volume_name[256];
} NTFSProbeInfo;

typedef struct {
    uint32_t block_size;
    uint64_t total_blocks;
    uint64_t free_blocks;
    uint64_t total_files;
    uint64_t free_files;
    uint64_t volume_serial;
    bool is_dirty;
    bool is_hibernated;
    bool is_read_only;
    char volume_name[256];
} NTFSStatFS;

typedef enum {
    NTFS_ITEM_UNKNOWN = 0,
    NTFS_ITEM_FILE = 1,
    NTFS_ITEM_DIRECTORY = 2,
    NTFS_ITEM_SYMLINK = 3,
    NTFS_ITEM_FIFO = 4,
    NTFS_ITEM_CHAR_DEVICE = 5,
    NTFS_ITEM_BLOCK_DEVICE = 6,
    NTFS_ITEM_SOCKET = 7,
} NTFSItemType;

typedef struct {
    uint64_t mft_no;
    NTFSItemType item_type;
    uint32_t mode;
    uint32_t link_count;
    uint64_t size;
    uint64_t alloc_size;
    bool is_hidden;
    int64_t atime_sec;
    int64_t atime_nsec;
    int64_t mtime_sec;
    int64_t mtime_nsec;
    int64_t ctime_sec;
    int64_t ctime_nsec;
    int64_t btime_sec;
    int64_t btime_nsec;
} NTFSItemInfo;

/// Callback invoked for each directory entry.
/// Return 0 to continue enumeration, non-zero to stop.
typedef int (*NTFSReaddirEntryFn)(
    void * _Nullable ctx,
    const char * _Nonnull name_utf8,
    uint64_t mft_no,
    NTFSItemType item_type,
    int64_t next_pos
);

/// Root directory MFT number in NTFS (FILE_root = 5).
#define NTFS_ROOT_MFT_NO 5ULL

/// Probe whether a block device contains a valid NTFS filesystem.
int ntfs_bridge_probe(const NTFSIOCallbacks * _Nonnull io, NTFSProbeInfo * _Nonnull out_info);

/// Mount an NTFS volume via custom I/O callbacks.
NTFSVolumeHandle * _Nullable ntfs_bridge_mount(
    const NTFSIOCallbacks * _Nonnull io,
    bool read_only,
    int * _Nullable out_errno
);

/// Open an NTFS volume directly from a file path (.img) or device path (/dev/diskXsY).
/// Automatically falls back to read-only if the volume is dirty or Windows-hibernated.
NTFSVolumeHandle * _Nullable ntfs_bridge_open_path(
    const char * _Nonnull path,
    bool read_only,
    int * _Nullable out_errno
);

/// Open an NTFS volume from an already-open POSIX file descriptor (takes ownership on success).
NTFSVolumeHandle * _Nullable ntfs_bridge_open_fd(
    int fd,
    bool read_only,
    int * _Nullable out_errno
);

/// Create a listening Unix domain socket at sock_path for receiving a passed fd.
/// Returns listening socket fd >= 0, or -1 on error.
int ntfs_bridge_create_fd_socket(const char * _Nonnull sock_path);

/// Accept one connection on listen_sock (with timeout_ms) and receive a passed fd via SCM_RIGHTS.
/// Returns received fd >= 0, or -1 on timeout/error.
int ntfs_bridge_accept_fd(int listen_sock, int timeout_ms);

/// Unmount and free the NTFS volume handle.
int ntfs_bridge_unmount(NTFSVolumeHandle * _Nonnull handle);

/// Retrieve filesystem statistics and status flags.
int ntfs_bridge_statfs(NTFSVolumeHandle * _Nonnull handle, NTFSStatFS * _Nonnull out_stat);

/// Sync / flush metadata to disk.
int ntfs_bridge_sync(NTFSVolumeHandle * _Nonnull handle);

/// Look up an entry by UTF-8 name in a directory.
int ntfs_bridge_lookup(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t parent_mft,
    const char * _Nonnull name_utf8,
    NTFSItemInfo * _Nonnull out_info,
    char * _Nullable out_actual_name,
    size_t actual_name_cap
);

/// Fetch attributes for a given MFT record number.
int ntfs_bridge_get_info(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t mft_no,
    NTFSItemInfo * _Nonnull out_info
);

/// Enumerate entries in a directory starting at *io_pos.
int ntfs_bridge_readdir(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t dir_mft,
    int64_t * _Nonnull io_pos,
    NTFSReaddirEntryFn _Nonnull callback,
    void * _Nullable callback_ctx
);

/// Read file data from the unnamed $DATA attribute.
int ntfs_bridge_read(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t mft_no,
    int64_t offset,
    void * _Nonnull buf,
    size_t length,
    size_t * _Nonnull out_bytes_read
);

/// Read symbolic link target (UTF-8).
int ntfs_bridge_readlink(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t mft_no,
    char * _Nonnull out_buf,
    size_t buf_cap,
    size_t * _Nonnull out_len
);

/* =========================================================================
 * Write & File Transfer Operations
 * ========================================================================= */

/// Create a new directory inside parent_mft.
int ntfs_bridge_create_dir(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t parent_mft,
    const char * _Nonnull name_utf8,
    NTFSItemInfo * _Nullable out_info
);

/// Create a new empty regular file inside parent_mft.
int ntfs_bridge_create_file(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t parent_mft,
    const char * _Nonnull name_utf8,
    NTFSItemInfo * _Nullable out_info
);

/// Write bytes to a file's unnamed $DATA attribute at the given offset.
int ntfs_bridge_write(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t mft_no,
    int64_t offset,
    const void * _Nonnull buf,
    size_t length,
    size_t * _Nonnull out_bytes_written
);

/// Truncate or extend a file's unnamed $DATA attribute to new_size.
int ntfs_bridge_truncate(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t mft_no,
    int64_t new_size
);

/// Delete a file or empty directory from parent_mft.
int ntfs_bridge_delete(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t parent_mft,
    const char * _Nonnull name_utf8
);

/// Rename or move an entry within the volume.
int ntfs_bridge_rename(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t old_parent_mft,
    const char * _Nonnull old_name_utf8,
    uint64_t new_parent_mft,
    const char * _Nonnull new_name_utf8
);

/// Import (copy) a local macOS file into the NTFS directory (overwrites if same name exists).
int ntfs_bridge_import_file(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t parent_mft,
    const char * _Nonnull name_utf8,
    const char * _Nonnull host_src_path,
    NTFSItemInfo * _Nullable out_info
);

/// Export (copy) an NTFS file out to a local macOS file path.
int ntfs_bridge_export_file(
    NTFSVolumeHandle * _Nonnull handle,
    uint64_t mft_no,
    const char * _Nonnull host_dst_path
);

#ifdef __cplusplus
}
#endif

#endif /* NTFS_BRIDGE_H */
