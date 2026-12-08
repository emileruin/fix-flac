#!/usr/bin/env bash
#
# library_fixer.sh — normalize a FLAC library to 16-bit / 44.1 kHz with a
# uniform block size
#
# - Skips already-conforming files (safe to re-run any time).
# - Dithers only when reducing bit depth (16-bit sources are not dithered).
# - Forces a uniform FLAC max block size (some portable players choke on
#   files encoded with unusual block sizes; ffmpeg's FLAC encoder cannot
#   set one, so the reference `flac` CLI does the final encode).
# - Preserves ALL metadata (Vorbis tags, cover art, cuesheet, …) by
#   transplanting the original's metadata blocks byte-for-byte onto the
#   newly encoded audio. The stale SEEKTABLE is dropped (its offsets
#   describe the old audio); everything else is kept verbatim.
# - Writes to a sibling .norm.tmp, verifies, then atomically replaces.
# - Cleans up stale .norm.tmp from interrupted prior runs.
# - Probes and converts several files in parallel (-j).
# - Keeps all file lists NUL-delimited and disables stdin on child processes
#   so a child can never consume (and corrupt) a list mid-run.
#
# Note: only one run per library at a time is safe. Concurrent runs
#       could delete each other's .norm.tmp files during the cleanup step.
#
set -euo pipefail

TARGET_RATE=44100
TARGET_BITS=16
TARGET_BLOCKSIZE=4608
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
${TARGET_BITS}-bit / ${TARGET_RATE} Hz with a uniform max block size
of ${TARGET_BLOCKSIZE} samples. Already-conforming files are left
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

# ffmpeg handles decoding/resampling/dithering; the reference flac CLI does
# the final encode because only it can set the block size (ffmpeg's built-in
# FLAC encoder cannot). metaflac is used for fast STREAMINFO probes.
for tool in ffmpeg ffprobe flac metaflac; do
    command -v "$tool" >/dev/null || { echo "Required tool not found: $tool" >&2; exit 1; }
done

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

# probe <file> -> "<bits> <rate> <max-blocksize>" on a single line.
# Uses "?" as a sentinel for unknown values so it never compares equal
# to a real target and so `read` always succeeds.
# metaflac reads STREAMINFO directly (bits_per_raw_sample preferred,
# bits_per_sample as fallback).
probe_metaflac() {
    local out bps rate bs
    out=$(metaflac --show-bps --show-sample-rate --show-max-blocksize -- "$1" 2>/dev/null </dev/null) || return 1
    { IFS= read -r bps; IFS= read -r rate; IFS= read -r bs; } <<< "$out"
    case "$bps" in
        ""|0|N/A|*[!0-9]*) return 1 ;;
    esac
    case "$rate" in
        ""|0|N/A|*[!0-9]*) return 1 ;;
    esac
    case "$bs" in
        ""|0|N/A|*[!0-9]*) bs="?" ;;
    esac
    printf '%s %s %s\n' "$bps" "$rate" "$bs"
}

# ffprobe cannot report the FLAC block size; it emits "?" so such files
# are treated as non-conforming and converted (the pipeline normalizes
# the block size regardless).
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
    printf '%s %s ?\n' "$bits" "$rate"
}

probe() {
    if probe_metaflac "$1"; then
        return 0
    fi
    probe_ffprobe "$1"
}

# ---- Parallel workers ------------------------------------------------------
# These are exported to the bash processes xargs starts. The parent shell
# never calls them directly.

# scan_chunk <file>... — write "bits rate blocksize path\0" records for
# files that do not match the targets. Each worker writes its own file
# (named by PID), so results never interleave and no locking is needed.
scan_chunk() {
    local f pair bits rate bs outfile="$CAND_DIR/$$" rc=0
    for f in "$@"; do
        if ! pair=$(probe "$f"); then
            pair="? ? ?"
        fi
        read -r bits rate bs <<< "$pair"
        if [ "$bits" != "$TARGET_BITS" ] || [ "$rate" != "$TARGET_RATE" ] || [ "$bs" != "$TARGET_BLOCKSIZE" ]; then
            printf '%s %s %s %s\0' "$bits" "$rate" "$bs" "$f" >> "$outfile" || rc=1
        fi
    done
    return "$rc"
}

# transplant_meta <source> <dest-template> <out>
# Copies every metadata block of <source> except STREAMINFO (type 0, which
# describes the new audio) and SEEKTABLE (type 3, whose offsets are stale
# after re-encoding) into <out>. Appends nothing else.
transplant_meta() {
    local src=$1 out=$2 off=4 b0 b1 b2 b3 len btype last
    while :; do
        read -r b0 b1 b2 b3 <<< "$(od -An -tu1 -N4 -j"$off" -- "$src" 2>/dev/null)" || return 1
        case "$b0$b1$b2$b3" in
            *[!0-9]*|"") return 1 ;;
        esac
        len=$(( (b1 << 16) | (b2 << 8) | b3 ))
        btype=$(( b0 & 0x7f ))
        last=$(( b0 & 0x80 ))
        if [ "$btype" -ne 0 ] && [ "$btype" -ne 3 ]; then
            dd if="$src" bs=1 skip="$off" count=$(( 4 + len )) status=none >> "$out" || return 1
        fi
        off=$(( off + 4 + len ))
        if [ "$last" -ne 0 ]; then
            return 0
        fi
    done
}

# audio_start <file> — byte offset where the first audio frame begins
# (i.e. just past the last metadata block).
audio_start() {
    local f=$1 off=4 b0 b1 b2 b3 len last
    while :; do
        read -r b0 b1 b2 b3 <<< "$(od -An -tu1 -N4 -j"$off" -- "$f" 2>/dev/null)" || return 1
        case "$b0$b1$b2$b3" in
            *[!0-9]*|"") return 1 ;;
        esac
        len=$(( (b1 << 16) | (b2 << 8) | b3 ))
        last=$(( b0 & 0x80 ))
        off=$(( off + 4 + len ))
        if [ "$last" -ne 0 ]; then
            printf '%s\n' "$off"
            return 0
        fi
    done
}

# convert_one <record> — record is "bits rate blocksize path" from
# scan_chunk. Handles one file end to end and records its outcome as a
# single "C" or "F" byte in $STATUS. Always returns 0; failures are
# counted, not fatal.
convert_one() {
    local rec=$1 bits rate bs rest f tmp tmp2 err pair new_bits new_rate new_bs bpath dither
    local wav blocks astart

    bits=${rec%% *}
    rest=${rec#* }
    rate=${rest%% *}
    rest=${rest#* }
    bs=${rest%% *}
    f=${rest#* }

    tmp="${f}.norm.tmp"
    tmp2="${f}.norm.tmp2"
    wav="$WORKDIR/audio.$$.wav"
    blocks="$WORKDIR/blocks.$$"

    # Dither is only needed when reducing bit depth. Sources already at or
    # below the target depth can be resampled without adding noise. Unknown
    # depths keep dithering to stay on the safe side.
    dither=triangular_hp
    case "$bits" in
        ''|*[!0-9]*) ;;
        *) if [ "$bits" -le "$TARGET_BITS" ]; then dither=none; fi ;;
    esac

    printf 'CONV  %s-bit / %s Hz / bs=%s -> %d / %d / bs=%d   %s\n' \
        "$bits" "$rate" "$bs" "$TARGET_BITS" "$TARGET_RATE" "$TARGET_BLOCKSIZE" "$f"

    # Decode/resample/dither with ffmpeg to an intermediate WAV, then let
    # the reference flac CLI do the actual encode: only it can set the
    # max block size (ffmpeg's built-in FLAC encoder cannot).
    if ! err=$(ffmpeg -nostdin -hide_banner -loglevel error -y -i "$f" \
            -vn -map 0:a:0 \
            -af "aresample=${TARGET_RATE}:osf=s${TARGET_BITS}:dither_method=${dither}" \
            -f wav -write_xing 0 -- "$wav" </dev/null 2>&1) ||
       ! err=$(flac -s --blocksize="$TARGET_BLOCKSIZE" -o "$tmp" -- "$wav" 2>&1 </dev/null); then
        printf '  FAILED (ffmpeg/flac) [%s]:\n' "$f" >&2
        if [ -n "$err" ]; then
            printf '%s\n' "$err" | sed 's/^/    /' >&2
        else
            printf '    (no error output)\n' >&2
        fi
        rm -f -- "$tmp" "$wav" "$blocks" "$tmp2"
        printf 'F' >> "$STATUS"
        return 0
    fi
    rm -f -- "$wav"

    # Transplant the original's metadata blocks (tags, pictures, cuesheet,
    # …) onto the freshly encoded audio. The STREAMINFO of the new file
    # stays (it describes the new audio); the stale SEEKTABLE is dropped.
    : > "$blocks"
    if ! transplant_meta "$f" "$blocks"; then
        printf '  FAILED (metadata transplant) [%s]\n' "$f" >&2
        rm -f -- "$tmp" "$blocks" "$tmp2"
        printf 'F' >> "$STATUS"
        return 0
    fi
    if ! astart=$(audio_start "$tmp"); then
        printf '  FAILED (locating audio start) [%s]\n' "$f" >&2
        rm -f -- "$tmp" "$blocks" "$tmp2"
        printf 'F' >> "$STATUS"
        return 0
    fi
    # STREAMINFO is always the first block: 4-byte magic + 4-byte header +
    # 34-byte payload = 42 bytes.
    if ! { head -c 42 -- "$tmp"; cat -- "$blocks"; tail -c +"$((astart + 1))" -- "$tmp"; } > "$tmp2"; then
        printf '  FAILED (assembling output) [%s]\n' "$f" >&2
        rm -f -- "$tmp" "$blocks" "$tmp2"
        printf 'F' >> "$STATUS"
        return 0
    fi
    rm -f -- "$blocks"
    mv -- "$tmp2" "$tmp"

    # Verify bits, rate AND block size before replacing the original.
    if ! pair=$(probe "$tmp"); then
        pair="? ? ?"
    fi
    read -r new_bits new_rate new_bs <<< "$pair"
    if [ "$new_bits" != "$TARGET_BITS" ] || [ "$new_rate" != "$TARGET_RATE" ] || [ "$new_bs" != "$TARGET_BLOCKSIZE" ]; then
        printf '  FAILED (verification: got %s-bit / %s Hz / bs=%s) [%s]\n' \
            "$new_bits" "$new_rate" "$new_bs" "$f" >&2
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

    # The temp file is created with the process umask; keep the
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

export -f probe probe_metaflac probe_ffprobe scan_chunk convert_one transplant_meta audio_start
export TARGET_RATE TARGET_BITS TARGET_BLOCKSIZE KEEP_ORIGINALS
export BACKUP_ROOT STATUS CAND_DIR WORKDIR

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
        rest=${rest#* }
        bs=${rest%% *}
        f=${rest#* }
        printf 'WOULD CONVERT  %s-bit / %s Hz / bs=%s   %s\n' "$bits" "$rate" "$bs" "$f"
    done < "$CANDIDATES"
    printf '\nTotal FLACs:        %d\n' "$total"
    printf 'Need conversion:    %d\n' "$toconvert"
    printf 'Already conforming: %d\n' "$((total - toconvert))"
    exit 0
fi

if [ "$toconvert" = 0 ]; then
    printf 'Library already conforming (%d files at %d-bit / %d Hz / bs=%d). Nothing to do.\n' \
        "$total" "$TARGET_BITS" "$TARGET_RATE" "$TARGET_BLOCKSIZE"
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