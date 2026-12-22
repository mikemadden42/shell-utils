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

# Mirrors the Antigravity CLI ("agy") native builds. The official install.sh
# reads a per-platform manifest (version, url, sha512) from the Cloud Run
# auto-updater, downloads that platform's artifact, and installs it as agy.
# This walks every platform manifest and downloads each artifact into
# antigravity-<version>/, verifying it against the manifest's SHA512.
#
# The manifests only ever describe the current latest release; there is no
# versioned manifest endpoint, so this always mirrors latest.

BASE_URL="${ANTIGRAVITY_BASE_URL:-https://antigravity-cli-auto-updater-974169037036.us-central1.run.app}"

# Platform manifests to mirror. There is no index endpoint, so this list is
# the full namespace the official installers can request: install.sh builds
# darwin_<arch>, linux_<arch>, and linux_<arch>_musl when it detects musl;
# install.ps1 builds windows_<arch>. Both only ever emit amd64 or arm64.
#
# The musl manifests 404 today (Antigravity publishes glibc-only Linux builds),
# which the resolve loop reports and skips. They are listed anyway so that if
# musl builds do appear they get mirrored without a code change.
PLATFORMS=(
	darwin_amd64
	darwin_arm64
	linux_amd64
	linux_arm64
	linux_amd64_musl
	linux_arm64_musl
	windows_amd64
	windows_arm64
)

usage() {
	cat <<'EOF'
Usage: download-antigravity.bash

Download the latest release of the Antigravity CLI (agy) builds into
antigravity-<version>/, each file checked against the SHA512 its platform
manifest publishes. It takes no arguments.

Environment overrides: ANTIGRAVITY_BASE_URL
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

# Resolve every manifest first so the output directory can be named for the
# version before any large download starts.
VERSION=""
plats=() urls=() digests=() files=()
echo "Fetching manifests from ${BASE_URL}..."
for platform in "${PLATFORMS[@]}"; do
	manifest_url="$BASE_URL/manifests/${platform}.json"
	if ! response="$(metadata_curl "$manifest_url" -sSL --connect-timeout 10 --max-time 30 --write-out $'\n%{http_code}')"; then
		echo "Error: could not fetch manifest for ${platform}." >&2
		exit 1
	fi
	status="${response##*$'\n'}"
	if [[ $status == 404 && $platform == *_musl ]]; then
		echo "  [${platform}] manifest unavailable (HTTP 404), skipping"
		continue
	fi
	if [[ $status != 200 ]]; then
		echo "Error: manifest for ${platform} returned HTTP ${status}." >&2
		exit 1
	fi
	manifest="${response%$'\n'*}"
	ver="$(jq -r '.version // empty' <<<"$manifest")"
	url="$(jq -r '.url // empty' <<<"$manifest")"
	digest="$(jq -r '.sha512 // empty' <<<"$manifest")"
	if [[ -z $url || -z $digest ]]; then
		echo "Error: malformed manifest for ${platform}." >&2
		exit 1
	fi
	if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9._+-]+)?$ ]]; then
		echo "Error: bad version '${ver}' for ${platform}." >&2
		exit 1
	fi
	if [[ ! $digest =~ ^[0-9a-f]{128}$ ]]; then
		echo "Error: bad sha512 for ${platform}." >&2
		exit 1
	fi
	if [[ $url != https://* ]]; then
		echo "Error: refusing non-HTTPS URL for ${platform}: ${url}" >&2
		exit 1
	fi
	if [[ -z $VERSION ]]; then
		VERSION="$ver"
	elif [[ $ver != "$VERSION" ]]; then
		echo "Error: ${platform} version ${ver} differs from ${VERSION}; retry after the rollout." >&2
		exit 1
	fi

	case "$url" in
	*.tar.gz*) ext=".tar.gz" ;;
	*.exe*) ext=".exe" ;;
	*) ext="" ;;
	esac

	plats+=("$platform")
	urls+=("$url")
	digests+=("$digest")
	files+=("antigravity-${VERSION}-${platform}${ext}")
done

if [[ -z $VERSION ]]; then
	echo "Error: no usable manifests found." >&2
	exit 1
fi

echo "Version ${VERSION} (${#files[@]} artifacts)"

outdir="antigravity-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="antigravity-${VERSION}-SHA512SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!files[@]}"; do
	file="${files[i]}"
	url="${urls[i]}"
	digest="${digests[i]}"
	echo "[${plats[i]}] ${file}"

	# Skip only when the existing file already matches the advertised digest.
	if [[ -f $file && "$(sha512_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--url "$url" -o "$part"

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
