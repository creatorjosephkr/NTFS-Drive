#include "NTFSBridge.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* Also test populating an image using libntfs-3g directly before read-only bridge verification */
#include "attrib.h"
#include "dir.h"
#include "inode.h"
#include "layout.h"
#include "unistr.h"
#include "volume.h"

typedef struct {
    int fd;
    uint64_t block_size;
    uint64_t block_count;
} FileIOCtx;

/* Strictly enforce sector alignment like FSBlockDeviceResource */
static int64_t strict_aligned_pread(void *ctx, void *buf, int64_t count, int64_t offset) {
    FileIOCtx *f = (FileIOCtx *)ctx;
    if ((uint64_t)offset % f->block_size != 0 || (uint64_t)count % f->block_size != 0) {
        fprintf(stderr, "FAIL: unaligned pread offset=%lld count=%lld bs=%llu\n",
                (long long)offset, (long long)count, (unsigned long long)f->block_size);
        return -EINVAL;
    }
    ssize_t r = pread(f->fd, buf, (size_t)count, (off_t)offset);
    if (r < 0) return -errno;
    return (int64_t)r;
}

static int strict_sync(void *ctx) {
    FileIOCtx *f = (FileIOCtx *)ctx;
    return fsync(f->fd) == 0 ? 0 : errno;
}

static int write_file_into_ntfs(ntfs_volume *vol, ntfs_inode *dir_ni, const char *name, const char *content) {
    ntfschar *uname = NULL;
    int ulen = ntfs_mbstoucs(name, &uname);
    if (ulen < 0 || !uname) return -1;

    ntfs_inode *ni = ntfs_create(dir_ni, 0, uname, (u8)ulen, S_IFREG);
    free(uname);
    if (!ni) return -1;

    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        ntfs_inode_close(ni);
        return -1;
    }
    size_t len = strlen(content);
    s64 w = ntfs_attr_pwrite(na, 0, (s64)len, content);
    ntfs_attr_close(na);
    ntfs_inode_close(ni);
    return (w == (s64)len) ? 0 : -1;
}

static int populate_test_image(const char *image_path) {
    ntfs_set_char_encoding("UTF-8");
    ntfs_volume *vol = ntfs_mount(image_path, 0);
    if (!vol) {
        perror("ntfs_mount (populate)");
        return -1;
    }
    ntfs_inode *root = ntfs_inode_open(vol, FILE_root);
    assert(root != NULL);

    assert(write_file_into_ntfs(vol, root, "hello.txt", "Hello from NTFSDrive FSKit!\n") == 0);
    assert(write_file_into_ntfs(vol, root, "한글테스트.txt", "맥에서 NTFS 읽기 테스트 성공!") == 0);

    ntfschar *dname = NULL;
    int dlen = ntfs_mbstoucs("docs", &dname);
    assert(dlen > 0 && dname != NULL);
    ntfs_inode *docs = ntfs_create(root, 0, dname, (u8)dlen, S_IFDIR);
    free(dname);
    assert(docs != NULL);

    assert(write_file_into_ntfs(vol, docs, "readme.txt", "Nested directory file content 1234567890") == 0);

    ntfs_inode_close(docs);
    ntfs_inode_close(root);
    assert(ntfs_umount(vol, FALSE) == 0);
    return 0;
}

typedef struct {
    char names[16][256];
    uint64_t mfts[16];
    NTFSItemType types[16];
    int64_t last_next_pos;
    int count;
    int max_entries;
} CollectEntries;

static int collect_cb(void *ctx, const char *name_utf8, uint64_t mft_no, NTFSItemType type, int64_t next_pos) {
    CollectEntries *c = (CollectEntries *)ctx;
    if (c->max_entries > 0 && c->count >= c->max_entries) {
        return 1; /* Simulate packer full */
    }
    assert(c->count < 16);
    snprintf(c->names[c->count], sizeof(c->names[c->count]), "%s", name_utf8);
    c->mfts[c->count] = mft_no;
    c->types[c->count] = type;
    c->last_next_pos = next_pos;
    c->count++;
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <ntfs-image-path>\n", argv[0]);
        return 2;
    }
    const char *image_path = argv[1];

    /* 1. Populate the freshly formatted NTFS image with test files & directories */
    assert(populate_test_image(image_path) == 0);

    /* 2. Open image via strict sector-aligned callbacks (simulating FSBlockDeviceResource) */
    int fd = open(image_path, O_RDONLY);
    assert(fd >= 0);
    struct stat st;
    assert(fstat(fd, &st) == 0);

    FileIOCtx fctx = {
        .fd = fd,
        .block_size = 512,
        .block_count = (uint64_t)st.st_size / 512,
    };
    NTFSIOCallbacks io = {
        .context = &fctx,
        .block_size = fctx.block_size,
        .block_count = fctx.block_count,
        .is_writable = false,
        .pread = strict_aligned_pread,
        .pwrite = NULL,
        .sync = strict_sync,
    };

    /* 3. Probe */
    NTFSProbeInfo probe;
    assert(ntfs_bridge_probe(&io, &probe) == 0);
    assert(probe.recognized == true);
    assert(strcmp(probe.volume_name, "NTFS_TEST") == 0);
    assert(probe.is_dirty == false);
    assert(probe.is_hibernated == false);
    printf("[PASS] probe: name='%s' serial=0x%llx\n", probe.volume_name, (unsigned long long)probe.volume_serial);

    /* 4. Mount read-only */
    int err = 0;
    NTFSVolumeHandle *vol = ntfs_bridge_mount(&io, true, &err);
    assert(vol != NULL && err == 0);

    /* 5. StatFS */
    NTFSStatFS sfs;
    assert(ntfs_bridge_statfs(vol, &sfs) == 0);
    assert(sfs.block_size > 0 && sfs.total_blocks > 0 && sfs.free_blocks > 0 && sfs.is_read_only == true);
    printf("[PASS] statfs: bs=%u total=%llu free=%llu\n",
           sfs.block_size, (unsigned long long)sfs.total_blocks, (unsigned long long)sfs.free_blocks);

    /* 6. Readdir (full + paginated 1-by-1 using next_pos cookie) */
    CollectEntries full = {0};
    int64_t pos = 0;
    assert(ntfs_bridge_readdir(vol, NTFS_ROOT_MFT_NO, &pos, collect_cb, &full) == 0);
    assert(full.count == 3);
    printf("[PASS] readdir full: %d entries (%s, %s, %s)\n",
           full.count, full.names[0], full.names[1], full.names[2]);

    /* Paginated readdir: 1 entry at a time */
    int64_t page_pos = 0;
    int total_paged = 0;
    for (int iter = 0; iter < 10; iter++) {
        CollectEntries page = {0};
        page.max_entries = 1;
        assert(ntfs_bridge_readdir(vol, NTFS_ROOT_MFT_NO, &page_pos, collect_cb, &page) == 0);
        if (page.count == 0) break;
        total_paged += page.count;
        page_pos = page.last_next_pos;
    }
    assert(total_paged == 3);
    printf("[PASS] readdir paginated (1-by-1): %d entries\n", total_paged);

    /* 7. Lookup & Read */
    NTFSItemInfo info;
    assert(ntfs_bridge_lookup(vol, NTFS_ROOT_MFT_NO, "$MFT", &info, NULL, 0) == ENOENT);
    assert(ntfs_bridge_lookup(vol, NTFS_ROOT_MFT_NO, "nonexistent", &info, NULL, 0) == ENOENT);

    assert(ntfs_bridge_lookup(vol, NTFS_ROOT_MFT_NO, "hello.txt", &info, NULL, 0) == 0);
    assert(info.item_type == NTFS_ITEM_FILE);
    char buf[256] = {0};
    size_t nread = 0;
    assert(ntfs_bridge_read(vol, info.mft_no, 0, buf, sizeof(buf) - 1, &nread) == 0);
    assert(strcmp(buf, "Hello from NTFSDrive FSKit!\n") == 0);

    /* Partial offset read */
    memset(buf, 0, sizeof(buf));
    assert(ntfs_bridge_read(vol, info.mft_no, 6, buf, 4, &nread) == 0);
    assert(nread == 4 && strcmp(buf, "from") == 0);
    printf("[PASS] lookup & read hello.txt (full + partial offset)\n");

    /* Korean UTF-8 filename lookup & read */
    assert(ntfs_bridge_lookup(vol, NTFS_ROOT_MFT_NO, "한글테스트.txt", &info, NULL, 0) == 0);
    memset(buf, 0, sizeof(buf));
    assert(ntfs_bridge_read(vol, info.mft_no, 0, buf, sizeof(buf) - 1, &nread) == 0);
    assert(strcmp(buf, "맥에서 NTFS 읽기 테스트 성공!") == 0);
    printf("[PASS] UTF-8 Korean filename lookup & read\n");

    /* Nested directory lookup & read */
    NTFSItemInfo docs_info;
    assert(ntfs_bridge_lookup(vol, NTFS_ROOT_MFT_NO, "docs", &docs_info, NULL, 0) == 0);
    assert(docs_info.item_type == NTFS_ITEM_DIRECTORY);
    NTFSItemInfo readme_info;
    assert(ntfs_bridge_lookup(vol, docs_info.mft_no, "readme.txt", &readme_info, NULL, 0) == 0);
    memset(buf, 0, sizeof(buf));
    assert(ntfs_bridge_read(vol, readme_info.mft_no, 0, buf, sizeof(buf) - 1, &nread) == 0);
    assert(strcmp(buf, "Nested directory file content 1234567890") == 0);
    printf("[PASS] nested directory docs/readme.txt lookup & read\n");

    /* 8. Unmount read-only handle */
    assert(ntfs_bridge_unmount(vol) == 0);
    close(fd);

    /* 9. Path-based R/W mount: create dir, import, export, rename, delete, reopen persistence */
    NTFSVolumeHandle *rw = ntfs_bridge_open_path(image_path, false, &err);
    assert(rw != NULL && err == 0);

    NTFSItemInfo new_dir;
    assert(ntfs_bridge_create_dir(rw, NTFS_ROOT_MFT_NO, "새폴더", &new_dir) == 0);
    assert(new_dir.item_type == NTFS_ITEM_DIRECTORY);

    /* Write a host temp file and import it into NTFS */
    const char *src_tmp = "/tmp/ntfs_bridge_import_src.txt";
    const char *dst_tmp = "/tmp/ntfs_bridge_export_dst.txt";
    FILE *fp = fopen(src_tmp, "wb");
    assert(fp != NULL);
    const char *payload = "Mac -> NTFS -> Mac roundtrip payload (한글 포함)!";
    fwrite(payload, 1, strlen(payload), fp);
    fclose(fp);

    NTFSItemInfo imported;
    assert(ntfs_bridge_import_file(rw, new_dir.mft_no, "copied.txt", src_tmp, &imported) == 0);
    assert(imported.size == strlen(payload));

    /* Rename copied.txt -> renamed.txt */
    assert(ntfs_bridge_rename(rw, new_dir.mft_no, "copied.txt", new_dir.mft_no, "renamed.txt") == 0);
    assert(ntfs_bridge_lookup(rw, new_dir.mft_no, "copied.txt", &info, NULL, 0) == ENOENT);
    assert(ntfs_bridge_lookup(rw, new_dir.mft_no, "renamed.txt", &info, NULL, 0) == 0);

    /* Export renamed.txt back to Mac and verify byte-for-byte */
    assert(ntfs_bridge_export_file(rw, info.mft_no, dst_tmp) == 0);
    FILE *fp2 = fopen(dst_tmp, "rb");
    assert(fp2 != NULL);
    char exported_buf[256] = {0};
    size_t er = fread(exported_buf, 1, sizeof(exported_buf) - 1, fp2);
    fclose(fp2);
    assert(er == strlen(payload) && strcmp(exported_buf, payload) == 0);

    /* Delete renamed.txt and 새폴더 */
    assert(ntfs_bridge_delete(rw, new_dir.mft_no, "renamed.txt") == 0);
    assert(ntfs_bridge_delete(rw, NTFS_ROOT_MFT_NO, "새폴더") == 0);
    assert(ntfs_bridge_lookup(rw, NTFS_ROOT_MFT_NO, "새폴더", &info, NULL, 0) == ENOENT);

    assert(ntfs_bridge_sync(rw) == 0);
    assert(ntfs_bridge_unmount(rw) == 0);
    unlink(src_tmp);
    unlink(dst_tmp);

    printf("[PASS] R/W lifecycle: mkdir, import, rename, export, delete\n");
    printf("ALL NTFSBridge TESTS PASSED!\n");
    return 0;
}
