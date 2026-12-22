#!/usr/bin/env bash
set -euo pipefail

# Mirrors the Antigravity IDE builds (the standalone VS Code-based editor, not
# the Antigravity desktop app). The IDE updates itself through a VS Code-style
# update API, /api/update/<platform>/stable/latest, which answers with the
# artifact URL and its SHA256. This asks it for every platform and downloads
# each artifact into antigravity-ide-<version>/, verifying it against that
# SHA256.
#
# Those artifacts are the update payloads: the macOS .zip (the .app, not the
# download page's .dmg), the Linux .tar.gz, and the Windows user installer.
# The API only has a stable channel and only describes its latest release, so
# this always mirrors latest stable.

BASE_URL="${ANTIGRAVITY_IDE_BASE_URL:-https://antigravity-ide-auto-updater-974169037036.us-central1.run.app}"

# Update API platform keys, in VS Code's naming: darwin is Intel, and Windows
# serves the per-user installer (win32-x64-archive answers with the same
# file). Keys the API does not know answer 400 and are reported and skipped.
PLATFORMS=(
	darwin-arm64
	darwin
	linux-x64
	linux-arm64
	win32-x64-user
	win32-arm64-user
)

for required in curl jq; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

if command -v sha256sum >/dev/null; then
	sha256=(sha256sum)
	sha_style=coreutils
elif command -v shasum >/dev/null; then
	sha256=(shasum -a 256)
	sha_style=coreutils
elif command -v openssl >/dev/null; then
	sha256=(openssl dgst -sha256)
	sha_style=openssl
else
	echo "Error: sha256sum, shasum, or openssl is required." >&2
	exit 1
fi

sha256_of() {
	local out
	out="$("${sha256[@]}" "$1")" || return 1
	if [[ $sha_style == openssl ]]; then
		# "SHA2-256(file)= <hex>" -> "<hex>"
		out="${out##*=}"
		printf '%s' "${out# }"
	else
		printf '%s' "${out%% *}"
	fi
}

# Resolve every platform first so the output directory can be named for the
# version before any large download starts.
VERSION=""
plats=() urls=() digests=() files=()
echo "Querying the update API at ${BASE_URL}..."
for platform in "${PLATFORMS[@]}"; do
	if ! info="$(curl -fsSL --connect-timeout 10 --max-time 30 "$BASE_URL/api/update/${platform}/stable/latest" 2>/dev/null)"; then
		echo "  [${platform}] no update entry, skipping"
		continue
	fi
	url="$(jq -r '.url // empty' <<<"$info")"
	digest="$(jq -r '.sha256hash // empty' <<<"$info")"
	if [[ -z $url || -z $digest ]]; then
		echo "  [${platform}] malformed update entry, skipping"
		continue
	fi
	if [[ ! $digest =~ ^[0-9a-f]{64}$ ]]; then
		echo "Error: bad sha256 for ${platform}." >&2
		exit 1
	fi
	if [[ $url != https://* ]]; then
		echo "Error: refusing non-HTTPS URL for ${platform}: ${url}" >&2
		exit 1
	fi

	# productVersion is the VS Code base; the IDE's own version only appears
	# in the release directory, .../stable/<version>-<build id>/<platform>/.
	if [[ ! $url =~ /stable/([0-9]+\.[0-9]+\.[0-9]+)-[0-9]+/ ]]; then
		echo "Error: no version in the ${platform} URL ${url}." >&2
		exit 1
	fi
	ver="${BASH_REMATCH[1]}"
	if [[ -z $VERSION ]]; then
		VERSION="$ver"
	elif [[ $ver != "$VERSION" ]]; then
		echo "  [${platform}] version ${ver} differs from ${VERSION}, skipping"
		continue
	fi

	case "$url" in
	*.zip) ext=".zip" ;;
	*.tar.gz) ext=".tar.gz" ;;
	*.exe) ext=".exe" ;;
	*.dmg) ext=".dmg" ;;
	*) ext="" ;;
	esac

	plats+=("$platform")
	# The file names hold a space ("Antigravity IDE.zip").
	urls+=("${url// /%20}")
	digests+=("$digest")
	files+=("antigravity-ide-${VERSION}-${platform}${ext}")
done

if [[ -z $VERSION ]]; then
	echo "Error: no usable update entries found." >&2
	exit 1
fi

echo "Version ${VERSION} (${#files[@]} artifacts)"

outdir="antigravity-ide-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"

sums_file="antigravity-ide-${VERSION}-SHA256SUMS.txt"
: >"$sums_file"

for i in "${!files[@]}"; do
	file="${files[i]}"
	url="${urls[i]}"
	digest="${digests[i]}"
	echo "[${plats[i]}] ${file}"

	# Skip only when the existing file already matches the advertised digest.
	if [[ -f $file && "$(sha256_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_file"
		continue
	fi

	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--url "$url" -o "$file"
	# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
	# leaving no file behind.
	if [[ ! -f $file ]]; then
		echo "Error: download of ${file} failed." >&2
		exit 1
	fi

	actual="$(sha256_of "$file")"
	if [[ $actual != "$digest" ]]; then
		echo "Error: checksum mismatch for ${file}" >&2
		echo "  expected ${digest}" >&2
		echo "  actual   ${actual}" >&2
		echo "  delete the file and re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified sha256"
	printf '%s  %s\n' "$digest" "$file" >>"$sums_file"
done

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
