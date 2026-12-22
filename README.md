# Fedora ARM64 for the Samsung Galaxy S10 (beyond1lte)

An experimental Fedora ARM64 port for beyond1lte, using a close-to-mainline kernel (https://github.com/tannerbruhn/exynos-9820-mainline-linux), Mu-Silicium firmware (https://github.com/AurexDev/uefi-beyond1lte) and systemd-boot.

## Requirements
- An unlocked Samsung Galaxy S10 (G973F)
- Extracted stock 4.14 samsung kernel
- A Linux machine, with dnf5, an aarch64 toolchain, and root access.

## Building
```bash
./extract-bcm4773-firmware.sh path/to/stock/kernel # extract required firmware
sudo ./build.sh # add rootfs|kernel|uefi|all to build specific components
```

Optionally, testing the built image via QEMU is possible:
```bash
./qemu.sh
```

## Flashing
### This erases ALL of your android data

Flashing can be done via a standard AOSP recovery, by using the fastbootd mode:
```bash
fastboot devices # verify that the device shows
fastboot flash boot out/Mu-beyond1lte.img
fastboot flash userdata out/fedora-aarch64-4kn.simg
```

The login username is "user" with the password "123456". 

You can later change the password with:
```bash
sudo passwd user
```

## What works
- Display
- Touchscreen
- Brightness
- Wi-Fi
- GPU acceleration (With some visual artifacts)
- Bluetooth
- Haptics
- Sensor hub
- Accelerometer
- Waydroid

## What does not work
- SELinux (enforcing=0)
- Front & back camera
- Mobile data & calling
- Audio
- NFC
- Fingerprint sensor

# Notes
- Bluetooth audio may be silent after pairing, use the fix-role-volume helper to fix this.
- SSH is off by default, run `sudo systemctl enable --now sshd.service && sudo systemctl enable --now sshd.socket` to enable it.
- To disable Wi-Fi power saving use: `printf '[connection]\nwifi.powersave=2\n' | sudo tee /etc/NetworkManager/conf.d/wifi-powersave.conf && sudo systemctl restart NetworkManager`

## License
- This project and the Linux kernel are licensed under the GPL-2.0-only license.
- Mu-Silicium is licensed under BSD-2-Clause, with drivers under GPLDrivers licensed under GPL-2.0-or-later.
- Samsung firmware is proprietary and is not distributed in this project.
