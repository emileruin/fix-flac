#!/usr/bin/env bash
#
# library_fixer.sh — normalize a FLAC library to 16-bit / 44.1 kHz
#
# - Skips already-conforming files (safe to re-run any time).
# - Dithers only when reducing bit depth (16-bit sources are not dithered).
# - Preserves Vorbis tags and embedded cover art.
# - Writes to a sibling .norm.tmp, verifies, then atomically replaces.
# - Cleans up stale .norm.tmp from interrupted prior runs.
# - Probes and converts several files in parallel (-j).
# - Uses metaflac for fast header probes when available, ffprobe otherwise.
# - Keeps all file lists NUL-delimited and disables ffmpeg/ffprobe stdin so a
#   child process can never consume (and corrupt) a list mid-run.
#
# Note: only one run per library at a time is safe. Concurrent runs
#       could delete each other's .norm.tmp files during the cleanup step.
#
set -euo pipefail

TARGET_RATE=44100
TARGET_BITS=16
KEEP_ORIGINALS=0
DRY_RUN=0
LIBRARY="."
BACKUP_ROOT=""
DEFAULT_JOBS="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
JOBS="$DEFAULT_JOBS"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options] [library-path]

Converts every FLAC under the given path (recursively) to
${TARGET_BITS}-bit / ${TARGET_RATE} Hz. Already-conforming files are left
untouched, so this is safe to run as often as you like.

Options:
  -j, --jobs N           Probe/convert up to N files in parallel
                         (default: ${DEFAULT_JOBS})
  -k, --keep-originals   Copy originals to .originals-<timestamp>/ before replacing
  -n, --dry-run          Show what would be converted, change nothing
  -h, --help             Show this help

Default library path: current directory
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -j|--jobs)
            if [ $# -lt 2 ]; then
                echo "Option $1 requires an argument" >&2
                usage >&2
                exit 2
            fi
            JOBS="$2"
            shift 2 ;;
        --jobs=*)
            JOBS="${1#*=}"
            shift ;;
        -k|--keep-originals) KEEP_ORIGINALS=1; shift ;;
        -n|--dry-run)        DRY_RUN=1; shift ;;
        -h|--help)           usage; exit 0 ;;
        --)                  shift
                             # Everything after "--" is positional; the last
                             # one wins (consistent with the main loop below).
                             while [ $# -gt 0 ]; do
                                 LIBRARY="$1"; shift
                             done ;;
        -*)                  echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)                   LIBRARY="$1"; shift ;;
    esac
done

case "$JOBS" in
    ''|*[!0-9]*)
        echo "Invalid job count: $JOBS (must be a positive integer)" >&2
        exit 2 ;;
esac
if [ "$JOBS" -lt 1 ]; then
    echo "Invalid job count: $JOBS (must be a positive integer)" >&2
    exit 2
fi

# Preserve the user-supplied path for error messages before cd() wipes it.
_requested_library="$LIBRARY"
if ! LIBRARY="$(cd -- "$LIBRARY" 2>/dev/null && pwd)"; then
    echo "No such directory: $_requested_library" >&2
    exit 1
fi
cd -- "$LIBRARY"

for tool in ffmpeg ffprobe; do
    command -v "$tool" >/dev/null || { echo "Required tool not found: $tool" >&2; exit 1; }
done

# ffprobe works everywhere, but for FLAC the bit depth and sample rate live in
# the STREAMINFO header, which metaflac reads in a couple of milliseconds.
HAVE_METAFLAC=0
if command -v metaflac >/dev/null 2>&1; then
    HAVE_METAFLAC=1
fi

# Clean stale temp files from prior interrupted runs. Never touch anything
# in dry-run mode.
if [ "$DRY_RUN" = 0 ]; then
    find . -type f -name '*.norm.tmp' -delete 2>/dev/null || true
fi

WORKDIR="$(mktemp -d)"

MANIFEST="$WORKDIR/manifest"
CAND_DIR="$WORKDIR/candidates"
CANDIDATES="$WORKDIR/queue"
STATUS="$WORKDIR/status"

mkdir -- "$CAND_DIR"
: > "$STATUS"

trap 'rm -rf -- "$WORKDIR"' EXIT

# Build manifest of all FLACs, skipping .originals-* backup trees.
if ! find . \
        -type d -name '.originals-*' -prune -o \
        -type f -iname '*.flac' -print0 > "$MANIFEST"; then
    if [ -s "$MANIFEST" ]; then
        echo "Warning: some paths could not be scanned; continuing" >&2
    else
        echo "Error: failed to enumerate FLAC files" >&2
        exit 1
    fi
fi

# probe <file> -> "<bits> <rate>" on a single line.
# Uses "?" as a sentinel for unknown values so it never compares equal
# to a real target and so `read` always succeeds.
# metaflac reads STREAMINFO directly; fall back to ffprobe if that fails.
# bits_per_raw_sample is preferred, bits_per_sample is the fallback.
# Parse key=value output rather than CSV: ffprobe emits CSV fields in
# its own internal order, not the order requested with -show_entries.
probe_metaflac() {
    local out bps rate
    out=$(metaflac --show-bps --show-sample-rate -- "$1" 2>/dev/null </dev/null) || return 1
    { IFS= read -r bps; IFS= read -r rate; } <<< "$out"
    case "$bps" in
        ""|0|N/A|*[!0-9]*) return 1 ;;
    esac
    case "$rate" in
        ""|0|N/A|*[!0-9]*) return 1 ;;
    esac
    printf '%s %s\n' "$bps" "$rate"
}

probe_ffprobe() {
    local out raw_bits="" stream_bits="" rate="" bits key value
    out=$(ffprobe -v error -select_streams a:0 \
            -show_entries stream=bits_per_raw_sample,bits_per_sample,sample_rate \
            -of default=noprint_wrappers=1 -- "$1" 2>/dev/null </dev/null) || out=""
    while IFS='=' read -r key value; do
        case "$key" in
            bits_per_raw_sample) raw_bits="$value" ;;
            bits_per_sample)     stream_bits="$value" ;;
            sample_rate)         rate="$value" ;;
        esac
    done <<< "$out"
    case "$raw_bits" in
        ""|0|N/A) raw_bits="" ;;
    esac
    case "$stream_bits" in
        ""|0|N/A) stream_bits="" ;;
    esac
    bits="${raw_bits:-$stream_bits}"
    if [ -z "$bits" ]; then
        bits="?"
    fi
    case "$rate" in
        ""|0|N/A) rate="?" ;;
    esac
    printf '%s %s\n' "$bits" "$rate"
}

probe() {
    if [ "${HAVE_METAFLAC:-0}" = 1 ]; then
        if probe_metaflac "$1"; then
            return 0
        fi
    fi
    probe_ffprobe "$1"
}

# ---- Parallel workers ------------------------------------------------------
# These are exported to the bash processes xargs starts. The parent shell
# never calls them directly.

# scan_chunk <file>... — write "bits rate path\0" records for files that do
# not match the target. Each worker writes its own file (named by PID), so
# results never interleave and no locking is needed.
scan_chunk() {
    local f pair bits rate outfile="$CAND_DIR/$$" rc=0
    for f in "$@"; do
        if ! pair=$(probe "$f"); then
            pair="? ?"
        fi
        read -r bits rate <<< "$pair"
        if [ "$bits" != "$TARGET_BITS" ] || [ "$rate" != "$TARGET_RATE" ]; then
            printf '%s %s %s\0' "$bits" "$rate" "$f" >> "$outfile" || rc=1
        fi
    done
    return "$rc"
}

# convert_one <record> — record is "bits rate path" from scan_chunk.
# Handles one file end to end and records its outcome as a single "C" or "F"
# byte in $STATUS. Always returns 0; failures are counted, not fatal.
convert_one() {
    local rec=$1 bits rate rest f tmp err pair new_bits new_rate bpath dither

    bits=${rec%% *}
    rest=${rec#* }
    rate=${rest%% *}
    f=${rest#* }

    tmp="${f}.norm.tmp"

    # Dither is only needed when reducing bit depth. Sources already at or
    # below the target depth can be resampled without adding noise. Unknown
    # depths keep dithering to stay on the safe side.
    dither=triangular_hp
    case "$bits" in
        ''|*[!0-9]*) ;;
        *) if [ "$bits" -le "$TARGET_BITS" ]; then dither=none; fi ;;
    esac

    printf 'CONV  %s-bit / %s Hz -> %d / %d   %s\n' \
        "$bits" "$rate" "$TARGET_BITS" "$TARGET_RATE" "$f"

    # -c:v copy preserves embedded cover art; the attached_pic disposition
    # is normally carried through by ffmpeg. If your build drops it, add
    #   -disposition:v:0? attached_pic
    # before -c:a flac.
    if ! err=$(ffmpeg -nostdin -hide_banner -loglevel error -y -i "$f" \
            -map 0 -c:v copy \
            -af "aresample=${TARGET_RATE}:osf=s${TARGET_BITS}:dither_method=${dither}" \
            -c:a flac -f flac "$tmp" </dev/null 2>&1); then
        printf '  FAILED (ffmpeg) [%s]:\n' "$f" >&2
        if [ -n "$err" ]; then
            printf '%s\n' "$err" | sed 's/^/    /' >&2
        else
            printf '    (no error output)\n' >&2
        fi
        rm -f -- "$tmp"
        printf 'F' >> "$STATUS"
        return 0
    fi

    if ! pair=$(probe "$tmp"); then
        pair="? ?"
    fi
    read -r new_bits new_rate <<< "$pair"
    if [ "$new_bits" != "$TARGET_BITS" ] || [ "$new_rate" != "$TARGET_RATE" ]; then
        printf '  FAILED (verification: got %s-bit / %s Hz) [%s]\n' \
            "$new_bits" "$new_rate" "$f" >&2
        rm -f -- "$tmp"
        printf 'F' >> "$STATUS"
        return 0
    fi

    if [ "$KEEP_ORIGINALS" = 1 ]; then
        bpath="$BACKUP_ROOT/${f#./}"
        if ! mkdir -p -- "$(dirname -- "$bpath")" || ! cp -p -- "$f" "$bpath"; then
            printf '  FAILED (backup to %s) [%s]\n' "$bpath" "$f" >&2
            rm -f -- "$tmp"
            printf 'F' >> "$STATUS"
            return 0
        fi
    fi

    # ffmpeg creates the temp file with the process umask; keep the
    # original file's permissions (e.g. private 0600 files stay private).
    chmod --reference="$f" "$tmp" 2>/dev/null || true

    if ! mv -- "$tmp" "$f"; then
        printf '  FAILED (mv) [%s]\n' "$f" >&2
        rm -f -- "$tmp"
        printf 'F' >> "$STATUS"
        return 0
    fi
    printf 'C' >> "$STATUS"
    return 0
}

export -f probe probe_metaflac probe_ffprobe scan_chunk convert_one
export TARGET_RATE TARGET_BITS KEEP_ORIGINALS HAVE_METAFLAC
export BACKUP_ROOT STATUS CAND_DIR

count_nul() {
    tr -cd '\000' < "$1" | wc -c | tr -d '[:space:]'
}

count_bytes() {
    tr -cd "$1" < "$2" | wc -c | tr -d '[:space:]'
}

# ---- Scan pass ----
# Probe in parallel; each worker writes non-conforming entries to a private
# file, then the files are concatenated (so record order is arbitrary).
# The manifest is fed to xargs, not stdin of any child, and probe tools also
# explicitly use </dev/null.
if [ -s "$MANIFEST" ]; then
    if ! xargs -0 -r -P "$JOBS" -n 32 bash -c 'scan_chunk "$@"' _ < "$MANIFEST"; then
        echo "Error: failed while probing FLAC files" >&2
        exit 1
    fi
fi
find "$CAND_DIR" -type f -exec cat -- {} + > "$CANDIDATES"

total=$(count_nul "$MANIFEST")
toconvert=$(count_nul "$CANDIDATES")

if [ "$DRY_RUN" = 1 ]; then
    while IFS= read -r -d '' rec; do
        bits=${rec%% *}
        rest=${rec#* }
        rate=${rest%% *}
        f=${rest#* }
        printf 'WOULD CONVERT  %s-bit / %s Hz   %s\n' "$bits" "$rate" "$f"
    done < "$CANDIDATES"
    printf '\nTotal FLACs:        %d\n' "$total"
    printf 'Need conversion:    %d\n' "$toconvert"
    printf 'Already conforming: %d\n' "$((total - toconvert))"
    exit 0
fi

if [ "$toconvert" = 0 ]; then
    printf 'Library already conforming (%d files at %d-bit / %d Hz). Nothing to do.\n' \
        "$total" "$TARGET_BITS" "$TARGET_RATE"
    exit 0
fi

printf 'Library: %d FLACs — %d to convert, %d already conforming.\n\n' \
    "$total" "$toconvert" "$((total - toconvert))"

# ---- Convert pass ----
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_ROOT=".originals-$TIMESTAMP"
converted=0
failed=0

if ! xargs -0 -r -P "$JOBS" -n 1 bash -c 'convert_one "$1"' _ < "$CANDIDATES"; then
    echo "Warning: a conversion worker exited abnormally" >&2
fi

converted=$(count_bytes 'C' "$STATUS")
failed=$(count_bytes 'F' "$STATUS")
missing=$((toconvert - converted - failed))
if [ "$missing" -gt 0 ]; then
    printf 'Warning: %d file(s) produced no result\n' "$missing" >&2
    failed=$((failed + missing))
fi

printf '\nDone. Converted: %d   Failed: %d\n' "$converted" "$failed"
if [ "$KEEP_ORIGINALS" = 1 ] && [ "$converted" -gt 0 ]; then
    printf 'Originals preserved under: %s/\n' "$BACKUP_ROOT"
fi

[ "$failed" -eq 0 ]
