#!/usr/bin/env bash
# concat-mp4.sh — Concatenate all .mp4 files from ./mp4 (a symlink) into a single output.
#
# Usage:
#   ./concat-mp4.sh [--by-date] [output.mp4]
#
# The ./mp4 directory must be a symlink pointing to whatever content you want to merge.
# Example:
#   ln -sfn /path/to/content ./mp4
#   ./concat-mp4.sh --by-date screenmakerbydate.mp4
#
# This script:
#   1. Validates each file with ffprobe (skips corrupt/invalid ones)
#   2. Sorts by file size (smallest first, largest last) or by file date
#   3. Normalizes all files to a common format (1280x720, h264, aac) via a two-pass process
#   4. Concatenates the normalized files into the final output

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MP4_DIR="$SCRIPT_DIR/mp4"
SORT_MODE="size"
OUTPUT="$SCRIPT_DIR/screenmakerbydate.mp4"

while [ $# -gt 0 ]; do
    case "$1" in
        --by-date)
            SORT_MODE="date"
            ;;
        --by-size)
            SORT_MODE="size"
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./concat-mp4.sh [--by-date|--by-size] [output.mp4]

Options:
  --by-date   Sort input files by creation date when available, otherwise mtime.
  --by-size   Sort input files by size, smallest first. Default.
  -h, --help  Show this help text.
EOF
            exit 0
            ;;
        *)
            OUTPUT="$1"
            ;;
    esac
    shift
done

# Resolve the symlink to verify it exists
if [ ! -d "$MP4_DIR" ]; then
    echo "Error: $MP4_DIR is not a directory (or symlink target is missing)." >&2
    exit 1
fi

echo "=== Scanning for valid MP4 files ==="

# Collect valid .mp4 files with their sort keys, skip tiny/corrupt ones
declare -a VALID_FILES=()
declare -a SORT_KEYS=()

for f in "$MP4_DIR"/*.mp4; do
    [ -f "$f" ] || continue
    
    # Skip files smaller than 100KB (likely corrupt)
    fsize=$(stat -c%s "$f" 2>/dev/null || echo 0)
    if [ "$fsize" -lt 102400 ]; then
        echo "  SKIP (too small): $(basename "$f") ($((fsize / 1024))KB)"
        continue
    fi
    
    # Validate with ffprobe
    if ffprobe -v error -show_entries format=duration -of csv=p=0 "$f" >/dev/null 2>&1; then
        VALID_FILES+=("$f")
        if [ "$SORT_MODE" = "date" ]; then
            birth_time=$(stat -c %W "$f" 2>/dev/null || echo -1)
            if [ "$birth_time" -le 0 ]; then
                birth_time=$(stat -c %Y "$f" 2>/dev/null || echo 0)
            fi
            SORT_KEYS+=("$birth_time")
        else
            SORT_KEYS+=("$fsize")
        fi
        echo "  OK: $(basename "$f") ($((fsize / 1024))KB)"
    else
        echo "  SKIP (invalid): $(basename "$f")"
    fi
done

if [ ${#VALID_FILES[@]} -eq 0 ]; then
    echo "Error: No valid .mp4 files found in $MP4_DIR" >&2
    exit 1
fi

echo ""
echo "Found ${#VALID_FILES[@]} valid MP4 file(s)"

# Sort files by the selected key using bubble sort on parallel arrays
n=${#VALID_FILES[@]}
for ((i = 0; i < n; i++)); do
    for ((j = 0; j < n - i - 1; j++)); do
        if [ "${SORT_KEYS[$j]}" -gt "${SORT_KEYS[$((j + 1))]}" ]; then
            # Swap sort keys
            tmp="${SORT_KEYS[$j]}"
            SORT_KEYS[$j]="${SORT_KEYS[$((j + 1))]}"
            SORT_KEYS[$((j + 1))]="$tmp"
            # Swap files
            tmp="${VALID_FILES[$j]}"
            VALID_FILES[$j]="${VALID_FILES[$((j + 1))]}"
            VALID_FILES[$((j + 1))]="$tmp"
        fi
    done
done

echo "Ordering mode: $SORT_MODE"

echo ""
echo "=== Normalizing files (1280x720, h264, aac) ==="

# Create temp paths and clean them up on exit
NORM_DIR=""
LIST_FILE=""
cleanup() {
    [ -n "$NORM_DIR" ] && [ -d "$NORM_DIR" ] && rm -rf "$NORM_DIR"
    [ -n "$LIST_FILE" ] && [ -f "$LIST_FILE" ] && rm -f "$LIST_FILE"
}
trap cleanup EXIT

NORM_DIR=$(mktemp -d)

for i in "${!VALID_FILES[@]}"; do
    fname=$(basename "${VALID_FILES[$i]}")
    norm_file="$NORM_DIR/$(printf '%03d_' "$i")${fname%.mp4}.mp4"
    
    echo "  [$((i + 1))/${#VALID_FILES[@]}] Normalizing: $fname"
    
    # Check whether this input has an audio stream.
    has_audio=$(ffprobe -v error -select_streams a:0 -show_entries stream=index -of csv=p=0 "${VALID_FILES[$i]}" | head -n1 || true)

    if [ -n "$has_audio" ]; then
        # Normalize with source audio.
        ffmpeg -y -i "${VALID_FILES[$i]}" \
            -map 0:v:0 -map 0:a:0 \
            -vf "scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720:(ow-iw)/2:(oh-ih)/2" \
            -r 30 \
            -c:v libx264 -preset fast -crf 23 \
            -c:a aac -b:a 128k -ar 48000 \
            -af "aresample=async=1:first_pts=0" \
            -movflags +faststart \
            "$norm_file" 2>/dev/null
    else
        # Input has no audio, add silent stereo so concat always keeps audio.
        duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "${VALID_FILES[$i]}" | head -n1)
        ffmpeg -y -i "${VALID_FILES[$i]}" \
            -f lavfi -t "$duration" -i anullsrc=channel_layout=stereo:sample_rate=48000 \
            -map 0:v:0 -map 1:a:0 \
            -vf "scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720:(ow-iw)/2:(oh-ih)/2" \
            -r 30 \
            -c:v libx264 -preset fast -crf 23 \
            -c:a aac -b:a 128k -ar 48000 \
            -af "aresample=async=1:first_pts=0" \
            -shortest \
            -movflags +faststart \
            "$norm_file" 2>/dev/null
    fi
    
    if [ ! -f "$norm_file" ] || [ ! -s "$norm_file" ]; then
        echo "    WARNING: Normalization failed, skipping"
    fi
done

echo ""
echo "=== Building concat list ==="

# Build the ffmpeg concat list
LIST_FILE=$(mktemp)

for norm_file in "$NORM_DIR"/*.mp4; do
    [ -f "$norm_file" ] || continue
    escaped=$(echo "$norm_file" | sed "s/'/'\\\\''/g")
    echo "file '$escaped'" >> "$LIST_FILE"
done

valid_count=$(wc -l < "$LIST_FILE")
echo "  $valid_count files in concat list"

echo ""
echo "=== Concatenating ==="

# Re-encode the final concat to regenerate clean timestamps and avoid DTS drift.
ffmpeg -y -f concat -safe 0 -fflags +genpts -i "$LIST_FILE" \
    -map 0:v:0 -map 0:a:0 \
    -r 30 \
    -c:v libx264 -preset medium -crf 21 \
    -c:a aac -b:a 192k -ar 48000 \
    -af "aresample=async=1:first_pts=0" \
    -movflags +faststart \
    -max_muxing_queue_size 4096 \
    "$OUTPUT"

echo ""
echo "Done: $OUTPUT"
echo "Size: $(( $(stat -c%s "$OUTPUT") / 1024 / 1024 ))MB"
