#!/bin/bash
#
# Build an Alpine Linux SD card image for the Banana Pi M5 (Amlogic S905X3)
#
# Runs inside Docker — no loop devices or privileged mode required.
# Uses mtools (mcopy) to populate the FAT32 partition.
#
set -euo pipefail

# --- Configuration (overridable via environment) ---
ALPINE_VERSION="${ALPINE_VERSION:-3.21}"
ALPINE_ARCH="aarch64"
IMAGE_SIZE_MB="${IMAGE_SIZE_MB:-512}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
WORK_DIR="${WORK_DIR:-/build/work}"
OUTPUT_DIR="${OUTPUT_DIR:-/build/output}"
ROOT_PASSWORD="${ROOT_PASSWORD:-alpine}"

ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine"
ALPINE_RELEASE="v${ALPINE_VERSION}"
ALPINE_TARBALL="alpine-uboot-${ALPINE_VERSION}.0-${ALPINE_ARCH}.tar.gz"
ALPINE_URL="${ALPINE_MIRROR}/${ALPINE_RELEASE}/releases/${ALPINE_ARCH}/${ALPINE_TARBALL}"

UBOOT_REPO="https://source.denx.de/u-boot/u-boot.git"
UBOOT_TAG="v2025.01"

FIP_REPO="https://github.com/LibreELEC/amlogic-boot-fip.git"

IMAGE_NAME="alpine-bananapi-m5.img"
BOARD="bananapi-m5"
DTB="amlogic/meson-sm1-bananapi-m5.dtb"

# Partition starts at 16 MiB to avoid overwriting the bootloader area
PART_START_SECTOR=32768   # 32768 * 512 = 16 MiB
PART_OFFSET_BYTES=$((PART_START_SECTOR * 512))

# --- Helpers ---
info() { printf '\033[1;34m>>> %s\033[0m\n' "$*"; }
error() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

check_deps() {
    local deps=(wget git make sfdisk mkfs.vfat mcopy dd tar)
    for cmd in "${deps[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || error "Missing dependency: $cmd"
    done
    if ! command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1; then
        error "Cross-compiler not found: ${CROSS_COMPILE}gcc"
    fi
}

# --- Step 1: Download Alpine rootfs tarball ---
download_alpine() {
    local dest="${WORK_DIR}/alpine/${ALPINE_TARBALL}"
    if [ -f "$dest" ]; then
        info "Alpine tarball already downloaded"
        return
    fi
    info "Downloading Alpine ${ALPINE_RELEASE} for ${ALPINE_ARCH}"
    mkdir -p "${WORK_DIR}/alpine"
    wget -q --show-progress -O "$dest" "$ALPINE_URL"
}

# --- Step 2: Build U-Boot ---
build_uboot() {
    local uboot_dir="${WORK_DIR}/u-boot"
    if [ -f "${WORK_DIR}/u-boot-bins/u-boot.bin" ]; then
        info "U-Boot already built"
        return
    fi
    info "Cloning U-Boot (${UBOOT_TAG})"
    if [ ! -d "$uboot_dir" ]; then
        git clone --depth 1 --branch "${UBOOT_TAG}" "${UBOOT_REPO}" "$uboot_dir"
    fi
    info "Building U-Boot for ${BOARD}"
    make -C "$uboot_dir" CROSS_COMPILE="${CROSS_COMPILE}" "${BOARD}_defconfig"
    make -C "$uboot_dir" CROSS_COMPILE="${CROSS_COMPILE}" -j"$(nproc)"
    mkdir -p "${WORK_DIR}/u-boot-bins"
    cp "${uboot_dir}/u-boot.bin" "${WORK_DIR}/u-boot-bins/"
}

# --- Step 3: Build Amlogic FIP (signed bootloader) ---
build_fip() {
    local fip_dir="${WORK_DIR}/amlogic-boot-fip"
    local fip_output="${WORK_DIR}/fip-output"
    if [ -f "${fip_output}/u-boot.bin.sd.bin" ]; then
        info "FIP already built"
        return
    fi
    info "Cloning amlogic-boot-fip"
    if [ ! -d "$fip_dir" ]; then
        git clone --depth 1 "${FIP_REPO}" "$fip_dir"
    fi
    info "Building FIP for ${BOARD}"
    mkdir -p "$fip_output"
    # build-fip.sh checks for the board directory relative to cwd
    (cd "$fip_dir" && ./build-fip.sh "${BOARD}" "${WORK_DIR}/u-boot-bins/u-boot.bin" "$fip_output")
}

# --- Step 4: Create headless overlay ---
create_overlay() {
    local ovl="${WORK_DIR}/overlay"
    local ovl_tarball="${WORK_DIR}/headless.apkovl.tar.gz"
    if [ -f "$ovl_tarball" ]; then
        info "Overlay already built"
        return
    fi
    info "Creating headless overlay"
    rm -rf "$ovl"
    mkdir -p \
        "$ovl/etc/apk" \
        "$ovl/etc/network" \
        "$ovl/etc/runlevels/sysinit" \
        "$ovl/etc/runlevels/boot" \
        "$ovl/etc/runlevels/default" \
        "$ovl/etc/runlevels/shutdown" \
        "$ovl/etc/local.d"

    # Package list
    cat > "$ovl/etc/apk/world" <<EOF
alpine-base
dropbear
EOF

    # Hostname
    echo "bananapi-m5" > "$ovl/etc/hostname"

    # Network: DHCP on eth0
    cat > "$ovl/etc/network/interfaces" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOF

    # Runlevel symlinks — sysinit
    for svc in devfs dmesg hwdrivers mdev modloop; do
        ln -s /etc/init.d/$svc "$ovl/etc/runlevels/sysinit/$svc"
    done

    # Runlevel symlinks — boot
    for svc in bootmisc hostname hwclock modules networking sysctl syslog; do
        ln -s /etc/init.d/$svc "$ovl/etc/runlevels/boot/$svc"
    done

    # Runlevel symlinks — default (dropbear)
    ln -s /etc/init.d/dropbear "$ovl/etc/runlevels/default/dropbear"

    # Runlevel symlinks — shutdown
    for svc in killprocs mount-ro savecache; do
        ln -s /etc/init.d/$svc "$ovl/etc/runlevels/shutdown/$svc"
    done

    # First-boot script: set root password
    cat > "$ovl/etc/local.d/headless.start" <<EOF
#!/bin/sh
echo "root:${ROOT_PASSWORD}" | chpasswd
EOF
    chmod +x "$ovl/etc/local.d/headless.start"

    # Pack the overlay
    tar --owner=0 --group=0 -czf "$ovl_tarball" -C "$ovl" .
    info "Overlay created: $ovl_tarball"
}

# --- Step 5: Create the SD card image ---
create_image() {
    local img="${OUTPUT_DIR}/${IMAGE_NAME}"
    local fip="${WORK_DIR}/fip-output/u-boot.bin.sd.bin"
    local staging="${WORK_DIR}/staging"

    info "Creating ${IMAGE_SIZE_MB} MiB image"
    mkdir -p "${OUTPUT_DIR}" "${staging}"
    dd if=/dev/zero of="$img" bs=1M count="${IMAGE_SIZE_MB}" status=progress

    # Partition table: single FAT32 partition starting at 16 MiB
    info "Writing partition table"
    sfdisk "$img" <<EOF
label: dos
start=${PART_START_SECTOR}, type=c, bootable
EOF

    # Write U-Boot bootloader
    info "Writing U-Boot to image"
    dd if="$fip" of="$img" conv=fsync,notrunc bs=512 skip=1 seek=1
    dd if="$fip" of="$img" conv=fsync,notrunc bs=1 count=440

    # Compute partition size and create a standalone FAT32 filesystem image
    local part_size_bytes=$(( IMAGE_SIZE_MB * 1024 * 1024 - PART_OFFSET_BYTES ))
    local part_img="${WORK_DIR}/partition.fat32"
    dd if=/dev/zero of="$part_img" bs=1 count=0 seek="$part_size_bytes"
    mkfs.vfat -F 32 -n ALPINE "$part_img"

    # Prepare Alpine rootfs in staging directory
    info "Extracting Alpine rootfs to staging"
    tar xzf "${WORK_DIR}/alpine/${ALPINE_TARBALL}" -C "${staging}"

    # Replace stock overlay with headless overlay
    info "Installing headless overlay"
    rm -f "${staging}"/*.apkovl.tar.gz
    cp "${WORK_DIR}/headless.apkovl.tar.gz" "${staging}/"

    # Write extlinux.conf
    mkdir -p "${staging}/extlinux"
    cat > "${staging}/extlinux/extlinux.conf" <<EOF
TIMEOUT 20
PROMPT 1
DEFAULT default

LABEL default
    MENU LABEL Alpine Linux
    LINUX /boot/vmlinuz-lts
    INITRD /boot/initramfs-lts
    FDT /boot/dtbs-lts/${DTB}
    APPEND modules=loop,squashfs,sd-mod,usb-storage console=ttyAML0,115200 quiet
EOF

    # Copy all files into the FAT32 image using mcopy (no mount needed)
    info "Copying files into FAT32 partition (mcopy)"
    export MTOOLS_SKIP_CHECK=1
    mcopy -i "$part_img" -s -p -m -v "${staging}"/* ::

    # Splice the FAT32 partition into the final image at the right offset
    info "Writing FAT32 partition into image"
    dd if="$part_img" of="$img" bs=512 seek="${PART_START_SECTOR}" conv=notrunc

    # Clean up temporary partition image
    rm -f "$part_img"

    info "Image ready: ${img}"
}

# --- Main ---
main() {
    check_deps

    info "Building Alpine Linux image for Banana Pi M5"
    info "Alpine ${ALPINE_RELEASE} | U-Boot ${UBOOT_TAG} | Image ${IMAGE_SIZE_MB} MiB"
    download_alpine
    build_uboot
    build_fip
    create_overlay
    create_image

    info "Done! Flash with:"
    info "  sudo dd if=${OUTPUT_DIR}/${IMAGE_NAME} of=/dev/sdX bs=1M status=progress"
}

main "$@"
