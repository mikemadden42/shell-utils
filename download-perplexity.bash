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

# Mirrors the Perplexity CLI ("perplexity") release bundles. The official
# install.sh is a small bootstrap: it downloads a versioned installer, checks
# it against an ECDSA P-256 signature from a pinned release key, and runs it.
# That installer carries the size and SHA256 of the bundle for every platform,
# signed again as a perplexity-bundles-v1 statement, and fetches the one for
# this machine. This makes the same checks without running the installer: it
# resolves the channel's current publication, verifies the installer's
# signature and then the bundle statement's, and downloads every platform's
# bundle into perplexity-<version>/, checking each against its size and SHA256.
#
# Usage: download-perplexity.bash [CHANNEL]   (defaults to production)

if [[ ${1-} == -h || ${1-} == --help ]]; then
	print_script_help "$script_path"
	exit 0
fi

HOST="${PERPLEXITY_SETUP_HOST:-https://releases.perplexity.ai}"
CHANNEL="${1:-${PERPLEXITY_CHANNEL:-production}}"

# Release keys to trust, as base64 SPKI DER, copied from the official
# install.sh. A publication names its key by the SHA-256 of that DER, so when
# Perplexity rotates keys, add the new one from install.sh here.
RELEASE_KEYS=(
	MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAELPdaXJO5SrskxWOpCju5GnzlLxOmcBV/RPSr2KIVCi6/N07G4kE4gIY4hKRdhaEi5pjZCrjk0i+MrwRBzsEORg==
)

# The platform the channel is resolved for. One publication carries the
# bundles for every platform, and the channel API refuses some (windows-amd64
# answers 403), so one that answers stands in for all of them.
RESOLVE_PLATFORM=linux-amd64

for required in curl jq openssl; do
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

verify_signature() {
	openssl dgst -sha256 -verify "$key_pem" -signature "$2" "$1" >/dev/null 2>&1
}

if [[ ! $CHANNEL =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
	fail "invalid channel '${CHANNEL}'."
fi

workspace="$(mktemp -d)"
trap 'rm -rf "$workspace"' EXIT

# The channel endpoint names its current publication in a canonical Link
# header, as the installer's own channel lookup reads it.
echo "Resolving the ${CHANNEL} channel..."
headers="$(fetch -o /dev/null -D - "$HOST/api/v1/artifacts/perplexity/channels/$CHANNEL/$RESOLVE_PLATFORM")" ||
	fail "could not resolve channel '${CHANNEL}'."
link="$(tr -d '\r' <<<"$headers" | sed -n 's/^[Ll]ink: *<\([^>]*\)>; rel="canonical"$/\1/p' | tail -n 1)"
if [[ ! $link =~ ^/api/v1/artifacts/perplexity/([a-z]+)/records/([A-Za-z0-9][A-Za-z0-9_-]*)$ ]]; then
	fail "channel '${CHANNEL}' names no publication."
fi
class="${BASH_REMATCH[1]}"
id="${BASH_REMATCH[2]}"

record="$(fetch "$HOST$link")" || fail "could not fetch publication ${id}."
version="$(jq -r '.display_version // empty' <<<"$record")"
key_id="$(jq -r '.key_id // empty' <<<"$record")"
version_pattern='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.[0-9]+(-rc)?\+[0-9a-f]{7,40}$'
if [[ ! $version =~ $version_pattern ]]; then
	fail "bad version '${version}' in publication ${id}."
fi
if [[ ! $key_id =~ ^[0-9a-f]{64}$ ]]; then
	fail "bad key id in publication ${id}."
fi

key_pem=""
for key in "${RELEASE_KEYS[@]}"; do
	printf '%s' "$key" | openssl base64 -d -A >"$workspace/key.der"
	[[ "$(sha256_of "$workspace/key.der")" == "$key_id" ]] || continue
	openssl pkey -pubin -inform DER -in "$workspace/key.der" -out "$workspace/key.pem" 2>/dev/null ||
		fail "release key ${key_id} does not parse."
	key_pem="$workspace/key.pem"
	break
done
if [[ -z $key_pem ]]; then
	fail "publication ${id} is signed by key ${key_id}, which this script does not trust; add the current key from ${HOST}/install.sh to RELEASE_KEYS."
fi

# The publication's own installer is immutable and signed; the record that
# pointed at it is not, so everything below is checked against the installer.
echo "Verifying publication ${id} (${version})..."
artifacts="$HOST/artifacts/pplx-maven/com/perplexity/devx/perplexity/$version"
installer="$workspace/install.sh"
fetch -o "$installer" "$artifacts/perplexity-$version-install-$id.sh" ||
	fail "could not fetch the installer for ${version}."
fetch -o "$installer.sig" "$artifacts/perplexity-$version-install-$id.sh.sig" ||
	fail "could not fetch the installer signature for ${version}."
verify_signature "$installer" "$installer.sig" || fail "installer signature verification failed."

# Read the installer's catalog declarations as text; it is never run.
catalog_value() {
	sed -n "s/^readonly CATALOG_$1='\([^']*\)'\$/\1/p" "$installer"
}
grep -qxF '# perplexity-install-protocol: catalog-v1' "$installer" ||
	fail "installer for ${version} does not use the catalog protocol."
for pair in "CLASS $class" "PUBLICATION_ID $id" "VERSION $version" "SIGNING_KEY_ID $key_id"; do
	if [[ "$(catalog_value "${pair%% *}")" != "${pair#* }" ]]; then
		fail "installer's CATALOG_${pair%% *} does not match publication ${id}."
	fi
done
read -ra platforms <<<"$(catalog_value PLATFORMS)"
[[ ${#platforms[@]} -gt 0 ]] || fail "installer lists no platforms."

# catalog_bundle's case arms read: <platform>) printf '%s\n' '<size> <sha256>' ;;
bundles="$(awk -v q="'" '
	/^catalog_bundle\(\) \($/ { inside = 1; next }
	inside && /^\)$/ { exit }
	inside && $2 == "printf" {
		platform = $1; sub(/\)$/, "", platform)
		size = $4; sha = $5; gsub(q, "", size); gsub(q, "", sha)
		print platform, size, sha
	}
' "$installer")"

sizes=() digests=()
for platform in "${platforms[@]}"; do
	[[ $platform =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || fail "unsafe platform name ${platform}."
	read -r size digest extra <<<"$(awk -v p="$platform" '$1 == p { print $2, $3 }' <<<"$bundles")"
	if [[ ! ${size:-} =~ ^[1-9][0-9]*$ || ! ${digest:-} =~ ^[0-9a-f]{64}$ || -n ${extra:-} ]]; then
		fail "bad bundle entry for ${platform}."
	fi
	sizes+=("$size")
	digests+=("$digest")
done

# Rebuild the perplexity-bundles-v1 statement the publisher signed, so the
# sizes and digests count only once the release key vouches for them.
{
	printf 'perplexity-bundles-v1\nartifact=perplexity\nclass=%s\npublication_id=%s\ndisplay_version=%s\n' \
		"$class" "$id" "$version"
	for i in "${!platforms[@]}"; do
		printf 'file=%s/bundle.tar\tsize=%s\tsha256=%s\n' "${platforms[i]}" "${sizes[i]}" "${digests[i]}"
	done
} >"$workspace/bundles.txt"
catalog_value BUNDLES_SIGNATURE | openssl base64 -d -A >"$workspace/bundles.sig" ||
	fail "installer has no bundle signature."
verify_signature "$workspace/bundles.txt" "$workspace/bundles.sig" ||
	fail "bundle signature verification failed."

# Every platform's bundle is signed, but not every one is served: the Windows
# bundles answer 403 (the CLI officially supports only macOS and Linux). Ask
# first, so those are reported and skipped while any other failure stops.
served=()
for i in "${!platforms[@]}"; do
	status="$(curl -sS -I -o /dev/null -w '%{http_code}' --proto '=https' --tlsv1.2 \
		--connect-timeout 10 --max-time 30 \
		"$artifacts/perplexity-$version-executable-${platforms[i]}.tar")" || status=000
	case "$status" in
	200) served+=("$i") ;;
	403 | 404)
		[[ ${platforms[i]} == windows-* ]] || fail "could not reach the ${platforms[i]} bundle (HTTP ${status})."
		echo "  [${platforms[i]}] bundle not served (HTTP ${status}), skipping"
		;;
	*) fail "could not reach the ${platforms[i]} bundle (HTTP ${status})." ;;
	esac
done
[[ ${#served[@]} -gt 0 ]] || fail "no bundles are served for ${version}."

echo "Version ${version} (${#served[@]} of ${#platforms[@]} bundles)"

outdir="perplexity-${version}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir" "$workspace"' EXIT
lock_mirror "$stage_dir"

sums_file="perplexity-${version}-SHA256SUMS.txt"
files=()
for i in "${served[@]}"; do
	files+=("perplexity-${version}-${platforms[i]}.tar")
done
check_mirror_names "$sums_file" "${files[@]}"
sums_path="$stage_dir/.sums"
: >"$sums_path"

for i in "${served[@]}"; do
	platform="${platforms[i]}"
	size="${sizes[i]}"
	digest="${digests[i]}"
	file="perplexity-${version}-${platform}.tar"
	echo "[${platform}] ${file} ($((size / 1048576)) MiB)"

	# Skip only when the existing file already matches the signed digest.
	if [[ -f $file && "$(wc -c <"$file" | tr -d ' ')" == "$size" && "$(sha256_of "$file")" == "$digest" ]]; then
		echo "  already complete, skipping"
		printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		"$artifacts/perplexity-$version-executable-$platform.tar" -o "$part"
	# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
	# leaving no file behind.
	[[ -f $part ]] || fail "download of ${file} failed."

	actual_size="$(wc -c <"$part" | tr -d ' ')"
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
