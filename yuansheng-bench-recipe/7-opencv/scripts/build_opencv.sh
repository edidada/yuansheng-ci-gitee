#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
INSTALL_DIR="${INSTALL_DIR:-/workspace/install}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
OPENCV_MAKE_JOBS="${OPENCV_MAKE_JOBS:-16}"

CFLAGS="${CFLAGS:--O2 -g -fno-omit-frame-pointer}"
ARCH_CFLAGS="${ARCH_CFLAGS:-}"
LDFLAGS="${LDFLAGS:--Wl,--build-id}"
CC="${CC:-gcc}"
CXX="${CXX:-g++}"
FULL_CFLAGS="${CFLAGS} ${ARCH_CFLAGS}"

OPENCV_TEST_DATA_DIR="${OPENCV_TEST_DATA_DIR:-/workspace/opencv_extra}"

BUILD_LIST="core,imgproc,dnn,features2d,flann,highgui,imgcodecs,ml,objdetect,photo,stitching,video,videoio,calib3d,ts"

mkdir -p "$BUILD_DIR" "$INSTALL_DIR" "$RESULTS_DIR"

# Ensure build tools are available (container may have been restarted, skipping install_deps)
_install_tool() {
    local tool="$1"
    echo "OpenCV build: $tool not found; installing via Huawei mirror"
    local ARCH; ARCH=$(uname -m)
    local RP; case "$ARCH" in riscv64) RP="riscv64/rva20/riscv64";; aarch64) RP="aarch64";; x86_64) RP="x86_64";; esac
    local HW="https://repo.huaweicloud.com/openeuler/openEuler-24.03-LTS-SP3"
    timeout -k 60s 600 dnf install -y --nogpgcheck \
        --repofrompath=hw-os,"$HW/OS/$RP" --repofrompath=hw-everything,"$HW/everything/$RP" --repofrompath=hw-update,"$HW/update/$RP" \
        --disablerepo="*" --enablerepo=hw-os --enablerepo=hw-everything --enablerepo=hw-update \
        --setopt=timeout=120 --setopt=retries=5 --setopt=install_weak_deps=False \
        "$tool" || true
}
for tool in cmake make git; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        _install_tool "$tool"
    fi
done
command -v cmake >/dev/null 2>&1 || { echo "ERROR: cmake still missing"; exit 1; }
command -v make >/dev/null 2>&1 || { echo "ERROR: make still missing"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "ERROR: git still missing"; exit 1; }

echo "============================================"
echo "OpenCV Build Configuration"
echo "============================================"
echo "SOURCE_DIR:           $SOURCE_DIR"
echo "BUILD_DIR:            $BUILD_DIR"
echo "INSTALL_DIR:          $INSTALL_DIR"
echo "FULL_CFLAGS:          $FULL_CFLAGS"
echo "LDFLAGS:              $LDFLAGS"
echo "OPENCV_MAKE_JOBS:     $OPENCV_MAKE_JOBS"
echo "BUILD_LIST:           $BUILD_LIST"
echo "TEST_DATA_DIR:        $OPENCV_TEST_DATA_DIR"
echo "CC:                   $(command -v "$CC" || echo "$CC not found")"
echo "CXX:                  $(command -v "$CXX" || echo "$CXX not found")"
"$CC" --version | head -1
"$CXX" --version | head -1
test "$("$CC" -dumpversion | cut -d. -f1)" -ge "15"
echo "============================================"

if [ ! -f "$SOURCE_DIR/CMakeLists.txt" ]; then
    echo "ERROR: OpenCV source not found at $SOURCE_DIR"
    exit 1
fi

# The platform prepares opencv_extra through host-side checkout.resources.
# Builds and restarts must use that checkout without container network access.
if [ ! -d "$OPENCV_TEST_DATA_DIR/testdata" ]; then
    echo "ERROR: opencv_extra testdata not found at $OPENCV_TEST_DATA_DIR/testdata; prepare checkout.resources before building"
    exit 1
fi
echo "opencv_extra testdata ready at $OPENCV_TEST_DATA_DIR/testdata"

cd "$BUILD_DIR"
echo "Configuring OpenCV with CMake..."
cmake "$SOURCE_DIR" \
    -DCMAKE_C_COMPILER="$CC" \
    -DCMAKE_CXX_COMPILER="$CXX" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR" \
    -DCMAKE_C_FLAGS="$FULL_CFLAGS" \
    -DCMAKE_CXX_FLAGS="$FULL_CFLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS" \
    -DBUILD_LIST="$BUILD_LIST" \
    -DBUILD_PERF_TESTS=ON \
    -DBUILD_TESTS=ON \
    -DBUILD_EXAMPLES=OFF \
    -DBUILD_opencv_apps=OFF \
    -DBUILD_opencv_python3=OFF \
    -DBUILD_opencv_python2=OFF \
    -DBUILD_opencv_java=OFF \
    -DBUILD_opencv_js=OFF \
    -DBUILD_opencv_ts=ON \
    -DWITH_OPENCL=OFF \
    -DWITH_CUDA=OFF \
    -DWITH_1394=OFF \
    -DWITH_GSTREAMER=OFF \
    -DWITH_VTK=OFF \
    -DWITH_GTK=OFF \
    -DWITH_QT=OFF \
    -DOPENCV_TEST_DATA_PATH="$OPENCV_TEST_DATA_DIR/testdata" \
    -DENABLE_PIC=ON \
    -DCPU_BASELINE_DISABLE=ON \
    -DCV_DISABLE_OPTIMIZATION=OFF

echo "Building OpenCV (jobs=$OPENCV_MAKE_JOBS)..."
cmake --build "$BUILD_DIR" --parallel "$OPENCV_MAKE_JOBS"

echo "Listing built perf test binaries:"
find "$BUILD_DIR/bin" -name 'opencv_perf_*' -type f -print 2>/dev/null | sort || true

echo "Listing built accuracy test binaries:"
find "$BUILD_DIR/bin" -name 'opencv_test_*' -type f -print 2>/dev/null | sort || true

BIN_COUNT=$(find "$BUILD_DIR/bin" -name 'opencv_perf_*' -type f 2>/dev/null | wc -l)
if [ "$BIN_COUNT" -eq 0 ]; then
    echo "ERROR: No opencv_perf_* binaries found in $BUILD_DIR/bin"
    exit 1
fi
echo "Built $BIN_COUNT perf test binary(s)."

EXPECTED_TEST_MODULES=(calib3d core dnn features2d flann highgui imgcodecs imgproc ml objdetect photo stitching video videoio)
for module in "${EXPECTED_TEST_MODULES[@]}"; do
    test_bin="$BUILD_DIR/bin/opencv_test_$module"
    if [ ! -x "$test_bin" ]; then
        echo "ERROR: Required upstream CI accuracy test binary not found: $test_bin"
        exit 1
    fi
done
echo "Built ${#EXPECTED_TEST_MODULES[@]} required accuracy test binary(s)."

echo "OpenCV build completed."
