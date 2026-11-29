#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
INSTALL_DIR="${INSTALL_DIR:-/workspace/install}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
MEDIA_DIR="${FFMPEG_MEDIA_DIR:-/workspace/media}"
CC="${CC:-gcc}"
CXX="${CXX:-g++}"
CFLAGS="${CFLAGS:--O2 -g -fno-omit-frame-pointer}"
ARCH_CFLAGS="${ARCH_CFLAGS:-}"
LDFLAGS="${LDFLAGS:--Wl,--build-id}"
BUILD_JOBS="${FFMPEG_BUILD_JOBS:-16}"
CONFIGURE_EXTRA="${FFMPEG_CONFIGURE_EXTRA:---enable-gpl --disable-doc --disable-stripping}"
ARCH_CONFIGURE="${FFMPEG_ARCH_CONFIGURE:-}"
SAMPLE_BASE_URL="${FFMPEG_SAMPLE_BASE_URL:-https://fate-suite.ffmpeg.org}"
RAW_SIZE="${FFMPEG_RAW_SIZE:-1280x720}"
RAW_FRAMES="${FFMPEG_RAW_FRAMES:-120}"
# Deliberately larger than a typical FATE conformance clip so the smoke test
# also crosses at least one -stream_loop boundary, which is where a looped
# decode would fail during the real run.
SMOKE_FRAMES="${FFMPEG_SMOKE_FRAMES:-200}"
SMOKE_TIMEOUT="${FFMPEG_SMOKE_TIMEOUT:-180}"

RAW_FILE="$MEDIA_DIR/testsrc2_${RAW_SIZE}_${RAW_FRAMES}.yuv"
BUILD_ENV="$BUILD_DIR/ffmpeg_build.env"
STATUS_FILE="$BUILD_DIR/ffmpeg_case_status.txt"
PREP_LOG="$RESULTS_DIR/ffmpeg-media-prep.log"
CONFIG_LOG="$RESULTS_DIR/ffmpeg-build-config.log"
CASE_FILES=(
    ffmpeg_media_cases.txt
    ffmpeg_media_dev_cases.txt
    ffmpeg_checkasm_cases.txt
    ffmpeg_checkasm_dev_cases.txt
)

mkdir -p "$BUILD_DIR" "$INSTALL_DIR" "$RESULTS_DIR" "$MEDIA_DIR"
. "$(dirname "$0")/ffmpeg_case_cmd.sh"

# FFmpeg's configure prints nothing until its final summary while it runs a
# thousand compile probes, which takes minutes on native RISC-V hardware.  A
# heartbeat keeps that from looking like a hung stage.
HEARTBEAT_PID=""
heartbeat_stop() {
    if [ -n "${HEARTBEAT_PID:-}" ]; then
        kill "$HEARTBEAT_PID" 2>/dev/null || true
        wait "$HEARTBEAT_PID" 2>/dev/null || true
        HEARTBEAT_PID=""
    fi
}
heartbeat_start() {
    local label="$1" interval="${2:-30}"
    heartbeat_stop
    (
        waited=0
        # 1s granularity: bash does not act on the kill from heartbeat_stop
        # while it is waiting for a long foreground sleep, so a "sleep
        # $interval" here would make every stop block for up to $interval.
        while sleep 1; do
            waited=$((waited + 1))
            [ $((waited % interval)) -eq 0 ] || continue
            printf '[HEARTBEAT] %s: running, %ss elapsed\n' "$label" "$waited"
        done
    ) &
    HEARTBEAT_PID=$!
}
trap heartbeat_stop EXIT

test -x "$SOURCE_DIR/configure" || { echo "ERROR: FFmpeg configure script missing: $SOURCE_DIR/configure"; exit 1; }
for tool in make git curl python3 "$CC" "$CXX"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: required build tool missing: $tool"; exit 1; }
done
gcc_major=$("$CC" -dumpversion | cut -d. -f1)
if ! [[ "$gcc_major" =~ ^[0-9]+$ ]] || [ "$gcc_major" -lt 15 ]; then
    echo "ERROR: GCC major version must be >= 15, got: ${gcc_major:-unknown}"
    "$CC" --version | head -1 || true
    exit 1
fi
[[ "$BUILD_JOBS" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid build jobs: $BUILD_JOBS"; exit 1; }
[[ "$RAW_SIZE" =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]] || { echo "ERROR: invalid FFMPEG_RAW_SIZE: $RAW_SIZE"; exit 1; }
[[ "$RAW_FRAMES" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid FFMPEG_RAW_FRAMES: $RAW_FRAMES"; exit 1; }
[[ "$SMOKE_FRAMES" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid FFMPEG_SMOKE_FRAMES: $SMOKE_FRAMES"; exit 1; }
case "$SAMPLE_BASE_URL" in
    https://*) ;;
    *) echo "ERROR: FATE sample base URL must be https: $SAMPLE_BASE_URL"; exit 1 ;;
esac

configure_options=()
for option in $CONFIGURE_EXTRA $ARCH_CONFIGURE; do
    [[ "$option" =~ ^--[a-z0-9][a-z0-9-]*(=[A-Za-z0-9_.,:=/+-]+)?$ ]] \
        || { echo "ERROR: unsupported FFmpeg configure option: $option"; exit 1; }
    configure_options+=("$option")
done

FFMPEG_GIT_COMMIT=$(git -C "$SOURCE_DIR" rev-parse HEAD)
ARCH=$(uname -m)

{
    echo "FFmpeg performance build"
    echo "SOURCE_DIR=$SOURCE_DIR"
    echo "FFMPEG_GIT_COMMIT=$FFMPEG_GIT_COMMIT"
    echo "BUILD_DIR=$BUILD_DIR"
    echo "INSTALL_DIR=$INSTALL_DIR"
    echo "MEDIA_DIR=$MEDIA_DIR"
    echo "ARCH=$ARCH"
    echo "CC=$CC"
    echo "CXX=$CXX"
    echo "CFLAGS=$CFLAGS"
    echo "ARCH_CFLAGS=${ARCH_CFLAGS:-<none>}"
    echo "LDFLAGS=$LDFLAGS"
    echo "BUILD_JOBS=$BUILD_JOBS"
    echo "FFMPEG_CONFIGURE_EXTRA=$CONFIGURE_EXTRA"
    echo "FFMPEG_ARCH_CONFIGURE=${ARCH_CONFIGURE:-<none>}"
    echo "FFMPEG_SAMPLE_BASE_URL=$SAMPLE_BASE_URL"
    echo "RAW_SIZE=$RAW_SIZE"
    echo "RAW_FRAMES=$RAW_FRAMES"
    echo "FFmpeg RVV/NEON kernels are gated by configure (--disable-rvv/--disable-neon/--disable-asm)"
    echo "and by runtime CPU dispatch; -march alone only changes C code generation."
    "$CC" --version | head -1
} | tee "$CONFIG_LOG"

echo "Phase 1/5: configuring FFmpeg (this step prints nothing until it finishes)"
heartbeat_start "configure" 30
set +e
(
    cd "$BUILD_DIR"
    "$SOURCE_DIR/configure" \
        --prefix="$INSTALL_DIR" \
        --cc="$CC" \
        --cxx="$CXX" \
        --extra-cflags="$CFLAGS $ARCH_CFLAGS" \
        --extra-cxxflags="$CFLAGS $ARCH_CFLAGS" \
        --extra-ldflags="$LDFLAGS" \
        "${configure_options[@]}"
) 2>&1 | tee -a "$CONFIG_LOG"
configure_status=${PIPESTATUS[0]}
set -e
heartbeat_stop
[ "$configure_status" -eq 0 ] || { echo "ERROR: FFmpeg configure failed with exit code $configure_status"; exit "$configure_status"; }

{
    echo "--- configure result (optimization switches) ---"
    grep -E "RISC-V Vector enabled|ARCH|big-endian|runtime cpu detection|neon" "$BUILD_DIR/ffbuild/config.log" 2>/dev/null | head -20 || true
    grep -E "^(HAVE_RVV|CONFIG_RVV|ARCH_RISCV|ARCH_AARCH64|HAVE_NEON|CONFIG_CHECKASM)" "$BUILD_DIR/ffbuild/config.h" 2>/dev/null | head -20 || true
} | tee -a "$CONFIG_LOG"

echo "Phase 2/5: building FFmpeg with $BUILD_JOBS jobs"
make -C "$BUILD_DIR" -j"$BUILD_JOBS"

echo "Phase 3/5: building the upstream checkasm binary and installing FFmpeg"
make -C "$BUILD_DIR" -j"$BUILD_JOBS" checkasm
make -C "$BUILD_DIR" install

FFMPEG_BIN="$INSTALL_DIR/bin/ffmpeg"
CHECKASM_BIN="$BUILD_DIR/tests/checkasm/checkasm"
test -x "$FFMPEG_BIN" || { echo "ERROR: installed ffmpeg missing: $FFMPEG_BIN"; exit 1; }
test -x "$CHECKASM_BIN" || { echo "ERROR: checkasm binary missing: $CHECKASM_BIN"; exit 1; }
export FFMPEG_BIN CHECKASM_BIN
export FFMPEG_MEDIA_DIR="$MEDIA_DIR" FFMPEG_RAW_FILE="$RAW_FILE" FFMPEG_RAW_SIZE="$RAW_SIZE"

CHECKASM_HAS_DURATION=0
if "$CHECKASM_BIN" --help 2>&1 | grep -q -- "--duration"; then
    CHECKASM_HAS_DURATION=1
fi
export CHECKASM_HAS_DURATION

{
    "$FFMPEG_BIN" -hide_banner -version 2>&1 | head -3 || true
    readelf -h "$FFMPEG_BIN" 2>&1 | sed -n '1,16p' || true
    echo "checkasm_has_duration=$CHECKASM_HAS_DURATION"
} | tee -a "$CONFIG_LOG"

echo "Phase 4/5: preparing benchmark media"
: > "$PREP_LOG"

for case_file in "${CASE_FILES[@]}"; do
    [ -f "$BUILD_DIR/$case_file" ] || { echo "ERROR: case list missing: $BUILD_DIR/$case_file"; exit 1; }
done

# Generate the deterministic raw clip used by the swscale/filter/encoder cases.
if [ ! -s "$RAW_FILE" ]; then
    echo "Generating $RAW_FILE from the built-in testsrc2 source" | tee -a "$PREP_LOG"
    "$FFMPEG_BIN" -nostdin -hide_banner -y \
        -f lavfi -i "testsrc2=size=$RAW_SIZE:rate=25" \
        -frames:v "$RAW_FRAMES" -pix_fmt yuv420p -f rawvideo "$RAW_FILE" 2>&1 | tee -a "$PREP_LOG"
fi
raw_width=${RAW_SIZE%x*}
raw_height=${RAW_SIZE#*x}
expected_raw_bytes=$((raw_width * raw_height * 3 / 2 * RAW_FRAMES))
actual_raw_bytes=$(stat -c %s "$RAW_FILE")
[ "$actual_raw_bytes" = "$expected_raw_bytes" ] || {
    echo "ERROR: raw clip size mismatch: expected $expected_raw_bytes bytes, found $actual_raw_bytes"
    exit 1
}
echo "raw_clip=$RAW_FILE bytes=$actual_raw_bytes" | tee -a "$PREP_LOG"

# Collect the FATE suite inputs referenced by the media case lists.  Only the
# handful of files the cases use is fetched; the functional recipe is the one
# that mirrors upstream's full "make fate-rsync" sync.
declare -A downloaded=()
download_sample() {
    local relative="$1"
    if [ -n "${downloaded[$relative]:-}" ]; then
        return 0
    fi
    ffmpeg_case_path_ok "$relative" || { echo "ERROR: unsafe FATE sample path: $relative"; exit 1; }
    local target="$MEDIA_DIR/$relative"
    if [ ! -s "$target" ]; then
        mkdir -p "$(dirname "$target")"
        echo "Downloading $SAMPLE_BASE_URL/$relative" | tee -a "$PREP_LOG"
        curl --fail --location --silent --show-error \
            --retry 5 --retry-delay 3 --connect-timeout 60 --max-time 900 \
            --output "$target" "$SAMPLE_BASE_URL/$relative" 2>&1 | tee -a "$PREP_LOG"
    fi
    [ -s "$target" ] || { echo "ERROR: FATE sample download failed: $relative"; exit 1; }
    printf 'sample=%s size=%s sha256=%s\n' \
        "$relative" "$(stat -c %s "$target")" "$(sha256sum "$target" | cut -d' ' -f1)" | tee -a "$PREP_LOG"
    downloaded[$relative]=1
}

checkasm_tests=""
if "$CHECKASM_BIN" --list-tests > "$RESULTS_DIR/ffmpeg-checkasm-tests.txt" 2>/dev/null; then
    checkasm_tests=$(cat "$RESULTS_DIR/ffmpeg-checkasm-tests.txt")
fi

: > "$STATUS_FILE"
declare -A seen_case=()
smoke_case() {
    local case_name="$1" kind="$2" input="$3" count="$4"
    shift 4
    local extra=("$@")
    local frames="$count" status detail

    if [ -n "${seen_case[$case_name]:-}" ]; then
        return 0
    fi
    seen_case[$case_name]=1

    case "$kind" in
        sample|audio)
            download_sample "$input"
            if [ "$frames" -gt "$SMOKE_FRAMES" ]; then frames="$SMOKE_FRAMES"; fi
            ;;
        raw)
            if [ "$frames" -gt "$SMOKE_FRAMES" ]; then frames="$SMOKE_FRAMES"; fi
            ;;
        checkasm)
            if [ -n "$checkasm_tests" ] && ! printf '%s\n' "$checkasm_tests" | tr ' ,' '\n\n' | grep -qx "$input"; then
                printf '%s=skip:checkasm module %s is not built into this configuration\n' "$case_name" "$input" \
                    | tee -a "$STATUS_FILE" "$PREP_LOG"
                return 0
            fi
            # Correctness only: this is exactly what upstream FATE runs as
            # fate-checkasm-<module>.  The bench phase is added at test time.
            set +e
            timeout -k 30s "$SMOKE_TIMEOUT" "$CHECKASM_BIN" --test="$input" "${FFMPEG_CHECKASM_SEED:-1}" \
                < /dev/null >> "$PREP_LOG" 2>&1
            status=$?
            set -e
            if [ "$status" -ne 0 ]; then
                printf '%s=skip:checkasm --test=%s failed the upstream correctness check (exit %s)\n' \
                    "$case_name" "$input" "$status" | tee -a "$STATUS_FILE" "$PREP_LOG"
            else
                printf '%s=ok\n' "$case_name" | tee -a "$STATUS_FILE"
            fi
            return 0
            ;;
    esac

    ffmpeg_build_case_command "$kind" "$input" "$frames" "${extra[@]}"
    printf '[SMOKE] %s: ' "$case_name" | tee -a "$PREP_LOG"
    printf '%q ' "${CMD[@]}" | tee -a "$PREP_LOG"
    echo | tee -a "$PREP_LOG"
    set +e
    timeout -k 30s "$SMOKE_TIMEOUT" "${CMD[@]}" < /dev/null >> "$PREP_LOG" 2>&1
    status=$?
    set -e
    if [ "$status" -ne 0 ]; then
        detail="ffmpeg smoke test failed (exit $status); see ffmpeg-media-prep.log"
        printf '%s=skip:%s\n' "$case_name" "$detail" | tee -a "$STATUS_FILE" "$PREP_LOG"
    else
        printf '%s=ok\n' "$case_name" | tee -a "$STATUS_FILE"
    fi
}

for case_file in "${CASE_FILES[@]}"; do
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        line=${raw_line%%#*}
        line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -n "$line" ] || continue
        IFS='|' read -r case_name kind input count extra <<< "$line"
        [[ "$case_name" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "ERROR: invalid case name in $case_file: $case_name"; exit 1; }
        [[ "$count" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid fixed count for $case_name: $count"; exit 1; }
        extra_args=()
        for token in ${extra:-}; do
            ffmpeg_case_token_ok "$token" || { echo "ERROR: unsafe argument for $case_name: $token"; exit 1; }
            extra_args+=("$token")
        done
        case "$kind" in
            sample|audio|raw|checkasm) ;;
            *) echo "ERROR: invalid case kind for $case_name: $kind"; exit 1 ;;
        esac
        smoke_case "$case_name" "$kind" "$input" "$count" "${extra_args[@]}"
    done < "$BUILD_DIR/$case_file"
done

cp "$STATUS_FILE" "$RESULTS_DIR/ffmpeg-case-status.txt"
skipped=$(grep -c '=skip:' "$STATUS_FILE" || true)
total=$(wc -l < "$STATUS_FILE" | tr -d ' ')
echo "Case preflight: $total case(s), $skipped skipped" | tee -a "$PREP_LOG"
grep '=ok$' "$STATUS_FILE" >/dev/null || { echo "ERROR: no benchmark case passed the preflight"; exit 1; }

echo "Phase 5/5: writing the build environment for the profiling stage"
{
    echo "FFMPEG_BIN=$FFMPEG_BIN"
    echo "CHECKASM_BIN=$CHECKASM_BIN"
    echo "FFMPEG_MEDIA_DIR=$MEDIA_DIR"
    echo "FFMPEG_RAW_FILE=$RAW_FILE"
    echo "FFMPEG_RAW_SIZE=$RAW_SIZE"
    echo "FFMPEG_RAW_FRAMES=$RAW_FRAMES"
    echo "FFMPEG_CASE_STATUS_FILE=$STATUS_FILE"
    echo "CHECKASM_HAS_DURATION=$CHECKASM_HAS_DURATION"
    echo "FFMPEG_GIT_COMMIT=$FFMPEG_GIT_COMMIT"
} > "$BUILD_ENV"

echo "FFmpeg performance build and media preparation completed."
