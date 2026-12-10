FROM fedora:45

ENV container=docker
WORKDIR /work

RUN dnf5 -y upgrade --refresh && \
    dnf5 -y install \
    android-tools \
    bash bc bison cpio clang coreutils diffutils dosfstools \
    dwarves elfutils-libelf-devel findutils flex gcc gcc-c++ git gzip \
    grub2-efi-aa64 grub2-efi-aa64-modules grub2-tools grub2-tools-extra \
    lld llvm make mtools openssl openssl-devel \
    gnutls-devel ncurses-devel pkgconf-pkg-config \
    python3 python3-asteval python3-devel python3-jsonschema \
    python3-pyelftools python3-pyyaml python3-setuptools rsync \
    swig tar util-linux libuuid-devel dtc zstd \
    btrfs-progs kmod systemd && \
    dnf5 clean all

ENTRYPOINT ["/work/build.sh"]
