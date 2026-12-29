#!/bin/bash
#
# Build GDAL Python wheel against installed libgdal from deb packages.
# Runs inside kx-base-py314-build container via docker plugin.
#
# Expects deb artifacts to be downloaded (via artifacts plugin) into build-*/.
# Installs the debs, runs SWIG to generate Python bindings, then builds a
# wheel that links against the installed libgdal.
#
# With CROSS_ARCH=arm64, cross-compiles the wheel in an amd64 container. The
# arm64 debs are only unpacked, for their headers and libgdal, so nothing from
# them gets run.
#
set -eu

if [ -n "${KX_BUILD_DEBUG-}" ]; then
  set -x
fi

# Newer kx-base-py314-build images ship python at /usr/bin/python3.14 rather
# than in /opt/python. Prefer /opt/python when present, else fall back.
PYTHON=/opt/python/bin/python3
if [ ! -x "${PYTHON}" ]; then
  PYTHON=/usr/bin/python3.14
fi
if [ ! -x "${PYTHON}" ]; then
  echo "No usable python3.14 found (tried /opt/python/bin/python3 and ${PYTHON})" >&2
  exit 1
fi
echo "Using python: ${PYTHON} ($(${PYTHON} -V 2>&1))"

SRCDIR=/src
WORKDIR=$(mktemp -d)

echo "--- Installing GDAL deb packages ..."
# kx-proposed carries pgdg builds of PROJ and GEOS, newer than the ones GDAL is
# built against. Left alone, apt picks those libraries, can't then install
# libproj-dev/libgeos-dev (each wants its own exact library version), and
# removes libgdal-dev, taking gdal-config with it.
cat >/etc/apt/preferences.d/kx-gdal-wheel <<'PIN'
Package: *
Pin: release l=kx-proposed trixie
Pin-Priority: 100
PIN
CROSS_ENV=()
BUILD_EXT_ARGS=()
if [ "${CROSS_ARCH-}" = arm64 ]; then
  SYSROOT="${WORKDIR}/sysroot"
  TRIPLET=aarch64-linux-gnu
  mkdir -p "${SYSROOT}" "${WORKDIR}/debs"

  dpkg --add-architecture arm64
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends "g++-${TRIPLET}"
  # Python's arm64 headers and build settings.
  (cd "${WORKDIR}/debs" && apt-get download -q libpython-3.14-dev:arm64 libpython-3.14-minimal:arm64)
  for deb in "${WORKDIR}"/debs/*.deb "${SRCDIR}"/build-*/libgdal*_arm64.deb; do
    case "${deb}" in *-dbgsym_*) continue ;; esac
    dpkg-deb -x "${deb}" "${SYSROOT}"
  done

  # On PATH, because setup.py drops its --gdal-config option when bdist_wheel
  # sets up build_ext again to list the sources.
  ln -s "${SYSROOT}/usr/bin/gdal-config" /usr/local/bin/gdal-config

  # Make setuptools compile, link and name everything for arm64.
  cp "${SYSROOT}/usr/lib/python3.14/_sysconfigdata__linux_${TRIPLET}.py" "${WORKDIR}/"
  CROSS_ENV=(
    "PYTHONPATH=${WORKDIR}"
    "_PYTHON_HOST_PLATFORM=linux-aarch64"
    "_PYTHON_SYSCONFIGDATA_NAME=_sysconfigdata__linux_${TRIPLET}"
    "CC=${TRIPLET}-gcc"
    "CXX=${TRIPLET}-g++"
  )
  BUILD_EXT_ARGS=(
    build_ext
    "--include-dirs=${SYSROOT}/usr/include/gdal:${SYSROOT}/usr/include/python3.14:${SYSROOT}/usr/include"
    "--library-dirs=${SYSROOT}/usr/lib/${TRIPLET}"
  )
else
  apt-get update -qq
  # apt rather than dpkg -i, so an unsatisfiable dependency fails here and says why.
  apt-get install -y -qq --no-install-recommends ${SRCDIR}/build-*/*.deb
fi

echo "--- Installing build dependencies ..."
apt-get install -y -qq swig

echo "--- Installing Python build dependencies ..."
${PYTHON} -m pip install --quiet --index-url https://pypi.org/simple/ numpy setuptools wheel

echo "--- Generating SWIG wrappers ..."
SWIG_ARGS="-Wall -I${SRCDIR}/swig/include -I${SRCDIR}/swig/include/python -I${SRCDIR}/swig/include/python/docs -threads -relativeimport"

SWIG_VERSION=$(swig -version | grep "SWIG Version" | awk '{print $3}')
if dpkg --compare-versions "${SWIG_VERSION}" lt "4.1"; then
  SWIG_ARGS="${SWIG_ARGS} -py3"
fi

mkdir -p "${WORKDIR}/extensions" "${WORKDIR}/osgeo"

swig ${SWIG_ARGS} -python -outdir "${WORKDIR}/osgeo" \
  -o "${WORKDIR}/extensions/gdalconst_wrap.c" \
  "${SRCDIR}/swig/include/gdalconst.i"

for mod in gdal ogr osr gnm; do
  swig ${SWIG_ARGS} -c++ -python -outdir "${WORKDIR}/osgeo" \
    -o "${WORKDIR}/extensions/${mod}_wrap.cpp" \
    "${SRCDIR}/swig/include/${mod}.i"
done

swig ${SWIG_ARGS} -I${SRCDIR}/gdal -c++ -python -outdir "${WORKDIR}/osgeo" \
  -o "${WORKDIR}/extensions/gdal_array_wrap.cpp" \
  "${SRCDIR}/swig/include/gdal_array.i"

echo "--- Patching SWIG output ..."
for f in "${WORKDIR}/extensions"/*.cpp "${WORKDIR}/extensions"/*.c; do
  cmake -DFILE="$f" -P "${SRCDIR}/swig/python/modify_cpp_files.cmake"
done

echo "--- Setting up wheel build directory ..."
cp "${SRCDIR}/swig/python/osgeo/__init__.py" "${WORKDIR}/osgeo/"
cp "${SRCDIR}/swig/python/osgeo/gdalnumeric.py" "${WORKDIR}/osgeo/"
ln -s "${SRCDIR}/swig/python/gdal-utils" "${WORKDIR}/gdal-utils"
cp "${SRCDIR}/swig/python/README.rst" "${WORKDIR}/"
cp "${SRCDIR}/swig/python/pyproject.toml" "${WORKDIR}/"

BASE_VERSION=$(cat "${SRCDIR}/VERSION")
PATCH=$(echo "${BASE_VERSION}" | cut -d. -f3)
NEXT_PATCH=$((PATCH + 1))
MAJOR_MINOR=$(echo "${BASE_VERSION}" | cut -d. -f1-2)
DEV_TIMESTAMP=$(git -C "${SRCDIR}" show -s --pretty=format:"%cd" --date=format:'%Y%m%d%H%M%S')
GDAL_VERSION="${MAJOR_MINOR}.${NEXT_PATCH}.dev${DEV_TIMESTAMP}"
echo "Wheel version: ${GDAL_VERSION}"

sed \
  -e "s|@GDAL_PYTHON_VERSION@|${GDAL_VERSION}|g" \
  -e "s|@PROJECT_BINARY_DIR@|/nonexistent|g" \
  -e "s|@PROJECT_SOURCE_DIR@|${SRCDIR}|g" \
  -e "s|@GDAL_LIB_DIR@||g" \
  -e "s|@GDAL_LIB_OUTPUT_NAME@|gdal|g" \
  -e "s|@GNM_ENABLED@|True|g" \
  -e "s|@CMAKE_OSX_SYSROOT@||g" \
  -e "s|extras_require={'numpy': \['numpy > 1.0.0'\]}|install_requires=['numpy>=2.0,<3']|g" \
  -e "s|gdal_python_version = \[int(x) for x in bindings_version.split('.')\]|gdal_python_version = [int(x) for x in bindings_version.split('.')[:3]]|g" \
  -e "s|if library_version_num < gdal_python_version:|if False:|g" \
  "${SRCDIR}/swig/python/setup.py.in" > "${WORKDIR}/setup.py"

echo "--- Building wheel ..."
cd "${WORKDIR}"
env "${CROSS_ENV[@]}" "${PYTHON}" setup.py "${BUILD_EXT_ARGS[@]}" bdist_wheel

if [ "${CROSS_ARCH-}" = arm64 ]; then
  for module in $(find build -name '*.so'); do
    case "${module}" in
      *".cpython-314-${TRIPLET}.so") ;;
      *) echo "${module} isn't named for arm64" >&2; exit 1 ;;
    esac
    if ! "${TRIPLET}-readelf" -h "${module}" | grep -q AArch64; then
      echo "${module} isn't built for arm64" >&2
      exit 1
    fi
  done
  ls dist/gdal-*-linux_aarch64.whl
fi

echo "--- Copying wheel to output ..."
mkdir -p "${SRCDIR}/dist"
cp "${WORKDIR}/dist"/gdal-*.whl "${SRCDIR}/dist/"

echo "Done. Wheel:"
ls -la "${SRCDIR}/dist"/gdal-*.whl
