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

# Mirrors a Zig release into zig-<version>/. ziglang.org publishes a JSON index
# (download/index.json) listing every tarball of every release with its
# SHA256 and size; this downloads the chosen tarballs, each with its minisign
# signature (.minisig), and verifies each against both.
#
# ziglang.org asks automated downloads to use the community mirrors
# (download/community-mirrors.txt) rather than its single server, so each file
# is fetched from those, tried in random order, with ziglang.org as the last
# resort. The index itself always comes from ziglang.org, so a mirror cannot
# change the SHA256 a file is checked against. When minisign is installed,
# each tarball's signature is also verified against the Zig Software
# Foundation's public key; either way the signature's "file:" field must name
# the tarball, which stops a mirror passing off a different release.
#
# By default it takes the newest release, and the macOS, Linux and Windows
# builds for x86_64 and aarch64 plus the source tarball. --all takes every
# tarball the release publishes instead: the BSDs, the other Linux and Windows
# architectures, and the zig-bootstrap tarball too. VERSION may be "master",
# the latest development build.
#
# Usage: download-zig.bash [--all] [VERSION]   (e.g. 0.17.1 or master)

INDEX_URL="${ZIG_INDEX_URL:-https://ziglang.org/download/index.json}"
MIRRORS_URL="${ZIG_MIRRORS_URL:-https://ziglang.org/download/community-mirrors.txt}"
# The Zig Software Foundation's minisign key, from https://ziglang.org/download/.
ZIG_PUBKEY="RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U"
# Identifies the requests to the mirrors, which ziglang.org asks for.
SOURCE_TAG="mirror-script"

# What the default takes, besides the source tarball.
DEFAULT_PLATFORMS=(
	x86_64-macos
	aarch64-macos
	x86_64-linux
	aarch64-linux
	x86_64-windows
	aarch64-windows
)

usage() {
	cat <<'EOF'
Usage: download-zig.bash [--all] [VERSION]

Download a Zig release into zig-<VERSION>/, from the community mirrors with
ziglang.org as the fallback, verified against the SHA256 and size in
ziglang.org's download index and, when minisign is installed, against each
tarball's signature. VERSION defaults to the newest release; "master" takes
the latest development build.

  --all    download every tarball of the release instead of the macOS, Linux
           and Windows builds for x86_64 and aarch64 and the source tarball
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

for required in curl jq awk; do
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

have_minisign=false
if command -v minisign >/dev/null; then
	have_minisign=true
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

echo "Fetching the release index..."
index="$(metadata_curl "$INDEX_URL" -fsSL --connect-timeout 10 --max-time 60)" ||
	fail "could not fetch ${INDEX_URL}."
[[ -n $index ]] || fail "the release index is empty."

# The index lists "master" first, then releases newest first.
if [[ -z $version_input ]]; then
	key="$(jq -r '[keys_unsorted[] | select(. != "master")][0] // empty' <<<"$index")"
	[[ -n $key ]] || fail "the release index lists no release."
else
	key="$version_input"
fi
if [[ $key == master ]]; then
	version="$(jq -r '.master.version // empty' <<<"$index")"
else
	version="$key"
fi
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-dev\.[0-9]+\+[0-9a-f]+)?$ ]]; then
	fail "invalid version '${version_input:-$version}'."
fi

# One "url size sha256" line per tarball to mirror.
selection="$(jq -r --arg k "$key" --argjson all "$all" --arg platforms "${DEFAULT_PLATFORMS[*]}" '
	($platforms | split(" ")) as $wanted
	| .[$k] // {}
	| to_entries[]
	| select(.value | type == "object" and has("tarball"))
	| select($all or .key == "src" or (.key as $p | $wanted | index($p)))
	| "\(.value.tarball) \(.value.size) \(.value.shasum)"
' <<<"$index")"
[[ -n $selection ]] || fail "${version_input:-$key} is not in the release index."

urls=() names=() sizes=() digests=()
while read -r url size digest; do
	name="${url##*/}"
	# URLs come from the index, so hold them to ziglang.org and Zig's own
	# naming before they become paths.
	if [[ ! $url =~ ^https://ziglang\.org/(download/[0-9.]+|builds)/[^/]+$ ]]; then
		fail "unexpected tarball URL '${url}' in the release index."
	fi
	if [[ ! $name =~ ^zig-[A-Za-z0-9_.+-]+\.(tar\.xz|zip)$ ]]; then
		fail "unexpected file name '${name}' in the release index."
	fi
	[[ $size =~ ^[0-9]+$ ]] || fail "bad size for ${name}."
	[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "bad sha256 for ${name}."
	urls+=("$url")
	names+=("$name")
	sizes+=("$size")
	digests+=("$digest")
done <<<"$selection"

total=0
for size in "${sizes[@]}"; do
	total=$((total + size))
done
echo "Zig ${version} (${#names[@]} tarballs, $((total / 1048576)) MiB)"

# Mirrors in random order. Without the list, everything comes from ziglang.org.
mirrors=()
if mirror_list="$(metadata_curl "$MIRRORS_URL" -fsSL --connect-timeout 10 --max-time 30 2>/dev/null)"; then
	while read -r mirror; do
		[[ $mirror =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] || continue
		mirrors+=("${mirror%/}")
	done < <(awk -v seed="$RANDOM" 'BEGIN { srand(seed) } NF { print rand() "\t" $0 }' <<<"$mirror_list" |
		sort -n | cut -f2-)
fi
if [[ ${#mirrors[@]} -eq 0 ]]; then
	echo "  community mirror list unavailable; downloading from ziglang.org"
fi
if ! $have_minisign; then
	echo "  minisign not installed; checking signatures' file field and SHA256 only"
fi

outdir="zig-${version}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="zig-${version}-SHA256SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

all_names=("$sums_file")
for name in "${names[@]}"; do
	all_names+=("$name" "${name}.minisig")
done
check_mirror_names "${all_names[@]}"

# Check a downloaded tarball and its signature; print why on failure.
verify_tarball() {
	local file=$1 name=$2 size=$3 digest=$4 actual comment
	actual="$(size_of "$file")"
	if [[ $actual != "$size" ]]; then
		echo "size ${actual}, expected ${size}"
		return 1
	fi
	actual="$(sha256_of "$file")"
	if [[ $actual != "$digest" ]]; then
		echo "sha256 ${actual}, expected ${digest}"
		return 1
	fi
	comment="$(sed -n 's/^trusted comment: //p' "${file}.minisig")"
	if [[ $'\t'"$comment"$'\t' != *$'\t'"file:${name}"$'\t'* ]]; then
		echo "signature is for a different file (${comment:-no trusted comment})"
		return 1
	fi
	if $have_minisign && ! minisign -Vm "$file" -x "${file}.minisig" -P "$ZIG_PUBKEY" -q >/dev/null 2>&1; then
		echo "minisign signature does not verify"
		return 1
	fi
}

fetch_file() {
	curl -fL -R --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 2 --retry-delay 2 --connect-timeout 15 "$@"
}

for i in "${!names[@]}"; do
	name="${names[i]}"
	size="${sizes[i]}"
	digest="${digests[i]}"
	echo "${name} ($((size / 1048576)) MiB)"

	# Skip only when the existing file and signature already verify.
	if [[ -f $name && -f ${name}.minisig ]] && verify_tarball "$name" "$name" "$size" "$digest" >/dev/null; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$name" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$name"
	done_ok=false
	for source in ${mirrors[@]+"${mirrors[@]}"} ziglang; do
		if [[ $source == ziglang ]]; then
			url="${urls[i]}"
			query=""
			label="ziglang.org"
		else
			url="${source}/${name}"
			query="?source=${SOURCE_TAG}"
			label="${source#https://}"
		fi
		rm -f "$part" "${part}.minisig"
		echo "  from ${label}"
		# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
		# leaving no file behind, so check for the files as well.
		if ! fetch_file --progress-bar "${url}${query}" -o "$part" ||
			[[ ! -f $part ]] ||
			! fetch_file -sS "${url}.minisig${query}" -o "${part}.minisig" ||
			[[ ! -f ${part}.minisig ]]; then
			echo "    download failed"
			continue
		fi
		if reason="$(verify_tarball "$part" "$name" "$size" "$digest")"; then
			done_ok=true
			break
		fi
		echo "    rejected: ${reason}"
	done
	if ! $done_ok; then
		rm -f "$part" "${part}.minisig"
		fail "could not download a verified ${name} from any source."
	fi
	if $have_minisign; then
		echo "  verified sha256 and minisign signature"
	else
		echo "  verified sha256"
	fi
	printf '%s  %s\n' "$digest" "$name" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
