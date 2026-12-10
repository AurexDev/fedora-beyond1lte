# Fedora ARM64 for the Samsung Galaxy S10 (beyond1lte)

An experimental Fedora ARM64 port for beyond1lte, using a close-to-mainline kernel (https://github.com/tannerbruhn/exynos-9820-mainline-linux).

# Building
Docker is required for building, run:
```bash
./build.sh
```

GitHub Workflows are also available.

The final disk image (fedora-aarch64-4kn.img) is produced in the out/ directory, containg a GPT table, the ESP, and the Root FS.

# Flashing
TWRP, or LineageOS recovery is recommended, enter fastbootd mode and execute:
```bash
fastboot flash boot out/u-boot.img
fastboto flash userdata out/fedora-aarch64-4kn.img
```
