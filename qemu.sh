#!/usr/bin/env bash
exec qemu-system-aarch64 \
  -machine virt,acpi=off,gic-version=3 \
  -accel tcg,thread=multi \
  -cpu max,pauth-impdef=on \
  -smp 4 -m 4096 \
  -bios /usr/share/edk2/aarch64/QEMU_EFI.fd \
  -drive if=none,id=disk,file=out/fedora-aarch64-4kn.img,format=raw,cache=unsafe \
  -device virtio-blk-pci,drive=disk,logical_block_size=4096,physical_block_size=4096 \
  -device virtio-gpu-gl-pci,xres=1280,yres=720 \
  -device qemu-xhci -device usb-kbd -device usb-tablet \
  -nic user,hostfwd=tcp::2222-:22 \
  -display gtk,gl=on \
  -serial stdio -monitor none
