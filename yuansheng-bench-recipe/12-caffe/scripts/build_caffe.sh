#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
PATCH_FILE="${CAFFE_PATCH_FILE:-/workspace/caffe-modern-riscv.patch.txt}"
CAFFE_BUILD_TYPE="${CAFFE_BUILD_TYPE:-Release}"
CAFFE_MAKE_JOBS="${CAFFE_MAKE_JOBS:-8}"
CC="${CC:-gcc-15}"
CXX="${CXX:-g++-15}"
CFLAGS="${CFLAGS:--O2 -g -fno-omit-frame-pointer}"
CXXFLAGS="${CXXFLAGS:-$CFLAGS}"
ARCH_CFLAGS="${ARCH_CFLAGS:-}"
LDFLAGS="${LDFLAGS:--Wl,--build-id}"

mkdir -p "$BUILD_DIR" "$RESULTS_DIR"
ARCH=$(uname -m)
case "$ARCH" in
    riscv64|aarch64) ;;
    *) echo "ERROR: native riscv64 or aarch64 required, got $ARCH" >&2; exit 1 ;;
esac
if [ "$ARCH" = aarch64 ]; then
    ARCH_CFLAGS=""
fi
FULL_CFLAGS="$CFLAGS $ARCH_CFLAGS"
FULL_CXXFLAGS="$CXXFLAGS $ARCH_CFLAGS"
[[ "$CAFFE_MAKE_JOBS" =~ ^(4|8|16)$ ]] || {
    echo "ERROR: CAFFE_MAKE_JOBS must be 4, 8, or 16"
    exit 1
}
for tool in "$CC" "$CXX" cmake make git python3; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: missing required tool: $tool"; exit 1; }
done
test -f "$SOURCE_DIR/CMakeLists.txt" || { echo "ERROR: Caffe source missing at $SOURCE_DIR"; exit 1; }
test -f "$PATCH_FILE" || { echo "ERROR: compatibility patch missing: $PATCH_FILE"; exit 1; }

echo "Phase 1/4: build configuration"
echo "SOURCE_DIR=$SOURCE_DIR"
echo "BUILD_DIR=$BUILD_DIR"
echo "RESULTS_DIR=$RESULTS_DIR"
echo "CC=$CC"
echo "CXX=$CXX"
echo "CFLAGS=$FULL_CFLAGS"
echo "CXXFLAGS=$FULL_CXXFLAGS"
echo "LDFLAGS=$LDFLAGS"
echo "CAFFE_BUILD_TYPE=$CAFFE_BUILD_TYPE"
echo "CAFFE_MAKE_JOBS=$CAFFE_MAKE_JOBS"
"$CC" --version | head -1
"$CXX" --version | head -1
cmake --version | head -1
python3 --version
"$CC" -dumpfullversion -dumpversion
test "$("$CC" -dumpversion | cut -d. -f1)" -ge 15 || { echo "ERROR: GCC 15 or newer required"; exit 1; }

echo "Phase 2/4: apply recipe-owned compatibility patch"
if git -C "$SOURCE_DIR" apply --reverse --check "$PATCH_FILE" >/dev/null 2>&1; then
    echo "Compatibility patch already applied"
elif git -C "$SOURCE_DIR" apply --check "$PATCH_FILE"; then
    git -C "$SOURCE_DIR" apply "$PATCH_FILE"
else
    echo "ERROR: caffe-modern-riscv.patch.txt does not apply cleanly"
    exit 1
fi

echo "Phase 3/4: configure and build Caffe once"
cmake -S "$SOURCE_DIR" -B "$BUILD_DIR" \
    -DCMAKE_C_COMPILER="$CC" \
    -DCMAKE_CXX_COMPILER="$CXX" \
    -DCMAKE_BUILD_TYPE="$CAFFE_BUILD_TYPE" \
    -DCMAKE_C_FLAGS="$FULL_CFLAGS" \
    -DCMAKE_CXX_FLAGS="$FULL_CXXFLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS" \
    -DCPU_ONLY=ON \
    -DUSE_CUDNN=OFF \
    -DUSE_NCCL=OFF \
    -DUSE_OPENCV=OFF \
    -DUSE_LMDB=ON \
    -DUSE_LEVELDB=ON \
    -DUSE_HDF5=ON \
    -DBLAS=Open \
    -DBUILD_python=ON \
    -DBUILD_python_layer=ON \
    -Dpython_version=3
cmake --build "$BUILD_DIR" --target all test.testbin --parallel "$CAFFE_MAKE_JOBS"

echo "Phase 4/4: verify CMake features and build artifacts"
CACHE="$BUILD_DIR/CMakeCache.txt"
test -f "$CACHE" || { echo "ERROR: CMakeCache.txt missing"; exit 1; }

require_cache_value() {
    local key="$1" value="$2"
    grep -Eq "^${key}:[^=]+=${value}$" "$CACHE" || {
        echo "ERROR: required CMake value ${key}=${value} not found"
        grep -E "^${key}:" "$CACHE" || true
        exit 1
    }
}

require_cache_match() {
    local label="$1" pattern="$2" matches
    matches=$(grep -Ei "$pattern" "$CACHE" || true)
    [ -n "$matches" ] || { echo "ERROR: CMake did not find $label"; exit 1; }
    printf '%s\n' "$matches" | grep -Eiv 'NOTFOUND' >/dev/null || {
        echo "ERROR: every CMake entry for $label is NOTFOUND"
        printf '%s\n' "$matches"
        exit 1
    }
}

require_cache_value CPU_ONLY ON
require_cache_value USE_NCCL OFF
require_cache_value USE_OPENCV OFF
require_cache_value USE_LMDB ON
require_cache_value USE_LEVELDB ON
require_cache_value USE_HDF5 ON
require_cache_value BUILD_python ON
require_cache_value BUILD_python_layer ON
require_cache_value python_version 3
require_cache_match OpenBLAS '(^|_)BLAS.*openblas|openblas.*(LIBRARY|INCLUDE)'
require_cache_match LMDB '^LMDB_.*(LIBRARY|INCLUDE)'
require_cache_match LevelDB '^LevelDB_.*(LIBRARY|INCLUDE)|^LEVELDB_.*(LIBRARY|INCLUDE)'
require_cache_match HDF5 '^HDF5_.*(LIBRARY|INCLUDE)'
require_cache_match Python '^PYTHON(_|3_).*(EXECUTABLE|INCLUDE|LIBRARY)'
require_cache_match NumPy 'NUMPY.*(INCLUDE|VERSION)'
require_cache_match Boost.Python 'Boost_.*PYTHON.*LIBRARY'

CAFFE_BIN="$BUILD_DIR/tools/caffe"
TEST_BIN="$BUILD_DIR/test/test.testbin"
test -x "$CAFFE_BIN" || { echo "ERROR: build/tools/caffe missing"; exit 1; }
test -x "$TEST_BIN" || { echo "ERROR: aggregate test.testbin missing"; exit 1; }
PYCAFFE_SO=$(find "$BUILD_DIR" "$SOURCE_DIR/python/caffe" -type f -name '_caffe*.so' -print -quit 2>/dev/null || true)
test -n "$PYCAFFE_SO" || { echo "ERROR: pycaffe _caffe extension missing"; exit 1; }

export PYTHONPATH="$BUILD_DIR/python:$SOURCE_DIR/python:${PYTHONPATH:-}"
python3 - <<'PY'
import platform
import sys
import caffe
import numpy
import google.protobuf

assert sys.version_info[:2] == (3, 11), sys.version
print("import caffe: OK")
print("python:", sys.version.replace("\n", " "))
print("numpy:", numpy.__version__)
print("protobuf:", google.protobuf.__version__)
print("architecture:", platform.machine())
PY

git -C "$SOURCE_DIR" rev-parse HEAD | tee "$RESULTS_DIR/caffe-source-commit.txt"
grep -E '^(CPU_ONLY|USE_CUDNN|USE_NCCL|USE_OPENCV|USE_LMDB|USE_LEVELDB|USE_HDF5|BUILD_python|BUILD_python_layer|python_version|BLAS):' "$CACHE" \
    | tee "$RESULTS_DIR/caffe-cmake-features.txt"
echo "Caffe build and verification completed"
