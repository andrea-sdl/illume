#!/bin/bash
set -euo pipefail
export LC_ALL=C
recipe=${1:?project.json}
minimum=${2:?minimum speed e.g. 1.0}
ext=${3:-mov}
[[ "$ext" == mov || "$ext" == m4a ]] || exit 2
awk -v m="$minimum" 'BEGIN {exit !(m+0>0)}'
swift build -c release
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sysctl -n hw.model
sw_vers -productVersion
shasum -a 256 "$recipe"
for i in 0 1 2 3 4 5; do
  rate=$(/usr/bin/time -lp .build/release/illume "$recipe" "$tmp/$i.$ext")
  echo "run $i = ${rate}x"
  if (( i > 0 )); then echo "$rate" >> "$tmp/rates"; fi
  rm "$tmp/$i.$ext"
done
sort -n "$tmp/rates" | awk -v m="$minimum" 'NR==1 {worst=$1} NR==3 {median=$1}
END {print "median",median,"worst",worst,"required",m; exit (NR!=5 || median+0<m+0)}'
