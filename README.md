# Fedora ARM64 for the Samsung Galaxy S10 (beyond1lte)

An experimental Fedora ARM64 port for beyond1lte, using a close-to-mainline kernel (https://github.com/tannerbruhn/exynos-9820-mainline-linux), U-Boot and systemd-boot.

## Requirements
- An unlocked Samsung Galaxy S10 (G973F)
- A Linux machine, with dnf5, an aarch64 toolchain, and root access.

## Building
```bash
sudo ./build.sh # add rootfs|kernel|u-boot|all to build specific components
```

Optionally, testing the built image via QEMU is possible:
```bash
./qemu.sh
```

## Flashing
### This erases ALL of your data Android /data

Flashing can be done via a standard AOSP recovery, by using the fastbootd mode:
```bash
fastboot devices # verify that the device shows
fastboot flash boot out/u-boot.img
fastboot flash userdata out/fedora-aarch64-4kn.img
```

The login username is "user" with the password "123456". 

You can later change the password with:
```bash
sudo passwd user
```

## What works
- Display
- Touchscreen
- Wi-Fi
- GPU acceleration (With some visual artifacts)
- Haptics

## What does not work
- Landscape mode
- SELinux (enforcing=0)
- Front & back camera
- Sensors
- Mobile data & calling
- Bluetooth

## License
This project, the Linux kernel, and U-Boot are all licensed under the GPL-2.0-only license.
