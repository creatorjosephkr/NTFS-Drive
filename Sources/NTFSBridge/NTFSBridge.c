#ifdef HAVE_CONFIG_H
#include "config.h"
#endif

#include "NTFSBridge.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "attrib.h"
#include "bootsect.h"
#include "device.h"
#include "dir.h"
#include "endians.h"
#include "inode.h"
#include "layout.h"
#include "ntfstime.h"
#include "reparse.h"
#include "unistr.h"
#include "volume.h"

/* =========================================================================
 * Custom ntfs_device_operations backed by NTFSIOCallbacks
 * ========================================================================= */

typedef struct {
    NTFSIOCallbacks io;
    int64_t current_offset;
    uint64_t total_bytes;
} NTFSIODevicePriv;

static int ntfs_io_open(struct ntfs_device *dev, int flags) {
    if (!dev || !dev->d_private) {
        errno = EINVAL;
        return -1;
    }
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    if (NDevOpen(dev)) {
        errno = EBUSY;
        return -1;
    }
    if (((flags & O_RDWR) == O_RDWR || (flags & O_WRONLY) == O_WRONLY) && !priv->io.is_writable) {
        errno = EROFS;
        return -1;
    }
    NDevSetBlock(dev);
    if ((flags & O_RDWR) != O_RDWR && (flags & O_WRONLY) != O_WRONLY) {
        NDevSetReadOnly(dev);
    } else if (!priv->io.is_writable) {
        NDevSetReadOnly(dev);
    }
    priv->current_offset = 0;
    NDevSetOpen(dev);
    return 0;
}

static int ntfs_io_close(struct ntfs_device *dev) {
    if (!dev) {
        errno = EINVAL;
        return -1;
    }
    if (!NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    NDevClearOpen(dev);
    return 0;
}

static s64 ntfs_io_seek(struct ntfs_device *dev, s64 offset, int whence) {
    if (!dev || !dev->d_private) {
        errno = EINVAL;
        return -1;
    }
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    int64_t next = 0;
    switch (whence) {
        case SEEK_SET:
            next = offset;
            break;
        case SEEK_CUR:
            next = priv->current_offset + offset;
            break;
        case SEEK_END:
            next = (int64_t)priv->total_bytes + offset;
            break;
        default:
            errno = EINVAL;
            return -1;
    }
    if (next < 0) {
        errno = EINVAL;
        return -1;
    }
    priv->current_offset = next;
    return next;
}

static s64 ntfs_io_pread(struct ntfs_device *dev, void *buf, s64 count, s64 offset) {
    if (!dev || !dev->d_private || !buf || count < 0 || offset < 0) {
        errno = EINVAL;
        return -1;
    }
    if (count == 0) {
        return 0;
    }

    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    if ((uint64_t)offset >= priv->total_bytes) {
        return 0;
    }
    uint64_t avail = priv->total_bytes - (uint64_t)offset;
    uint64_t to_read = (uint64_t)count;
    if (to_read > avail) {
        to_read = avail;
    }

    uint64_t bs = priv->io.block_size ? priv->io.block_size : 512;
    bool aligned = ((uint64_t)offset % bs == 0) && (to_read % bs == 0);

    if (aligned) {
        int64_t r = priv->io.pread(priv->io.context, buf, (int64_t)to_read, offset);
        if (r < 0) {
            errno = (int)(-r);
            return -1;
        }
        return r;
    }

    /* Sector-aligned bounce read for unaligned requests */
    uint64_t aligned_start = ((uint64_t)offset / bs) * bs;
    uint64_t head_skip = (uint64_t)offset - aligned_start;
    uint64_t aligned_end = (((uint64_t)offset + to_read + bs - 1) / bs) * bs;
    if (aligned_end > priv->total_bytes) {
        aligned_end = priv->total_bytes;
    }
    uint64_t aligned_len = aligned_end - aligned_start;

    void *tmp = malloc((size_t)aligned_len);
    if (!tmp) {
        errno = ENOMEM;
        return -1;
    }

    int64_t r = priv->io.pread(priv->io.context, tmp, (int64_t)aligned_len, (int64_t)aligned_start);
    if (r < 0) {
        free(tmp);
        errno = (int)(-r);
        return -1;
    }

    uint64_t copied = 0;
    if ((uint64_t)r > head_skip) {
        copied = (uint64_t)r - head_skip;
        if (copied > to_read) {
            copied = to_read;
        }
        memcpy(buf, (const uint8_t *)tmp + head_skip, (size_t)copied);
    }
    free(tmp);
    return (s64)copied;
}

static s64 ntfs_io_pwrite(struct ntfs_device *dev, const void *buf, s64 count, s64 offset) {
    if (!dev || !dev->d_private || !buf || count < 0 || offset < 0) {
        errno = EINVAL;
        return -1;
    }
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    if (NDevReadOnly(dev) || !priv->io.is_writable || !priv->io.pwrite) {
        errno = EROFS;
        return -1;
    }
    if (count == 0) {
        return 0;
    }
    if ((uint64_t)offset >= priv->total_bytes) {
        errno = ENOSPC;
        return -1;
    }
    uint64_t avail = priv->total_bytes - (uint64_t)offset;
    uint64_t to_write = (uint64_t)count;
    if (to_write > avail) {
        to_write = avail;
    }

    uint64_t bs = priv->io.block_size ? priv->io.block_size : 512;
    bool aligned = ((uint64_t)offset % bs == 0) && (to_write % bs == 0);

    if (aligned) {
        int64_t w = priv->io.pwrite(priv->io.context, buf, (int64_t)to_write, offset);
        if (w < 0) {
            errno = (int)(-w);
            return -1;
        }
        return w;
    }

    /* Sector-aligned read-modify-write bounce buffer for unaligned writes */
    uint64_t aligned_start = ((uint64_t)offset / bs) * bs;
    uint64_t head_skip = (uint64_t)offset - aligned_start;
    uint64_t aligned_end = (((uint64_t)offset + to_write + bs - 1) / bs) * bs;
    if (aligned_end > priv->total_bytes) {
        aligned_end = priv->total_bytes;
    }
    uint64_t aligned_len = aligned_end - aligned_start;

    uint8_t *tmp = malloc((size_t)aligned_len);
    if (!tmp) {
        errno = ENOMEM;
        return -1;
    }

    int64_t r = priv->io.pread(priv->io.context, tmp, (int64_t)aligned_len, (int64_t)aligned_start);
    if (r < (int64_t)aligned_len) {
        free(tmp);
        errno = (r < 0) ? (int)(-r) : EIO;
        return -1;
    }

    memcpy(tmp + head_skip, buf, (size_t)to_write);

    int64_t w = priv->io.pwrite(priv->io.context, tmp, (int64_t)aligned_len, (int64_t)aligned_start);
    free(tmp);
    if (w < 0) {
        errno = (int)(-w);
        return -1;
    }
    return (s64)to_write;
}

static s64 ntfs_io_read(struct ntfs_device *dev, void *buf, s64 count) {
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    s64 r = ntfs_io_pread(dev, buf, count, priv->current_offset);
    if (r > 0) {
        priv->current_offset += r;
    }
    return r;
}

static s64 ntfs_io_write(struct ntfs_device *dev, const void *buf, s64 count) {
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    s64 w = ntfs_io_pwrite(dev, buf, count, priv->current_offset);
    if (w > 0) {
        priv->current_offset += w;
    }
    return w;
}

static int ntfs_io_sync(struct ntfs_device *dev) {
    if (!dev || !dev->d_private) {
        errno = EINVAL;
        return -1;
    }
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    if (priv->io.sync) {
        int rc = priv->io.sync(priv->io.context);
        if (rc != 0) {
            errno = rc > 0 ? rc : EIO;
            return -1;
        }
    }
    return 0;
}

static int ntfs_io_stat(struct ntfs_device *dev, struct stat *buf) {
    if (!dev || !dev->d_private || !buf) {
        errno = EINVAL;
        return -1;
    }
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    memset(buf, 0, sizeof(*buf));
    buf->st_mode = S_IFBLK | 0666;
    buf->st_size = (off_t)priv->total_bytes;
    buf->st_blksize = (blksize_t)(priv->io.block_size ? priv->io.block_size : 512);
    buf->st_blocks = (blkcnt_t)(priv->total_bytes / 512);
    return 0;
}

static int ntfs_io_ioctl(struct ntfs_device *dev, unsigned long request, void *argp) {
    if (!dev || !dev->d_private || !argp) {
        errno = EINVAL;
        return -1;
    }
    NTFSIODevicePriv *priv = (NTFSIODevicePriv *)dev->d_private;
    switch (request) {
        case DKIOCGETBLOCKSIZE:
            *(uint32_t *)argp = (uint32_t)(priv->io.block_size ? priv->io.block_size : 512);
            return 0;
        case DKIOCGETBLOCKCOUNT:
            *(uint64_t *)argp = priv->io.block_count;
            return 0;
        default:
            errno = ENOTSUP;
            return -1;
    }
}

static struct ntfs_device_operations g_ntfs_fskit_dops = {
    .open = ntfs_io_open,
    .close = ntfs_io_close,
    .seek = ntfs_io_seek,
    .read = ntfs_io_read,
    .write = ntfs_io_write,
    .pread = ntfs_io_pread,
    .pwrite = ntfs_io_pwrite,
    .sync = ntfs_io_sync,
    .stat = ntfs_io_stat,
    .ioctl = ntfs_io_ioctl,
};

/* =========================================================================
 * Volume Handle
 * ========================================================================= */

struct NTFSVolumeHandle {
    pthread_mutex_t lock;
    struct ntfs_device *dev;
    NTFSIODevicePriv *priv;
    int owned_fd; /* >= 0 if opened via ntfs_bridge_open_path */
    ntfs_volume *vol;
    uint64_t volume_serial;
    bool is_read_only;
    bool is_dirty;
    bool is_hibernated;
};

static pthread_once_t g_ntfs_init_once = PTHREAD_ONCE_INIT;

static void ntfs_bridge_global_init(void) {
    ntfs_set_char_encoding("UTF-8");
#ifdef ENABLE_NFCONV
    /* Preserve UTF-8 as stored on disk; APFS/FSKit handles normalization */
    ntfs_macosx_normalize_filenames(0);
#endif
}

static uint64_t read_volume_serial(const NTFSIOCallbacks *io, bool *out_is_ntfs) {
    uint64_t bs = io->block_size ? io->block_size : 512;
    size_t read_len = (bs >= 512) ? (size_t)bs : 512;
    uint8_t *buf = calloc(1, read_len);
    if (!buf) {
        if (out_is_ntfs) *out_is_ntfs = false;
        return 0;
    }
    int64_t r = io->pread(io->context, buf, (int64_t)read_len, 0);
    if (r < 512) {
        free(buf);
        if (out_is_ntfs) *out_is_ntfs = false;
        return 0;
    }
    NTFS_BOOT_SECTOR *boot = (NTFS_BOOT_SECTOR *)buf;
    bool valid = ntfs_boot_sector_is_ntfs(boot) != 0;
    uint64_t serial = valid ? (uint64_t)le64_to_cpu(boot->volume_serial_number) : 0;
    free(buf);
    if (out_is_ntfs) *out_is_ntfs = valid;
    return serial;
}

static struct ntfs_device *alloc_bridge_device(const NTFSIOCallbacks *io, NTFSIODevicePriv **out_priv) {
    NTFSIODevicePriv *priv = calloc(1, sizeof(NTFSIODevicePriv));
    if (!priv) {
        return NULL;
    }
    priv->io = *io;
    uint64_t bs = io->block_size ? io->block_size : 512;
    priv->total_bytes = bs * io->block_count;

    struct ntfs_device *dev = ntfs_device_alloc("fskit-ntfs", 0, &g_ntfs_fskit_dops, priv);
    if (!dev) {
        free(priv);
        return NULL;
    }
    *out_priv = priv;
    return dev;
}

static void fill_item_info_from_inode(ntfs_inode *ni, bool is_read_only, NTFSItemInfo *out_info) {
    memset(out_info, 0, sizeof(*out_info));
    out_info->mft_no = (uint64_t)ni->mft_no;
    out_info->link_count = le16_to_cpu(ni->mrec->link_count);
    if (out_info->link_count == 0) {
        out_info->link_count = 1;
    }

    out_info->is_hidden = (ni->flags & FILE_ATTR_HIDDEN) != 0;

    bool is_dir = (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0;
    bool is_reparse = (ni->flags & FILE_ATTR_REPARSE_POINT) != 0;

    if (is_reparse && ntfs_possible_symlink(ni)) {
        out_info->item_type = NTFS_ITEM_SYMLINK;
        out_info->mode = S_IFLNK | 0777;
        out_info->size = (uint64_t)ni->data_size;
        out_info->alloc_size = (uint64_t)ni->allocated_size;
    } else if (is_dir) {
        out_info->item_type = NTFS_ITEM_DIRECTORY;
        out_info->mode = S_IFDIR | (is_read_only ? 0555 : 0755);
        out_info->size = (uint64_t)ni->data_size;
        out_info->alloc_size = (uint64_t)ni->allocated_size;
    } else {
        out_info->item_type = NTFS_ITEM_FILE;
        out_info->mode = S_IFREG | (is_read_only ? 0444 : 0644);
        out_info->size = (uint64_t)ni->data_size;
        out_info->alloc_size = (uint64_t)ni->allocated_size;
    }

    struct timespec at = ntfs2timespec(ni->last_access_time);
    struct timespec mt = ntfs2timespec(ni->last_data_change_time);
    struct timespec ct = ntfs2timespec(ni->last_mft_change_time);
    struct timespec bt = ntfs2timespec(ni->creation_time);

    out_info->atime_sec = at.tv_sec;
    out_info->atime_nsec = at.tv_nsec;
    out_info->mtime_sec = mt.tv_sec;
    out_info->mtime_nsec = mt.tv_nsec;
    out_info->ctime_sec = ct.tv_sec;
    out_info->ctime_nsec = ct.tv_nsec;
    out_info->btime_sec = bt.tv_sec;
    out_info->btime_nsec = bt.tv_nsec;
}

/* =========================================================================
 * Public API
 * ========================================================================= */

int ntfs_bridge_probe(const NTFSIOCallbacks *io, NTFSProbeInfo *out_info) {
    if (!io || !io->pread || !out_info) {
        return EINVAL;
    }
    pthread_once(&g_ntfs_init_once, ntfs_bridge_global_init);
    memset(out_info, 0, sizeof(*out_info));

    bool is_ntfs = false;
    uint64_t serial = read_volume_serial(io, &is_ntfs);
    if (!is_ntfs) {
        out_info->recognized = false;
        return 0;
    }

    out_info->recognized = true;
    out_info->volume_serial = serial;
    snprintf(out_info->volume_name, sizeof(out_info->volume_name), "Untitled");

    /* Lightweight forensic read-only mount to read volume label & dirty/hiber state */
    NTFSIOCallbacks ro_io = *io;
    ro_io.is_writable = false;
    ro_io.pwrite = NULL;

    NTFSIODevicePriv *priv = NULL;
    struct ntfs_device *dev = alloc_bridge_device(&ro_io, &priv);
    if (!dev) {
        return 0;
    }

    ntfs_volume *vol = ntfs_device_mount(dev, NTFS_MNT_RDONLY | NTFS_MNT_FORENSIC);
    if (vol) {
        if (vol->vol_name && vol->vol_name[0] != '\0') {
            snprintf(out_info->volume_name, sizeof(out_info->volume_name), "%s", vol->vol_name);
        }
        out_info->is_dirty = (vol->flags & VOLUME_IS_DIRTY) != 0;
        if (ntfs_volume_check_hiberfile(vol, 0) < 0 && errno == EPERM) {
            out_info->is_hibernated = true;
        }
        ntfs_umount(vol, FALSE);
    } else {
        ntfs_device_free(dev);
    }
    free(priv);
    return 0;
}

NTFSVolumeHandle *ntfs_bridge_mount(
    const NTFSIOCallbacks *io,
    bool read_only,
    int *out_errno
) {
    if (!io || !io->pread) {
        if (out_errno) *out_errno = EINVAL;
        return NULL;
    }
    pthread_once(&g_ntfs_init_once, ntfs_bridge_global_init);

    bool is_ntfs = false;
    uint64_t serial = read_volume_serial(io, &is_ntfs);
    if (!is_ntfs) {
        if (out_errno) *out_errno = EINVAL;
        return NULL;
    }

    NTFSIOCallbacks effective_io = *io;
    if (read_only) {
        effective_io.is_writable = false;
        effective_io.pwrite = NULL;
    }

    NTFSIODevicePriv *priv = NULL;
    struct ntfs_device *dev = alloc_bridge_device(&effective_io, &priv);
    if (!dev) {
        if (out_errno) *out_errno = ENOMEM;
        return NULL;
    }

    ntfs_mount_flags mflags = read_only
        ? (NTFS_MNT_RDONLY | NTFS_MNT_FORENSIC)
        : (NTFS_MNT_MAY_RDONLY);

    ntfs_volume *vol = ntfs_device_mount(dev, mflags);
    if (!vol) {
        int err = errno ? errno : EIO;
        ntfs_device_free(dev);
        free(priv);
        if (out_errno) *out_errno = err;
        return NULL;
    }

    /* Preserve filename casing and include hidden files so macOS/Finder can manage visibility */
    NVolSetCaseSensitive(vol);
    NVolSetShowHidFiles(vol);

    NTFSVolumeHandle *handle = calloc(1, sizeof(NTFSVolumeHandle));
    if (!handle) {
        ntfs_umount(vol, FALSE);
        free(priv);
        if (out_errno) *out_errno = ENOMEM;
        return NULL;
    }

    pthread_mutexattr_t mattr;
    pthread_mutexattr_init(&mattr);
    pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&handle->lock, &mattr);
    pthread_mutexattr_destroy(&mattr);
    handle->dev = dev;
    handle->priv = priv;
    handle->owned_fd = -1;
    handle->vol = vol;
    handle->volume_serial = serial;
    handle->is_read_only = read_only || NVolReadOnly(vol);
    handle->is_dirty = (vol->flags & VOLUME_IS_DIRTY) != 0;
    if (ntfs_volume_check_hiberfile(vol, 0) < 0 && errno == EPERM) {
        handle->is_hibernated = true;
    }

    if (out_errno) *out_errno = 0;
    return handle;
}

int ntfs_bridge_unmount(NTFSVolumeHandle *handle) {
    if (!handle) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    int rc = 0;
    if (handle->vol) {
        if (ntfs_umount(handle->vol, FALSE) != 0) {
            rc = errno ? errno : EIO;
        }
        handle->vol = NULL;
        handle->dev = NULL;
    }
    free(handle->priv);
    handle->priv = NULL;
    if (handle->owned_fd >= 0) {
        close(handle->owned_fd);
        handle->owned_fd = -1;
    }
    pthread_mutex_unlock(&handle->lock);
    pthread_mutex_destroy(&handle->lock);
    free(handle);
    return rc;
}

int ntfs_bridge_statfs(NTFSVolumeHandle *handle, NTFSStatFS *out_stat) {
    if (!handle || !out_stat) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    ntfs_volume *vol = handle->vol;
    memset(out_stat, 0, sizeof(*out_stat));
    out_stat->block_size = vol->cluster_size;
    out_stat->total_blocks = vol->nr_clusters > 0 ? (uint64_t)vol->nr_clusters : 0;

    if (vol->free_clusters <= 0) {
        ntfs_volume_get_free_space(vol);
    }
    out_stat->free_blocks = vol->free_clusters > 0 ? (uint64_t)vol->free_clusters : 0;

    uint64_t total_mft = 0;
    if (vol->mft_na && vol->mft_record_size > 0) {
        total_mft = (uint64_t)(vol->mft_na->data_size / vol->mft_record_size);
    }
    out_stat->total_files = total_mft;
    out_stat->free_files = vol->free_mft_records > 0 ? (uint64_t)vol->free_mft_records : 0;
    out_stat->volume_serial = handle->volume_serial;
    out_stat->is_dirty = handle->is_dirty;
    out_stat->is_hibernated = handle->is_hibernated;
    out_stat->is_read_only = handle->is_read_only;
    if (vol->vol_name && vol->vol_name[0] != '\0') {
        snprintf(out_stat->volume_name, sizeof(out_stat->volume_name), "%s", vol->vol_name);
    } else {
        snprintf(out_stat->volume_name, sizeof(out_stat->volume_name), "Untitled");
    }

    pthread_mutex_unlock(&handle->lock);
    return 0;
}

int ntfs_bridge_sync(NTFSVolumeHandle *handle) {
    if (!handle) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    int rc = 0;
    if (handle->vol && !handle->is_read_only && handle->vol->dev) {
        if (ntfs_device_sync(handle->vol->dev) != 0) {
            rc = errno ? errno : EIO;
        }
    }
    pthread_mutex_unlock(&handle->lock);
    return rc;
}

int ntfs_bridge_get_info(
    NTFSVolumeHandle *handle,
    uint64_t mft_no,
    NTFSItemInfo *out_info
) {
    if (!handle || !out_info) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)mft_no);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }
    fill_item_info_from_inode(ni, handle->is_read_only, out_info);
    ntfs_inode_close(ni);
    pthread_mutex_unlock(&handle->lock);
    return 0;
}

int ntfs_bridge_lookup(
    NTFSVolumeHandle *handle,
    uint64_t parent_mft,
    const char *name_utf8,
    NTFSItemInfo *out_info,
    char *out_actual_name,
    size_t actual_name_cap
) {
    if (!handle || !name_utf8 || !out_info) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }

    ntfs_inode *dir_ni = ntfs_inode_open(handle->vol, (MFT_REF)parent_mft);
    if (!dir_ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfschar *uname = NULL;
    int uname_len = ntfs_mbstoucs(name_utf8, &uname);
    if (uname_len < 0 || !uname) {
        int err = errno ? errno : EINVAL;
        ntfs_inode_close(dir_ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    u64 mref = ntfs_inode_lookup_by_name(dir_ni, uname, uname_len);
    free(uname);
    ntfs_inode_close(dir_ni);

    if (mref == (u64)-1) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    uint64_t child_mft = (uint64_t)MREF(mref);
    /* Hide NTFS system metadata files ($MFT, $Bitmap, etc.) from user lookups */
    if (child_mft < FILE_first_user && child_mft != FILE_root) {
        pthread_mutex_unlock(&handle->lock);
        return ENOENT;
    }

    ntfs_inode *child_ni = ntfs_inode_open(handle->vol, (MFT_REF)child_mft);
    if (!child_ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    fill_item_info_from_inode(child_ni, handle->is_read_only, out_info);
    if (out_actual_name && actual_name_cap > 0) {
        snprintf(out_actual_name, actual_name_cap, "%s", name_utf8);
    }

    ntfs_inode_close(child_ni);
    pthread_mutex_unlock(&handle->lock);
    return 0;
}

typedef struct {
    ntfs_volume *vol;
    NTFSReaddirEntryFn callback;
    void *callback_ctx;
    bool stopped;
} ReaddirBridgeCtx;

static int bridge_filldir(
    void *dirent,
    const ntfschar *name,
    const int name_len,
    const int name_type,
    const s64 pos,
    const MFT_REF mref,
    const unsigned dt_type
) {
    ReaddirBridgeCtx *rctx = (ReaddirBridgeCtx *)dirent;

    /* Skip DOS 8.3 short alias names when a Win32/POSIX long name exists */
    if (name_type == FILE_NAME_DOS) {
        return 0;
    }

    uint64_t mft_no = (uint64_t)MREF(mref);

    /* Skip NTFS system metadata files ($MFT .. $Extend) */
    if (mft_no < FILE_first_user && mft_no != FILE_root) {
        return 0;
    }

    /* Convert UTF-16LE name to UTF-8 */
    char *utf8 = NULL;
    int utf8_len = ntfs_ucstombs(name, name_len, &utf8, 0);
    if (utf8_len < 0 || !utf8) {
        return 0;
    }

    /* FSKit enumerateDirectory does not expect "." or ".." entries */
    if ((utf8[0] == '.' && utf8[1] == '\0') ||
        (utf8[0] == '.' && utf8[1] == '.' && utf8[2] == '\0')) {
        free(utf8);
        return 0;
    }

    NTFSItemType item_type = NTFS_ITEM_UNKNOWN;
    switch (dt_type) {
        case NTFS_DT_REG:
            item_type = NTFS_ITEM_FILE;
            break;
        case NTFS_DT_DIR:
            item_type = NTFS_ITEM_DIRECTORY;
            break;
        case NTFS_DT_LNK:
            item_type = NTFS_ITEM_SYMLINK;
            break;
        case NTFS_DT_FIFO:
            item_type = NTFS_ITEM_FIFO;
            break;
        case NTFS_DT_CHR:
            item_type = NTFS_ITEM_CHAR_DEVICE;
            break;
        case NTFS_DT_BLK:
            item_type = NTFS_ITEM_BLOCK_DEVICE;
            break;
        case NTFS_DT_SOCK:
            item_type = NTFS_ITEM_SOCKET;
            break;
        case NTFS_DT_REPARSE: {
            ntfs_inode *ni = ntfs_inode_open(rctx->vol, (MFT_REF)mft_no);
            if (ni) {
                if (ntfs_possible_symlink(ni)) {
                    item_type = NTFS_ITEM_SYMLINK;
                } else if (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) {
                    item_type = NTFS_ITEM_DIRECTORY;
                } else {
                    item_type = NTFS_ITEM_FILE;
                }
                ntfs_inode_close(ni);
            } else {
                item_type = NTFS_ITEM_FILE;
            }
            break;
        }
        default:
            item_type = NTFS_ITEM_FILE;
            break;
    }

    /* Passing pos + 1 as nextCookie ensures ntfs_readdir resumes strictly after this entry */
    int rc = rctx->callback(rctx->callback_ctx, utf8, mft_no, item_type, pos + 1);
    free(utf8);

    if (rc != 0) {
        rctx->stopped = true;
        return 1;
    }
    return 0;
}

int ntfs_bridge_readdir(
    NTFSVolumeHandle *handle,
    uint64_t dir_mft,
    int64_t *io_pos,
    NTFSReaddirEntryFn callback,
    void *callback_ctx
) {
    if (!handle || !io_pos || !callback) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }

    ntfs_inode *dir_ni = ntfs_inode_open(handle->vol, (MFT_REF)dir_mft);
    if (!dir_ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ReaddirBridgeCtx rctx = {
        .vol = handle->vol,
        .callback = callback,
        .callback_ctx = callback_ctx,
        .stopped = false,
    };

    s64 pos = (s64)(*io_pos);
    int rc = ntfs_readdir(dir_ni, &pos, &rctx, bridge_filldir);
    *io_pos = (int64_t)pos;
    ntfs_inode_close(dir_ni);

    int ret = 0;
    if (rc != 0 && !rctx.stopped) {
        ret = errno ? errno : EIO;
    }
    pthread_mutex_unlock(&handle->lock);
    return ret;
}

int ntfs_bridge_read(
    NTFSVolumeHandle *handle,
    uint64_t mft_no,
    int64_t offset,
    void *buf,
    size_t length,
    size_t *out_bytes_read
) {
    if (!handle || !buf || !out_bytes_read || offset < 0) {
        return EINVAL;
    }
    *out_bytes_read = 0;
    if (length == 0) {
        return 0;
    }

    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }

    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)mft_no);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        int err = errno ? errno : ENOENT;
        ntfs_inode_close(ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    if (offset >= na->data_size) {
        ntfs_attr_close(na);
        ntfs_inode_close(ni);
        pthread_mutex_unlock(&handle->lock);
        *out_bytes_read = 0;
        return 0;
    }

    s64 max_read = na->data_size - offset;
    s64 req = (s64)length;
    if (req > max_read) {
        req = max_read;
    }

    s64 total = 0;
    while (total < req) {
        s64 r = ntfs_attr_pread(na, offset + total, req - total, (uint8_t *)buf + total);
        if (r < 0) {
            int err = errno ? errno : EIO;
            ntfs_attr_close(na);
            ntfs_inode_close(ni);
            pthread_mutex_unlock(&handle->lock);
            return err;
        }
        if (r == 0) {
            break;
        }
        total += r;
    }

    ntfs_attr_close(na);
    ntfs_inode_close(ni);
    pthread_mutex_unlock(&handle->lock);

    *out_bytes_read = (size_t)total;
    return 0;
}

int ntfs_bridge_readlink(
    NTFSVolumeHandle *handle,
    uint64_t mft_no,
    char *out_buf,
    size_t buf_cap,
    size_t *out_len
) {
    if (!handle || !out_buf || buf_cap == 0 || !out_len) {
        return EINVAL;
    }
    *out_len = 0;

    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }

    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)mft_no);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    char *target = ntfs_make_symlink(ni, "");
    int err = 0;
    if (!target) {
        err = errno ? errno : EINVAL;
    } else {
        size_t len = strlen(target);
        if (len >= buf_cap) {
            len = buf_cap - 1;
        }
        memcpy(out_buf, target, len);
        out_buf[len] = '\0';
        *out_len = len;
        free(target);
    }

    ntfs_inode_close(ni);
    pthread_mutex_unlock(&handle->lock);
    return err;
}

/* =========================================================================
 * Path-based Open (standalone app for /dev/rdiskXsY, /dev/diskXsY, and .img)
 * Uses our sector-aligned device I/O instead of unix_io.c so macOS block/char
 * devices work cleanly without fcntl(F_SETLK) EOPNOTSUPP failures.
 * ========================================================================= */

static int64_t posix_fd_pread(void *ctx, void *buf, int64_t count, int64_t offset) {
    int fd = (int)(intptr_t)ctx;
    ssize_t r = pread(fd, buf, (size_t)count, (off_t)offset);
    if (r < 0) return -errno;
    return (int64_t)r;
}

static int64_t posix_fd_pwrite(void *ctx, const void *buf, int64_t count, int64_t offset) {
    int fd = (int)(intptr_t)ctx;
    ssize_t w = pwrite(fd, buf, (size_t)count, (off_t)offset);
    if (w < 0) return -errno;
    return (int64_t)w;
}

static int posix_fd_sync(void *ctx) {
    int fd = (int)(intptr_t)ctx;
    if (fsync(fd) != 0) {
        int err = errno;
        /* Some raw devices return EINVAL/ENOTSUP on fsync; treat as flushed */
        if (err == EINVAL || err == ENOTSUP || err == EROFS) {
            return 0;
        }
        return err;
    }
    return 0;
}

NTFSVolumeHandle *ntfs_bridge_open_fd(
    int fd,
    bool read_only,
    int *out_errno
) {
    if (fd < 0) {
        if (out_errno) *out_errno = EBADF;
        return NULL;
    }
    pthread_once(&g_ntfs_init_once, ntfs_bridge_global_init);

    struct stat st;
    if (fstat(fd, &st) != 0) {
        if (out_errno) *out_errno = errno ? errno : EIO;
        return NULL;
    }

    uint64_t block_size = 512;
    uint64_t block_count = 0;

    if (S_ISBLK(st.st_mode) || S_ISCHR(st.st_mode)) {
        uint32_t bs32 = 0;
        uint64_t bc64 = 0;
        if (ioctl(fd, DKIOCGETBLOCKSIZE, &bs32) == 0 && bs32 > 0) {
            block_size = bs32;
        }
        if (ioctl(fd, DKIOCGETBLOCKCOUNT, &bc64) == 0 && bc64 > 0) {
            block_count = bc64;
        }
    } else if (S_ISREG(st.st_mode)) {
        block_size = 512;
        block_count = (uint64_t)st.st_size / block_size;
    }

    if (block_count == 0) {
        if (out_errno) *out_errno = EINVAL;
        return NULL;
    }

    NTFSIOCallbacks io = {
        .context = (void *)(intptr_t)fd,
        .block_size = block_size,
        .block_count = block_count,
        .is_writable = !read_only,
        .pread = posix_fd_pread,
        .pwrite = read_only ? NULL : posix_fd_pwrite,
        .sync = posix_fd_sync,
    };

    NTFSVolumeHandle *handle = ntfs_bridge_mount(&io, read_only, out_errno);
    if (!handle) {
        return NULL;
    }
    handle->owned_fd = fd;
    return handle;
}

NTFSVolumeHandle *ntfs_bridge_open_path(
    const char *path,
    bool read_only,
    int *out_errno
) {
    if (!path || path[0] == '\0') {
        if (out_errno) *out_errno = EINVAL;
        return NULL;
    }

    int open_flags = read_only ? O_RDONLY : O_RDWR;
    int fd = open(path, open_flags);
    bool effective_ro = read_only;
    if (fd < 0 && !read_only && (errno == EACCES || errno == EROFS)) {
        fd = open(path, O_RDONLY);
        effective_ro = true;
    }
    if (fd < 0) {
        if (out_errno) *out_errno = errno ? errno : EIO;
        return NULL;
    }

    NTFSVolumeHandle *handle = ntfs_bridge_open_fd(fd, effective_ro, out_errno);
    if (!handle) {
        close(fd);
        return NULL;
    }
    return handle;
}

int ntfs_bridge_create_fd_socket(const char *sock_path) {
    if (!sock_path) return -1;
    unlink(sock_path);

    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0) return -1;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    if (bind(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sock, 1) != 0) {
        close(sock);
        unlink(sock_path);
        return -1;
    }
    chmod(sock_path, 0666);
    return sock;
}

int ntfs_bridge_accept_fd(int listen_sock, int timeout_ms) {
    if (listen_sock < 0) return -1;
    struct pollfd pfd = { .fd = listen_sock, .events = POLLIN };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr <= 0) return -1;

    int client = accept(listen_sock, NULL, NULL);
    if (client < 0) return -1;

    char dummy = 0;
    struct iovec iov = { .iov_base = &dummy, .iov_len = 1 };
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } cmsg_buf;
    memset(&cmsg_buf, 0, sizeof(cmsg_buf));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cmsg_buf.buf;
    msg.msg_controllen = sizeof(cmsg_buf.buf);

    int received_fd = -1;
    if (recvmsg(client, &msg, 0) > 0) {
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        if (cmsg && cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
            memcpy(&received_fd, CMSG_DATA(cmsg), sizeof(int));
        }
    }
    close(client);
    return received_fd;
}

/* =========================================================================
 * Write & File Transfer Operations
 * ========================================================================= */

static int bridge_create_entry(
    NTFSVolumeHandle *handle,
    uint64_t parent_mft,
    const char *name_utf8,
    mode_t mode_type,
    NTFSItemInfo *out_info
) {
    if (!handle || !name_utf8 || name_utf8[0] == '\0') {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    if (handle->is_read_only) {
        pthread_mutex_unlock(&handle->lock);
        return EROFS;
    }

    ntfs_inode *dir_ni = ntfs_inode_open(handle->vol, (MFT_REF)parent_mft);
    if (!dir_ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfschar *uname = NULL;
    int ulen = ntfs_mbstoucs(name_utf8, &uname);
    if (ulen <= 0 || ulen > 255 || !uname) {
        int err = errno ? errno : EINVAL;
        free(uname);
        ntfs_inode_close(dir_ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfs_inode *ni = ntfs_create(dir_ni, 0, uname, (u8)ulen, mode_type);
    int err = 0;
    if (!ni) {
        err = errno ? errno : EIO;
    } else {
        if (out_info) {
            fill_item_info_from_inode(ni, handle->is_read_only, out_info);
        }
        ntfs_inode_close(ni);
    }

    free(uname);
    ntfs_inode_close(dir_ni);
    pthread_mutex_unlock(&handle->lock);
    return err;
}

int ntfs_bridge_create_dir(
    NTFSVolumeHandle *handle,
    uint64_t parent_mft,
    const char *name_utf8,
    NTFSItemInfo *out_info
) {
    return bridge_create_entry(handle, parent_mft, name_utf8, S_IFDIR, out_info);
}

int ntfs_bridge_create_file(
    NTFSVolumeHandle *handle,
    uint64_t parent_mft,
    const char *name_utf8,
    NTFSItemInfo *out_info
) {
    return bridge_create_entry(handle, parent_mft, name_utf8, S_IFREG, out_info);
}

int ntfs_bridge_write(
    NTFSVolumeHandle *handle,
    uint64_t mft_no,
    int64_t offset,
    const void *buf,
    size_t length,
    size_t *out_bytes_written
) {
    if (!handle || !buf || !out_bytes_written || offset < 0) {
        return EINVAL;
    }
    *out_bytes_written = 0;
    if (length == 0) {
        return 0;
    }

    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    if (handle->is_read_only) {
        pthread_mutex_unlock(&handle->lock);
        return EROFS;
    }

    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)mft_no);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        int err = errno ? errno : EIO;
        ntfs_inode_close(ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    s64 total = 0;
    s64 req = (s64)length;
    while (total < req) {
        s64 w = ntfs_attr_pwrite(na, offset + total, req - total, (const uint8_t *)buf + total);
        if (w < 0) {
            int err = errno ? errno : EIO;
            ntfs_attr_close(na);
            ntfs_inode_close(ni);
            pthread_mutex_unlock(&handle->lock);
            return err;
        }
        if (w == 0) {
            break;
        }
        total += w;
    }

    ntfs_attr_close(na);
    ntfs_inode_close(ni);
    pthread_mutex_unlock(&handle->lock);

    *out_bytes_written = (size_t)total;
    return 0;
}

int ntfs_bridge_truncate(
    NTFSVolumeHandle *handle,
    uint64_t mft_no,
    int64_t new_size
) {
    if (!handle || new_size < 0) {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    if (handle->is_read_only) {
        pthread_mutex_unlock(&handle->lock);
        return EROFS;
    }

    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)mft_no);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        int err = errno ? errno : EIO;
        ntfs_inode_close(ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    int err = 0;
    if (ntfs_attr_truncate(na, (s64)new_size) != 0) {
        err = errno ? errno : EIO;
    }

    ntfs_attr_close(na);
    ntfs_inode_close(ni);
    pthread_mutex_unlock(&handle->lock);
    return err;
}

int ntfs_bridge_delete(
    NTFSVolumeHandle *handle,
    uint64_t parent_mft,
    const char *name_utf8
) {
    if (!handle || !name_utf8 || name_utf8[0] == '\0') {
        return EINVAL;
    }
    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    if (handle->is_read_only) {
        pthread_mutex_unlock(&handle->lock);
        return EROFS;
    }

    ntfs_inode *dir_ni = ntfs_inode_open(handle->vol, (MFT_REF)parent_mft);
    if (!dir_ni) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfschar *uname = NULL;
    int ulen = ntfs_mbstoucs(name_utf8, &uname);
    if (ulen <= 0 || ulen > 255 || !uname) {
        int err = errno ? errno : EINVAL;
        free(uname);
        ntfs_inode_close(dir_ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    u64 mref = ntfs_inode_lookup_by_name(dir_ni, uname, ulen);
    if (mref == (u64)-1) {
        int err = errno ? errno : ENOENT;
        free(uname);
        ntfs_inode_close(dir_ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    uint64_t target_mft = (uint64_t)MREF(mref);
    if (target_mft < FILE_first_user) {
        free(uname);
        ntfs_inode_close(dir_ni);
        pthread_mutex_unlock(&handle->lock);
        return EACCES;
    }

    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)target_mft);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        free(uname);
        ntfs_inode_close(dir_ni);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    /* Note: ntfs_delete ALWAYS closes both ni and dir_ni (even on error) */
    int rc = ntfs_delete(handle->vol, NULL, ni, dir_ni, uname, (u8)ulen);
    int err = (rc == 0) ? 0 : (errno ? errno : EIO);

    free(uname);
    pthread_mutex_unlock(&handle->lock);
    return err;
}

int ntfs_bridge_rename(
    NTFSVolumeHandle *handle,
    uint64_t old_parent_mft,
    const char *old_name_utf8,
    uint64_t new_parent_mft,
    const char *new_name_utf8
) {
    if (!handle || !old_name_utf8 || !new_name_utf8 ||
        old_name_utf8[0] == '\0' || new_name_utf8[0] == '\0') {
        return EINVAL;
    }
    if (old_parent_mft == new_parent_mft && strcmp(old_name_utf8, new_name_utf8) == 0) {
        return 0;
    }

    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        return ENODEV;
    }
    if (handle->is_read_only) {
        pthread_mutex_unlock(&handle->lock);
        return EROFS;
    }

    ntfs_inode *old_dir = ntfs_inode_open(handle->vol, (MFT_REF)old_parent_mft);
    if (!old_dir) {
        int err = errno ? errno : ENOENT;
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfs_inode *new_dir = (old_parent_mft == new_parent_mft)
        ? old_dir
        : ntfs_inode_open(handle->vol, (MFT_REF)new_parent_mft);
    if (!new_dir) {
        int err = errno ? errno : ENOENT;
        ntfs_inode_close(old_dir);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfschar *old_u = NULL;
    ntfschar *new_u = NULL;
    int old_len = ntfs_mbstoucs(old_name_utf8, &old_u);
    int new_len = ntfs_mbstoucs(new_name_utf8, &new_u);
    if (old_len <= 0 || old_len > 255 || new_len <= 0 || new_len > 255 || !old_u || !new_u) {
        free(old_u);
        free(new_u);
        if (new_dir != old_dir) ntfs_inode_close(new_dir);
        ntfs_inode_close(old_dir);
        pthread_mutex_unlock(&handle->lock);
        return EINVAL;
    }

    /* Refuse if destination already exists */
    if (ntfs_inode_lookup_by_name(new_dir, new_u, new_len) != (u64)-1) {
        free(old_u);
        free(new_u);
        if (new_dir != old_dir) ntfs_inode_close(new_dir);
        ntfs_inode_close(old_dir);
        pthread_mutex_unlock(&handle->lock);
        return EEXIST;
    }

    u64 mref = ntfs_inode_lookup_by_name(old_dir, old_u, old_len);
    if (mref == (u64)-1) {
        int err = errno ? errno : ENOENT;
        free(old_u);
        free(new_u);
        if (new_dir != old_dir) ntfs_inode_close(new_dir);
        ntfs_inode_close(old_dir);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    ntfs_inode *ni = ntfs_inode_open(handle->vol, (MFT_REF)MREF(mref));
    if (!ni) {
        int err = errno ? errno : ENOENT;
        free(old_u);
        free(new_u);
        if (new_dir != old_dir) ntfs_inode_close(new_dir);
        ntfs_inode_close(old_dir);
        pthread_mutex_unlock(&handle->lock);
        return err;
    }

    int err = 0;
    bool old_dir_closed = false;
    if (ntfs_link(ni, new_dir, new_u, (u8)new_len) != 0) {
        err = errno ? errno : EIO;
        ntfs_inode_close(ni);
    } else {
        /* ntfs_delete ALWAYS closes both ni and old_dir */
        old_dir_closed = true;
        if (ntfs_delete(handle->vol, NULL, ni, old_dir, old_u, (u8)old_len) != 0) {
            err = errno ? errno : EIO;
        }
    }

    free(old_u);
    free(new_u);
    if (new_dir != old_dir) ntfs_inode_close(new_dir);
    if (!old_dir_closed) ntfs_inode_close(old_dir);
    pthread_mutex_unlock(&handle->lock);
    return err;
}

int ntfs_bridge_import_file(
    NTFSVolumeHandle *handle,
    uint64_t parent_mft,
    const char *name_utf8,
    const char *host_src_path,
    NTFSItemInfo *out_info
) {
    if (!handle || !name_utf8 || !host_src_path) {
        return EINVAL;
    }
    int src_fd = open(host_src_path, O_RDONLY);
    if (src_fd < 0) {
        return errno ? errno : EIO;
    }

    pthread_mutex_lock(&handle->lock);
    if (!handle->vol) {
        pthread_mutex_unlock(&handle->lock);
        close(src_fd);
        return ENODEV;
    }
    if (handle->is_read_only) {
        pthread_mutex_unlock(&handle->lock);
        close(src_fd);
        return EROFS;
    }

    /* Reuse existing file (and truncate) or create a new one */
    NTFSItemInfo info;
    int err = ntfs_bridge_lookup(handle, parent_mft, name_utf8, &info, NULL, 0);
    if (err == 0) {
        if (info.item_type != NTFS_ITEM_FILE) {
            pthread_mutex_unlock(&handle->lock);
            close(src_fd);
            return EISDIR;
        }
        err = ntfs_bridge_truncate(handle, info.mft_no, 0);
        if (err != 0) {
            pthread_mutex_unlock(&handle->lock);
            close(src_fd);
            return err;
        }
    } else if (err == ENOENT) {
        err = ntfs_bridge_create_file(handle, parent_mft, name_utf8, &info);
        if (err != 0) {
            pthread_mutex_unlock(&handle->lock);
            close(src_fd);
            return err;
        }
    } else {
        pthread_mutex_unlock(&handle->lock);
        close(src_fd);
        return err;
    }

    const size_t chunk_size = 256 * 1024;
    uint8_t *buf = malloc(chunk_size);
    if (!buf) {
        pthread_mutex_unlock(&handle->lock);
        close(src_fd);
        return ENOMEM;
    }

    int64_t offset = 0;
    while (true) {
        ssize_t r = read(src_fd, buf, chunk_size);
        if (r < 0) {
            err = errno ? errno : EIO;
            break;
        }
        if (r == 0) {
            err = 0;
            break;
        }
        size_t written = 0;
        err = ntfs_bridge_write(handle, info.mft_no, offset, buf, (size_t)r, &written);
        if (err != 0) {
            break;
        }
        offset += (int64_t)written;
    }

    free(buf);
    close(src_fd);

    if (err == 0 && out_info) {
        ntfs_bridge_get_info(handle, info.mft_no, out_info);
    }
    pthread_mutex_unlock(&handle->lock);
    return err;
}

int ntfs_bridge_export_file(
    NTFSVolumeHandle *handle,
    uint64_t mft_no,
    const char *host_dst_path
) {
    if (!handle || !host_dst_path) {
        return EINVAL;
    }
    int dst_fd = open(host_dst_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (dst_fd < 0) {
        return errno ? errno : EIO;
    }

    const size_t chunk_size = 256 * 1024;
    uint8_t *buf = malloc(chunk_size);
    if (!buf) {
        close(dst_fd);
        return ENOMEM;
    }

    int err = 0;
    int64_t offset = 0;
    while (true) {
        size_t nread = 0;
        err = ntfs_bridge_read(handle, mft_no, offset, buf, chunk_size, &nread);
        if (err != 0 || nread == 0) {
            break;
        }
        size_t total_w = 0;
        while (total_w < nread) {
            ssize_t w = write(dst_fd, buf + total_w, nread - total_w);
            if (w < 0) {
                err = errno ? errno : EIO;
                break;
            }
            total_w += (size_t)w;
        }
        if (err != 0) {
            break;
        }
        offset += (int64_t)nread;
    }

    free(buf);
    close(dst_fd);
    return err;
}
