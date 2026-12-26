#!/bin/bash
# Build, test and check Illume. --media adds the hardware checks, which need FFmpeg.
# --media stereo.mov also opens the player and plays one second of sound.
set -euo pipefail
usage="Usage: ./check.sh [--media [stereo.mov]]"
media=
movie=
if (( $# > 0 )); then
  [[ "$1" == --media && $# -le 2 ]] || { echo "$usage" >&2; exit 2; }
  media=1
  if (( $# == 2 )); then
    [[ -f "$2" ]] || { echo "Cannot read $2" >&2; exit 2; }
    movie="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
  fi
  command -v ffmpeg >/dev/null || { echo "Install FFmpeg to run the media checks" >&2; exit 2; }
fi
cd "$(dirname "$0")"
bin=.build/release

swift --version
# @testable changes how every module compiles, so the tests keep their own build folder.
swift test -c release --scratch-path .build/testing
swift build -c release
"$bin/illume" --version
test -x "$bin/illume-focus"
test -x "$bin/illume-stabilize"
python3 verify-cli.py "$bin/illume"
python3 verify-mcp.py "$bin/illume"
if [[ -n "$media" ]]; then
  python3 verify-audio.py "$bin/illume"
  python3 verify-overlays.py "$bin/illume"
  python3 verify-motion.py "$bin/illume-stabilize"
fi
if [[ -n "$movie" ]]; then
  python3 verify-mcp.py "$bin/illume" "$movie"
fi
echo "All checks passed"
