#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${TMPDIR:-/tmp}/ntfsdrive_bridge_test"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

CFLAGS=(
  -O2 -arch arm64 -mmacosx-version-min=15.4
  -DHAVE_CONFIG_H
  -I"$ROOT_DIR/Sources/LibNTFSConfig"
  -I"$ROOT_DIR/Sources/NTFSBridge/include"
  -I"$ROOT_DIR/Vendor/ntfs-3g/include/ntfs-3g"
  -I"$ROOT_DIR/Vendor/ntfs-3g/ntfsprogs"
  -Wno-deprecated-declarations
  -Wno-unused-parameter
  -Wno-address-of-packed-member
  -Wno-gnu-variable-sized-type-not-at-end
  -Wno-cpp
)

SRCS=(acls attrib attrlist bitmap bootsect cache collate compat compress debug device dir ea efs index inode ioctl lcnalloc logfile logging mft misc mst object_id realpath reparse runlist security unistr volume xattrs unix_io)
OBJS=()
for s in "${SRCS[@]}"; do
  clang -c "${CFLAGS[@]}" -DNTFS_ENABLE_DEFAULT_IO_OPS \
    "$ROOT_DIR/Vendor/ntfs-3g/libntfs-3g/${s}.c" \
    -o "$BUILD_DIR/${s}.o"
  OBJS+=("$BUILD_DIR/${s}.o")
done

# Build mkntfs helper from vendored ntfsprogs
clang "${CFLAGS[@]}" -DNTFS_ENABLE_DEFAULT_IO_OPS \
  "$ROOT_DIR/Vendor/ntfs-3g/ntfsprogs/mkntfs.c" \
  "$ROOT_DIR/Vendor/ntfs-3g/ntfsprogs/attrdef.c" \
  "$ROOT_DIR/Vendor/ntfs-3g/ntfsprogs/boot.c" \
  "$ROOT_DIR/Vendor/ntfs-3g/ntfsprogs/sd.c" \
  "$ROOT_DIR/Vendor/ntfs-3g/ntfsprogs/utils.c" \
  "${OBJS[@]}" \
  -framework CoreFoundation \
  -o "$BUILD_DIR/mkntfs"

# Build test_ntfs_bridge
clang "${CFLAGS[@]}" -DNTFS_ENABLE_DEFAULT_IO_OPS \
  "$ROOT_DIR/Sources/NTFSBridge/NTFSBridge.c" \
  "$ROOT_DIR/Tests/NTFSBridgeTests/test_ntfs_bridge.c" \
  "${OBJS[@]}" \
  -framework CoreFoundation \
  -o "$BUILD_DIR/test_ntfs_bridge"

# Create a 16MB raw NTFS image
IMG="$BUILD_DIR/test_ntfs.img"
dd if=/dev/zero of="$IMG" bs=1m count=16 status=none
"$BUILD_DIR/mkntfs" -F -Q -L "NTFS_TEST" "$IMG" >/dev/null

# Run bridge verification tests
"$BUILD_DIR/test_ntfs_bridge" "$IMG"
