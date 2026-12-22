#!/usr/bin/env bash
set -euo pipefail

script_path="${BASH_SOURCE[0]}"
while [[ -L $script_path ]]; do
	link="$(readlink "$script_path")"
	if [[ $link == /* ]]; then
		script_path="$link"
	else
		script_path="$(dirname "$script_path")/$link"
	fi
done
# shellcheck source=mirror-common.bash
source "$(dirname "$script_path")/mirror-common.bash"

# Mirrors the muse ("Muse Code") platform binaries. The launcher script served
# at api.meta.ai/muse-launcher.sh is only a bootstrapper; the real binaries are
# resolved through two JSON manifests and live on lookaside.facebook.com. This
# walks the same manifests and downloads every artifact, verifying each against
# the SHA256 the release manifest advertises.

CHANNEL="${MUSE_CHANNEL:-muse-stable}"
CHANNEL_URL="${MUSE_CHANNEL_URL:-https://api.meta.ai/muse-code/channels/${CHANNEL}}"
USER_AGENT="muse-code/launcher-2"

usage() {
	cat <<'EOF'
Usage: download-muse.bash

Download every platform binary of the latest Muse Code release into
muse-<version>/, each file checked against the SHA256 the release manifest
publishes. It takes no arguments.

Environment overrides: MUSE_CHANNEL (default muse-stable), MUSE_CHANNEL_URL
EOF
}

if (($#)); then
	case "$1" in
	-h | --help)
		usage
		exit 0
		;;
	*)
		printf 'Error: unexpected argument '\''%s'\''.\n\n' "$1" >&2
		usage >&2
		exit 1
		;;
	esac
fi

for required in curl jq; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

if command -v sha256sum >/dev/null; then
	sha256=(sha256sum)
else
	sha256=(shasum -a 256)
fi

sha256_of() {
	local out
	out="$("${sha256[@]}" "$1")" || return 1
	printf '%s' "${out%% *}"
}

fetch_json=(curl -fsSL
	--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3
	--user-agent "$USER_AGENT" --header 'Accept: application/json')

echo "Fetching channel manifest (${CHANNEL})..."
channel_json="$("${fetch_json[@]}" "$CHANNEL_URL")"
VERSION="$(jq -r '.version' <<<"$channel_json")"
manifest_url="$(jq -r '.manifest_url' <<<"$channel_json")"
if [[ ! $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+-R[0-9]+(\.[0-9]+)?$ ]]; then
	echo "Error: unexpected version '${VERSION}'." >&2
	exit 1
fi
if [[ -z $manifest_url || $manifest_url != https://* ]]; then
	echo "Error: channel manifest has no usable manifest_url." >&2
	exit 1
fi

echo "Version ${VERSION}; fetching release manifest..."
release_json="$("${fetch_json[@]}" --url "$manifest_url")"
if [[ "$(jq -r '.checksum_algorithm' <<<"$release_json")" != sha256 ]]; then
	echo "Error: release manifest is not sha256-checksummed." >&2
	exit 1
fi

# Mirror whatever the release manifest publishes, so newly added platforms are
# picked up automatically instead of silently going unmirrored.
platforms=()
while IFS= read -r platform; do
	platforms+=("$platform")
done < <(jq -r '.artifacts | keys[]' <<<"$release_json")
if ((${#platforms[@]} == 0)); then
	echo "Error: release manifest lists no artifacts." >&2
	exit 1
fi

echo "Mirroring ${#platforms[@]} artifacts..."

outdir="muse-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="muse-${VERSION}-sha256sums.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

files=() plats=() urls=() digests=() sizes=() extensions=()
for platform in "${platforms[@]}"; do
	artifact="$(jq -c --arg p "$platform" '.artifacts[$p]' <<<"$release_json")"
	url="$(jq -r '.url' <<<"$artifact")"
	if [[ $url != https://* ]]; then
		echo "Error: refusing non-HTTPS URL for ${platform}: ${url}" >&2
		exit 1
	fi
	checksum="$(jq -r '.checksum' <<<"$artifact")"
	size="$(jq -r '.size' <<<"$artifact")"
	if [[ ! $checksum =~ ^[0-9a-f]{64}$ || ! $size =~ ^[1-9][0-9]*$ ]]; then
		echo "Error: bad checksum/size for ${platform}." >&2
		exit 1
	fi

	# The download URL carries the real filename in its file= parameter; take
	# the extension from there (.pkg, .exe) instead of guessing per platform.
	ext=""
	if [[ $url == *file=* ]]; then
		remote_name="${url##*file=}"
		remote_name="${remote_name%%&*}"
		[[ $remote_name == *.* ]] && ext=".${remote_name##*.}"
	fi
	if [[ ! $platform =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ || (-n $ext && ! $ext =~ ^\.[A-Za-z0-9]+$) ]]; then
		echo "Error: unsafe platform or filename extension for ${platform}." >&2
		exit 1
	fi
	file="muse-${VERSION}-${platform}${ext}"

	files+=("$file")
	plats+=("$platform")
	urls+=("$url")
	digests+=("$checksum")
	sizes+=("$size")
	extensions+=("$ext")
done

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!files[@]}"; do
	file="${files[i]}"
	platform="${plats[i]}"
	url="${urls[i]}"
	checksum="${digests[i]}"
	size="${sizes[i]}"
	ext="${extensions[i]}"
	printf '[%s] %s (%s bytes)\n' "$platform" "$file" "$size"

	# Skip only when the existing file already matches the advertised digest.
	if [[ -f $file ]]; then
		local_size=$(wc -c <"$file" | tr -dc '0-9')
		if [[ $local_size == "$size" && "$(sha256_of "$file")" == "$checksum" ]]; then
			echo "  already complete, skipping"
			[[ $ext == .pkg ]] || chmod +x "$file"
			printf '%s  %s\n' "$checksum" "$file" >>"$sums_path"
			continue
		fi
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--user-agent "$USER_AGENT" \
		--url "$url" -o "$part"

	actual_size="$(wc -c <"$part" | tr -dc '0-9')"
	if [[ $actual_size != "$size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${size}, got ${actual_size}." >&2
		exit 1
	fi
	actual="$(sha256_of "$part")"
	if [[ $actual != "$checksum" ]]; then
		echo "Error: checksum mismatch for ${file}" >&2
		echo "  expected ${checksum}" >&2
		echo "  actual   ${actual}" >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified ${checksum}"
	printf '%s  %s\n' "$checksum" "$file" >>"$sums_path"

	[[ $ext == .pkg ]] || chmod +x "$part"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
