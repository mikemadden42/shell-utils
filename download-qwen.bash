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

# Mirrors the Qwen Code CLI standalone archives. The official
# install-qwen-standalone.sh resolves a version, downloads one
# qwen-code-<target>.<ext> archive for the current platform, verifies it
# against SHA256SUMS, and unpacks it. This downloads SHA256SUMS and every
# archive it lists into qwen-code-<version>/, verifying each checksum.
#
# SHA256SUMS is itself the manifest, so this mirrors exactly what the release
# publishes (currently macOS/Linux .tar.gz plus a Windows x64 .zip) and needs
# no JSON parser.
#
# Usage: download-qwen.bash [VERSION]   (VERSION defaults to latest)

if [[ ${1-} == -h || ${1-} == --help ]]; then
	print_script_help "$script_path"
	exit 0
fi

RELEASE_BASE="${QWEN_RELEASE_BASE:-https://qwen-code-assets.oss-cn-hangzhou.aliyuncs.com/releases/qwen-code}"
VERSION_INPUT="${1:-${QWEN_INSTALL_VERSION:-latest}}"

command -v curl >/dev/null ||
	{
		echo "Error: curl is required." >&2
		exit 1
	}

if command -v sha256sum >/dev/null; then
	sha256=(sha256sum)
elif command -v shasum >/dev/null; then
	sha256=(shasum -a 256)
else
	echo "Error: sha256sum or shasum is required." >&2
	exit 1
fi

sha256_of() {
	local out
	out="$("${sha256[@]}" "$1")" || return 1
	printf '%s' "${out%% *}"
}

# Resolve the version path (the release directory name, e.g. v0.21.7).
if [[ $VERSION_INPUT == latest ]]; then
	echo "Resolving latest version from ${RELEASE_BASE}/latest/VERSION..."
	version_path="$(metadata_curl "${RELEASE_BASE}/latest/VERSION" -fsSL --connect-timeout 10 --max-time 30 | tr -d '[:space:]')"
	[[ -n $version_path ]] || {
		echo "Error: could not resolve latest version." >&2
		exit 1
	}
else
	ver="${VERSION_INPUT#v}"
	if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]; then
		echo "Error: invalid version '${VERSION_INPUT}'." >&2
		exit 1
	fi
	version_path="v${ver}"
fi
if [[ ! $version_path =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]; then
	echo "Error: unexpected version path '${version_path}'." >&2
	exit 1
fi

VERSION="${version_path#v}"
base="${RELEASE_BASE}/${version_path}"

# Fetch the checksum list before creating anything, so a version that does
# not exist leaves no empty mirror directory behind.
echo "Fetching SHA256SUMS for ${version_path}..."
upstream_sums="$(metadata_curl "${base}/SHA256SUMS" -fsSL --connect-timeout 10 --max-time 30)" || {
	echo "Error: could not fetch SHA256SUMS for ${version_path}; is ${VERSION} a published version?" >&2
	exit 1
}
# curl 8.14 can exit 0 on an HTTP error it does not retry, with no output.
[[ -n $upstream_sums ]] || {
	echo "Error: SHA256SUMS for ${version_path} is empty or missing." >&2
	exit 1
}

outdir="qwen-code-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"
printf '%s\n' "$upstream_sums" >"$stage_dir/.upstream-sums"

# SHA256SUMS drives the mirror: one "<sha256>  [*]<name>" line per archive.
names=() digests=()
while read -r hash name <&3 || [[ -n $hash || -n $name ]]; do
	[[ -n $hash ]] || continue
	name="${name#\*}"    # binary-mode marker
	name="${name%$'\r'}" # tolerate CRLF
	if [[ ! $hash =~ ^[0-9a-f]{64}$ ]]; then
		echo "Error: malformed SHA256SUMS line for '${name}'." >&2
		exit 1
	fi

	if [[ ! $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ || $name =~ ^SHA256SUMS$ ]]; then
		echo "Error: unsafe filename in SHA256SUMS: ${name}." >&2
		exit 1
	fi

	names+=("$name")
	digests+=("$hash")
done 3<"$stage_dir/.upstream-sums"

if ((${#names[@]} == 0)); then
	echo "Error: checksum listing contains no matching assets." >&2
	exit 1
fi
check_mirror_names SHA256SUMS "${names[@]}"
mirrored=0
for i in "${!names[@]}"; do
	name="${names[i]}"
	hash="${digests[i]}"
	echo "[${name}]"

	# Skip only when the existing file already matches the advertised digest.
	if [[ -f $name && "$(sha256_of "$name")" == "$hash" ]]; then
		echo "  already complete, skipping"
		mirrored=$((mirrored + 1))
		continue
	fi

	part="$stage_dir/$name"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		"${base}/${name}" -o "$part"

	actual="$(sha256_of "$part")"
	if [[ $actual != "$hash" ]]; then
		echo "Error: checksum mismatch for ${name}" >&2
		echo "  expected ${hash}" >&2
		echo "  actual   ${actual}" >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified ${hash}"
	mirrored=$((mirrored + 1))
done

if ((mirrored == 0)); then
	echo "Error: SHA256SUMS listed no archives." >&2
	exit 1
fi
publish_mirror "$stage_dir" "$stage_dir/.upstream-sums" SHA256SUMS

echo
echo "SHA256SUMS written to ${outdir}/SHA256SUMS"
cat SHA256SUMS
