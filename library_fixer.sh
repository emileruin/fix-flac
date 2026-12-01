#!/usr/bin/env bash
#
# library_fixer.sh — normalize a FLAC library to 16-bit / 44.1 kHz
#
# - Skips already-conforming files (safe to re-run any time).
# - Preserves Vorbis tags and embedded cover art.
# - Writes to a sibling .norm.tmp, verifies, then atomically replaces.
# - Cleans up stale .norm.tmp from interrupted prior runs.
# - Feeds the file list on fd 3 and disables ffmpeg/ffprobe stdin so a
#   child process can never consume (and corrupt) the list mid-run.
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

usage() {
    cat <<EOF
Usage: $(basename "$0") [options] [library-path]

Converts every FLAC under the given path (recursively) to
${TARGET_BITS}-bit / ${TARGET_RATE} Hz. Already-conforming files are left
untouched, so this is safe to run as often as you like.

Options:
  -k, --keep-originals   Copy originals to .originals-<timestamp>/ before replacing
  -n, --dry-run          Show what would be converted, change nothing
  -h, --help             Show this help

Default library path: current directory
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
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

# Clean stale temp files from prior interrupted runs. Never touch anything
# in dry-run mode.
if [ "$DRY_RUN" = 0 ]; then
    find . -type f -name '*.norm.tmp' -delete 2>/dev/null || true
fi

MANIFEST="$(mktemp)"
FFLOG="$(mktemp)"
trap 'rm -f "$MANIFEST" "$FFLOG"' EXIT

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
# bits_per_raw_sample is preferred, bits_per_sample is the fallback.
# Parse key=value output rather than CSV: ffprobe emits CSV fields in
# its own internal order, not the order requested with -show_entries.
probe() {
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

# ---- Scan pass ----
# The manifest is read on fd 3, not stdin: ffmpeg historically reads stdin
# even when it is not a terminal, which would otherwise consume bytes out of
# the manifest and turn "./Album/..." into "/Album/..." for later entries.
total=0
toconvert=0
while IFS= read -r -d '' f <&3; do
    total=$((total + 1))
    read -r bits rate < <(probe "$f") || { bits="?"; rate="?"; }
    if [ "$bits" != "$TARGET_BITS" ] || [ "$rate" != "$TARGET_RATE" ]; then
        toconvert=$((toconvert + 1))
        if [ "$DRY_RUN" = 1 ]; then
            printf 'WOULD CONVERT  %s-bit / %s Hz   %s\n' "$bits" "$rate" "$f"
        fi
    fi
done 3< "$MANIFEST"

if [ "$DRY_RUN" = 1 ]; then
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

while IFS= read -r -d '' f <&3; do
    read -r bits rate < <(probe "$f") || { bits="?"; rate="?"; }
    if [ "$bits" = "$TARGET_BITS" ] && [ "$rate" = "$TARGET_RATE" ]; then
        continue
    fi

    printf 'CONV  %s-bit / %s Hz -> %d / %d   %s\n' \
        "$bits" "$rate" "$TARGET_BITS" "$TARGET_RATE" "$f"

    tmp="${f}.norm.tmp"

    # -c:v copy preserves embedded cover art; the attached_pic disposition
    # is normally carried through by ffmpeg. If your build drops it, add
    #   -disposition:v:0? attached_pic
    # before -c:a flac.
    if ! ffmpeg -nostdin -hide_banner -loglevel error -y -i "$f" \
            -map 0 -c:v copy \
            -af "aresample=${TARGET_RATE}:osf=s${TARGET_BITS}:dither_method=triangular_hp" \
            -c:a flac -f flac "$tmp" </dev/null 2>"$FFLOG"; then
        printf '  FAILED (ffmpeg):\n' >&2
        if [ -s "$FFLOG" ]; then
            sed 's/^/    /' "$FFLOG" >&2
        else
            printf '    (no error output)\n' >&2
        fi
        rm -f -- "$tmp"
        failed=$((failed + 1))
        continue
    fi

    read -r new_bits new_rate < <(probe "$tmp") || { new_bits="?"; new_rate="?"; }
    if [ "$new_bits" != "$TARGET_BITS" ] || [ "$new_rate" != "$TARGET_RATE" ]; then
        printf '  FAILED (verification: got %s-bit / %s Hz)\n' "$new_bits" "$new_rate" >&2
        rm -f -- "$tmp"
        failed=$((failed + 1))
        continue
    fi

    if [ "$KEEP_ORIGINALS" = 1 ]; then
        bpath="$BACKUP_ROOT/${f#./}"
        if ! mkdir -p -- "$(dirname -- "$bpath")" || ! cp -p -- "$f" "$bpath"; then
            printf '  FAILED (backup to %s)\n' "$bpath" >&2
            rm -f -- "$tmp"
            failed=$((failed + 1))
            continue
        fi
    fi

    # ffmpeg creates the temp file with the process umask; keep the
    # original file's permissions (e.g. private 0600 files stay private).
    chmod --reference="$f" "$tmp" 2>/dev/null || true

    if ! mv -- "$tmp" "$f"; then
        printf '  FAILED (mv)\n' >&2
        rm -f -- "$tmp"
        failed=$((failed + 1))
        continue
    fi
    converted=$((converted + 1))
done 3< "$MANIFEST"

printf '\nDone. Converted: %d   Failed: %d\n' "$converted" "$failed"
if [ "$KEEP_ORIGINALS" = 1 ] && [ "$converted" -gt 0 ]; then
    printf 'Originals preserved under: %s/\n' "$BACKUP_ROOT"
fi

[ "$failed" -eq 0 ]
