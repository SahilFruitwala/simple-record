#!/usr/bin/env bash
# Runs the app's self-test (record, edit and export made-up media; needs no
# permission, screen, microphone or camera), then has ffmpeg decode every
# movie and scripts/synccheck.py measure its sound against its picture, so
# AVFoundation isn't the only judge of its own files.
#
#   apple/scripts/selftest.sh [--case NAME]...
#
# Build first with scripts/bundle.sh, or point $SIMPLERECORD at a binary. The
# movies stay in $SELFTEST_DIR/simplerecord-selftest (default: $TMPDIR).
set -euo pipefail
cd "$(dirname "$0")/.."
app="${SIMPLERECORD:-dist/SimpleRecord.app/Contents/MacOS/SimpleRecord}"
base="${SELFTEST_DIR:-${TMPDIR:-/tmp}}"
out="${base%/}/simplerecord-selftest"
rm -rf "$out"
mkdir -p "$out"

status=0
"$app" selftest --keep "$out" "$@" 2>&1 | tee "$out/selftest.log" || status=$?

missing=""
for tool in ffmpeg ffprobe python3; do
    command -v "$tool" >/dev/null || missing="$missing $tool"
done
if [ -n "$missing" ]; then
    echo "SKIP  second opinion  (needs$missing)" | tee -a "$out/selftest.log"
    exit "$status"
fi

pass=0
fail=0
report() { # PASS|FAIL name details
    echo "$1  $2  ($3)" | tee -a "$out/selftest.log"
    if [ "$1" = PASS ]; then pass=$((pass + 1)); else fail=$((fail + 1)); fi
}

# check NAME FILE MAX_MS: decodes FILE, then checks its flashes and beeps.
check() {
    local name=$1 file=$2 max=$3 log="$out/$1.check"
    if ! ffmpeg -nostdin -v error -xerror -i "$file" -map 0 -fps_mode passthrough -f null - >"$log" 2>&1; then
        cat "$log"
        report FAIL "$name" "ffmpeg can't decode $file"
        return 0
    fi
    # The camera has no sound of its own.
    if [ "$max" = none ]; then report PASS "$name" "decodes"; return 0; fi
    # synccheck.py counts frames and samples, but recordings keep each
    # frame's own time and a track may start late: give it a small copy with
    # a steady 200 fps and silence where there is no sound.
    if ffmpeg -nostdin -v error -y -i "$file" -map 0:v:0 -map 0:a -vf "scale=64:36,fps=200" \
            -af "aresample=48000:async=1:min_hard_comp=0.005:first_pts=0" \
            -c:v mjpeg -q:v 2 -pix_fmt yuvj420p -c:a pcm_s16le "$out/steady.mov" >>"$log" 2>&1 \
        && ../scripts/synccheck.py "$out/steady.mov" --max-ms "$max" -v >>"$log" 2>&1; then
        report PASS "$name" "$(sed -n 's/^audio \([0-9]*\): .*worst \([^,]*\),.*/track \1 worst \2/p' "$log" | paste -s -d , -)"
    else
        cat "$log"
        report FAIL "$name" "out of sync or unreadable, see $log"
    fi
    rm -f "$out/steady.mov"
}

# Limits are the self-test's own plus half a 200 fps frame.
for package in "$out"/*.simplerecord; do
    [ -d "$package" ] || continue
    case_name=$(basename "$package" .simplerecord)
    check "$case_name-screen" "$package/screen.mov" 8
    if [ -e "$package/camera.mov" ]; then check "$case_name-camera" "$package/camera.mov" none; fi
    for export in "$out/$case_name.mov" "$out/$case_name.mp4"; do
        [ -e "$export" ] || continue
        # Stretching sound to 2x smears its beeps.
        if [ "$case_name" = edit ]; then max=120; else max=25; fi
        check "$case_name-export" "$export" "$max"
    done
done
echo "ffmpeg and synccheck: $pass passed, $fail failed"
if [ "$fail" -gt 0 ] || { [ "$pass" -eq 0 ] && [ "$status" -eq 0 ]; }; then exit 1; fi
exit "$status"
