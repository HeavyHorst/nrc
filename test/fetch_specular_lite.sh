#!/usr/bin/env bash
set -euo pipefail

# Only fetch the standalone runner. No agent configuration or global install.
rev=8305ecac6dad3ca1ee6667de3d86057898b316d2
base="https://raw.githubusercontent.com/specular-org/Specular/$rev/skills/specular-lite"
cache="${SPECULAR_LITE_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/specular-lite}"
lite="$cache/nrc-$rev"
mkdir -p "$lite/scripts" "$lite/assets"
tmp=$(mktemp -d "$cache/.fetch.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

fetch() {
	local url=$1 path=$2 hash=$3
	if [[ ! -f "$path" ]]; then
		curl -fsSL --proto '=https' --proto-redir '=https' --max-time 180 --retry 3 "$url" -o "$tmp/download"
		printf '%s  %s\n' "$hash" "$tmp/download" | sha256sum -c --status || { echo "Checksum mismatch: $url" >&2; exit 1; }
		mv "$tmp/download" "$path"
	fi
	printf '%s  %s\n' "$hash" "$path" | sha256sum -c --status || { echo "Checksum mismatch: $path" >&2; exit 1; }
}

fetch "$base/scripts/prepare.py" "$lite/scripts/prepare.py" c44a15195fea130b8799a88e0257600a2e0e74b180f42b260da887e03b63a6a4
fetch "$base/scripts/tlc.py" "$lite/scripts/tlc.py" 30b4805df76a82626a7065e3ca31ba20d72930c5d2adce712c4bfbb1b83dce67
fetch "$base/assets/shared.zip" "$lite/assets/shared.zip" ec340dff1a38b88dc3094ab8bd10022b6dc851efc4a732f465b1305ecd97d6ee
# Lite checks the Java and CommunityModules downloads, but only checks TLC's ZIP structure.
fetch https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar "$cache/tla2tools-1.8.0.jar" b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7
realpath "$lite/scripts/tlc.py"
