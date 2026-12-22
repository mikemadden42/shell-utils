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

# Mirrors the OpenAI Codex CLI standalone package archives. The official
# install.sh resolves a release, downloads one codex-package-<target>.tar.gz
# for the current platform, and unpacks it into ~/.codex. This downloads the
# package archive for every platform into codex-<version>/ and verifies each
# against the SHA256 digest the release metadata advertises.
#
# Usage: download-codex.bash [VERSION]   (VERSION defaults to latest)

if [[ ${1-} == -h || ${1-} == --help ]]; then
	print_script_help "$script_path"
	exit 0
fi

VERSION_INPUT="${1:-${CODEX_RELEASE:-latest}}"
BASE_URL="${CODEX_RELEASES_BASE_URL:-https://releases.openai.com/codex}"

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

# Accept latest, x.y.z, and pre-releases, with or without a rust-v / v prefix.
version="${VERSION_INPUT#rust-v}"
version="${version#v}"
if [[ $version != latest &&
	! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-alpha(\.[0-9]+){0,2}|-beta(\.[0-9]+)?)?$ ]]; then
	echo "Error: invalid version '${VERSION_INPUT}'. Expected latest or x.y.z[-alpha|-beta]." >&2
	exit 1
fi

if [[ $version == latest ]]; then
	metadata_url="$BASE_URL/channels/latest"
else
	metadata_url="$BASE_URL/releases/$version/release.json"
fi

echo "Fetching release metadata (${version})..."
metadata="$(metadata_curl "$metadata_url" -fsSL --connect-timeout 10 --max-time 30)"

# tag_name looks like rust-v0.147.0; the release version is the part after it.
tag="$(jq -r '.tag_name // empty' <<<"$metadata")"
VERSION="${tag#rust-v}"
if [[ ! $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9._+-]+)?$ ]]; then
	echo "Error: could not resolve version from metadata (tag '${tag}')." >&2
	exit 1
fi
if [[ $version != latest && $VERSION != "$version" ]]; then
	echo "Error: metadata version ${VERSION} does not match requested ${version}." >&2
	exit 1
fi

# Mirror every codex-package-<target>.tar.gz the release publishes (a
# self-contained package: codex plus the codex-code-mode-host, rg, and — on
# Linux — bwrap helpers). Deriving the list from the release means newly added
# targets are picked up automatically instead of silently going unmirrored.
targets=()
while IFS= read -r target; do
	targets+=("$target")
done < <(jq -r '.assets[].name
	| select(startswith("codex-package-") and endswith(".tar.gz"))
	| ltrimstr("codex-package-") | rtrimstr(".tar.gz")' <<<"$metadata" | sort)
if ((${#targets[@]} == 0)); then
	echo "Error: release publishes no codex-package archives." >&2
	exit 1
fi

echo "Mirroring ${#targets[@]} targets..."

outdir="codex-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="codex-${VERSION}-SHA256SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

assets=()
for target in "${targets[@]}"; do
	if [[ ! $target =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
		echo "Error: unsafe target name ${target}." >&2
		exit 1
	fi
	assets+=("codex-package-${target}.tar.gz")
done

check_mirror_names "$sums_file" "${assets[@]}"
for i in "${!assets[@]}"; do
	target="${targets[i]}"
	asset="${assets[i]}"
	entry="$(jq -c --arg n "$asset" '.assets[] | select(.name == $n)' <<<"$metadata")"
	url="$(jq -r '.browser_download_url' <<<"$entry")"
	if [[ $url != https://* ]]; then
		echo "Error: refusing non-HTTPS URL for ${asset}: ${url}" >&2
		exit 1
	fi
	digest="$(jq -r '.digest' <<<"$entry")"
	digest="${digest#sha256:}"
	if [[ ! $digest =~ ^[0-9a-f]{64}$ ]]; then
		echo "Error: bad digest for ${asset}." >&2
		exit 1
	fi

	echo "[${target}] ${asset}"

	# Skip only when the existing file already matches the advertised digest.
	if [[ -f $asset && "$(sha256_of "$asset")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$asset" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$asset"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--url "$url" -o "$part"

	actual="$(sha256_of "$part")"
	if [[ $actual != "$digest" ]]; then
		echo "Error: checksum mismatch for ${asset}" >&2
		echo "  expected ${digest}" >&2
		echo "  actual   ${actual}" >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified ${digest}"
	printf '%s  %s\n' "$digest" "$asset" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
