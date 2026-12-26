#!/bin/sh
set -eu

# Refreshes the Geo files shipped inside the app. Run it before a release; the
# result is committed, so ordinary builds need no network access.
# Usage: update-geodata.sh [full meta-rules-dat commit]   (default: release branch)

repository=MetaCubeX/meta-rules-dat
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
output="$script_dir/../LuckyClash/Resources/Geodata"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/luckyclash-geodata.XXXXXXXX")
trap 'rm -rf "$work_dir"' EXIT

# Only the commit is needed from git; the files come from a CDN pinned to it.
git init --quiet "$work_dir/repository"
git -C "$work_dir/repository" fetch --quiet --depth 1 --filter=tree:0 \
    "https://github.com/$repository.git" "${1:-release}"
revision=$(git -C "$work_dir/repository" rev-parse FETCH_HEAD)
updated=$(TZ=UTC git -C "$work_dir/repository" log -1 --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd FETCH_HEAD)

download() {
    curl -fsSL --retry 5 --connect-timeout 10 --max-time 120 \
        "https://cdn.jsdelivr.net/gh/$repository@$revision/$1" -o "$work_dir/$1"
}

# Prints the verified SHA-256 of the uncompressed file.
fetch() {
    download "$1"
    download "$1.sha256sum"
    expected=$(awk '{ print $1 }' "$work_dir/$1.sha256sum")
    actual=$(shasum -a 256 "$work_dir/$1" | awk '{ print $1 }')
    if [ "$actual" != "$expected" ]; then
        echo "Checksum mismatch for $1" >&2
        exit 1
    fi
    compression_tool -encode -a lzma -i "$work_dir/$1" -o "$work_dir/$2.lzma"
    echo "$actual"
}

geoip=$(fetch geoip.dat GeoIP.dat)
geosite=$(fetch geosite.dat GeoSite.dat)

cat >"$work_dir/Geodata.json" <<JSON
{
  "source": "https://github.com/$repository",
  "license": "GPL-3.0",
  "revision": "$revision",
  "updated": "$updated",
  "sha256": {
    "GeoIP.dat": "$geoip",
    "GeoSite.dat": "$geosite"
  }
}
JSON

mkdir -p "$output"
mv "$work_dir/GeoIP.dat.lzma" "$work_dir/GeoSite.dat.lzma" "$work_dir/Geodata.json" "$output/"
echo "Bundled $repository@$revision ($updated)"
