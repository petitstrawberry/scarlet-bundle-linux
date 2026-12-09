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
# The libraries are redistributed, so the Ubuntu source packages of the exact
# binary versions are packaged beside them. Fetching those needs deb-src
# entries in APT's sources; versions the mirror has dropped are taken from
# Launchpad.
#
# Produces, in ARTIFACT_DIR:
#   crosvm-aarch64.tar.zst          ./usr/bin/crosvm, the libraries, docs
#   crosvm-sources-aarch64.tar.zst  the libraries' Ubuntu source packages
#   crosvm-sources-aarch64.toml     which source package each library is from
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
declare -A library_package=()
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
    library_package["${library}"]="${package}"
done < <(ldd "${binary}" | grep -o '/[^ ]*' | sort -u)

runtime_doc="${stage}/usr/share/doc/crosvm/runtime"
mkdir -p "${runtime_doc}"
packages="$(printf '%s\n' "${library_package[@]}" | sort -u)"
for package in ${packages}; do
    mkdir -p "${runtime_doc}/${package}"
    cp "/usr/share/doc/${package}/copyright" "${runtime_doc}/${package}/copyright"
    dpkg-query -W -f '${Package} ${Version} ${source:Package} ${source:Version}\n' "${package}" \
        >> "${runtime_doc}/packages.txt"
done

# The source package of each library's exact binary version. APT verifies
# what it fetches against the signed archive index; a version the mirror has
# superseded is fetched from Launchpad and checked against its .dsc.
fetch_launchpad_source() {
    local source="$1" version="$2" dir="$3"
    local base="https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/${source}/${version}"
    local dsc="${source}_${version#*:}.dsc" sum file
    # The librarian drops long transfers; resume them.
    local curl=(curl -fsSL --retry 8 --retry-all-errors --retry-delay 5 -C -)
    "${curl[@]}" "${base}/${dsc}" -o "${dir}/${dsc}"
    while read -r sum _ file; do
        "${curl[@]}" "${base}/${file}" -o "${dir}/${file}"
        echo "${sum}  ${dir}/${file}" | sha256sum -c --quiet -
    done < <(sed -n '/^Checksums-Sha256:/,/^[^ ]/{/^ /p}' "${dir}/${dsc}")
}

sources_stage="${WORKDIR}/crosvm-sources-aarch64"
sources_toml="${ARTIFACT_DIR}/crosvm-sources-aarch64.toml"
rm -rf "${sources_stage}"
mkdir -p "${sources_stage}" "${ARTIFACT_DIR}"
: > "${sources_toml}"
while read -r package version source source_version; do
    dir="${source}_${source_version#*:}"
    if [[ ! -d "${sources_stage}/${dir}" ]]; then
        mkdir -p "${sources_stage}/${dir}"
        if ! (cd "${sources_stage}/${dir}" &&
              apt-get source --download-only -qq "${source}=${source_version}"); then
            echo "APT has no ${source} ${source_version}; fetching it from Launchpad" >&2
            rm -f "${sources_stage}/${dir}"/*
            fetch_launchpad_source "${source}" "${source_version}" "${sources_stage}/${dir}"
        fi
    fi
    libraries=()
    for library in "${!library_package[@]}"; do
        [[ "${library_package[${library}]}" == "${package}" ]] && libraries+=("\"${library}\"")
    done
    {
        printf '[[sources.packages]]\n'
        printf 'binary = "%s"\nbinary_version = "%s"\n' "${package}" "${version}"
        printf 'source = "%s"\nsource_version = "%s"\n' "${source}" "${source_version}"
        printf 'path = "%s"\n' "${dir}"
        printf 'libraries = [%s]\n\n' "$(printf '%s\n' "${libraries[@]}" | sort | paste -sd, - | sed 's/,/, /g')"
    } >> "${sources_toml}"
done < "${runtime_doc}/packages.txt"
cp "${runtime_doc}/packages.txt" "${sources_toml}" "${sources_stage}/"

normalized_tar() {
    tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner \
        --pax-option=delete=atime,delete=ctime -C "${WORKDIR}" -cf - "$1"
}
normalized_tar crosvm-aarch64 | \
    zstd -q --no-progress -19 -T0 -f -o "${ARTIFACT_DIR}/crosvm-aarch64.tar.zst"
# Source packages are compressed already.
normalized_tar crosvm-sources-aarch64 | \
    zstd -q --no-progress -3 -T0 -f -o "${ARTIFACT_DIR}/crosvm-sources-aarch64.tar.zst"
echo "Packaged crosvm: ${ARTIFACT_DIR}/crosvm-aarch64.tar.zst"
echo "Packaged its runtime sources: ${ARTIFACT_DIR}/crosvm-sources-aarch64.tar.zst"
