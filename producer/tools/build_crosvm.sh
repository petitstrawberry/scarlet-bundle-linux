#!/usr/bin/env bash
set -euo pipefail

# Build pinned upstream crosvm for Scarlet's Linux AArch64 environment and
# package it with the glibc shared libraries it loads.
#
# crosvm links glibc, not the musl of the Buildroot rootfs, so this runs on a
# native Linux/arm64 host (Ubuntu 24.04) with its own Rust toolchain instead
# of the Buildroot SDK. The archive holds one top-level directory; unpack it
# with strip_components = 1 at /systems/linux-aarch64, where Scarlet's crosvm
# images expect ./usr/bin/crosvm and the libraries at their absolute paths.
#
# Environment variables:
#  WORKDIR       - checkout and build directory, defaults to ../cache/work
#  ARTIFACT_DIR  - archive output directory, defaults to ../artifacts
#  CROSVM_SOURCE - existing clean checkout at CROSVM_REV (optional)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
BUNDLE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
: "${WORKDIR:=${BUNDLE_DIR}/cache/work}"
: "${ARTIFACT_DIR:=${BUNDLE_DIR}/artifacts}"
readonly CROSVM_REV=88c1385ccb8cb31e8e4d683f580c37057cfc4b48
readonly CROSVM_URL=https://chromium.googlesource.com/crosvm/crosvm
readonly FEATURES=default-no-sandbox

if [[ "$(uname -s)" != Linux || "$(uname -m)" != aarch64 ]]; then
    echo "build_crosvm.sh runs on a Linux/arm64 host (Ubuntu 24.04)." >&2
    exit 1
fi

source_dir="${CROSVM_SOURCE:-${WORKDIR}/crosvm}"
if [[ ! -d "${source_dir}/.git" ]]; then
    rm -rf "${source_dir}"
    git init -q "${source_dir}"
    git -C "${source_dir}" remote add origin "${CROSVM_URL}"
    git -C "${source_dir}" fetch -q --depth=1 origin "${CROSVM_REV}"
    git -C "${source_dir}" checkout -q --detach "${CROSVM_REV}"
    git -C "${source_dir}" submodule update -q --init --depth=1 third_party/minijail
fi
if [[ "$(git -C "${source_dir}" rev-parse HEAD)" != "${CROSVM_REV}" ||
      -n "$(git -C "${source_dir}" status --porcelain)" ]]; then
    echo "crosvm checkout must be clean and at ${CROSVM_REV}: ${source_dir}" >&2
    exit 1
fi

(cd "${source_dir}" && cargo build --locked --release --no-default-features --features "${FEATURES}")
binary="${source_dir}/target/release/crosvm"

stage="${WORKDIR}/crosvm-aarch64"
rm -rf "${stage}"
mkdir -p "${stage}/usr/bin" "${stage}/usr/share/doc/crosvm"
cp "${binary}" "${stage}/usr/bin/crosvm"
cp "${source_dir}/LICENSE" "${stage}/usr/share/doc/crosvm/LICENSE"
printf '%s\n' "${CROSVM_REV}" > "${stage}/usr/share/doc/crosvm/revision"
printf '%s\n' "--no-default-features --features ${FEATURES}" > "${stage}/usr/share/doc/crosvm/features"

# Each library at the path the binary loads it from, with the copyright of
# the Ubuntu package that ships it and that package's exact version.
packages=()
while read -r library; do
    target="${stage}/${library#/}"
    mkdir -p "$(dirname "${target}")"
    cp -L "${library}" "${target}"
    # With merged /usr, dpkg records a file under either spelling.
    resolved="$(readlink -f "${library}")"
    package=""
    for candidate in "${library}" "${resolved}" "${resolved#/usr}" "/usr${library}"; do
        # Diversion lines name the diverting package in prose; skip them.
        owner="$(dpkg -S "${candidate}" 2>/dev/null | grep -v '^diversion ' | head -n1)" || true
        if [[ -n "${owner}" ]]; then
            package="${owner%%:*}"
            break
        fi
    done
    if [[ -z "${package}" ]]; then
        echo "no Ubuntu package owns ${library}" >&2
        exit 1
    fi
    packages+=("${package}")
done < <(ldd "${binary}" | grep -o '/[^ ]*' | sort -u)

runtime_doc="${stage}/usr/share/doc/crosvm/runtime"
mkdir -p "${runtime_doc}"
for package in $(printf '%s\n' "${packages[@]}" | sort -u); do
    mkdir -p "${runtime_doc}/${package}"
    cp "/usr/share/doc/${package}/copyright" "${runtime_doc}/${package}/copyright"
    dpkg-query -W -f '${Package} ${Version} ${source:Package} ${source:Version}\n' "${package}" \
        >> "${runtime_doc}/packages.txt"
done

mkdir -p "${ARTIFACT_DIR}"
tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner \
    --pax-option=delete=atime,delete=ctime \
    -C "${WORKDIR}" -cf - crosvm-aarch64 | \
    zstd -q --no-progress -19 -T0 -f -o "${ARTIFACT_DIR}/crosvm-aarch64.tar.zst"
echo "Packaged crosvm: ${ARTIFACT_DIR}/crosvm-aarch64.tar.zst"
