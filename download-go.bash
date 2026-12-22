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

# Mirrors a Go release from https://go.dev/dl/ into go<version>/. The download
# page publishes a JSON index (?mode=json) listing every file of a release
# with its SHA256 and size; this downloads the chosen files and verifies each
# against both.
#
# By default it takes the newest stable release, and the macOS, Linux and
# Windows builds for amd64 and arm64 (archives and installers) plus the source
# tarball. --all takes every file the release publishes instead: the BSDs,
# AIX, illumos, Plan 9, Solaris and the other Linux architectures too.
#
# Usage: download-go.bash [--all] [VERSION]   (e.g. 1.26.12 or go1.26.12)

INDEX_URL="${GO_DL_INDEX_URL:-https://go.dev/dl/?mode=json}"
DOWNLOAD_BASE="${GO_DOWNLOAD_BASE:-https://dl.google.com/go}"

# What the default takes, besides the source tarball.
DEFAULT_PLATFORMS=(
	darwin-amd64
	darwin-arm64
	linux-amd64
	linux-arm64
	windows-amd64
	windows-arm64
)

usage() {
	cat <<'EOF'
Usage: download-go.bash [--all] [VERSION]

Download a Go release from go.dev/dl into go<VERSION>/, verified against the
SHA256 and size the download page publishes. VERSION defaults to the newest
stable release; it may be written 1.26.12 or go1.26.12.

  --all    download every file of the release instead of the macOS, Linux
           and Windows builds for amd64 and arm64 and the source tarball
EOF
}

all=false
version_input=""
for arg in "$@"; do
	case "$arg" in
	-h | --help)
		usage
		exit 0
		;;
	--all) all=true ;;
	-*)
		printf 'Error: unknown option '\''%s'\''.\n\n' "$arg" >&2
		usage >&2
		exit 1
		;;
	*)
		if [[ -n $version_input ]]; then
			printf 'Error: unexpected argument '\''%s'\''.\n\n' "$arg" >&2
			usage >&2
			exit 1
		fi
		version_input="$arg"
		;;
	esac
done

for required in curl jq; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

if command -v sha256sum >/dev/null; then
	sha256=(sha256sum)
elif command -v shasum >/dev/null; then
	sha256=(shasum -a 256)
else
	echo "Error: sha256sum or shasum is required." >&2
	exit 1
fi

fail() {
	echo "Error: $*" >&2
	exit 1
}

sha256_of() {
	local out
	out="$("${sha256[@]}" "$1")" || return 1
	printf '%s' "${out%% *}"
}

size_of() {
	wc -c <"$1" | tr -d ' '
}

# The plain index lists only the current releases; include=all lists every
# release, for a pinned version.
if [[ -z $version_input ]]; then
	echo "Fetching the release index..."
	index="$(metadata_curl "$INDEX_URL" -fsSL --connect-timeout 10 --max-time 60)" ||
		fail "could not fetch ${INDEX_URL}."
	version="$(jq -r '[.[] | select(.stable)][0].version // empty' <<<"$index")"
	[[ -n $version ]] || fail "the release index lists no stable release."
	[[ $version =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?((rc|beta)[0-9]+)?$ ]] || fail "invalid version in release index: ${version}."
else
	version="go${version_input#go}"
	if [[ ! $version =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?((rc|beta)[0-9]+)?$ ]]; then
		fail "invalid version '${version_input}'."
	fi
	echo "Fetching the full release index..."
	index="$(metadata_curl "${INDEX_URL}&include=all" -fsSL --connect-timeout 10 --max-time 60)" ||
		fail "could not fetch the full release index."
fi

# One "filename size sha256" line per file to mirror.
selection="$(jq -r --arg v "$version" --argjson all "$all" --arg platforms "${DEFAULT_PLATFORMS[*]}" '
	($platforms | split(" ")) as $wanted
	| [.[] | select(.version == $v)][0].files // []
	| .[]
	| select($all or .kind == "source" or ((.os + "-" + .arch) as $p | $wanted | index($p)))
	| "\(.filename) \(.size) \(.sha256)"
' <<<"$index")"
[[ -n $selection ]] || fail "${version} is not in the release index."

names=() sizes=() digests=()
while read -r name size digest; do
	# Names come from the index, so hold them to Go's own naming before they
	# become paths and URLs.
	if [[ ! $name =~ ^go[0-9A-Za-z.]+(\.src|\.[a-z0-9]+-[a-z0-9]+)\.(tar\.gz|zip|pkg|msi)$ ]]; then
		fail "unexpected file name '${name}' in the release index."
	fi
	[[ $size =~ ^[0-9]+$ ]] || fail "bad size for ${name}."
	[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "bad sha256 for ${name}."
	names+=("$name")
	sizes+=("$size")
	digests+=("$digest")
done <<<"$selection"

total=0
for size in "${sizes[@]}"; do
	total=$((total + size))
done
echo "${version} (${#names[@]} files, $((total / 1048576)) MiB)"

outdir="$version"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="${version}-SHA256SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

check_mirror_names "$sums_file" "${names[@]}"
for i in "${!names[@]}"; do
	file="${names[i]}"
	size="${sizes[i]}"
	digest="${digests[i]}"
	echo "${file} ($((size / 1048576)) MiB)"

	# Skip only when the existing file already matches the published digest.
	if [[ -f $file && "$(size_of "$file")" == "$size" && "$(sha256_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		"${DOWNLOAD_BASE}/${file}" -o "$part"
	# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
	# leaving no file behind.
	[[ -f $part ]] || fail "download of ${file} failed."

	actual_size="$(size_of "$part")"
	if [[ $actual_size != "$size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${size}, got ${actual_size}." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	actual="$(sha256_of "$part")"
	if [[ $actual != "$digest" ]]; then
		echo "Error: checksum mismatch for ${file}" >&2
		echo "  expected ${digest}" >&2
		echo "  actual   ${actual}" >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified sha256"
	printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
