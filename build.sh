#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
FEDORA_RELEASE="${FEDORA_RELEASE:-45}"
ESP_SIZE="${ESP_SIZE:-300M}"
ROOT_SIZE="${ROOT_SIZE:-8G}"
IMAGE_NAME="${IMAGE_NAME:-fedora-aarch64-4kn.img}"
SECTOR_SIZE=4096

if [[ ! -f /.dockerenv && ! -f /run/.containerenv && "${IN_IMAGE_BUILDER:-0}" != 1 ]]; then
    command -v docker >/dev/null 2>&1 || {
        echo "docker is required on the host" >&2
        exit 1
    }

    cd "$PROJECT_DIR"
    docker buildx build \
        --progress=plain \
        --platform linux/arm64 \
        --load \
        -t fedora-image-builder:45 .

    exec docker run --rm -t \
        --platform linux/arm64 \
        --cap-add SYS_ADMIN \
        --security-opt apparmor=unconfined \
        -e IN_IMAGE_BUILDER=1 \
        -v "$PROJECT_DIR:/work" \
        -w /work \
        fedora-image-builder:45
fi

cd "$PROJECT_DIR"

if [[ "$(uname -m)" != aarch64 ]]; then
    echo "Builder container must be ARM64; got $(uname -m)" >&2
    exit 1
fi

for cmd in dnf5 mount umount mountpoint mkfs.btrfs mkfs.vfat mcopy mmd \
           sfdisk uuidgen numfmt grub2-mkstandalone cpio gzip curl jq tar \
           sha256sum blkid depmod systemctl git make clang ld.lld llvm-ar \
           llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip \
           bc bison flex pahole openssl; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "Missing build dependency: $cmd" >&2
        exit 1
    }
done

ROOTFS="$PROJECT_DIR/rootfs"
ESP="$PROJECT_DIR/esp"
OUT="$PROJECT_DIR/out"
BUILD="$PROJECT_DIR/.build"
INITRD_PKGS="$BUILD/initramfs-packages"
INITRD_ROOT="$BUILD/initramfs"
ROOT_IMAGE="$OUT/rootfs.btrfs"
KERNEL_RELEASE_DIR="$BUILD/kernel-release"
KERNEL_ARCHIVE="$BUILD/kernel-release.tar.gz"
KERNEL_SOURCE="$BUILD/kernel-source"
KERNEL_MAKE_ARGS=(
    ARCH=arm64
    LLVM=1
    LOCALVERSION=
)
KERNEL_OUTPUT="$BUILD/kernel-output"
KERNEL_REPO="https://github.com/tannerbruhn/exynos-9820-mainline-linux.git"
KERNEL_BRANCH="${KERNEL_BRANCH:-main}"
EXPECTED_KREL="7.2.0-rc2"
DNF_CACHE="$PROJECT_DIR/.cache/dnf"
DNF_LOG_DIR="$PROJECT_DIR/logs/dnf"
ESP_IMAGE="$OUT/esp.fat"
DISK_IMAGE="$OUT/$IMAGE_NAME"

mkdir -p \
    "$OUT" "$BUILD" "$DNF_CACHE" "$DNF_LOG_DIR" \
    "$DNF_CACHE/system" "$DNF_CACHE/packages"
rm -f "$ROOT_IMAGE" "$ESP_IMAGE" "$DISK_IMAGE" "$OUT/u-boot.img"
mkdir -p "$ROOTFS" "$ESP/EFI/BOOT" "$INITRD_PKGS" "$INITRD_ROOT"

DNF_COMMON_ARGS=(
    --use-host-config
    --releasever="$FEDORA_RELEASE"
    --setopt=install_weak_deps=False
    --setopt=keepcache=True
    --setopt=max_downloads_per_mirror=10
    --setopt=fastestmirror=True
    --setopt=system_cachedir="$DNF_CACHE/system"
    --setopt=destdir="$DNF_CACHE/packages"
    --setopt=logdir="$DNF_LOG_DIR"
    --setopt=build_cache=True
)

read_packages() {
    awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$1"
}

mapfile -t ROOT_PACKAGES < <(read_packages "$PROJECT_DIR/packages.txt")
mapfile -t INITRD_PACKAGES < <(read_packages "$PROJECT_DIR/initramfs/packages.txt")

if ((${#ROOT_PACKAGES[@]} == 0)); then
    echo "packages.txt is empty" >&2
    exit 1
fi
if ((${#INITRD_PACKAGES[@]} == 0)); then
    echo "initramfs/packages.txt is empty" >&2
    exit 1
fi

for pkg in "${ROOT_PACKAGES[@]}"; do
    case "$pkg" in
        kernel|kernel-core|kernel-modules|kernel-modules-core|kernel-modules-extra)
            echo "Fedora kernel package '$pkg' must not be installed." >&2
            exit 1
            ;;
    esac
done

cleanup_mounts() {
    set +e
    for target in run dev sys proc; do
        if mountpoint -q "$ROOTFS/$target"; then
            umount -R "$ROOTFS/$target"
        fi
    done
    set -e
}

trap cleanup_mounts EXIT

echo "==> Preparing Fedora $FEDORA_RELEASE ARM64 rootfs"
mkdir -p "$ROOTFS"/{proc,sys,dev,run}

mount -t proc proc "$ROOTFS/proc"
mount --rbind /sys "$ROOTFS/sys"
mount --make-rslave "$ROOTFS/sys"
mount --rbind /dev "$ROOTFS/dev"
mount --make-rslave "$ROOTFS/dev"
mount --rbind /run "$ROOTFS/run"
mount --make-rslave "$ROOTFS/run"

mkdir -p "$ROOTFS/etc"
touch "$ROOTFS/etc"/{passwd,group,shadow,gshadow}

echo "==> Installing ${#ROOT_PACKAGES[@]} rootfs packages with DNF5"
dnf5 -y "${DNF_COMMON_ARGS[@]}" \
    --installroot="$ROOTFS" \
    install "${ROOT_PACKAGES[@]}"

for file in passwd group shadow gshadow; do
    if [[ -f "$ROOTFS/etc/$file.rpmnew" ]]; then
        mv -f "$ROOTFS/etc/$file.rpmnew" "$ROOTFS/etc/$file"
    fi
done

cleanup_mounts
trap - EXIT

if [[ -d "$PROJECT_DIR/rootfs-overlay" ]]; then
    cp -a "$PROJECT_DIR/rootfs-overlay/." "$ROOTFS/"
fi

echo "==> Creating default user"

if ! chroot "$ROOTFS" id user &>/dev/null; then
    chroot "$ROOTFS" /usr/sbin/groupadd wheel 2>/dev/null || true

    chroot "$ROOTFS" /usr/sbin/useradd \
        --no-create-home \
        --user-group \
        --groups wheel \
        --shell /bin/bash \
        user

    USER_UID="$(chroot "$ROOTFS" /usr/bin/id -u user)"
    USER_GID="$(chroot "$ROOTFS" /usr/bin/id -g user)"

    install -d -m 0750 -o "$USER_UID" -g "$USER_GID" "$ROOTFS/home/user"
    cp -a "$ROOTFS/etc/skel/." "$ROOTFS/home/user/"
    chown -R "$USER_UID:$USER_GID" "$ROOTFS/home/user"

    PASSWORD_HASH="$(openssl passwd -6 '123456')"
    sed -i "s|^user:[^:]*:|user:${PASSWORD_HASH}:|" "$ROOTFS/etc/shadow"
fi

ROOT_FS_UUID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
ROOT_PARTUUID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
ESP_PARTUUID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
DISK_GUID="$(uuidgen | tr '[:upper:]' '[:lower:]')"

ESP_BYTES="$(numfmt --from=iec "$ESP_SIZE")"
ROOT_BYTES="$(numfmt --from=iec "$ROOT_SIZE")"

if (( ESP_BYTES % SECTOR_SIZE != 0 || ROOT_BYTES % SECTOR_SIZE != 0 )); then
    echo "ESP_SIZE and ROOT_SIZE must be multiples of 4096 bytes" >&2
    exit 1
fi

ESP_SECTORS=$((ESP_BYTES / SECTOR_SIZE))
ROOT_SECTORS=$((ROOT_BYTES / SECTOR_SIZE))
ESP_START=256
ROOT_START=$((ESP_START + ESP_SECTORS))
DISK_SECTORS=$((ROOT_START + ROOT_SECTORS + 8))
DISK_BYTES=$((DISK_SECTORS * SECTOR_SIZE))

truncate -s "$ESP_BYTES" "$ESP_IMAGE"
mkfs.vfat -F 32 -S 4096 -n EFI "$ESP_IMAGE"

BOOT_FS_UUID="$(blkid -p -s UUID -o value "$ESP_IMAGE")"

if [[ -z "$BOOT_FS_UUID" ]]; then
    echo "Could not determine ESP filesystem UUID" >&2
    exit 1
fi

mkdir -p "$ROOTFS/boot/efi" "$ROOTFS/etc"

echo "==> Fetching the Galaxy S10 release assets (U-Boot and Wi-Fi config)"

RELEASE_JSON="$BUILD/github-release.json"

if ! curl -fsSL --retry 3 \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    -H 'User-Agent: fedora-beyond1lte-image-builder' \
    "https://api.github.com/repos/tannerbruhn/exynos-9820-mainline-linux/releases/latest" \
    -o "$RELEASE_JSON.tmp"; then

    rm -f "$RELEASE_JSON.tmp"

    if [[ -f "$RELEASE_JSON" && -f "$KERNEL_ARCHIVE" ]]; then
        echo "==> GitHub unavailable; using cached release metadata"
    else
        echo "GitHub unavailable and no cached release is available" >&2
        exit 1
    fi
else
    mv "$RELEASE_JSON.tmp" "$RELEASE_JSON"
fi


RELEASE_JSON="$BUILD/github-release.json"

if curl -fsSL --retry 3 \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    -H 'User-Agent: fedora-beyond1lte-image-builder' \
    "https://api.github.com/repos/tannerbruhn/exynos-9820-mainline-linux/releases/latest" \
    -o "$RELEASE_JSON.tmp"; then

    mv "$RELEASE_JSON.tmp" "$RELEASE_JSON"
elif [[ -f "$RELEASE_JSON" ]]; then
    rm -f "$RELEASE_JSON.tmp"
    echo "==> GitHub unavailable; using cached release metadata"
else
    rm -f "$RELEASE_JSON.tmp"
    echo "GitHub unavailable and no cached release metadata is available" >&2
    exit 1
fi

ASSET_NAME="$(
    jq -er \
        '[.assets[] | select(.name | test("^s10-mainline-.*\\.tar\\.gz$"))][0].name // empty' \
        "$RELEASE_JSON"
)"

ASSET_URL="$(
    jq -er --arg name "$ASSET_NAME" \
        '.assets[] | select(.name == $name) | .browser_download_url' \
        "$RELEASE_JSON"
)"

ASSET_DIGEST="$(
    jq -er --arg name "$ASSET_NAME" \
        '.assets[] | select(.name == $name) | .digest // empty' \
        "$RELEASE_JSON"
)"

if [[ "$ASSET_DIGEST" != sha256:* ]]; then
    echo "GitHub did not provide a SHA256 digest for $ASSET_NAME" >&2
    exit 1
fi

if [[ ! -f "$KERNEL_ARCHIVE" ]] ||
   ! printf '%s  %s\n' "${ASSET_DIGEST#sha256:}" "$KERNEL_ARCHIVE" |
       sha256sum -c --status; then

    echo "==> Downloading $ASSET_NAME"

    curl -fL --retry 3 "$ASSET_URL" -o "$KERNEL_ARCHIVE.tmp"

    printf '%s  %s\n' "${ASSET_DIGEST#sha256:}" "$KERNEL_ARCHIVE.tmp" |
        sha256sum -c -

    mv "$KERNEL_ARCHIVE.tmp" "$KERNEL_ARCHIVE"
fi

printf '%s  %s\n' "${ASSET_DIGEST#sha256:}" "$KERNEL_ARCHIVE" |
    sha256sum -c -

KERNEL_TOP="$(
    tar -tzf "$KERNEL_ARCHIVE" |
        sed -n '1{s#^\./##;s#/.*##;p;}'
)"
if [[ -z "$KERNEL_TOP" ]]; then
    echo "Could not determine kernel archive directory" >&2
    exit 1
fi

KERNEL_RELEASE_SRC="$KERNEL_RELEASE_DIR/$KERNEL_TOP"

if [[ ! -f "$KERNEL_RELEASE_SRC/.extracted" ]]; then
    mkdir -p "$KERNEL_RELEASE_DIR"
    tar -xzf "$KERNEL_ARCHIVE" -C "$KERNEL_RELEASE_DIR"
    touch "$KERNEL_RELEASE_SRC/.extracted"
fi

for file in uboot-wifi-boot.img SHA256SUMS s10-install.sh s10-wifi.config; do
    if [[ ! -f "$KERNEL_RELEASE_SRC/$file" ]]; then
        echo "Kernel release is missing $file" >&2
        exit 1
    fi
done

(
    cd "$KERNEL_RELEASE_SRC"
    sha256sum -c SHA256SUMS
)

RELEASE_KREL="$(
    sed -n 's/^KREL=//p' "$KERNEL_RELEASE_SRC/s10-install.sh" |
        head -n 1 |
        tr -d '"'
)"
if [[ "$RELEASE_KREL" != "$EXPECTED_KREL" ]]; then
    echo "Release expects kernel $RELEASE_KREL; this builder is pinned to $EXPECTED_KREL." >&2
    exit 1
fi

install -m 0644 "$KERNEL_RELEASE_SRC/s10-wifi.config" \
    "$ROOTFS/boot/s10-wifi.config"
install -m 0644 "$KERNEL_RELEASE_SRC/uboot-wifi-boot.img" "$OUT/u-boot.img"

echo "==> Fetching kernel source from $KERNEL_REPO ($KERNEL_BRANCH)"
if [[ ! -d "$KERNEL_SOURCE/.git" ]]; then
    git clone --depth=1 --single-branch --branch "$KERNEL_BRANCH" \
        "$KERNEL_REPO" "$KERNEL_SOURCE"
fi

PATCH="$PROJECT_DIR/patches/kernel/0001-tools-add-u128-types.patch"

if git -C "$KERNEL_SOURCE" apply --reverse --check "$PATCH" 2>/dev/null; then
    echo "==> Kernel patch already applied"
elif git -C "$KERNEL_SOURCE" apply --check "$PATCH"; then
    echo "==> Applying kernel patches"
    git -C "$KERNEL_SOURCE" apply "$PATCH"
else
    echo "Cannot apply kernel patch: $PATCH" >&2
    exit 1
fi

if [[ ! -f "$PROJECT_DIR/config" ]]; then
    echo "Missing the bundled kernel config: $PROJECT_DIR/config" >&2
    exit 1
fi

mkdir -p "$KERNEL_OUTPUT"
CONFIG_STAMP="$KERNEL_OUTPUT/.config-inputs"

CONFIG_HASH="$(
    {
        cat "$PROJECT_DIR/config"
        cat "$KERNEL_RELEASE_SRC/s10-wifi.config"
        [[ -f "$KERNEL_SOURCE/.config" ]] && cat "$KERNEL_SOURCE/.config"
        git -C "$KERNEL_SOURCE" rev-parse HEAD
        sha256sum "$PATCH"
        printf '%s\n' \
            'XFS_FS=y' \
            'HFSPLUS_FS=y' \
            'BTRFS_FS=y' \
            'BLK_DEV_DM=y' \
            'LOCALVERSION=' \
            'LOCALVERSION_AUTO=n'
    } | sha256sum | cut -d' ' -f1
)"

if [[ ! -f "$KERNEL_OUTPUT/.config" ]] ||
   [[ ! -f "$CONFIG_STAMP" ]] ||
   [[ "$(cat "$CONFIG_STAMP")" != "$CONFIG_HASH" ]]; then
    echo "==> Resolving kernel configuration"

    cp "$PROJECT_DIR/config" "$KERNEL_OUTPUT/.config"

    KCONFIG_CONFIG="$KERNEL_OUTPUT/.config" \
        "$KERNEL_SOURCE/scripts/kconfig/merge_config.sh" -m \
        "$KERNEL_OUTPUT/.config" "$KERNEL_RELEASE_SRC/s10-wifi.config"

    "$KERNEL_SOURCE/scripts/config" --file "$KERNEL_OUTPUT/.config" \
        --enable XFS_FS \
        --enable HFSPLUS_FS \
        --enable BTRFS_FS \
        --enable BLK_DEV_DM \
        --enable OVERLAY_FS \
        --enable BLK_CGROUP \
        --enable CGROUP_BPF \
        --enable BRIDGE \
        --enable NF_TABLES \
        --enable NF_TABLES_IPV4 \
        --enable NF_TABLES_IPV6 \
        --enable NFT_CT \
        --enable NFT_NAT \
        --enable NFT_MASQ \
        --enable NETFILTER_XT_MATCH_ADDRTYPE \
        --enable NETFILTER_XT_TARGET_MASQUERADE \
        --enable BINFMT_MISC \
        --enable FHANDLE \
        --enable FANOTIFY \
        --enable AUTOFS_FS \
        --set-str LOCALVERSION "" \
        --disable LOCALVERSION_AUTO

    make -s -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
        "${KERNEL_MAKE_ARGS[@]}" olddefconfig

    printf '%s\n' "$CONFIG_HASH" > "$CONFIG_STAMP"
else
    echo "==> Kernel configuration inputs unchanged, reusing config"
fi

KREL="$(make -s -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
    "${KERNEL_MAKE_ARGS[@]}" kernelrelease)"
if [[ "$KREL" != "$EXPECTED_KREL" ]]; then
    echo "Kernel source produced release '$KREL'; expected '$EXPECTED_KREL'." >&2
    exit 1
fi

KERNEL_CONFIG="$KERNEL_OUTPUT/.config"
require_builtin() {
    local option="$1"

    if ! grep -qx "CONFIG_${option}=y" "$KERNEL_CONFIG"; then
        echo "Kernel config must have CONFIG_${option}=y" >&2
        echo "It needs to be built in, not provided as an external module." >&2
        exit 1
    fi
}

for option in \
    MODULES \
    BLK_DEV_INITRD \
    EFI \
    EFI_STUB \
    OF \
    SCSI \
    BLK_DEV_SD \
    SCSI_UFSHCD \
    SCSI_UFSHCD_PLATFORM \
    SCSI_UFS_EXYNOS \
    XFS_FS \
    HFSPLUS_FS \
    BTRFS_FS \
    BLK_DEV_DM \
    FAT_FS \
    VFAT_FS \
    DEVTMPFS \
    EFI_PARTITION; do
    require_builtin "$option"
done

echo "==> Building Linux $KREL with LLVM"
JOBS="${JOBS:-$(nproc)}"
make -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
    "${KERNEL_MAKE_ARGS[@]}" -j"$JOBS" Image modules dtbs

make -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
    "${KERNEL_MAKE_ARGS[@]}" \
    INSTALL_MOD_PATH="$ROOTFS" modules_install

make -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
    "${KERNEL_MAKE_ARGS[@]}" \
    INSTALL_DTBS_PATH="$ROOTFS/boot/dtbs" \
    dtbs_install

echo "==> Installing custom kernel $KREL"
install -m 0644 "$KERNEL_OUTPUT/arch/arm64/boot/Image" \
    "$ROOTFS/boot/vmlinuz"

if [[ ! -d "$ROOTFS/lib/modules/$KREL" ]]; then
    echo "Expected modules directory /lib/modules/$KREL was not installed" >&2
    exit 1
fi

depmod -b "$ROOTFS" "$KREL"
install -m 0644 "$KERNEL_CONFIG" "$ROOTFS/boot/config-$KREL"
install -m 0644 "$KERNEL_OUTPUT/System.map" "$ROOTFS/boot/System.map-$KREL"

echo "==> Preparing custom initramfs packages"

mkdir -p "$INITRD_PKGS"/{etc,var/lib/rpm,var/cache/dnf}
touch "$INITRD_PKGS/etc"/{passwd,group,shadow,gshadow}

echo "==> Installing ${#INITRD_PACKAGES[@]} initramfs packages with DNF5"
dnf5 -y "${DNF_COMMON_ARGS[@]}" \
    --installroot="$INITRD_PKGS" \
    install "${INITRD_PACKAGES[@]}"

cp -a "$INITRD_PKGS/." "$INITRD_ROOT/"

if [[ ! -x "$INITRD_ROOT/usr/bin/busybox.musl.static" ]]; then
    echo "Expected static BusyBox at /usr/bin/busybox.musl.static." >&2
    echo "The Fedora busybox package should provide it; check initramfs/packages.txt." >&2
    exit 1
fi

mkdir -p "$INITRD_ROOT/usr/bin/bb" "$INITRD_ROOT"/{dev,proc,sys,run,sysroot,init.d}
ln -sf ../busybox.musl.static "$INITRD_ROOT/usr/bin/bb/busybox"
"$INITRD_ROOT/usr/bin/bb/busybox" --install -s "$INITRD_ROOT/usr/bin/bb"

if [[ ! -f "$PROJECT_DIR/initramfs/init" ]]; then
    echo "Missing initramfs/init" >&2
    exit 1
fi
install -m 0755 "$PROJECT_DIR/initramfs/init" "$INITRD_ROOT/init"

mknod -m 0600 "$INITRD_ROOT/dev/console" c 5 1 2>/dev/null || true
mknod -m 0666 "$INITRD_ROOT/dev/null" c 1 3 2>/dev/null || true
mknod -m 0666 "$INITRD_ROOT/dev/tty" c 5 0 2>/dev/null || true

echo "==> Packing custom initramfs"
(
    cd "$INITRD_ROOT"
    find . -print0 | cpio --null -o -H newc --owner=0:0 | gzip -9n
) > "$ROOTFS/boot/initramfs.img"

cat > "$ROOTFS/etc/fstab" <<EOF
UUID=$ROOT_FS_UUID / btrfs defaults,noatime,compress=zstd:1 0 0
UUID=$BOOT_FS_UUID /boot/efi vfat defaults,umask=0077 0 2
EOF

systemctl --root="$ROOTFS" set-default graphical.target

systemctl --root="$ROOTFS" enable \
    NetworkManager.service \
    bluetooth.service \
    plasmalogin.service \
    s10-firmware.service

if [[ ! -e "$ROOTFS/etc/hostname" ]]; then
    printf '%s\n' fedora-arm64 > "$ROOTFS/etc/hostname"
fi
: > "$ROOTFS/etc/machine-id"

touch "$ROOTFS/etc/environment"

grep -qxF 'PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1' "$ROOTFS/etc/environment" ||
    printf '%s\n' 'PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1' >> "$ROOTFS/etc/environment"

echo "==> Preparing GRUB2 ARM64 EFI loader"
GRUB_MODULE_DIR="/usr/lib/grub/arm64-efi"
if [[ ! -d "$GRUB_MODULE_DIR" ]]; then
    echo "GRUB ARM64 module directory not found: $GRUB_MODULE_DIR" >&2
    exit 1
fi

sed \
    -e "s/@BOOT_FS_UUID@/$BOOT_FS_UUID/g" \
    -e "s/@ROOT_FS_UUID@/$ROOT_FS_UUID/g" \
    "$PROJECT_DIR/grub/grub.cfg" > "$ESP/EFI/BOOT/grub.cfg"

grub2-mkstandalone \
    --directory="$GRUB_MODULE_DIR" \
    --format=arm64-efi \
    --output="$ESP/EFI/BOOT/BOOTAA64.EFI" \
    --modules="part_gpt fat btrfs search search_fs_uuid linux normal" \
    "boot/grub/grub.cfg=$ESP/EFI/BOOT/grub.cfg"

if [[ -d "$PROJECT_DIR/esp-overlay" ]]; then
    cp -a "$PROJECT_DIR/esp-overlay/." "$ESP/"
fi

ESP_BYTES="$(numfmt --from=iec "$ESP_SIZE")"
ROOT_BYTES="$(numfmt --from=iec "$ROOT_SIZE")"
if (( ESP_BYTES % SECTOR_SIZE != 0 || ROOT_BYTES % SECTOR_SIZE != 0 )); then
    echo "ESP_SIZE and ROOT_SIZE must be multiples of 4096 bytes" >&2
    exit 1
fi

ESP_SECTORS=$((ESP_BYTES / SECTOR_SIZE))
ROOT_SECTORS=$((ROOT_BYTES / SECTOR_SIZE))
ESP_START=256
ROOT_START=$((ESP_START + ESP_SECTORS))
DISK_SECTORS=$((ROOT_START + ROOT_SECTORS + 8))
DISK_BYTES=$((DISK_SECTORS * SECTOR_SIZE))

echo "==> Creating filesystem images"

mmd -i "$ESP_IMAGE" ::/EFI
mmd -i "$ESP_IMAGE" ::/EFI/BOOT

mcopy -i "$ESP_IMAGE" \
    "$ESP/EFI/BOOT/BOOTAA64.EFI" \
    ::/EFI/BOOT/

mcopy -i "$ESP_IMAGE" \
    "$ESP/EFI/BOOT/grub.cfg" \
    ::/EFI/BOOT/

truncate -s "$ROOT_BYTES" "$ROOT_IMAGE"

mkfs.btrfs -f \
    -s 4096 \
    -L fedora-root \
    -U "$ROOT_FS_UUID" \
    --rootdir "$ROOTFS" \
    "$ROOT_IMAGE"

ROOT_IMAGE_BYTES="$(stat -c '%s' "$ROOT_IMAGE")"

if (( ROOT_IMAGE_BYTES > ROOT_BYTES )); then
    echo "Btrfs image exceeds ROOT_SIZE ($ROOT_SIZE)." >&2
    echo "Increase ROOT_SIZE or reduce the installed rootfs." >&2
    exit 1
fi

echo "==> Creating 4Kn GPT disk image"
truncate -s "$DISK_BYTES" "$DISK_IMAGE"
sfdisk --no-reread --no-tell-kernel --sector-size "$SECTOR_SIZE" "$DISK_IMAGE" <<EOF
label: gpt
label-id: $DISK_GUID
unit: sectors
sector-size: $SECTOR_SIZE

start=$ESP_START, size=$ESP_SECTORS, type=c12a7328-f81f-11d2-ba4b-00a0c93ec93b, uuid=$ESP_PARTUUID, name="EFI System"
start=$ROOT_START, size=$ROOT_SECTORS, type=0fc63daf-8483-4772-8e79-3d69d8477de4, uuid=$ROOT_PARTUUID, name="Fedora root"
EOF

dd if="$ESP_IMAGE" of="$DISK_IMAGE" bs=4M oflag=seek_bytes seek=$((ESP_START * SECTOR_SIZE)) conv=notrunc,sparse status=progress
dd if="$ROOT_IMAGE" of="$DISK_IMAGE" bs=4M oflag=seek_bytes seek=$((ROOT_START * SECTOR_SIZE)) conv=notrunc,sparse status=progress

echo
echo "Build complete:"
echo "  Root filesystem: $ROOTFS/"
echo "  ESP staging:     $ESP/"
echo "  Disk image:      $DISK_IMAGE"
echo
sfdisk --dump --sector-size "$SECTOR_SIZE" "$DISK_IMAGE"
