# shellcheck shell=bash
# Shared FFmpeg benchmark case command builder.
#
# Sourced by both build_ffmpeg.sh (input smoke tests) and
# profile_ffmpeg_bench.sh (perf stat / perf record), so a case is always
# executed with exactly the same command in every phase.
#
# Required environment:
#   FFMPEG_BIN, CHECKASM_BIN, FFMPEG_MEDIA_DIR, FFMPEG_RAW_FILE, FFMPEG_RAW_SIZE
# Optional:
#   FFMPEG_THREADS, FFMPEG_CPUFLAGS, FFMPEG_CHECKASM_SEED, CHECKASM_HAS_DURATION

# Case fields are pasted onto an argv array, never into a shell string; this
# keeps recipe case lists from being able to inject commands.
ffmpeg_case_token_ok() {
    [[ "$1" =~ ^[-A-Za-z0-9_.:=,/+*%@]+$ ]]
}

ffmpeg_case_path_ok() {
    case "$1" in
        *..*|/*) return 1 ;;
    esac
    [[ "$1" =~ ^[A-Za-z0-9][-A-Za-z0-9_./+]*$ ]]
}

# Usage: ffmpeg_build_case_command <kind> <input> <count> [extra args...]
# Sets the global CMD array.
ffmpeg_build_case_command() {
    local kind="$1" input="$2" count="$3"
    shift 3
    local extra=("$@")
    # Upstream FATE splits this the same way: tests/fate-run.sh uses
    # DEC_OPTS="-threads $threads ..." for decoding but pins
    # ENC_OPTS="-threads 1 ...", because an encoder's slice partitioning — and
    # therefore its output and its workload — changes with the thread count.
    local threads="${FFMPEG_THREADS:-1}"
    local encode_threads=1
    local cpuflags="${FFMPEG_CPUFLAGS:-}"
    local global=()

    case "$kind" in
        sample|audio|raw)
            global=("$FFMPEG_BIN" -nostdin -hide_banner -benchmark)
            [ -z "$cpuflags" ] || global+=(-cpuflags "$cpuflags")
            ;;
    esac

    case "$kind" in
        sample)
            CMD=("${global[@]}" -threads "$threads" -stream_loop -1
                 -i "$FFMPEG_MEDIA_DIR/$input" -frames:v "$count"
                 "${extra[@]}" -threads "$encode_threads" -f null -)
            ;;
        audio)
            CMD=("${global[@]}" -threads "$threads" -stream_loop -1
                 -i "$FFMPEG_MEDIA_DIR/$input" -vn -frames:a "$count"
                 "${extra[@]}" -f null -)
            ;;
        raw)
            CMD=("${global[@]}" -threads "$threads"
                 -f rawvideo -pix_fmt yuv420p -s "$FFMPEG_RAW_SIZE" -r 25 -stream_loop -1
                 -i "$FFMPEG_RAW_FILE" -frames:v "$count"
                 "${extra[@]}" -threads "$encode_threads" -f null -)
            ;;
        checkasm)
            # Upstream FATE runs the same binary as "checkasm --test=<module>";
            # --bench adds the benchmark phase FATE never enables.
            CMD=("$CHECKASM_BIN" --bench --test="$input")
            if [ "${CHECKASM_HAS_DURATION:-0}" = 1 ]; then
                CMD+=("--duration=$count")
            fi
            CMD+=("${FFMPEG_CHECKASM_SEED:-1}")
            ;;
        *)
            echo "ERROR: unknown case kind: $kind" >&2
            return 1
            ;;
    esac
}
