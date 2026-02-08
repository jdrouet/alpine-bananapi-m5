# Alpine Linux SD Card Image for Banana Pi M5

Build a bootable SD card image to install Alpine Linux on a Banana Pi M5 (Amlogic S905X3).

## Overview

The build runs inside a Docker container, so it works on **macOS** and Linux without
any special host dependencies beyond Docker. The output is a raw `.img` file that can
be flashed to an SD card with `dd` or Balena Etcher.

The image uses Alpine's **diskless** mode (runs entirely from RAM) with a FAT32 partition
containing the kernel, device tree, initramfs, and APK cache.

### Boot chain

```
Amlogic BootROM -> BL2 (DDR init) -> BL30 (SCP) -> BL31 (ATF) -> U-Boot
  -> extlinux.conf -> Linux kernel (meson-sm1-bananapi-m5.dtb)
```

### Partition layout

| Offset | Content |
|--------|---------|
| 0 - 439 bytes | U-Boot boot code |
| 440 - 511 bytes | MBR partition table |
| 512 - ~4 MiB | U-Boot FIP (BL2, BL30, BL31, BL33) |
| 16 MiB - end | Partition 1: FAT32 (boot + Alpine rootfs) |

## Prerequisites

- [Docker](https://docs.docker.com/get-docker/) (Docker Desktop on macOS)

That's it. All build tools run inside the container.

## Usage

### Build the image

```sh
docker build -t alpine-bananapi-m5 .
docker run --rm \
    -v "$(pwd)/output:/build/output" \
    -v "$(pwd)/work:/build/work" \
    alpine-bananapi-m5
```

The `work/` volume is optional — it caches downloaded sources and intermediate build
artifacts so re-runs are faster (U-Boot clone, Alpine tarball, etc.).

The output image is written to `output/alpine-bananapi-m5.img`.

### Flash to SD card

On macOS (find your disk with `diskutil list`):

```sh
diskutil unmountDisk /dev/diskN
sudo dd if=output/alpine-bananapi-m5.img of=/dev/rdiskN bs=1m
diskutil eject /dev/diskN
```

On Linux:

```sh
sudo dd if=output/alpine-bananapi-m5.img of=/dev/sdX bs=1M status=progress
sync
```

### Boot (headless)

No serial console or HDMI needed. The image is pre-configured for headless access:

1. Insert the SD card into the Banana Pi M5
2. Connect an Ethernet cable to your network
3. Power on — Alpine will boot, obtain a DHCP lease, and start SSH
4. Find the board's IP address (check your router's DHCP leases, or scan with `nmap -sn 192.168.1.0/24`)
5. Connect via SSH:
   ```sh
   ssh root@<ip>
   ```
6. Run `setup-alpine` to complete installation

**Default credentials:** `root` / `alpine` — change the password immediately after first login.

## Configuration

Pass environment variables to the Docker container with `-e`:

```sh
docker run --rm \
    -e ALPINE_VERSION=3.21 \
    -e IMAGE_SIZE_MB=1024 \
    -v "$(pwd)/output:/build/output" \
    -v "$(pwd)/work:/build/work" \
    alpine-bananapi-m5
```

| Variable | Default | Description |
|----------|---------|-------------|
| `ALPINE_VERSION` | `3.21` | Alpine release branch |
| `IMAGE_SIZE_MB` | `512` | Output image size in MiB |
| `CROSS_COMPILE` | `aarch64-linux-gnu-` | Cross-compiler prefix |
| `WORK_DIR` | `/build/work` | Build working directory |
| `OUTPUT_DIR` | `/build/output` | Output directory for final image |
| `ROOT_PASSWORD` | `alpine` | Root password for headless SSH access |

## How it works

The build avoids `losetup` / loop devices entirely (which require `--privileged` and
don't work on Docker Desktop for macOS). Instead it:

1. Creates a raw image file, writes the MBR partition table with `sfdisk`
2. Writes the U-Boot FIP bootloader at the correct sector offsets with `dd`
3. Creates a standalone FAT32 filesystem image with `mkfs.vfat`
4. Populates it using `mcopy` (from mtools) — no mounting required
5. Splices the FAT32 image into the final image at the partition offset with `dd`

## Serial console

The Banana Pi M5 UART is on the 3-pin header (GND, TX, RX) at 115200 8N1.
The Linux console device is `ttyAML0`.

## License

The build scripts in this repository are provided under the MIT license.
Alpine Linux, U-Boot, and the Amlogic firmware blobs have their own respective licenses.
