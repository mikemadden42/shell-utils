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

# Mirrors the ChatGPT desktop app (the Codex-based app, bundle com.openai.codex)
# for macOS and Linux into chatgpt-desktop-<version>/, from the same feeds the
# app and the package managers read, so every artifact is checked against
# published metadata:
#
#   macOS  Sparkle appcasts (appcast.xml for arm64, appcast-x64.xml for
#          Intel) list the full app .zip with its length and an Ed25519
#          signature, checked against the app's own SUPublicEDKey.
#   .deb   The apt repository's Release file gives the SHA256 of each
#          architecture's Packages index, which gives the SHA256 of the .deb.
#   .rpm   Each architecture's repomd.xml gives the SHA256 of primary.xml.zst,
#          which gives the SHA256 of the .rpm.
#
# Left out: the download page's .dmg files, which sit at fixed "latest" URLs
# with neither a version nor a checksum (the .zip carries the same app), and
# Windows, which ships only through the Microsoft Store. The feeds only
# describe the latest release, so this always mirrors latest.

BASE_URL="${CHATGPT_DESKTOP_BASE_URL:-https://persistent.oaistatic.com/codex-app-prod}"

# The Ed25519 key the app's Sparkle updater trusts, from SUPublicEDKey in
# ChatGPT.app/Contents/Info.plist. If OpenAI rotates it, copy the new one from
# there.
SPARKLE_PUBLIC_KEY='mNfr1v9t63BfgDtlw4C8lRvSY6uMggIXABDOCi3tS6k='

# "<platform> <appcast>" for macOS, and the architectures each Linux
# repository is read for.
APPCASTS=(
	"darwin-arm64 appcast.xml"
	"darwin-x64 appcast-x64.xml"
)
DEB_ARCHES=(amd64 arm64)
RPM_ARCHES=(x86_64 aarch64)

usage() {
	cat <<'EOF'
Usage: download-chatgpt-desktop.bash

Download the latest release of the ChatGPT desktop app for macOS and Linux
into chatgpt-desktop-<version>/, each file checked against the signatures
and checksums its update feeds publish. It takes no arguments.

Environment overrides: CHATGPT_DESKTOP_BASE_URL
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

for required in curl openssl zstd awk; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

fail() {
	echo "Error: $*" >&2
	exit 1
}

fetch() {
	curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
		--connect-timeout 10 --max-time 120 --retry 2 "$@"
}

# "SHA2-256(file)= <hex>" (OpenSSL) or "SHA256(file)= <hex>" (LibreSSL).
sha256_of() {
	local out
	out="$(openssl dgst -sha256 "$1")" || return 1
	printf '%s' "${out##* }"
}

size_of() {
	wc -c <"$1" | tr -d ' '
}

workspace="$(mktemp -d)"
trap 'rm -rf "$workspace"' EXIT

# An Ed25519 SPKI is a fixed 12-byte DER header followed by the raw 32-byte
# key. LibreSSL, which macOS ships as /usr/bin/openssl, cannot load one.
{
	printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'
	printf '%s' "$SPARKLE_PUBLIC_KEY" | openssl base64 -d -A
} >"$workspace/sparkle.der"
openssl pkey -pubin -inform DER -in "$workspace/sparkle.der" -out "$workspace/sparkle.pem" 2>/dev/null ||
	fail "this openssl cannot read Ed25519 keys; install OpenSSL 3 (macOS's LibreSSL cannot verify the app's Sparkle signatures)."

# Sparkle signs the whole archive with Ed25519, so the file is verified raw.
verify_sparkle() {
	printf '%s' "$2" | openssl base64 -d -A >"$workspace/sparkle.sig" &&
		openssl pkeyutl -verify -pubin -inkey "$workspace/sparkle.pem" -rawin \
			-in "$1" -sigfile "$workspace/sparkle.sig" >/dev/null 2>&1
}

# Prints the value of attribute $2 from the first tag in $1 that has it.
xml_attr() {
	sed -n "s/.*[[:space:]]$2=\"\([^\"]*\)\".*/\1/p" <<<"$1" | head -n 1
}

# Prints the newest of "version ..." lines, by version order.
newest() {
	sort -t ' ' -k 1,1V | tail -n 1
}

# Resolve every feed first so the output directory can be named for the
# version before any large download starts. Each artifact is either checked
# by SHA256 (kinds sha256) or by its Sparkle signature (kind sparkle).
VERSION=""
plats=() urls=() sizes=() kinds=() checks=() files=()

add_artifact() {
	local platform=$1 ver=$2 url=$3 size=$4 kind=$5 check=$6 ext=$7
	if [[ ! $size =~ ^[0-9]+$ ]]; then
		fail "bad size for ${platform}."
	fi
	if [[ -z $VERSION ]]; then
		VERSION="$ver"
	elif [[ $ver != "$VERSION" ]]; then
		echo "  [${platform}] version ${ver} differs from ${VERSION}, skipping"
		return
	fi
	if [[ $url != https://* ]]; then
		fail "refusing non-HTTPS URL for ${platform}: ${url}"
	fi
	plats+=("$platform")
	urls+=("$url")
	sizes+=("$size")
	kinds+=("$kind")
	checks+=("$check")
	files+=("chatgpt-desktop-${VERSION}-${platform}${ext}")
}

version_pattern='^[0-9]+\.[0-9]+\.[0-9]+$'

echo "Fetching feeds from ${BASE_URL}..."
for entry in "${APPCASTS[@]}"; do
	read -r platform appcast <<<"$entry"
	feed="$(fetch "$BASE_URL/$appcast")" || fail "could not fetch ${appcast}."
	# The newest release is the first item; its full archive is the first
	# enclosure, before the delta updates.
	item="$(awk '/<item>/ { inside = 1 } inside { print } /<\/item>/ { exit }' <<<"$feed")"
	ver="$(sed -n 's/.*<sparkle:shortVersionString>\([^<]*\)<.*/\1/p' <<<"$item" | head -n 1)"
	enclosure="$(grep -m 1 '<enclosure ' <<<"$item" || true)"
	url="$(xml_attr "$enclosure" url)"
	size="$(xml_attr "$enclosure" length)"
	signature="$(xml_attr "$enclosure" 'sparkle:edSignature')"
	if [[ ! $ver =~ $version_pattern || -z $url || -z $signature ]]; then
		fail "malformed appcast ${appcast}."
	fi
	add_artifact "$platform" "$ver" "$url" "$size" sparkle "$signature" .zip
done

release="$(fetch "$BASE_URL/linux/deb/dists/stable/Release")" || fail "could not fetch the apt Release file."
for arch in "${DEB_ARCHES[@]}"; do
	platform="linux-${arch}"
	index="main/binary-${arch}/Packages"
	# Release lists " <sha256> <size> <path>" lines under its SHA256: field.
	read -r index_sha index_size <<<"$(awk -v path="$index" '
		/^[^ ]/ { in_sha256 = ($1 == "SHA256:") }
		in_sha256 && $3 == path { print $1, $2; exit }
	' <<<"$release")"
	[[ ${index_sha:-} =~ ^[0-9a-f]{64}$ ]] || fail "Release lists no ${index}."
	fetch -o "$workspace/Packages" "$BASE_URL/linux/deb/dists/stable/$index" || fail "could not fetch ${index}."
	[[ "$(size_of "$workspace/Packages")" == "$index_size" ]] ||
		fail "${index} size does not match the Release file."
	[[ "$(sha256_of "$workspace/Packages")" == "$index_sha" ]] ||
		fail "${index} checksum does not match the Release file."
	read -r ver path size sha <<<"$(awk '
		function flush() { if (pkg == "chatgpt") print ver, file, size, sha; pkg = ver = file = size = sha = "" }
		/^$/ { flush(); next }
		/^Package: / { pkg = $2 } /^Version: / { ver = $2 } /^Filename: / { file = $2 }
		/^Size: / { size = $2 } /^SHA256: / { sha = $2 }
		END { flush() }
	' "$workspace/Packages" | newest)"
	if [[ ! ${ver:-} =~ $version_pattern || ! ${sha:-} =~ ^[0-9a-f]{64}$ || -z ${path:-} ]]; then
		fail "malformed ${index}."
	fi
	add_artifact "$platform" "$ver" "$BASE_URL/linux/deb/$path" "$size" sha256 "$sha" .deb
done

for arch in "${RPM_ARCHES[@]}"; do
	platform="linux-${arch}"
	repo="$BASE_URL/linux/rpm/$arch"
	repomd="$(fetch "$repo/repodata/repomd.xml")" || fail "could not fetch the ${arch} repomd.xml."
	# The <data type="primary"> block names primary.xml with its checksum.
	primary="$(awk '/<data type="primary">/ { inside = 1 } inside { print } inside && /<\/data>/ { exit }' <<<"$repomd")"
	primary_sha="$(sed -n 's/.*<checksum type="sha256">\([0-9a-f]*\)<.*/\1/p' <<<"$primary" | head -n 1)"
	primary_path="$(xml_attr "$primary" href)"
	if [[ ! $primary_sha =~ ^[0-9a-f]{64}$ || $primary_path != *.xml.zst ]]; then
		fail "unexpected ${arch} repomd.xml."
	fi
	fetch -o "$workspace/primary.xml.zst" "$repo/$primary_path" || fail "could not fetch the ${arch} primary.xml."
	[[ "$(sha256_of "$workspace/primary.xml.zst")" == "$primary_sha" ]] ||
		fail "${arch} primary.xml does not match repomd.xml."
	read -r ver path size sha <<<"$(zstd -dc "$workspace/primary.xml.zst" | awk '
		function attr(name,   s) {
			s = $0
			if (!match(s, name "=\"[^\"]*\"")) return ""
			s = substr(s, RSTART + length(name) + 2, RLENGTH - length(name) - 3)
			return s
		}
		/<package / { name = ver = sha = size = file = "" }
		/<name>/ { name = $0; gsub(/.*<name>|<\/name>.*/, "", name) }
		/<version / { ver = attr("ver") }
		/<checksum type="sha256"/ { sha = $0; gsub(/.*">|<\/checksum>.*/, "", sha) }
		/<size / { size = attr("package") }
		/<location / { file = attr("href") }
		/<\/package>/ { if (name == "chatgpt") print ver, file, size, sha }
	' | newest)"
	if [[ ! ${ver:-} =~ $version_pattern || ! ${sha:-} =~ ^[0-9a-f]{64}$ || -z ${path:-} || $path == */../* ]]; then
		fail "malformed ${arch} primary.xml."
	fi
	add_artifact "$platform" "$ver" "$repo/$path" "$size" sha256 "$sha" .rpm
done

[[ -n $VERSION ]] || fail "no usable feeds found."

echo "Version ${VERSION} (${#files[@]} artifacts)"

outdir="chatgpt-desktop-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir" "$workspace"' EXIT
lock_mirror "$stage_dir"

sums_file="chatgpt-desktop-${VERSION}-SHA256SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

# A file is complete when it has the advertised size and passes its check.
complete() {
	local file=$1 size=$2 kind=$3 check=$4
	[[ -f $file && "$(size_of "$file")" == "$size" ]] || return 1
	if [[ $kind == sparkle ]]; then
		verify_sparkle "$file" "$check"
	else
		[[ "$(sha256_of "$file")" == "$check" ]]
	fi
}

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!files[@]}"; do
	file="${files[i]}"
	size="${sizes[i]}"
	kind="${kinds[i]}"
	check="${checks[i]}"
	echo "[${plats[i]}] ${file} ($((size / 1048576)) MiB)"

	if complete "$file" "$size" "$kind" "$check"; then
		echo "  already complete, skipping"
		actual="$(sha256_of "$file")"
		printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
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

	actual_size="$(size_of "$part")"
	if [[ $actual_size != "$size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${size}, got ${actual_size}." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	actual="$(sha256_of "$part")"
	if [[ $kind == sparkle ]]; then
		if ! verify_sparkle "$part" "$check"; then
			echo "Error: Sparkle signature verification failed for ${file}." >&2
			echo "  re-run to download it fresh." >&2
			exit 1
		fi
		echo "  verified Ed25519 signature"
	else
		if [[ $actual != "$check" ]]; then
			echo "Error: checksum mismatch for ${file}" >&2
			echo "  expected ${check}" >&2
			echo "  actual   ${actual}" >&2
			echo "  re-run to download it fresh." >&2
			exit 1
		fi
		echo "  verified sha256"
	fi
	printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
