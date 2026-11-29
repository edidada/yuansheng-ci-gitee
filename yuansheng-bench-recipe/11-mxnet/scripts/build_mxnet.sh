#!/usr/bin/env bash
# Build archived Apache MXNet natively for RISC-V64 or ARM64 using the upstream CPU/OpenBLAS no-TVM lineage.
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
MXNET_BUILD_TYPE="${MXNET_BUILD_TYPE:-Release}"
MXNET_MAKE_JOBS="${MXNET_MAKE_JOBS:-32}"
MXNET_CLEAN_BUILD="${MXNET_CLEAN_BUILD:-1}"
MXNET_COMPAT_SITE_DIR="${MXNET_COMPAT_SITE_DIR:-/workspace}"
CC="${CC:-gcc-15}"
CXX="${CXX:-g++-15}"
CFLAGS="${CFLAGS:--O2 -g -fno-omit-frame-pointer}"
ARCH_CFLAGS="${ARCH_CFLAGS:-}"
LDFLAGS="${LDFLAGS:--Wl,--build-id}"

mkdir -p "$RESULTS_DIR"
command -v gcc-15 >/dev/null 2>&1 || { echo "ERROR: base image must provide gcc-15"; exit 1; }
command -v g++-15 >/dev/null 2>&1 || { echo "ERROR: base image must provide g++-15"; exit 1; }

check_c_header() {
    local header="$1" package="$2"
    local -a include_flags=()
    if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists "$package"; then
        read -r -a include_flags <<<"$(pkg-config --cflags "$package")"
    fi
    printf '#include <%s>\n' "$header" \
        | "$CC" "${include_flags[@]}" -E -x c - >/dev/null 2>&1
}

install_missing_tools() {
    local missing_packages=""
    command -v cmake >/dev/null 2>&1 || missing_packages="$missing_packages cmake"
    command -v ninja >/dev/null 2>&1 || missing_packages="$missing_packages ninja-build"
    command -v "$CC" >/dev/null 2>&1 || { echo "ERROR: required compiler missing: $CC"; exit 1; }
    command -v "$CXX" >/dev/null 2>&1 || { echo "ERROR: required compiler missing: $CXX"; exit 1; }
    command -v gfortran >/dev/null 2>&1 || missing_packages="$missing_packages gcc-gfortran"
    command -v python3 >/dev/null 2>&1 || missing_packages="$missing_packages python3 python3-devel"
    python3 -c 'import requests' >/dev/null 2>&1 || missing_packages="$missing_packages python3-requests"
    command -v perf >/dev/null 2>&1 || missing_packages="$missing_packages perf"
    readelf --version >/dev/null 2>&1 || missing_packages="$missing_packages elfutils-debuginfod-client"
    check_c_header openblas_config.h openblas || missing_packages="$missing_packages openblas-devel"
    check_c_header lapacke.h lapacke || missing_packages="$missing_packages lapack-devel"
    if [ -z "$missing_packages" ]; then
        return 0
    fi
    local arch repository_path mirror
    arch=$(uname -m)
    case "$arch" in
        riscv64) repository_path="riscv64/rva20/riscv64" ;;
        aarch64) repository_path="aarch64" ;;
        *) echo "ERROR: native riscv64 or aarch64 required, got $arch"; exit 1 ;;
    esac
    mirror="https://repo.huaweicloud.com/openeuler/openEuler-24.03-LTS-SP3"
    echo "Installing missing MXNet dependencies via Huawei mirror:$missing_packages"
    timeout -k 60s 600 dnf install -y --nogpgcheck \
        --repofrompath=hw-os,"$mirror/OS/$repository_path" \
        --repofrompath=hw-everything,"$mirror/everything/$repository_path" \
        --repofrompath=hw-update,"$mirror/update/$repository_path" \
        --disablerepo="*" --enablerepo=hw-os --enablerepo=hw-everything --enablerepo=hw-update \
        --setopt=timeout=120 --setopt=retries=5 --setopt=install_weak_deps=False \
        $missing_packages git make patch which findutils binutils libcurl-devel \
        libjpeg-turbo-devel libpng-devel libtiff-devel libffi-devel openssl-devel \
        python3-pip python3-numpy python3-scipy python3-pytest
}

install_missing_tools
for tool in cmake ninja "$CC" "$CXX" gfortran python3 perf readelf ldd; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: required tool missing: $tool"; exit 1; }
done
if ! readelf --version >/dev/null 2>&1; then
    echo "ERROR: readelf cannot start; install elfutils-debuginfod-client for libdebuginfod.so.1" >&2
    exit 1
fi
python3 -c 'import requests' >/dev/null 2>&1 || { echo "ERROR: Python requests is required by MXNet Gluon"; exit 1; }
arch=$(uname -m)
case "$arch" in
    riscv64|aarch64) ;;
    *) echo "ERROR: native riscv64 or aarch64 required, got $arch"; exit 1 ;;
esac
FULL_CFLAGS="$CFLAGS${ARCH_CFLAGS:+ $ARCH_CFLAGS}"
gcc_major=$("$CC" -dumpfullversion -dumpversion | cut -d. -f1)
if ! [[ "$gcc_major" =~ ^[0-9]+$ ]] || [ "$gcc_major" -lt 15 ]; then
    echo "ERROR: GCC major version must be >= 15"
    exit 1
fi
[[ "$MXNET_MAKE_JOBS" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: MXNET_MAKE_JOBS must be positive"; exit 1; }
[[ "$MXNET_CLEAN_BUILD" =~ ^[01]$ ]] || { echo "ERROR: MXNET_CLEAN_BUILD must be 0 or 1"; exit 1; }
[ -f "$SOURCE_DIR/CMakeLists.txt" ] || { echo "ERROR: MXNet source missing: $SOURCE_DIR"; exit 1; }
[ -f "$SOURCE_DIR/3rdparty/dmlc-core/CMakeLists.txt" ] || {
    echo "ERROR: MXNet submodules are not initialized: 3rdparty/dmlc-core missing"
    exit 1
}
if ! check_c_header openblas_config.h openblas; then
    echo "ERROR: OpenBLAS headers are missing"
    exit 1
fi
if ! check_c_header lapacke.h lapacke; then
    echo "ERROR: LAPACKE headers are missing"
    exit 1
fi
ldconfig_output=$(ldconfig -p 2>/dev/null) || {
    echo "ERROR: unable to query the dynamic linker cache"
    exit 1
}
grep -q libopenblas <<<"$ldconfig_output" || { echo "ERROR: OpenBLAS library is missing"; exit 1; }

if [ "$MXNET_CLEAN_BUILD" = "1" ] && [ -d "$BUILD_DIR" ]; then
    case "$BUILD_DIR" in
        /workspace/build|/workspace/build/*) ;;
        *) echo "ERROR: refusing to clean unsafe BUILD_DIR: $BUILD_DIR"; exit 1 ;;
    esac
    rm -rf -- "$BUILD_DIR"
fi
mkdir -p "$BUILD_DIR"

CMAKE_ARGS=(
    -G Ninja
    -DCMAKE_BUILD_TYPE="$MXNET_BUILD_TYPE"
    -DCMAKE_C_COMPILER="$CC"
    -DCMAKE_CXX_COMPILER="$CXX"
    -DCMAKE_C_FLAGS_RELEASE="$FULL_CFLAGS -DNDEBUG"
    -DCMAKE_CXX_FLAGS_RELEASE="$FULL_CFLAGS -DNDEBUG"
    -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS"
    -DUSE_CUDA=OFF
    -DUSE_TVM_OP=OFF
    -DUSE_BLAS=Open
    -DUSE_ONEDNN=OFF
    -DUSE_OPENCV=OFF
    -DUSE_LAPACK=ON
    -DUSE_OPENMP=ON
    -DUSE_SSE=OFF
    -DUSE_F16C=OFF
    -DUSE_DIST_KVSTORE=OFF
    -DBUILD_CPP_EXAMPLES=OFF
    -DBUILD_CYTHON_MODULES=OFF
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    "$SOURCE_DIR"
)

{
    echo "source_dir=$SOURCE_DIR"
    echo "build_dir=$BUILD_DIR"
    echo "library=$BUILD_DIR/libmxnet.so"
    echo "architecture=$arch"
    echo "cc=$CC"
    echo "cxx=$CXX"
    echo "cflags=$CFLAGS"
    echo "arch_cflags=$ARCH_CFLAGS"
    echo "full_cflags=$FULL_CFLAGS"
    echo "ldflags=$LDFLAGS"
    echo "build_type=$MXNET_BUILD_TYPE"
    echo "jobs=$MXNET_MAKE_JOBS"
    echo "compatibility_adapter=sitecustomize-legacy-numpy-aliases"
    printf 'cmake_args='; printf '%q ' "${CMAKE_ARGS[@]}"; echo
    echo "gcc_version=$("$CC" --version | head -1)"
    echo "gxx_version=$("$CXX" --version | head -1)"
    echo "cmake_version=$(cmake --version | head -1)"
    echo "ninja_version=$(ninja --version)"
    python3 - <<'PY'
import importlib.metadata as metadata
import platform
print(f"python_version={platform.python_version()}")
for name in ("numpy", "scipy", "pytest"):
    try:
        print(f"{name}_version={metadata.version(name)}")
    except metadata.PackageNotFoundError:
        print(f"{name}_version=missing")
PY
} | tee "$RESULTS_DIR/mxnet-build-config.txt"

cmake -S "$SOURCE_DIR" -B "$BUILD_DIR" "${CMAKE_ARGS[@]}"
cmake --build "$BUILD_DIR" --target mxnet --parallel "$MXNET_MAKE_JOBS"
test -s "$BUILD_DIR/libmxnet.so" || { echo "ERROR: libmxnet.so was not built"; exit 1; }
cp "$RESULTS_DIR/mxnet-build-config.txt" "$BUILD_DIR/mxnet_build.env"

readelf -h "$BUILD_DIR/libmxnet.so" | tee "$RESULTS_DIR/mxnet-readelf-h.txt"
readelf -A "$BUILD_DIR/libmxnet.so" | tee "$RESULTS_DIR/mxnet-readelf-A.txt"
ldd "$BUILD_DIR/libmxnet.so" | tee "$RESULTS_DIR/mxnet-ldd.txt"
MXNET_LIBRARY_PATH="$BUILD_DIR/libmxnet.so" \
PYTHONPATH="$MXNET_COMPAT_SITE_DIR:$SOURCE_DIR/python:$SOURCE_DIR${PYTHONPATH:+:$PYTHONPATH}" \
python3 - <<'PY' | tee "$RESULTS_DIR/mxnet-import-smoke.txt"
import mxnet
import numpy
print("mxnet", mxnet.__version__)
print("numpy", numpy.__version__)
print(mxnet.nd.ones((2, 2)).asnumpy())
PY
echo "MXNet native $arch build completed: $BUILD_DIR/libmxnet.so"
