#!/usr/bin/env bash
set -euo pipefail

# Mirrors the Antigravity desktop app builds. The app updates itself with
# electron-updater's generic provider: it reads latest-<arch>-<os>.yml from the
# auto-updater's /manifest/ path, which lists the artifact to fetch with its
# SHA512 and size. This walks every platform manifest and downloads each
# artifact into antigravity-desktop-<version>/, verifying it against both.
#
# Those artifacts are the update payloads, not every installer the download
# page links: the macOS .zip (the .app, not the .dmg), the Linux .AppImage (not
# the .tar.gz), and the Windows .exe installer. They are the only builds with
# published checksums; the download page's .dmg and .tar.gz have none.
#
# The manifests only ever describe the current latest release, so this always
# mirrors latest.

BASE_URL="${ANTIGRAVITY_DESKTOP_BASE_URL:-https://antigravity-hub-auto-updater-974169037036.us-central1.run.app}"

# Platform manifests to mirror. There is no index endpoint, so this list is
# the namespace the app itself requests: its update channel is
# latest-<process.arch>, to which electron-updater appends -mac or -linux, and
# the app appends -win on Windows.
#
# arm64-linux 404s today: the arm64 AppImage is published, but the app only
# updates itself from an AppImage and no manifest lists that one. It is listed
# anyway so that it gets mirrored once a manifest appears.
PLATFORMS=(
	arm64-mac
	x64-mac
	x64-linux
	arm64-linux
	x64-win
	arm64-win
)

for required in curl base64 od; do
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

# electron-updater manifests carry the SHA512 base64-encoded; sha512sum and
# SHA512SUMS.txt use hex.
base64_to_hex() {
	printf '%s' "$1" | base64 -d 2>/dev/null | od -An -v -tx1 | tr -d ' \n'
}

# Prints "url sha512 size" for each entry of the manifest's files list. The
# manifests are flat electron-builder YAML, so this reads them line by line
# rather than requiring a YAML parser.
manifest_files() {
	awk '
		function flush() { if (url != "") print url, sha, size; url = sha = size = "" }
		/^files:/ { in_files = 1; next }
		/^[^ ]/ { flush(); in_files = 0 }
		!in_files { next }
		/^  - url: / { flush(); url = $3; next }
		/^    sha512: / { sha = $2; next }
		/^    size: / { size = $2; next }
		END { flush() }
	' <<<"$1"
}

# Resolve every manifest first so the output directory can be named for the
# version before any large download starts.
VERSION=""
plats=() urls=() digests=() sizes=() files=()
echo "Fetching manifests from ${BASE_URL}..."
for platform in "${PLATFORMS[@]}"; do
	manifest_url="$BASE_URL/manifest/latest-${platform}.yml"
	# A missing manifest is expected (arm64-linux today), and this loop reports
	# it itself, so suppress curl's own error rather than printing both.
	if ! manifest="$(curl -fsSL --connect-timeout 10 --max-time 30 "$manifest_url" 2>/dev/null)"; then
		echo "  [${platform}] manifest unavailable, skipping"
		continue
	fi
	# The Windows manifests are served with CRLF line endings.
	manifest="${manifest//$'\r'/}"
	ver="$(sed -n 's/^version: *//p' <<<"$manifest" | head -n 1)"
	entries="$(manifest_files "$manifest")"
	if [[ -z $entries ]]; then
		echo "  [${platform}] manifest lists no files, skipping"
		continue
	fi
	if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
		echo "Error: bad version '${ver}' for ${platform}." >&2
		exit 1
	fi
	if [[ -z $VERSION ]]; then
		VERSION="$ver"
	elif [[ $ver != "$VERSION" ]]; then
		echo "  [${platform}] version ${ver} differs from ${VERSION}, skipping"
		continue
	fi

	while read -r url sha size; do
		digest="$(base64_to_hex "$sha")"
		if [[ ! $digest =~ ^[0-9a-f]{128}$ ]]; then
			echo "Error: bad sha512 for ${platform}." >&2
			exit 1
		fi
		if [[ ! $size =~ ^[0-9]+$ ]]; then
			echo "Error: bad size for ${platform}." >&2
			exit 1
		fi

		case "$url" in
		*.zip) ext=".zip" ;;
		*.AppImage) ext=".AppImage" ;;
		*.exe) ext=".exe" ;;
		*.dmg) ext=".dmg" ;;
		*) ext="" ;;
		esac
		file="antigravity-desktop-${VERSION}-${platform}${ext}"
		for seen in "${files[@]}"; do
			if [[ $seen == "$file" ]]; then
				echo "  [${platform}] second ${ext:-artifact} listed, skipping ${url##*/}"
				continue 2
			fi
		done

		plats+=("$platform")
		urls+=("$url")
		digests+=("$digest")
		sizes+=("$size")
		files+=("$file")
	done <<<"$entries"
done

if [[ -z $VERSION ]]; then
	echo "Error: no usable manifests found." >&2
	exit 1
fi

echo "Version ${VERSION} (${#files[@]} artifacts)"

outdir="antigravity-desktop-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"

sums_file="antigravity-desktop-${VERSION}-SHA512SUMS.txt"
: >"$sums_file"

for i in "${!files[@]}"; do
	file="${files[i]}"
	url="${urls[i]}"
	digest="${digests[i]}"
	size="${sizes[i]}"
	echo "[${plats[i]}] ${file} ($((size / 1048576)) MiB)"

	# Skip only when the existing file already matches the advertised digest.
	if [[ -f $file && "$(sha512_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_file"
		continue
	fi

	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		"$url" -o "$file"

	actual_size="$(wc -c <"$file" | tr -d ' ')"
	if [[ $actual_size != "$size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${size}, got ${actual_size}." >&2
		echo "  delete the file and re-run to download it fresh." >&2
		exit 1
	fi
	actual="$(sha512_of "$file")"
	if [[ $actual != "$digest" ]]; then
		echo "Error: checksum mismatch for ${file}" >&2
		echo "  expected ${digest}" >&2
		echo "  actual   ${actual}" >&2
		echo "  delete the file and re-run to download it fresh." >&2
		exit 1
	fi
	echo "  verified sha512"
	printf '%s  %s\n' "$digest" "$file" >>"$sums_file"
done

echo
echo "SHA512 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
