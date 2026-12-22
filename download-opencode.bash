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

# Mirrors the OpenCode CLI ("opencode") builds. The official install script
# asks opencode.ai for the latest version and its npm package, then downloads
# the per-platform package tarball (@opencode/cli-<target>) from the npm
# registry. This reads the platform list from the main package's
# optionalDependencies, downloads every tarball into opencode-<version>/, and
# verifies each against the SHA-512 integrity the registry publishes.
#
# Targets include musl builds and -baseline builds for x64 CPUs without AVX2.
#
# Usage: download-opencode.bash [VERSION]   (defaults to latest)

if [[ ${1-} == -h || ${1-} == --help ]]; then
	print_script_help "$script_path"
	exit 0
fi

VERSION_INPUT="${1:-${OPENCODE_VERSION:-latest}}"
LATEST_URL="${OPENCODE_LATEST_URL:-https://opencode.ai/update/api/latest/cli/npm}"
PACKAGE="${OPENCODE_PACKAGE:-@opencode/cli}"

# Like the installer, honour an npm registry override.
REGISTRY="${NPM_CONFIG_REGISTRY:-${npm_config_registry:-https://registry.npmjs.org}}"
while [[ $REGISTRY == */ ]]; do
	REGISTRY="${REGISTRY%/}"
done

for required in curl jq base64 od; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

if command -v sha512sum >/dev/null; then
	sha512=(sha512sum)
	sha_style=coreutils
elif command -v shasum >/dev/null; then
	sha512=(shasum -a 512)
	sha_style=coreutils
elif command -v openssl >/dev/null; then
	sha512=(openssl dgst -sha512)
	sha_style=openssl
else
	echo "Error: sha512sum, shasum, or openssl is required." >&2
	exit 1
fi

fail() {
	echo "Error: $*" >&2
	exit 1
}

sha512_of() {
	local out
	out="$("${sha512[@]}" "$1")" || return 1
	if [[ $sha_style == openssl ]]; then
		# "SHA2-512(file)= <hex>" -> "<hex>"
		out="${out##*=}"
		printf '%s' "${out# }"
	else
		printf '%s' "${out%% *}"
	fi
}

fetch() {
	metadata_curl "$1" -fsSL --connect-timeout 10 --max-time 60 --retry 2
}

# The registry URL of a package's metadata for one version; a scoped name's
# slash is escaped, as npm does.
metadata_url() {
	printf '%s/%s/%s' "$REGISTRY" "${1/\//%2f}" "$2"
}

# npm integrity strings are "sha512-<base64>", possibly beside other hashes.
integrity_to_hex() {
	local entry
	for entry in $1; do
		if [[ $entry == sha512-* ]]; then
			printf '%s' "${entry#sha512-}" | base64 -d 2>/dev/null | od -An -v -tx1 | tr -d ' \n'
			return
		fi
	done
}

version="${VERSION_INPUT#v}"
if [[ $version == latest ]]; then
	echo "Resolving latest version..."
	latest="$(fetch "$LATEST_URL")" || fail "could not fetch ${LATEST_URL}."
	version="$(jq -r '.version // empty' <<<"$latest")"
	# The installer takes the package scope from the latest metadata too.
	PACKAGE="$(jq -r --arg p "$PACKAGE" '.metadata.package // $p' <<<"$latest")"
fi
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
	fail "invalid version '${version}'."
fi
if [[ ! $PACKAGE =~ ^@[a-z0-9._-]+/[a-z0-9._-]+$ ]]; then
	fail "invalid package name '${PACKAGE}'."
fi

main="$(fetch "$(metadata_url "$PACKAGE" "$version")")" ||
	fail "${PACKAGE}@${version} is not on ${REGISTRY}."
# curl 8.14 can exit 0 on a 404 when retrying, so confirm what came back.
if [[ "$(jq -r '.version // empty' <<<"$main" 2>/dev/null)" != "$version" ]]; then
	fail "${PACKAGE}@${version} is not on ${REGISTRY}."
fi
# Each platform build is an optional dependency pinned to the same version.
platform_packages="$(jq -r '.optionalDependencies // {} | to_entries[] | "\(.key) \(.value)"' <<<"$main" | sort)"
[[ -n $platform_packages ]] || fail "${PACKAGE}@${version} lists no platform packages."

# Resolve every platform first so a bad entry stops the run before any large
# download starts.
targets=() urls=() digests=() files=()
echo "Fetching package metadata for ${PACKAGE}@${version}..."
while read -r name pinned; do
	target="${name#"${PACKAGE}-"}"
	if [[ $target == "$name" || ! $target =~ ^[a-z0-9-]+$ ]]; then
		echo "  [${name}] not a ${PACKAGE}-<target> package, skipping"
		continue
	fi
	if [[ $pinned != "$version" ]]; then
		echo "  [${target}] pinned to ${pinned}, not ${version}, skipping"
		continue
	fi
	info="$(fetch "$(metadata_url "$name" "$version")")" || fail "could not fetch ${name}@${version}."
	url="$(jq -r '.dist.tarball // empty' <<<"$info")"
	digest="$(integrity_to_hex "$(jq -r '.dist.integrity // empty' <<<"$info")")"
	if [[ ! $digest =~ ^[0-9a-f]{128}$ ]]; then
		fail "no sha512 integrity for ${name}@${version}."
	fi
	if [[ $url != https://* ]]; then
		fail "refusing non-HTTPS tarball URL for ${target}: ${url}"
	fi
	targets+=("$target")
	urls+=("$url")
	digests+=("$digest")
	files+=("opencode-${version}-${target}.tgz")
done <<<"$platform_packages"

[[ ${#targets[@]} -gt 0 ]] || fail "no usable platform packages found."

echo "Version ${version} (${#targets[@]} targets)"

outdir="opencode-${version}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="opencode-${version}-SHA512SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!targets[@]}"; do
	file="${files[i]}"
	digest="${digests[i]}"
	echo "[${targets[i]}] ${file}"

	# Skip only when the existing file already matches the published digest.
	if [[ -f $file && "$(sha512_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--url "${urls[i]}" -o "$part"
	# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
	# leaving no file behind.
	[[ -f $part ]] || fail "download of ${file} failed."

	actual="$(sha512_of "$part")"
	if [[ $actual != "$digest" ]]; then
		echo "Error: checksum mismatch for ${file}" >&2
		echo "  expected ${digest}" >&2
		echo "  actual   ${actual}" >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified sha512"
	printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA512 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
