#!/bin/bash
# Builds the smoke archives from content/: one archive per engine and common
# format, which every clone tests. The full set is in the MacPacker-TestArchives
# submodule. Each archive holds content/ and nothing else: no owner names, no
# Mac metadata, fixed dates and modes.
# Needs 7zz and lz4 (Homebrew: sevenzip, lz4).
set -euo pipefail
export TZ=UTC COPYFILE_DISABLE=1
cd "$(dirname "$0")"
out="$PWD"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cp -R content "$work/"
cd "$work/content"
chmod 644 "hello world.txt" folder/README.md
chmod 755 folder
touch -t 202512010000 "hello world.txt" folder/README.md folder
entries=(folder/ folder/README.md "hello world.txt")

rm -f "$out"/smoke.*
zip -X -q "$out/smoke.zip" "${entries[@]}"
7zz a -bso0 -bsp0 -mtc=off -mta=off "$out/smoke.7z" "${entries[@]}"
tar --format ustar --uid 0 --gid 0 --uname "" --gname "" --no-mac-metadata \
    -n -cf "$work/smoke.tar" "${entries[@]}"
gzip -n -9 -c "$work/smoke.tar" > "$out/smoke.tar.gz"
bzip2 -9 -c "$work/smoke.tar" > "$out/smoke.tar.bz2"
lz4 -q -B4 -c "$work/smoke.tar" > "$out/smoke.tar.lz4"
