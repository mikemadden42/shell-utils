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

# Mirrors the Blood programming language ("blood") toolchain builds
# (https://blood-lang.org). Each GitHub release publishes a
# blood-<version>-<os>-<arch> archive per platform and a SHA256SUMS.txt
# covering them. This downloads every platform archive into blood-<version>/
# and verifies each against that file. GitHub also records its own SHA256
# digest for every release asset, so when the API answers, each SHA256SUMS.txt
# entry is checked against it too.
#
# The release also ships UPGRADE.md, api-diff.txt and api-sigs.tar.gz; those
# are listed in SHA256SUMS.txt but not mirrored here.
#
# Usage: download-blood.bash [VERSION]   (VERSION defaults to latest)

if [[ ${1-} == -h || ${1-} == --help ]]; then
	print_script_help "$script_path"
	exit 0
fi

REPO="${BLOOD_REPO:-anomalyco/blood}"
REPO_URL="https://github.com/${REPO}"
API_URL="https://api.github.com/repos/${REPO}"
VERSION_INPUT="${1:-${BLOOD_VERSION:-latest}}"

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

# Resolve the release tag. /releases/latest redirects to /releases/tag/<tag>,
# which avoids the GitHub API and its unauthenticated rate limit.
if [[ $VERSION_INPUT == latest ]]; then
	echo "Resolving latest release from ${REPO_URL}..."
	effective="$(metadata_curl "${REPO_URL}/releases/latest" -fsSL -o /dev/null -w '%{url_effective}' \
		--connect-timeout 10 --max-time 30)"
	tag="${effective##*/tag/}"
	if [[ $tag == "$effective" || -z $tag ]]; then
		fail "could not resolve the latest tag from '${effective}'."
	fi
else
	tag="v${VERSION_INPUT#v}"
fi

VERSION="${tag#v}"
if [[ ! $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]; then
	fail "invalid version '${VERSION_INPUT}' (tag '${tag}')."
fi

base="${REPO_URL}/releases/download/${tag}"

echo "Fetching SHA256SUMS.txt for ${tag}..."
sums="$(metadata_curl "${base}/SHA256SUMS.txt" -fsSL --connect-timeout 10 --max-time 30)" ||
	fail "could not fetch SHA256SUMS.txt for ${tag}."
# curl 8.14 can exit 0 on an HTTP error when retrying; an empty body is that.
[[ -n $sums ]] || fail "SHA256SUMS.txt for ${tag} is empty or missing."

# GitHub's own digests, as "<name> <sha256>" lines. A cross-check only: the
# mirror still runs, on SHA256SUMS.txt alone, when the API is unavailable.
github_digests=""
if release="$(metadata_curl "${API_URL}/releases/tags/${tag}" -fsSL --connect-timeout 10 --max-time 30 2>/dev/null)"; then
	github_digests="$(jq -r '.assets[]? | select(.digest? // "" | startswith("sha256:")) | "\(.name) \(.digest[7:])"' <<<"$release" 2>/dev/null || true)"
fi
if [[ -z $github_digests ]]; then
	echo "  GitHub API unavailable; checking against SHA256SUMS.txt only"
fi

# SHA256SUMS.txt drives the mirror: the blood-<version>-<os>-<arch>.<ext> lines
# are the builds.
names=() digests=() files=()
while read -r digest name; do
	name="${name#\*}"
	[[ $name == "blood-${VERSION}-"* ]] || continue
	platform="${name#"blood-${VERSION}-"}"
	[[ $platform =~ ^[a-z]+-[a-z0-9_]+\.(tar\.gz|zip)$ ]] || continue
	[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "bad sha256 for ${name} in SHA256SUMS.txt."
	if [[ -n $github_digests ]]; then
		recorded="$(awk -v n="$name" '$1 == n { print $2 }' <<<"$github_digests")"
		if [[ $recorded != "$digest" ]]; then
			fail "SHA256SUMS.txt and GitHub disagree on ${name} (${digest} vs ${recorded:-none})."
		fi
	fi
	names+=("$name")
	digests+=("$digest")
	files+=("$name")
done <<<"$sums"

[[ ${#names[@]} -gt 0 ]] || fail "SHA256SUMS.txt for ${tag} lists no platform builds."

echo "Version ${VERSION} (${#names[@]} builds)"

outdir="blood-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="blood-${VERSION}-SHA256SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!names[@]}"; do
	file="${files[i]}"
	digest="${digests[i]}"
	echo "${file}"

	# Skip only when the existing file already matches the published digest.
	if [[ -f $file && "$(sha256_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 5 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		"${base}/${names[i]}" -o "$part"
	# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
	# leaving no file behind.
	[[ -f $part ]] || fail "download of ${file} failed."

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
