#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
FEDORA_RELEASE="${FEDORA_RELEASE:-45}"
ESP_SIZE="${ESP_SIZE:-300M}"
ROOT_SIZE="${ROOT_SIZE:-8G}"
IMAGE_NAME="${IMAGE_NAME:-fedora-aarch64-4kn.img}"
JOBS="${JOBS:-$(nproc)}"
SECTOR_SIZE=4096

TARGET="${1:-all}"
if (($# > 1)); then
    echo "Usage: $0 [kernel|rootfs|u-boot|all]" >&2
    exit 2
fi

case "$TARGET" in
    kernel|rootfs|u-boot|all) ;;
    *)
        echo "Unknown build target: $TARGET" >&2
        echo "Usage: $0 [kernel|rootfs|u-boot|all]" >&2
        exit 2
        ;;
esac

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
        -e "FEDORA_RELEASE=$FEDORA_RELEASE" \
        -e "ESP_SIZE=$ESP_SIZE" \
        -e "ROOT_SIZE=$ROOT_SIZE" \
        -e "IMAGE_NAME=$IMAGE_NAME" \
        -e "JOBS=$JOBS" \
        -v "$PROJECT_DIR:/work" \
        -w /work \
        fedora-image-builder:45 "$TARGET"
fi

cd "$PROJECT_DIR"

if [[ "$(uname -m)" != aarch64 ]]; then
    echo "Builder container must be ARM64; got $(uname -m)" >&2
    exit 1
fi

OUT="$PROJECT_DIR/out"
BUILD="$PROJECT_DIR/.build"
KERNEL_REPO="https://github.com/tannerbruhn/exynos-9820-mainline-linux.git"
KERNEL_BRANCH="${KERNEL_BRANCH:-main}"
EXPECTED_KREL="7.2.0-rc2"
KERNEL_SOURCE="$BUILD/kernel-source"
KERNEL_OUTPUT="$BUILD/kernel-output"
KERNEL_ARTIFACT="$BUILD/kernel-artifact"
KERNEL_CONFIG="$KERNEL_OUTPUT/.config"
PATCH="$PROJECT_DIR/patches/kernel/0001-tools-add-u128-types.patch"
UBOOT_REPO="https://github.com/tannerbruhn/u-boot.git"
UBOOT_BRANCH="main"
UBOOT_SOURCE="$BUILD/u-boot-source"
UBOOT_OUTPUT="$BUILD/u-boot-output"
UBOOT_PATCH_DIR="$PROJECT_DIR/patches/u-boot"

mkdir -p "$OUT" "$BUILD"

require_commands() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || {
            echo "Missing build dependency: $cmd" >&2
            exit 1
        }
    done
}

clone_or_update() {
    local repo="$1"
    local branch="$2"
    local destination="$3"

    if [[ ! -d "$destination/.git" ]]; then
        git clone --depth=1 --single-branch --branch "$branch" \
            "$repo" "$destination"
    else
        git -C "$destination" fetch --depth=1 origin "$branch"
        git -C "$destination" reset --hard FETCH_HEAD
    fi
}

apply_patch_series() {
    local source="$1"
    local patch_dir="$2"
    local patch
    local -a patches

    shopt -s nullglob
    patches=("$patch_dir"/*.patch)
    shopt -u nullglob

    if ((${#patches[@]} == 0)); then
        echo "No patches found in $patch_dir" >&2
        exit 1
    fi

    for patch in "${patches[@]}"; do
        if git -C "$source" apply --reverse --check "$patch" >/dev/null 2>&1; then
            echo "==> U-Boot patch already applied: $(basename "$patch")"
        elif git -C "$source" apply --check "$patch"; then
            echo "==> Applying U-Boot patch: $(basename "$patch")"
            git -C "$source" apply "$patch"
        else
            echo "Cannot apply U-Boot patch: $patch" >&2
            echo "The U-Boot source may have changed; inspect the patch before continuing." >&2
            exit 1
        fi
    done
}

build_kernel() {
    require_commands git make clang ld.lld llvm-ar llvm-nm llvm-objcopy \
        llvm-objdump llvm-readelf llvm-strip bc bison flex pahole sha256sum \
        tar depmod

    local krel
    local kernel_make_args=(ARCH=arm64 LLVM=1 LOCALVERSION=)

    echo "==> Fetching kernel source from $KERNEL_REPO ($KERNEL_BRANCH)"
    clone_or_update "$KERNEL_REPO" "$KERNEL_BRANCH" "$KERNEL_SOURCE"

    if [[ ! -f "$PATCH" ]]; then
        echo "Missing kernel patch: $PATCH" >&2
        exit 1
    fi

    if git -C "$KERNEL_SOURCE" apply --reverse --check "$PATCH" 2>/dev/null; then
        echo "==> Kernel patch already applied"
    elif git -C "$KERNEL_SOURCE" apply --check "$PATCH"; then
        echo "==> Applying kernel patch"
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
    rm -rf "$KERNEL_ARTIFACT" "$OUT/kernel.tar.gz" "$OUT/Image"

    echo "==> Loading the complete kernel config and running olddefconfig"
    cp "$PROJECT_DIR/config" "$KERNEL_CONFIG"
    make -s -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
        "${kernel_make_args[@]}" olddefconfig

    if grep -qx 'CONFIG_LOCALVERSION_AUTO=y' "$KERNEL_CONFIG"; then
        echo "CONFIG_LOCALVERSION_AUTO must be disabled in config." >&2
        echo "The patched source tree would otherwise add a local version suffix." >&2
        exit 1
    fi

    krel="$(make -s -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
        "${kernel_make_args[@]}" kernelrelease)"
    if [[ "$krel" != "$EXPECTED_KREL" ]]; then
        echo "Kernel source produced release '$krel'; expected '$EXPECTED_KREL'." >&2
        exit 1
    fi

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
        OVERLAY_FS \
        BLK_CGROUP \
        CGROUP_BPF \
        BRIDGE \
        NF_TABLES \
        NF_TABLES_IPV4 \
        NF_TABLES_IPV6 \
        NFT_CT \
        NFT_NAT \
        NFT_MASQ \
        NETFILTER_XT_MATCH_ADDRTYPE \
        NETFILTER_XT_TARGET_MASQUERADE \
        BINFMT_MISC \
        FHANDLE \
        FANOTIFY \
        AUTOFS_FS \
        FAT_FS \
        VFAT_FS \
        DEVTMPFS \
        EFI_PARTITION; do
        require_builtin "$option"
    done

    echo "==> Building Linux $krel with LLVM ($JOBS jobs)"
    make -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
        "${kernel_make_args[@]}" -j"$JOBS" Image modules dtbs

    mkdir -p "$KERNEL_ARTIFACT/boot/dtbs" "$KERNEL_ARTIFACT/lib/modules"

    make -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
        "${kernel_make_args[@]}" \
        INSTALL_MOD_PATH="$KERNEL_ARTIFACT" modules_install

    make -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
        "${kernel_make_args[@]}" \
        INSTALL_DTBS_PATH="$KERNEL_ARTIFACT/boot/dtbs" \
        dtbs_install

    install -m 0644 "$KERNEL_OUTPUT/arch/arm64/boot/Image" \
        "$KERNEL_ARTIFACT/boot/vmlinuz"
    install -m 0644 "$KERNEL_CONFIG" \
        "$KERNEL_ARTIFACT/boot/config-$krel"
    install -m 0644 "$KERNEL_OUTPUT/System.map" \
        "$KERNEL_ARTIFACT/boot/System.map-$krel"
    printf '%s\n' "$krel" > "$KERNEL_ARTIFACT/kernelrelease"

    if [[ ! -d "$KERNEL_ARTIFACT/lib/modules/$krel" ]]; then
        echo "Expected modules directory was not installed for $krel" >&2
        exit 1
    fi

    depmod -b "$KERNEL_ARTIFACT" "$krel"

    install -m 0644 "$KERNEL_OUTPUT/arch/arm64/boot/Image" "$OUT/Image"
    tar -czf "$OUT/kernel.tar.gz" -C "$KERNEL_ARTIFACT" .

    echo "==> Kernel build complete"
    echo "    Kernel image: $OUT/Image"
    echo "    Kernel bundle: $OUT/kernel.tar.gz"
}

build_uboot() {
    require_commands git make mkbootimg

    echo "==> Fetching U-Boot source from $UBOOT_REPO ($UBOOT_BRANCH)"
    clone_or_update "$UBOOT_REPO" "$UBOOT_BRANCH" "$UBOOT_SOURCE"
    apply_patch_series "$UBOOT_SOURCE" "$UBOOT_PATCH_DIR"

    rm -f "$OUT/u-boot.bin" "$OUT/u-boot.img"
    mkdir -p "$UBOOT_OUTPUT"

    echo "==> Configuring U-Boot for Exynos 9820"
    make -C "$UBOOT_SOURCE" O="$UBOOT_OUTPUT" exynos9820_defconfig

    echo "==> Building U-Boot ($JOBS jobs)"
    make -C "$UBOOT_SOURCE" O="$UBOOT_OUTPUT" -j"$JOBS"

    if [[ ! -s "$UBOOT_OUTPUT/u-boot.bin" ]]; then
        echo "U-Boot build did not produce $UBOOT_OUTPUT/u-boot.bin" >&2
        exit 1
    fi

    install -m 0644 "$UBOOT_OUTPUT/u-boot.bin" "$OUT/u-boot.bin"

    echo "==> Packaging U-Boot with AOSP mkbootimg"
    mkbootimg --kernel "$OUT/u-boot.bin" --output "$OUT/u-boot.img"

    echo "==> U-Boot build complete"
    echo "    Raw binary: $OUT/u-boot.bin"
    echo "    Android boot image: $OUT/u-boot.img"
}

build_rootfs() {
    require_commands dnf5 mount umount mountpoint mkfs.btrfs mkfs.vfat \
        mcopy mmd sfdisk uuidgen numfmt grub2-mkstandalone cpio gzip tar \
        sha256sum blkid systemctl openssl chroot id depmod find mknod dd stat \
        awk sed grep cp chown truncate

    local rootfs="$PROJECT_DIR/rootfs"
    local esp="$PROJECT_DIR/esp"
    local initrd_pkgs="$BUILD/initramfs-packages"
    local initrd_root="$BUILD/initramfs"
    local root_image="$OUT/rootfs.btrfs"
    local esp_image="$OUT/esp.fat"
    local disk_image="$OUT/$IMAGE_NAME"
    local kernel_release_dir="$KERNEL_ARTIFACT"
    local kernel_release
    local root_fs_uuid root_partuuid esp_partuuid disk_guid
    local boot_fs_uuid esp_bytes root_bytes esp_sectors root_sectors
    local esp_start root_start disk_sectors disk_bytes root_image_bytes
    local user_uid user_gid password_hash
    local dnf_cache="$PROJECT_DIR/.cache/dnf"
    local dnf_log_dir="$PROJECT_DIR/logs/dnf"

    if [[ ! -s "$kernel_release_dir/boot/vmlinuz" || \
          ! -s "$kernel_release_dir/kernelrelease" || \
          ! -d "$kernel_release_dir/lib/modules" ]]; then
        echo "Kernel build output is missing. Run './build.sh kernel' first, or use './build.sh all'." >&2
        exit 1
    fi
    kernel_release="$(cat "$kernel_release_dir/kernelrelease")"

    mkdir -p "$OUT" "$BUILD" "$dnf_cache/system" "$dnf_cache/packages" \
        "$dnf_log_dir"
    rm -rf "$rootfs" "$esp" "$initrd_pkgs" "$initrd_root"
    mkdir -p "$rootfs" "$esp/EFI/BOOT" "$initrd_pkgs" "$initrd_root"
    rm -f "$root_image" "$esp_image" "$disk_image"

    local dnf_common_args=(
        --use-host-config
        --releasever="$FEDORA_RELEASE"
        --setopt=install_weak_deps=False
        --setopt=keepcache=True
        --setopt=max_downloads_per_mirror=10
        --setopt=fastestmirror=True
        --setopt=system_cachedir="$dnf_cache/system"
        --setopt=destdir="$dnf_cache/packages"
        --setopt=logdir="$dnf_log_dir"
        --setopt=build_cache=True
    )

    read_packages() {
        awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$1"
    }

    local -a root_packages initrd_packages
    mapfile -t root_packages < <(read_packages "$PROJECT_DIR/packages.txt")
    mapfile -t initrd_packages < <(read_packages "$PROJECT_DIR/initramfs/packages.txt")

    if ((${#root_packages[@]} == 0)); then
        echo "packages.txt is empty" >&2
        exit 1
    fi
    if ((${#initrd_packages[@]} == 0)); then
        echo "initramfs/packages.txt is empty" >&2
        exit 1
    fi

    local pkg
    for pkg in "${root_packages[@]}"; do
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
            if mountpoint -q "$rootfs/$target"; then
                umount -R "$rootfs/$target"
            fi
        done
        set -e
    }
    trap cleanup_mounts EXIT

    echo "==> Preparing Fedora $FEDORA_RELEASE ARM64 rootfs"
    mkdir -p "$rootfs"/{proc,sys,dev,run} "$rootfs/etc"

    mount -t proc proc "$rootfs/proc"
    mount --rbind /sys "$rootfs/sys"
    mount --make-rslave "$rootfs/sys"
    mount --rbind /dev "$rootfs/dev"
    mount --make-rslave "$rootfs/dev"
    mount --rbind /run "$rootfs/run"
    mount --make-rslave "$rootfs/run"

    touch "$rootfs/etc"/{passwd,group,shadow,gshadow}

    echo "==> Installing ${#root_packages[@]} rootfs packages with DNF5"
    dnf5 -y "${dnf_common_args[@]}" \
        --installroot="$rootfs" \
        install "${root_packages[@]}"

    local file
    for file in passwd group shadow gshadow; do
        if [[ -f "$rootfs/etc/$file.rpmnew" ]]; then
            mv -f "$rootfs/etc/$file.rpmnew" "$rootfs/etc/$file"
        fi
    done

    cleanup_mounts
    trap - EXIT

    if [[ -d "$PROJECT_DIR/rootfs-overlay" ]]; then
        cp -a "$PROJECT_DIR/rootfs-overlay/." "$rootfs/"
    fi

    echo "==> Installing custom kernel $kernel_release into rootfs"
    install -d "$rootfs/boot/dtbs" "$rootfs/lib/modules"
    install -m 0644 "$kernel_release_dir/boot/vmlinuz" "$rootfs/boot/vmlinuz"
    cp -a "$kernel_release_dir/boot/dtbs/." "$rootfs/boot/dtbs/"
    cp -a "$kernel_release_dir/lib/modules/." "$rootfs/lib/modules/"
    install -m 0644 "$kernel_release_dir/boot/config-$kernel_release" \
        "$rootfs/boot/config-$kernel_release"
    install -m 0644 "$kernel_release_dir/boot/System.map-$kernel_release" \
        "$rootfs/boot/System.map-$kernel_release"
    depmod -b "$rootfs" "$kernel_release"

    echo "==> Creating default user"
    if ! chroot "$rootfs" id user &>/dev/null; then
        chroot "$rootfs" /usr/sbin/groupadd wheel 2>/dev/null || true
        chroot "$rootfs" /usr/sbin/useradd \
            --no-create-home \
            --user-group \
            --groups wheel \
            --shell /bin/bash \
            user

        user_uid="$(chroot "$rootfs" /usr/bin/id -u user)"
        user_gid="$(chroot "$rootfs" /usr/bin/id -g user)"

        install -d -m 0750 -o "$user_uid" -g "$user_gid" "$rootfs/home/user"
        cp -a "$rootfs/etc/skel/." "$rootfs/home/user/"
        chown -R "$user_uid:$user_gid" "$rootfs/home/user"

        password_hash="$(openssl passwd -6 '123456')"
        sed -i "s|^user:[^:]*:|user:${password_hash}:|" "$rootfs/etc/shadow"
    fi

    root_fs_uuid="$(uuidgen | tr '[:upper:]' '[:lower:]')"
    root_partuuid="$(uuidgen | tr '[:upper:]' '[:lower:]')"
    esp_partuuid="$(uuidgen | tr '[:upper:]' '[:lower:]')"
    disk_guid="$(uuidgen | tr '[:upper:]' '[:lower:]')"

    esp_bytes="$(numfmt --from=iec "$ESP_SIZE")"
    root_bytes="$(numfmt --from=iec "$ROOT_SIZE")"
    if ((esp_bytes % SECTOR_SIZE != 0 || root_bytes % SECTOR_SIZE != 0)); then
        echo "ESP_SIZE and ROOT_SIZE must be multiples of 4096 bytes" >&2
        exit 1
    fi

    esp_sectors=$((esp_bytes / SECTOR_SIZE))
    root_sectors=$((root_bytes / SECTOR_SIZE))
    esp_start=256
    root_start=$((esp_start + esp_sectors))
    disk_sectors=$((root_start + root_sectors + 8))
    disk_bytes=$((disk_sectors * SECTOR_SIZE))

    truncate -s "$esp_bytes" "$esp_image"
    mkfs.vfat -F 32 -S 4096 -n EFI "$esp_image"

    boot_fs_uuid="$(blkid -p -s UUID -o value "$esp_image")"
    if [[ -z "$boot_fs_uuid" ]]; then
        echo "Could not determine ESP filesystem UUID" >&2
        exit 1
    fi

    mkdir -p "$rootfs/boot/efi" "$rootfs/etc"

    cat > "$rootfs/etc/fstab" <<EOF_FSTAB
UUID=$root_fs_uuid / btrfs defaults,noatime,compress=zstd:1 0 0
UUID=$boot_fs_uuid /boot/efi vfat defaults,umask=0077 0 2
EOF_FSTAB

    echo "==> Preparing custom initramfs packages"
    mkdir -p "$initrd_pkgs"/{etc,var/lib/rpm,var/cache/dnf}
    touch "$initrd_pkgs/etc"/{passwd,group,shadow,gshadow}

    echo "==> Installing ${#initrd_packages[@]} initramfs packages with DNF5"
    dnf5 -y "${dnf_common_args[@]}" \
        --installroot="$initrd_pkgs" \
        install "${initrd_packages[@]}"

    cp -a "$initrd_pkgs/." "$initrd_root/"

    if [[ ! -x "$initrd_root/usr/bin/busybox.musl.static" ]]; then
        echo "Expected static BusyBox at /usr/bin/busybox.musl.static." >&2
        echo "Check initramfs/packages.txt." >&2
        exit 1
    fi

    mkdir -p "$initrd_root/usr/bin/bb" "$initrd_root"/{dev,proc,sys,run,sysroot,init.d}
    ln -sf ../busybox.musl.static "$initrd_root/usr/bin/bb/busybox"
    "$initrd_root/usr/bin/bb/busybox" --install -s "$initrd_root/usr/bin/bb"

    if [[ ! -f "$PROJECT_DIR/initramfs/init" ]]; then
        echo "Missing initramfs/init" >&2
        exit 1
    fi
    install -m 0755 "$PROJECT_DIR/initramfs/init" "$initrd_root/init"

    mknod -m 0600 "$initrd_root/dev/console" c 5 1 2>/dev/null || true
    mknod -m 0666 "$initrd_root/dev/null" c 1 3 2>/dev/null || true
    mknod -m 0666 "$initrd_root/dev/tty" c 5 0 2>/dev/null || true

    echo "==> Packing custom initramfs"
    (
        cd "$initrd_root"
        find . -print0 | cpio --null -o -H newc --owner=0:0 | gzip -9n
    ) > "$rootfs/boot/initramfs.img"

    systemctl --root="$rootfs" set-default graphical.target
    systemctl --root="$rootfs" enable \
        NetworkManager.service \
        bluetooth.service \
        plasmalogin.service \
        s10-firmware.service

    if [[ ! -e "$rootfs/etc/hostname" ]]; then
        printf '%s\n' fedora-arm64 > "$rootfs/etc/hostname"
    fi
    : > "$rootfs/etc/machine-id"

    touch "$rootfs/etc/environment"
    grep -qxF 'PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1' "$rootfs/etc/environment" ||
        printf '%s\n' 'PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1' >> "$rootfs/etc/environment"

    echo "==> Preparing GRUB2 ARM64 EFI loader"
    local grub_module_dir="/usr/lib/grub/arm64-efi"
    if [[ ! -d "$grub_module_dir" ]]; then
        echo "GRUB ARM64 module directory not found: $grub_module_dir" >&2
        exit 1
    fi

    sed \
        -e "s/@BOOT_FS_UUID@/$boot_fs_uuid/g" \
        -e "s/@ROOT_FS_UUID@/$root_fs_uuid/g" \
        "$PROJECT_DIR/grub/grub.cfg" > "$esp/EFI/BOOT/grub.cfg"

    grub2-mkstandalone \
        --directory="$grub_module_dir" \
        --format=arm64-efi \
        --output="$esp/EFI/BOOT/BOOTAA64.EFI" \
        --modules="part_gpt fat btrfs search search_fs_uuid linux normal" \
        "boot/grub/grub.cfg=$esp/EFI/BOOT/grub.cfg"

    if [[ -d "$PROJECT_DIR/esp-overlay" ]]; then
        cp -a "$PROJECT_DIR/esp-overlay/." "$esp/"
    fi

    echo "==> Populating ESP image"
    while IFS= read -r -d '' entry; do
        local relative="${entry#"$esp"/}"
        if [[ -d "$entry" ]]; then
            mmd -i "$esp_image" "::/$relative" 2>/dev/null || true
        else
            local parent
            parent="$(dirname -- "$relative")"
            if [[ "$parent" != . ]]; then
                mmd -i "$esp_image" "::/$parent" 2>/dev/null || true
            fi
            mcopy -o -i "$esp_image" "$entry" "::/$relative"
        fi
    done < <(find "$esp" -mindepth 1 -print0)

    echo "==> Creating Btrfs root filesystem image"
    truncate -s "$root_bytes" "$root_image"
    mkfs.btrfs -f \
        -s 4096 \
        -L fedora-root \
        -U "$root_fs_uuid" \
        --rootdir "$rootfs" \
        "$root_image"

    root_image_bytes="$(stat -c '%s' "$root_image")"
    if ((root_image_bytes > root_bytes)); then
        echo "Btrfs image exceeds ROOT_SIZE ($ROOT_SIZE)." >&2
        echo "Increase ROOT_SIZE or reduce the installed rootfs." >&2
        exit 1
    fi

    echo "==> Creating 4Kn GPT disk image"
    truncate -s "$disk_bytes" "$disk_image"
    sfdisk --no-reread --no-tell-kernel --sector-size "$SECTOR_SIZE" "$disk_image" <<EOF_GPT
label: gpt
label-id: $disk_guid
unit: sectors
sector-size: $SECTOR_SIZE

start=$esp_start, size=$esp_sectors, type=c12a7328-f81f-11d2-ba4b-00a0c93ec93b, uuid=$esp_partuuid, name="EFI System"
start=$root_start, size=$root_sectors, type=0fc63daf-8483-4772-8e79-3d69d8477de4, uuid=$root_partuuid, name="Fedora root"
EOF_GPT

    dd if="$esp_image" of="$disk_image" bs=4M oflag=seek_bytes \
        seek=$((esp_start * SECTOR_SIZE)) conv=notrunc,sparse status=progress
    dd if="$root_image" of="$disk_image" bs=4M oflag=seek_bytes \
        seek=$((root_start * SECTOR_SIZE)) conv=notrunc,sparse status=progress

    echo
    echo "==> Rootfs build complete"
    echo "    ESP:          $esp_image"
    echo "    Root FS:      $root_image"
    echo "    GPT image:    $disk_image"
    echo
    sfdisk --dump --sector-size "$SECTOR_SIZE" "$disk_image"
}

case "$TARGET" in
    kernel)
        build_kernel
        ;;
    u-boot)
        build_uboot
        ;;
    rootfs)
        build_rootfs
        ;;
    all)
        build_kernel
        build_uboot
        build_rootfs
        ;;
esac
