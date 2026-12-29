#!/bin/bash
# Cross-compile the debs for another architecture, with this image's native
# toolchain. Emulating the whole build under QEMU takes hours.
#
# Usage: cross_build.sh <arch>. Runs in a trixiebuild container, and leaves
# its output in build-trixie/ as the image's build_binary_package.sh does.
set -euo pipefail

ARCH=$1
SRC=$(pwd)
OUT="${SRC}/build-trixie"

export DEBIAN_FRONTEND=noninteractive
# The amd64 build runs the tests.
export DEB_BUILD_OPTIONS=nocheck
# Its links to the cross compilers appear when crossbuild-essential is installed.
export PATH="/usr/lib/ccache:${PATH}"

echo "--- Installing ${ARCH} build dependencies ..."
dpkg --add-architecture "${ARCH}"
apt-get update -q
apt-get install -y -q --no-install-recommends "crossbuild-essential-${ARCH}"
apt-get build-dep -y -q --no-install-recommends -a "${ARCH}" ./

echo "--- Cross-compiling for ${ARCH} ..."
mkdir -p /tmp/build.tmp
cp -a "${SRC}" /tmp/build.tmp/code
mkdir -p "${OUT}"
cd /tmp/build.tmp/code
dpkg-buildpackage -a"${ARCH}" -b -uc -us "-j${KX_BUILD_JOBS:-8}" 2>&1 | tee "${OUT}/trixiebuild.log"

find /tmp/build.tmp -maxdepth 1 -type f -exec cp -t "${OUT}" {} +

echo "--- Checking the packages are for ${ARCH} ..."
for deb in "${OUT}"/*.deb; do
  deb_arch=$(dpkg-deb -f "${deb}" Architecture)
  echo "$(basename "${deb}"): ${deb_arch}"
  case "${deb_arch}" in
    "${ARCH}" | all) ;;
    *) exit 1 ;;
  esac
done
