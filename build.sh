#!/usr/bin/env bash

# SPDX-License-Identifier: GPL-2.0-only
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
FEDORA_RELEASE="${FEDORA_RELEASE:-45}"
ESP_SIZE="${ESP_SIZE:-300M}"
ROOT_SIZE="${ROOT_SIZE:-8G}"
IMAGE_NAME="${IMAGE_NAME:-fedora-aarch64-4kn.img}"
JOBS="${JOBS:-$(nproc)}"
SECTOR_SIZE=4096

CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"

TARGET="${1:-all}"
if (($# > 1)); then
    echo "Usage: $0 [kernel|rootfs|uefi|all]" >&2
    exit 2
fi

case "$TARGET" in
    kernel|rootfs|uefi|all) ;;
    *)
        echo "Unknown build target: $TARGET" >&2
        echo "Usage: $0 [kernel|rootfs|uefi|all]" >&2
        exit 2
        ;;
esac

OWNER_UID="${SUDO_UID:-0}"
OWNER_GID="${SUDO_GID:-0}"

if ((EUID != 0)) && [[ "$TARGET" == rootfs || "$TARGET" == all ]]; then
    echo "Rootfs build requires root (run with sudo)." >&2
    exit 1
fi

cd "$PROJECT_DIR"

OUT="$PROJECT_DIR/out"
BUILD="$PROJECT_DIR/.build"
KERNEL_REPO="https://github.com/tannerbruhn/exynos-9820-mainline-linux.git"
KERNEL_REV="${KERNEL_REV:-c27008f754c7c8bd6e8f0c6c6431dbb8cff426af}"
EXPECTED_KREL="7.2.0-rc2"
KERNEL_SOURCE="$BUILD/kernel-source"
KERNEL_OUTPUT="$BUILD/kernel-output"
KERNEL_ARTIFACT="$BUILD/kernel-artifact"
KERNEL_CONFIG="$KERNEL_OUTPUT/.config"
KERNEL_PATCH_DIR="$PROJECT_DIR/patches/kernel"
UEFI_REPO="https://github.com/AurexDev/uefi-beyond1lte.git"
UEFI_REV="${UEFI_REV:-5dd75a27048cd5b03fb2f0b41e5af06bd43fa98e}"
UEFI_SOURCE="$BUILD/uefi-source"
UEFI_WORK="$BUILD/uefi-work"
UEFI_OUTPUT="$BUILD/uefi-output"
UEFI_IMAGE="$OUT/Mu-beyond1lte.img"
UEFI_DTB="$OUT/beyond1lte.dtb"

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

prepare_source() {
    local repo="$1" rev="$2" dest="$3" patch_dir="$4"
    local stamp="$dest.stamp" want patch
    local snapshot="" path old_hash old_mtime
    local -a patches

    shopt -s nullglob
    patches=("$patch_dir"/*.patch)
    shopt -u nullglob

    if ((${#patches[@]} == 0)); then
        echo "No patches found in $patch_dir" >&2
        exit 1
    fi

    want="$rev $(cat "${patches[@]}" | sha256sum | cut -d' ' -f1)"

    if [[ -d "$dest/.git" && -f "$stamp" && "$(<"$stamp")" == "$want" ]]; then
        echo "==> $(basename "$dest") is up to date, leaving it untouched"
        return 0
    fi

    # Snapshot hashes and timestamps before resetting the source tree.
    if [[ -d "$dest/.git" ]]; then
        snapshot="$(mktemp "$BUILD/source-mtimes.XXXXXX")"

        while IFS= read -r -d '' path; do
            [[ -f "$dest/$path" && ! -L "$dest/$path" ]] || continue

            printf '%s\0%s\0%s\0' \
                "$path" \
                "$(git -C "$dest" hash-object -- "$path")" \
                "$(stat -c '%y' -- "$dest/$path")" >> "$snapshot"
        done < <(git -C "$dest" ls-files -z)
    fi

    if [[ ! -d "$dest/.git" ]]; then
        git init -q "$dest"
        git -C "$dest" remote add origin "$repo"
    fi

    if [[ "$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)" != "$rev" ]]; then
        git -C "$dest" fetch --depth=1 origin "$rev"
    fi

    rm -f "$stamp"
    git -C "$dest" reset -q --hard "$rev"
    git -C "$dest" clean -fdq

    for patch in "${patches[@]}"; do
        echo "==> Applying $(basename "$patch")"
        git -C "$dest" apply "$patch" || {
            echo "Cannot apply $patch" >&2
            exit 1
        }
    done

    # Restore timestamps for files whose contents did not change.
    if [[ -n "$snapshot" ]]; then
        while IFS= read -r -d '' path &&
              IFS= read -r -d '' old_hash &&
              IFS= read -r -d '' old_mtime; do

            [[ -f "$dest/$path" && ! -L "$dest/$path" ]] || continue

            if [[ "$(git -C "$dest" hash-object -- "$path")" == "$old_hash" ]]; then
                touch -d "$old_mtime" -- "$dest/$path"
            fi
        done < "$snapshot"

        rm -f "$snapshot"
    fi

    printf '%s\n' "$want" > "$stamp"
}

build_kernel() {
    require_commands git make clang ld.lld llvm-ar llvm-nm llvm-objcopy \
        llvm-objdump llvm-readelf llvm-strip bc bison flex pahole sha256sum \
        tar depmod "${CROSS_COMPILE}gcc"

    local krel
    local kernel_make_args=(
        ARCH=arm64
        CROSS_COMPILE="$CROSS_COMPILE"
        LLVM=1
        LOCALVERSION=
    )

    echo "==> Preparing kernel source at ${KERNEL_REV:0:12}"

    prepare_source "$KERNEL_REPO" "$KERNEL_REV" "$KERNEL_SOURCE" "$KERNEL_PATCH_DIR"

    if [[ ! -f "$PROJECT_DIR/config" ]]; then
        echo "Missing the bundled kernel config: $PROJECT_DIR/config" >&2
        exit 1
    fi

    mkdir -p "$KERNEL_OUTPUT"
    rm -rf "$KERNEL_ARTIFACT" "$OUT/kernel.tar.gz" "$OUT/Image"

    local config_stamp="$KERNEL_OUTPUT/.config.bundled"
    if [[ ! -f "$KERNEL_CONFIG" ]] || ! cmp -s "$PROJECT_DIR/config" "$config_stamp"; then
        echo "==> Kernel config changed; loading it and running olddefconfig"
        cp "$PROJECT_DIR/config" "$KERNEL_CONFIG"
        make -s -C "$KERNEL_SOURCE" O="$KERNEL_OUTPUT" \
            "${kernel_make_args[@]}" olddefconfig
        cp "$PROJECT_DIR/config" "$config_stamp"
    else
        echo "==> Kernel config unchanged"
    fi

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


build_uefi() {
    require_commands git python3 make

    echo "==> Preparing Mu-Silicium builder at $UEFI_REV"

    if [[ ! -d "$UEFI_SOURCE/.git" ]]; then
        if [[ -e "$UEFI_SOURCE" ]]; then
            echo "UEFI source directory exists but is not a Git checkout." >&2
            exit 1
        fi

        git clone "$UEFI_REPO" "$UEFI_SOURCE"
    fi

    git -C "$UEFI_SOURCE" remote set-url origin "$UEFI_REPO"
    git -C "$UEFI_SOURCE" fetch --depth=1 origin "$UEFI_REV"
    git -C "$UEFI_SOURCE" reset --hard FETCH_HEAD
    git -C "$UEFI_SOURCE" clean -fdq
    git -C "$UEFI_SOURCE" submodule update --init --recursive

    if [[ ! -x "$UEFI_SOURCE/build.sh" ]]; then
        echo "Mu-Silicium build.sh is missing or not executable." >&2
        exit 1
    fi

    echo "==> Building Mu-Silicium for beyond1lte"

    rm -rf "$UEFI_OUTPUT"
    mkdir -p "$UEFI_OUTPUT" "$UEFI_WORK"

    WORK_DIR="$UEFI_WORK" \
        "$UEFI_SOURCE/build.sh" \
        --release \
        --output "$UEFI_OUTPUT"

    local image="$UEFI_OUTPUT/Mu-beyond1lte.img"
    local dtb="$UEFI_OUTPUT/beyond1lte.dtb"

    if [[ ! -s "$image" ]]; then
        echo "Mu-Silicium did not produce Mu-beyond1lte.img." >&2
        exit 1
    fi

    if [[ "$(head -c 8 "$image")" != "ANDROID!" ]]; then
        echo "Mu-Silicium output is not a valid Android boot image." >&2
        exit 1
    fi

    if [[ ! -s "$dtb" ]]; then
        echo "Mu-Silicium did not produce beyond1lte.dtb." >&2
        exit 1
    fi

    rm -rf "$OUT/uefi"
    mkdir -p "$OUT/uefi"
    cp -a "$UEFI_OUTPUT/." "$OUT/uefi/"

    install -m 0644 "$image" "$UEFI_IMAGE"
    install -m 0644 "$dtb" "$UEFI_DTB"

    echo
    echo "==> Mu-Silicium build complete"
    echo "    Android boot image: $UEFI_IMAGE"
    echo "    Device tree:        $UEFI_DTB"
    echo "    Firmware artifacts: $OUT/uefi/"
}

prepare_fedora_repos() {
    local repo_dir="$1"
    mkdir -p "$repo_dir"
    cat > "$repo_dir/fedora-aarch64.repo" <<EOF_REPOS
[fedora]
name=Fedora \$releasever - aarch64
metalink=https://mirrors.fedoraproject.org/metalink?repo=fedora-\$releasever&arch=aarch64
enabled=1
repo_gpgcheck=0
type=rpm
gpgcheck=0
skip_if_unavailable=False

[updates]
name=Fedora \$releasever - Updates - aarch64
metalink=https://mirrors.fedoraproject.org/metalink?repo=updates-released-f\$releasever&arch=aarch64
enabled=1
repo_gpgcheck=0
type=rpm
gpgcheck=0
skip_if_unavailable=False
EOF_REPOS
}

build_rootfs() {
    require_commands dnf5 mount umount mountpoint mkfs.btrfs mkfs.vfat \
        mcopy mmd sfdisk uuidgen numfmt cpio gzip tar \
        sha256sum blkid openssl chroot id depmod find mknod dd stat \
        awk sed grep cp chown truncate qemu-aarch64-static img2simg

    rootfs="$PROJECT_DIR/rootfs"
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
    local dnf_repos_dir="$BUILD/dnf-repos"
    local dnf_cache="$PROJECT_DIR/.cache/dnf"
    local dnf_log_dir="$PROJECT_DIR/logs/dnf"
    local uefi_dtb="$OUT/beyond1lte.dtb"

    if [[ ! -s "$kernel_release_dir/boot/vmlinuz" || \
          ! -s "$kernel_release_dir/kernelrelease" || \
          ! -d "$kernel_release_dir/lib/modules" ]]; then
        echo "Kernel build output is missing. Run './build.sh kernel' first, or use './build.sh all'." >&2
        exit 1
    fi
    kernel_release="$(cat "$kernel_release_dir/kernelrelease")"

    if [[ ! -s "$uefi_dtb" ]]; then
        echo "Mu-Silicium DTB is missing." >&2
        echo "Run './build.sh uefi' first, or use './build.sh all'." >&2
        exit 1
    fi

    mkdir -p "$OUT" "$BUILD" "$dnf_cache/system" "$dnf_cache/packages" \
        "$dnf_log_dir"
    prepare_fedora_repos "$dnf_repos_dir"
    if grep -qF -- "$rootfs/" /proc/self/mountinfo; then
        echo "==> Stale mounts under $rootfs, unmounting" >&2
        umount -R -l "$rootfs/run" "$rootfs/dev" "$rootfs/sys" "$rootfs/proc" 2>/dev/null || true
        if grep -qF -- "$rootfs/" /proc/self/mountinfo; then
            echo "Mounts under $rootfs are still active; refusing to delete." >&2
            exit 1
        fi
    fi
    rm -rf --one-file-system "$rootfs" "$esp" "$initrd_pkgs" "$initrd_root"
    mkdir -p "$rootfs" "$esp/EFI/BOOT" "$esp/EFI/systemd" \
        "$esp/loader/entries" "$esp/dtbs" "$initrd_pkgs" "$initrd_root"
    rm -f "$root_image" "$esp_image" "$disk_image" "${disk_image%.img}.simg"

    local dnf_common_args=(
        --setopt=reposdir="$dnf_repos_dir"
        --releasever="$FEDORA_RELEASE"
        --forcearch=aarch64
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

    if [[ -d "$PROJECT_DIR/rootfs-overlay" ]]; then
        cp -a --no-preserve=ownership "$PROJECT_DIR/rootfs-overlay/." "$rootfs/"
chown root:root "$rootfs"
    fi

    echo "==> Installing custom kernel $kernel_release into ESP and rootfs"
    install -d "$rootfs/boot" "$rootfs/lib/modules" "$esp/dtbs"
    install -m 0644 "$kernel_release_dir/boot/vmlinuz" "$esp/vmlinuz"
    cp -a "$kernel_release_dir/boot/dtbs/." "$esp/dtbs/"

    echo "==> Installing Mu-Silicium device tree onto ESP"
    install -m 0644 "$uefi_dtb" "$esp/beyond1lte.dtb"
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

echo "==> Installing phosh.service"
    cat > "$rootfs/etc/systemd/system/phosh.service" <<'EOF_PHOSH'
[Unit]
Description=Phosh, a shell for mobile phones
Conflicts=getty@tty1.service
After=getty@tty1.service
After=rc-local.service plymouth-quit-wait.service systemd-user-sessions.service
OnFailure=getty@tty1.service
Wants=dbus.socket
After=dbus.socket
After=NetworkManager.service
Wants=NetworkManager.service
After=session-c1.scope
Before=graphical.target
ConditionPathExists=/dev/tty0

[Service]
Environment=LANG=C.UTF-8
Environment=XDG_CURRENT_DESKTOP=Phosh:GNOME
Environment=XDG_SESSION_DESKTOP=phosh
Environment=XDG_SESSION_TYPE=wayland
ExecStart=capsh --noamb -- -c "exec /usr/bin/phosh-session"
ExecStartPost=+chvt 7
TimeoutStartSec=30
User=1000
PAMName=login
WorkingDirectory=~
Restart=always
RestartSec=5s
TTYPath=/dev/tty7
TTYReset=yes
TTYVHangup=yes
TTYVTDisallocate=yes
StandardInput=tty-fail
StandardOutput=journal
StandardError=journal
UtmpIdentifier=tty7
UtmpMode=user

[Install]
WantedBy=graphical.target
EOF_PHOSH

    for f in /usr/bin/phosh-session /usr/sbin/capsh /usr/bin/chvt /etc/pam.d/login; do
        [[ -e "$rootfs$f" ]] || echo "WARNING: $f is missing from the rootfs" >&2
    done

    chroot "$rootfs" /usr/bin/systemctl set-default graphical.target
    chroot "$rootfs" /usr/bin/systemctl enable \
        NetworkManager.service \
        phosh.service \
        s10-firmware.service \
        chronyd.service \
        bluetooth.service

    ln -sf /usr/share/zoneinfo/Etc/UTC "$rootfs/etc/localtime"

    cleanup_mounts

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

    mkdir -p "$initrd_root/usr/bin/bb" "$initrd_root"/{dev,proc,sys,run,sysroot,tmp,init.d}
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
    ) > "$esp/initramfs.img"

    if [[ ! -e "$rootfs/etc/hostname" ]]; then
        printf '%s\n' fedora-arm64 > "$rootfs/etc/hostname"
    fi
    : > "$rootfs/etc/machine-id"

    touch "$rootfs/etc/environment"
    grep -qxF 'PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1' "$rootfs/etc/environment" ||
        printf '%s\n' 'PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1' >> "$rootfs/etc/environment"

    echo "==> Preparing systemd-boot ARM64 EFI loader"
    local systemd_boot_binary="$rootfs/usr/lib/systemd/boot/efi/systemd-bootaa64.efi"
    if [[ ! -s "$systemd_boot_binary" ]]; then
        echo "Missing ARM64 systemd-boot binary: $systemd_boot_binary" >&2
        echo "Check that systemd-boot-unsigned is present in packages.txt." >&2
        exit 1
    fi

    install -m 0644 "$systemd_boot_binary" \
        "$esp/EFI/systemd/systemd-bootaa64.efi"
    install -m 0644 "$systemd_boot_binary" "$esp/EFI/BOOT/BOOTAA64.EFI"

    if [[ ! -f "$PROJECT_DIR/bootloader/loader.conf" ]]; then
        echo "Missing bootloader/loader.conf" >&2
        exit 1
    fi
    install -m 0644 "$PROJECT_DIR/bootloader/loader.conf" \
        "$esp/loader/loader.conf"

    shopt -s nullglob
    local -a boot_entries=("$PROJECT_DIR"/bootloader/entries/*.conf)
    shopt -u nullglob
    if ((${#boot_entries[@]} == 0)); then
        echo "No systemd-boot entries found in bootloader/entries" >&2
        exit 1
    fi

    local entry
    for entry in "${boot_entries[@]}"; do
        sed \
            -e "s/@BOOT_FS_UUID@/$boot_fs_uuid/g" \
            -e "s/@ROOT_FS_UUID@/$root_fs_uuid/g" \
            "$entry" > "$esp/loader/entries/$(basename "$entry")"
    done

    if [[ -d "$PROJECT_DIR/esp-overlay" ]]; then
        cp -a "$PROJECT_DIR/esp-overlay/." "$esp/"
    fi

    echo "==> Populating ESP image"
    mmd -i "$esp_image" ::/EFI 2>/dev/null || true
    mmd -i "$esp_image" ::/EFI/BOOT 2>/dev/null || true
    mcopy -s -o -i "$esp_image" "$esp"/* ::/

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

    echo
    echo "==> Converting GPT image to Android sparse image"
    local sparse_image="${disk_image%.img}.simg"
    img2simg "$disk_image" "$sparse_image"

    echo "==> Sparse image created"
    echo "    Raw image:    $disk_image"
    echo "    Sparse image: $sparse_image"
}

fix_permissions() {
    local uid="${SUDO_UID:-0}"
    local gid="${SUDO_GID:-0}"

    if ((uid == 0 && gid == 0)); then
        return 0
    fi

    echo "==> Restoring ownership to $uid:$gid"
    local path
    for path in "$OUT" "$BUILD" "$PROJECT_DIR/.cache" "$PROJECT_DIR/logs"; do
        if [[ -e "$path" ]]; then
            chown -R "$uid:$gid" "$path"
        fi
    done

    local dir
    for dir in "$PROJECT_DIR/rootfs" "$PROJECT_DIR/esp"; do
        if [[ -e "$dir" ]] && ! findmnt -rn -R "$dir" >/dev/null 2>&1; then
            chown -R "$uid:$gid" "$dir"
        fi
    done
}


cleanup() {
    local status=$?

    # Prevent recursive cleanup.
    trap - EXIT INT TERM

    # Unmount any remaining rootfs mounts.
    if [[ -d "$PROJECT_DIR/rootfs" ]]; then
        local target
        for target in run dev sys proc; do
            if mountpoint -q "$PROJECT_DIR/rootfs/$target"; then
                umount -R "$PROJECT_DIR/rootfs/$target" || {
                    echo "WARNING: Failed to unmount rootfs/$target" >&2
                    status=1
                }
            fi
        done
    fi

    # Restore ownership even when the build fails or is interrupted.
    fix_permissions || {
        echo "WARNING: Failed to restore ownership" >&2
        status=1
    }

    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$TARGET" in
    kernel)
        build_kernel
        ;;

    uefi)
        build_uefi
        ;;

    rootfs)
        build_rootfs
        ;;

    all)
        build_kernel
        build_uefi
        build_rootfs
        ;;
esac
