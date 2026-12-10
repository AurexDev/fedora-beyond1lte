FROM fedora:45

ENV container=docker
WORKDIR /work

RUN dnf5 -y upgrade --refresh && \
    dnf5 -y install \
    bash bc bison cpio clang coreutils curl diffutils dosfstools \
    dwarves elfutils-libelf-devel findutils flex gcc git gzip \
    pkgconf-pkg-config rsync openssl openssl-devel \
    grub2-efi-aa64 grub2-efi-aa64-modules grub2-tools \
    grub2-tools-extra jq lld llvm make mtools \
    perl python3 tar util-linux zstd \
    btrfs-progs kmod systemd && \
    dnf5 clean all

ENTRYPOINT ["/work/build.sh"]
