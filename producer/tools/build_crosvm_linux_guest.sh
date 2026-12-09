#!/usr/bin/env bash
set -euo pipefail

# Build the Linux guest that Scarlet's crosvm Linux fixture boots: a pinned
# Linux 6.12 arm64 Image and a static BusyBox for its initramfs. Scarlet
# assembles the initramfs itself around its own init script.
#
# Runs on a native Linux/arm64 host (Ubuntu 24.04), like build_crosvm.sh.
# Both are GPL-2.0, so the exact sources and configurations are packaged
# beside the binaries.
#
# Produces, in ARTIFACT_DIR:
#   crosvm-linux-guest-aarch64.tar.zst          ./guest/{Image,busybox}, configs
#   crosvm-linux-guest-sources-aarch64.tar.zst  source tarballs and configs
#
# Environment variables:
#  WORKDIR       - download and build directory, defaults to ../cache/work
#  ARTIFACT_DIR  - archive output directory, defaults to ../artifacts

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
BUNDLE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
: "${WORKDIR:=${BUNDLE_DIR}/cache/work}"
: "${ARTIFACT_DIR:=${BUNDLE_DIR}/artifacts}"
readonly LINUX_VERSION=6.12
readonly LINUX_SHA256=b1a2562be56e42afb3f8489d4c2a7ac472ac23098f1ef1c1e40da601f54625eb
readonly BUSYBOX_VERSION=1.36.1
readonly BUSYBOX_SHA256=b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314

if [[ "$(uname -s)" != Linux || "$(uname -m)" != aarch64 ]]; then
    echo "build_crosvm_linux_guest.sh runs on a Linux/arm64 host (Ubuntu 24.04)." >&2
    exit 1
fi

downloads="${WORKDIR}/crosvm-linux-guest-downloads"
mkdir -p "${downloads}"
fetch() {
    local url="$1" sha256="$2" file="${downloads}/$(basename "$1")"
    if [[ ! -f "${file}" ]] || ! echo "${sha256}  ${file}" | sha256sum -c --quiet -; then
        curl -fL --retry 3 "${url}" -o "${file}"
        echo "${sha256}  ${file}" | sha256sum -c --quiet -
    fi
}
fetch "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${LINUX_VERSION}.tar.xz" "${LINUX_SHA256}"
fetch "https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2" "${BUSYBOX_SHA256}"

build="${WORKDIR}/crosvm-linux-guest-build"
rm -rf "${build}"
mkdir -p "${build}"
tar -xJf "${downloads}/linux-${LINUX_VERSION}.tar.xz" -C "${build}"
tar -xjf "${downloads}/busybox-${BUSYBOX_VERSION}.tar.bz2" -C "${build}"

linux="${build}/linux-${LINUX_VERSION}"
make -C "${linux}" ARCH=arm64 defconfig
"${linux}/scripts/config" --file "${linux}/.config" \
    --enable SERIAL_8250 --enable SERIAL_8250_CONSOLE --enable SERIAL_OF_PLATFORM \
    --enable PCI_HOST_GENERIC --enable VIRTIO_PCI --enable VIRTIO_BLK --enable VIRTIO_MMIO \
    --enable BLK_DEV_INITRD --enable DEVTMPFS --enable DEVTMPFS_MOUNT --enable EXT4_FS \
    --enable IKCONFIG --enable IKCONFIG_PROC \
    --disable DEBUG_INFO --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT --disable DEBUG_INFO_BTF
make -C "${linux}" ARCH=arm64 olddefconfig
KBUILD_BUILD_TIMESTAMP='1970-01-01' KBUILD_BUILD_USER=scarlet KBUILD_BUILD_HOST=scarlet \
    make -C "${linux}" ARCH=arm64 -j"$(nproc)" Image

# A static BusyBox. tc is off: it needs CBQ definitions that kernel headers
# since 6.8 no longer provide.
busybox="${build}/busybox-${BUSYBOX_VERSION}"
make -C "${busybox}" defconfig
sed -i -e 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' -e 's/^CONFIG_TC=y/# CONFIG_TC is not set/' \
    "${busybox}/.config"
make -C "${busybox}" oldconfig < /dev/null > /dev/null
make -C "${busybox}" -j"$(nproc)" busybox
file "${busybox}/busybox" | grep -q 'statically linked'

stage="${WORKDIR}/crosvm-linux-guest-aarch64"
rm -rf "${stage}"
mkdir -p "${stage}/guest" "${stage}/usr/share/doc/crosvm-linux-guest"
cp "${linux}/arch/arm64/boot/Image" "${stage}/guest/Image"
cp "${busybox}/busybox" "${stage}/guest/busybox"
doc="${stage}/usr/share/doc/crosvm-linux-guest"
cp "${linux}/.config" "${doc}/linux.config"
cp "${busybox}/.config" "${doc}/busybox.config"
cp "${linux}/COPYING" "${doc}/linux-COPYING"
cp "${busybox}/LICENSE" "${doc}/busybox-LICENSE"
printf 'linux %s %s\nbusybox %s %s\n' "${LINUX_VERSION}" "${LINUX_SHA256}" \
    "${BUSYBOX_VERSION}" "${BUSYBOX_SHA256}" > "${doc}/sources.txt"
dpkg-query -W -f '${Package} ${Version}\n' gcc libc6-dev > "${doc}/build-packages.txt"

sources="${WORKDIR}/crosvm-linux-guest-sources-aarch64"
rm -rf "${sources}"
mkdir -p "${sources}"
cp "${downloads}/linux-${LINUX_VERSION}.tar.xz" "${downloads}/busybox-${BUSYBOX_VERSION}.tar.bz2" \
    "${doc}/linux.config" "${doc}/busybox.config" "${doc}/sources.txt" "${sources}/"

mkdir -p "${ARTIFACT_DIR}"
for name in crosvm-linux-guest-aarch64 crosvm-linux-guest-sources-aarch64; do
    level=-19
    [[ "${name}" == *sources* ]] && level=-3
    tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner \
        --pax-option=delete=atime,delete=ctime \
        -C "${WORKDIR}" -cf - "${name}" | \
        zstd -q --no-progress "${level}" -T0 -f -o "${ARTIFACT_DIR}/${name}.tar.zst"
done
echo "Packaged the crosvm Linux guest in ${ARTIFACT_DIR}"
