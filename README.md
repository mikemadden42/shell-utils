# shell-utils

Linux/macOS shell scripts

Run formatting and lint checks:

```bash
shfmt -d *.bash *.sh
shellcheck *.sh *.bash
```

Most scripts run on both. The utility sections below mark the ones that only
work on Linux (most of them Debian or Ubuntu) or only on macOS.

## Perl requirements

The `.pl` scripts are Perl 5.34 ports of the shell scripts and use only core
modules, but the ones that download over HTTPS also need `IO::Socket::SSL` and
`Net::SSLeay`, which are not core, plus the system CA certificates to verify
against. Without them they stop with `HTTPS support unavailable`.

- **macOS**: the system `/usr/bin/perl` includes both. Homebrew's Perl does not,
  and `#!/usr/bin/env perl` picks it when it comes first on `$PATH`; either run
  the script with `/usr/bin/perl` or install them with `cpan IO::Socket::SSL`.
- **Debian / Ubuntu**:

  ```bash
  sudo apt install perl libio-socket-ssl-perl libnet-ssleay-perl ca-certificates
  ```

- **RHEL / Fedora** (and Rocky, Alma, Amazon Linux):

  ```bash
  sudo dnf install perl perl-IO-Socket-SSL perl-Net-SSLeay ca-certificates
  ```

  Install the full `perl` package rather than just `perl-interpreter`: these
  distributions split core modules such as `HTTP::Tiny`, `JSON::PP`,
  `Digest::SHA` and `Time::Local` into packages of their own.

Check that HTTPS works:

```bash
perl -MHTTP::Tiny -e 'print HTTP::Tiny->can_ssl ? "ok\n" : (HTTP::Tiny->can_ssl)[1]'
```

## Download mirrors

The download scripts verify new artifacts in a temporary directory on the
destination filesystem. They publish the artifacts and their checksum lists
after every selected download passes verification and reject conflicting
output filenames, including names differing only in case. If a download
fails, the previous mirror stays intact. Rerun the script to fetch the missing
or changed artifacts afresh; verified files are reused.

The mirror scripts share publication helpers in `mirror-common.bash` and
`MirrorPublish.pm`. Keep the helper alongside the scripts when copying them.
Runs against the same output directory hold an advisory lock on
`.mirror-guard` (Bash needs `flock` or Perl for this). The guard file remains
in place so concurrent runs lock the same inode. The OS releases abandoned
locks automatically, and the next run removes abandoned staging files when
publication was never started. If publication was interrupted and recovery
files remain, the `.mirror-lock` symlink and staging directory are retained
for recovery. An existing lock from an older version without a guard marker
requires checking that the older run has stopped before removing its symlink.

Remote release metadata and its redirects require HTTPS. Downloaders that
support plaintext local mirrors allow direct HTTP requests to localhost,
127.0.0.1, or ::1, with redirects restricted to HTTPS.

## Codex CLI

`install-codex.bash` installs the OpenAI Codex CLI from its standalone package
archive, and `uninstall-codex.bash` removes it again:

```bash
./install-codex.bash            # latest
./install-codex.bash 0.154.0    # a specific release

./uninstall-codex.bash --dry-run  # show what would be removed
./uninstall-codex.bash            # remove the install, keep config and auth
./uninstall-codex.bash --purge    # also delete ~/.codex
```

The package cannot simply be unpacked onto `$PATH`: `codex` resolves its helper
binaries relative to its own directory. The installer reproduces the layout the
official `install.sh` builds, under `~/.codex/packages/standalone/releases/`,
with `~/.local/bin/codex` linked into it through a `current` symlink. Older
releases are left in place, so a bad upgrade can be rolled back by repointing
`current`.

Archives are verified against the digests the release metadata and
`codex-package_SHA256SUMS` publish before anything is unpacked. A mirror made by
`download-codex.bash` in the working directory is reused when its digest
matches. Neither script edits a shell profile; `$PATH` changes are printed for
you to make.

Both honour `CODEX_INSTALL_DIR` (default `~/.local/bin`) and `CODEX_HOME`
(default `~/.codex`).

`download-codex.bash` mirrors the `codex-package-<target>.tar.gz` archive for
every target the release publishes into `codex-<version>/`, verifying each
against the release metadata's SHA256 digest and writing a `SHA256SUMS.txt`:

```bash
./download-codex.bash           # latest
./download-codex.bash 0.154.0   # a specific release
```

`download-codex.pl` is a Perl 5.34 port with the same arguments, output and
`CODEX_RELEASES_BASE_URL` override. It needs no `curl`, `jq` or checksum tool:
`HTTP::Tiny`, `JSON::PP` and `Digest::SHA` replace them, and it resumes transfers
when retrying transient failures and holds archive downloads to HTTPS the way
the bash script's curl flags do.

`install-codex.pl` is a Perl 5.34 port of `install-codex.bash` with the same
arguments, output, layout and overrides, and it reuses a mirror from either
download script. It needs no `curl`, `jq` or checksum tool, but it still runs
the system `tar` to unpack: core `Archive::Tar` holds each entry in memory and
peaks around 1.5 GB on the `codex` binary, too much for an installer.

`uninstall-codex.pl` is a Perl 5.34 port of `uninstall-codex.bash` with the same
options, output and overrides. Like the bash script, it only removes links that
point into the standalone tree and asks before removing anything unless given
`--yes`; when input ends without an answer it reports the abort rather than
exiting silently.

## Release channel versions

`claude-code-versions.bash` and `codex-versions.bash` print the version each
release channel currently points at:

```console
$ ./claude-code-versions.bash
stable   2.1.236
latest   2.1.269

$ ./codex-versions.bash
latest      0.154.0
prerelease  0.155.0-alpha.3.10
```

Pass channel names to check others. A channel that cannot be fetched or does not
resolve to a version is reported without stopping the rest, and the script exits
non-zero.

The two tools' channels do not line up:

| Claude Code | Codex        | Meaning                                         |
|-------------|--------------|-------------------------------------------------|
| `stable`    | `latest`     | the current stable release                      |
| `latest`    | —            | a newer full release, not yet promoted          |
| —           | `prerelease` | the newest alpha                                |

Codex's `prerelease` channel is undocumented and unused by the official
`install.sh`, so it may change without notice.

`claude-code-versions.bash` needs only `curl`; `codex-versions.bash` also needs
`jq`, since Codex channels return release metadata rather than a bare version.
Both honour the same base-URL override as their download scripts
(`CLAUDE_CODE_RELEASES_BASE_URL`, `CODEX_RELEASES_BASE_URL`).

`claude-code-versions.pl` and `codex-versions.pl` are Perl 5.34 ports of the
bash scripts with the same arguments, output, exit status and base-URL
overrides. They fetch with the core `HTTP::Tiny` module instead of running
`curl`, and `codex-versions.pl` parses JSON with the core `JSON::PP` instead of
`jq`. HTTPS also needs `IO::Socket::SSL` and `Net::SSLeay`; see
[Perl requirements](#perl-requirements).

## Claude Code binaries

`download-claude-code.bash` mirrors the Claude Code native binary for every
platform `manifest.json` lists into `claude-<version>/`, verifying each against
the manifest's SHA256 and size and writing a `sha256sums.txt`:

```bash
./download-claude-code.bash           # stable
./download-claude-code.bash latest    # another channel
./download-claude-code.bash 2.1.311   # a specific release
```

`download-claude-code.pl` is a Perl 5.34 port with the same arguments, output
and `CLAUDE_CODE_RELEASES_BASE_URL` override. It needs no `curl`, `jq` or
checksum tool: `HTTP::Tiny`, `JSON::PP` and `Digest::SHA` replace them, and it
resumes transfers when retrying transient failures and holds binary downloads to
HTTPS the way the bash script's curl flags do.

## Claude desktop installers

`download-claude-desktop.bash` mirrors the Claude desktop app installers — the
macOS `.pkg`, both Windows `.msix` builds, and both Linux `.deb` packages:

```bash
./download-claude-desktop.bash                       # the five default targets
./download-claude-desktop.bash --dry-run             # resolve and print, download nothing
./download-claude-desktop.bash darwin/universal/dmg  # a specific target
```

Targets are written as `platform/arch/kind`. The macOS package is universal, so
it covers Intel as well as Apple Silicon; there is no separate Intel build. Also
published, and available by naming them: the macOS `.dmg`, the Squirrel
`Claude Setup.exe` for both Windows architectures, and per-arch darwin `.zip`s,
which are auto-update payloads rather than something to install. The download page hands each
platform an `/api/desktop/<target>/latest/redirect` URL that redirects to the
artifact on `downloads.claude.ai`, and `latest` is the only channel — pinned
versions and names like `stable` and `beta` are refused.

There is no manifest and no published checksum file, so unlike
`download-claude-code.bash` the target list is written out rather than derived.
Downloads are verified against the byte length and the ETag, which on these
objects is a plain MD5. That catches truncation and corruption but not
substitution, so the `sha256sums.txt` it writes is this mirror's own record, not
an upstream attestation.

The macOS endpoint may answer with a Cloudflare challenge instead of the
redirect. Because every target in a release shares one version and build id, a
challenged target is addressed directly on the CDN once any other target has
resolved, and that URL is confirmed there before anything is downloaded. That
needs a second target in the same run, so if the macOS endpoint is being
challenged, ask for a Windows target alongside it rather than on its own.

`download-claude-desktop.pl` is a Perl 5.34 port with the same arguments,
output and overrides (`CLAUDE_DESKTOP_API_BASE_URL`, `CLAUDE_DESKTOP_RELEASE`).
It needs no `curl`, checksum tool or MD5 tool: `HTTP::Tiny`, `Digest::SHA` and
`Digest::MD5` replace them, so the ETag check always runs. It keeps
`HTTP::Tiny`'s own User-Agent, which the bot challenge has been seen to let
through where it answers curl's with a 403, so the derivation above is needed
less often; it is kept for when the challenge does catch it.

## ChatGPT desktop app

`download-chatgpt-desktop.bash` mirrors the ChatGPT desktop app (the
Codex-based app that replaced ChatGPT Classic) for macOS and Linux into
`chatgpt-desktop-<version>/`, writing a `SHA256SUMS.txt`. The feeds only
describe the latest release, so it takes no arguments:

```bash
./download-chatgpt-desktop.bash
```

It reads the same feeds the app's updater and the package managers do, so
every artifact is checked against published metadata:

| Artifact                       | Source                                            | Check                       |
|--------------------------------|---------------------------------------------------|-----------------------------|
| macOS arm64 and x64 `.zip`     | Sparkle appcasts                                  | Ed25519 signature, length   |
| Linux amd64 and arm64 `.deb`   | apt `Release`, then the SHA256-checked `Packages` | SHA256, size                |
| Linux x86_64 and aarch64 `.rpm`| `repomd.xml`, then the SHA256-checked `primary.xml` | SHA256, size              |

The Sparkle signature is checked against the `SUPublicEDKey` pinned from the
app's `Info.plist`; if OpenAI rotates it, verification fails until the script
is updated. The repositories' GPG signatures are not checked, so the Linux
chain rests on HTTPS. The download page's `.dmg` files are left out, since they
sit at fixed "latest" URLs with no version or checksum and the `.zip` carries
the same app, and so is Windows, which ships only through the Microsoft Store.

It needs `curl`, `zstd` (for the rpm metadata) and OpenSSL 3: macOS's
`/usr/bin/openssl` is LibreSSL, which cannot verify Ed25519, and the script
says so up front. It honours `CHATGPT_DESKTOP_BASE_URL`.

## Kimi Code and Muse binaries

`download-kimi.bash` mirrors the Kimi Code CLI binary for every platform its
per-version `manifest.json` lists into `kimi-code-<version>/`, and
`download-muse.bash` mirrors every Muse Code artifact its release manifest
lists into `muse-<version>/`. Each verifies the downloads against the
manifest's SHA256 and writes a `sha256sums.txt`:

```bash
./download-kimi.bash           # latest
./download-kimi.bash 2.7.2     # a specific release
./download-muse.bash           # the muse-stable channel
MUSE_CHANNEL=other ./download-muse.bash
```

`download-kimi.pl` and `download-muse.pl` are Perl 5.34 ports with the same
arguments, output and overrides (`KIMI_DOWNLOAD_BASE` and `KIMI_VERSION`;
`MUSE_CHANNEL` and `MUSE_CHANNEL_URL`). Like `download-claude-code.pl`, they
need no `curl`, `jq` or checksum tool, and they resume transfers when retrying
transient failures and hold binary downloads to HTTPS. The Muse port holds its
manifest requests to HTTPS too and sends the launcher's User-Agent, as the bash
script does.

## Antigravity CLI builds

`download-antigravity.bash` mirrors the Antigravity CLI (`agy`) artifact for
every platform manifest the auto-updater serves into `antigravity-<version>/`,
verifying each against the manifest's SHA512 and writing a `SHA512SUMS.txt`.
The manifests only describe the latest release, so it takes no arguments:

```bash
./download-antigravity.bash
```

`download-antigravity.pl` is a Perl 5.34 port with the same output and
`ANTIGRAVITY_BASE_URL` override. `Digest::SHA` computes the SHA512 in place of
`sha512sum`, `shasum` or `openssl`, and like the other ports it needs no `curl`
or `jq`. Both scripts reject malformed manifests and failed requests, apart
from the expected HTTP 404 responses for unavailable musl builds.

## Antigravity desktop app builds

`download-antigravity-desktop.bash` mirrors the Antigravity desktop app for
every platform into `antigravity-desktop-<version>/`. It reads the same
`latest-<arch>-<os>.yml` manifests the app's own updater does, verifies each
download against the manifest's SHA512 and size, and writes a
`SHA512SUMS.txt`. Like the CLI script it only sees the latest release, so it
takes no arguments:

```bash
./download-antigravity-desktop.bash
```

Those manifests list the update payloads, the only builds with published
checksums: the macOS `.zip` holding the `.app`, the x64 Linux `.AppImage`, and
the Windows `.exe` installer. The Linux `.tar.gz` builds the download page links
and the arm64 `.AppImage` sit in the same release directory but no manifest
lists them, so they are mirrored too, checked only against the size the server
reports and, for the tarballs, by decompressing them. Their entries in
`SHA512SUMS.txt` are this mirror's own record, not an upstream attestation. The
macOS `.dmg` is left out, since the `.zip` carries the same app with a
checksum.

It needs `curl`, `base64`, `gzip` and a SHA512 tool, but not `jq`, and honours
`ANTIGRAVITY_DESKTOP_BASE_URL`.

## Antigravity IDE builds

`download-antigravity-ide.bash` mirrors the standalone Antigravity IDE (the VS
Code-based editor, separate from the desktop app) for every platform into
`antigravity-ide-<version>/`. It asks the IDE's own VS Code-style update API
(`/api/update/<platform>/stable/latest`) for each platform, verifies each
download against the SHA256 it returns, and writes a `SHA256SUMS.txt`. The API
only has a stable channel and only describes its latest release, so it takes no
arguments:

```bash
./download-antigravity-ide.bash
```

Those are the update payloads: the macOS `.zip` holding the `.app` rather than
the download page's `.dmg`, which has no published checksum, the Linux
`.tar.gz`, and the Windows per-user `.exe` installer. The API's
`productVersion` is the VS Code base, so the IDE's own version is read from
the release directory in the artifact URLs. It needs `curl`, `jq` and a SHA256
tool, and honours `ANTIGRAVITY_IDE_BASE_URL`.

## Perplexity CLI bundles

`download-perplexity.bash` mirrors the Perplexity CLI (`perplexity`) bundle for
every platform a release publishes into `perplexity-<version>/`, checking each
against its signed size and SHA256 and writing a `SHA256SUMS.txt`:

```bash
./download-perplexity.bash           # the production channel
./download-perplexity.bash testing   # another channel
```

The official `install.sh` only bootstraps a versioned installer, which holds
the bundle digests for every platform. This makes the installer's own checks
without running it: it resolves the channel's current publication, verifies
the installer against the ECDSA release key pinned from `install.sh`, then
verifies the installer's signed `perplexity-bundles-v1` statement before
trusting any digest. When Perplexity rotates that key, the script says so;
copy the new one from `install.sh` into `RELEASE_KEYS`.

Every platform's bundle is signed, but the Windows bundles answer 403 (the CLI
officially supports only macOS and Linux), so those are reported and skipped.
The bundles keep upstream's `.tar` names but are gzip-compressed, so unpack
them with `tar -xzf`. It needs `curl`, `jq` and `openssl`, and honours the
installer's `PERPLEXITY_SETUP_HOST` and `PERPLEXITY_CHANNEL`.

## OpenCode CLI packages

`download-opencode.bash` mirrors every OpenCode CLI (`opencode`) build into
`opencode-<version>/`, the way the official installer fetches one: as the
per-platform `@opencode/cli-<target>` package tarball from the npm registry.
The targets come from the main package's `optionalDependencies`, and each
tarball is verified against the SHA-512 integrity the registry publishes:

```bash
./download-opencode.bash          # latest
./download-opencode.bash 2.6.5    # a specific release
```

`latest` is resolved through `opencode.ai/update/api/latest/cli/npm`, as the
installer does. The targets include Linux `-musl` builds and `-baseline` builds
for x64 CPUs without AVX2, and each `.tgz` holds only `package/bin/opencode`.
OpenCode 1.x and older were published under other package names, which this
does not handle. It needs `curl`, `jq`, `base64` and a SHA-512 tool, and honours
`OPENCODE_VERSION` and, like the installer, `NPM_CONFIG_REGISTRY`.

## pi coding agent builds

`download-pi.bash` mirrors every pi coding agent (`pi`) standalone build a
GitHub release publishes, the `pi-<os>-<arch>` archives for macOS, Linux and
Windows on arm64 and x64, into `pi-<version>/`, verifying each against the
release's `SHA256SUMS`:

```bash
./download-pi.bash          # latest
./download-pi.bash 1.9.1    # a specific release
```

Like `download-copilot.bash`, it resolves `latest` from where
`/releases/latest` redirects rather than through the rate-limited API. It does
make one API call, to check each `SHA256SUMS` entry against the digest GitHub
records for that asset, and stops if they disagree; when the API is unavailable
it says so and relies on `SHA256SUMS` alone. The source tarball and the npm
install `package*.json` files are not mirrored.

pi moved from `badlogic/pi-mono` to `earendil-works/pi`, and the old npm package
(`@mariozechner/pi-coding-agent`) stopped at 0.73.1. It needs `curl`, `jq` and
a SHA256 tool, and honours `PI_VERSION` and `PI_REPO`.

## Blood toolchain builds

`download-blood.bash` mirrors every Blood programming language
(<https://blood-lang.org>) toolchain build a GitHub release publishes, the
`blood-<version>-<os>-<arch>` archives for Linux (x86_64 and arm64), macOS
(arm64) and Windows (x86_64), into `blood-<version>/`, verifying each against
the release's `SHA256SUMS.txt`:

```bash
./download-blood.bash           # latest
./download-blood.bash 0.0.26    # a specific release
```

Like `download-pi.bash`, it resolves `latest` from where `/releases/latest`
redirects, and makes one API call to check each `SHA256SUMS.txt` entry against
the digest GitHub records for that asset, stopping if they disagree. The
release's `UPGRADE.md`, `api-diff.txt` and `api-sigs.tar.gz` are not mirrored.
It needs `curl`, `jq` and a SHA256 tool, and honours `BLOOD_VERSION` and
`BLOOD_REPO`.

## Goose language builds

`download-goose.bash` mirrors every build a GitHub release of the Goose
programming language (`aardappel/goose`, not Block's goose AI agent)
publishes, the `goose-v<version>-<os>-<arch>` archives for Linux (x64), macOS
(arm64 and x64) and Windows (x64), into `goose-<version>/`, verifying each
SHA256:

```bash
./download-goose.bash            # latest
./download-goose.bash 2026.4     # a specific release
```

It resolves `latest` from where `/releases/latest` redirects. Releases from
v2026.5 on ship a `SHA256SUMS`, and each entry is checked against the digest
GitHub records for that asset; when the API is unavailable it says so and relies
on `SHA256SUMS` alone. Older releases have no `SHA256SUMS`, so it verifies
against GitHub's digests, and then the API is required. It needs `curl`, `jq`
and a SHA256 tool, and honours `GOOSE_VERSION` and `GOOSE_REPO`.

## Copilot CLI and Qwen Code archives

`download-copilot.bash` mirrors every `copilot-*` standalone build a GitHub
Copilot CLI release lists in its `SHA256SUMS.txt` into
`copilot-cli-<version>/`, skipping the `github-copilot-*.tgz` npm packages.
`download-qwen.bash` mirrors every Qwen Code archive the release's
`SHA256SUMS` lists into `qwen-code-<version>/`. Both verify each download
against that file:

```bash
./download-copilot.bash          # latest
./download-copilot.bash 1.0.114  # a specific release
./download-qwen.bash             # latest
./download-qwen.bash 0.28.3      # a specific release
```

`download-copilot.pl` and `download-qwen.pl` are Perl 5.34 ports with the same
arguments, output and overrides (`COPILOT_REPO_URL` and `COPILOT_VERSION`;
`QWEN_RELEASE_BASE` and `QWEN_INSTALL_VERSION`). Like the other ports they need
no `curl` or checksum tool. The Copilot port still resolves `latest` from where
GitHub's `/releases/latest` redirects rather than through the rate-limited API.

## Cursor Agent CLI packages

`download-cursor.bash` mirrors the Cursor Agent CLI (`cursor-agent`) package
for macOS, Linux and Windows into `cursor-agent-<version>/`:

```bash
./download-cursor.bash                     # the version cursor.com/install pins
./download-cursor.bash 2026.11.19-f005e9d  # a specific build
```

Cursor publishes no checksums, manifest or index, so the platform list is
written out, `latest` is read from the install script, and the
`sha256sums.txt` it writes is this mirror's own record. A download is accepted
when the archive decompresses cleanly, and an existing file is kept when it
also matches the advertised size.

`download-cursor.pl` is a Perl 5.34 port with the same arguments, output and
overrides (`CURSOR_INSTALL_URL`, `CURSOR_DOWNLOAD_BASE`, `CURSOR_VERSION`). It
needs no `curl`, checksum tool, `gzip` or `unzip`: the core
`IO::Uncompress::Gunzip` and `IO::Uncompress::Unzip` modules test the
archives, where the bash script requires `gzip` and `unzip`. Reading a zip front to back never touches its central
directory, so the port also checks that the directory and its end records
agree with the entries it read.

## Cursor IDE installers

`download-cursor-ide.bash` mirrors every Cursor IDE installer the download page
offers into `cursor-ide-<version>/`: the macOS `.dmg` for arm64, x64 and
universal, the Windows system and per-user installers for x64 and arm64, and
the Linux AppImage, `.deb` and `.rpm` for x64 and arm64. It asks the page's own
`cursor.com/api/download` for each platform:

```bash
./download-cursor-ide.bash                             # the stable track
CURSOR_RELEASE_TRACK=latest ./download-cursor-ide.bash
```

Cursor publishes no checksums, so each download is checked against its length
and its S3 ETag, the MD5 of its upload parts' MD5s; the part size is found by
trying each one that gives the ETag's part count. That catches truncation and
corruption but not substitution, so the `sha256sums.txt` it writes is this
mirror's own record, as with `download-cursor.bash`.

The API serves some macOS and Windows installers under `GrokBuild-` names.
They are byte-identical to the `Cursor-` files (same length and ETag), so files
are saved under `cursor-ide-<version>-<platform>` names either way. It needs
`curl`, `jq`, `openssl` and `dd`, and honours `CURSOR_DOWNLOAD_API`.

## Bun releases

`download-bun.bash` downloads the latest stable Bun release zip from GitHub
into the current directory as `bun-v<version>-<target>.zip`, verifying it
against the size and SHA-256 digest the release publishes:

```bash
./download-bun.bash        # the build for this machine
./download-bun.bash --all  # macOS, Linux (glibc and musl) and Windows, x64 and arm64
```

Without `--all` it picks the same variant as Bun's install script: musl on musl
Linux, `baseline` on x64 CPUs without AVX2, and the native arm64 build when an
x64 shell is running under Rosetta 2. `--all` fetches the eight common builds
and skips the baseline, profile, Android and FreeBSD ones. Digests come from
GitHub's asset metadata, falling back to the release's `SHASUMS256.txt`, and an
existing file is kept when its digest matches.

It needs `curl` and `jq`. Set `GITHUB_TOKEN` to raise the GitHub API rate
limit, and `BUN_RELEASE_API_URL` to point it at a mirror. The token is sent
only to `https://api.github.com`, never to a mirror.

## Go releases

`download-go.bash` downloads a Go release from [go.dev/dl](https://go.dev/dl/)
into `go<version>/`, verifying each file against the SHA256 and size the
download page's JSON index (`?mode=json`) publishes:

```bash
./download-go.bash                 # newest stable: macOS, Linux, Windows (amd64 and arm64) and source
./download-go.bash --all           # every file of the release
./download-go.bash 1.26.12         # a specific release (go1.26.12 also works)
./download-go.bash --all 1.26.12
```

By default it takes the `.tar.gz` or `.zip` archives and the `.pkg` or `.msi`
installers for macOS, Linux and Windows on amd64 and arm64, plus the source
tarball: 11 files, about 700 MiB. `--all` adds every other platform the release
publishes, the BSDs, AIX, illumos, Plan 9, Solaris and the remaining Linux
architectures, about 2.9 GiB. A pinned version is looked up in the full index
(`&include=all`), so older releases work too; note that Go 1.21 and later name
their first release with a `.0` (`go1.22.0`, not `go1.22`). Files keep Go's own
names and come from `dl.google.com/go`.

It needs `curl`, `jq` and a SHA256 tool, and honours `GO_DL_INDEX_URL` and
`GO_DOWNLOAD_BASE`.

## Zig releases

`download-zig.bash` mirrors a Zig release into `zig-<version>/`, each tarball
with its minisign signature (`.minisig`), verified against the SHA256 and size
in ziglang.org's `download/index.json`:

```bash
./download-zig.bash               # newest release, main platforms + source
./download-zig.bash --all         # every tarball of the newest release
./download-zig.bash 0.16.0        # a specific release
./download-zig.bash master        # the latest development build
```

By default it takes the macOS, Linux and Windows builds for x86_64 and aarch64
plus the source tarball; `--all` adds the BSDs, the other Linux and Windows
architectures, and `zig-bootstrap`.

As ziglang.org asks of automated downloads, files come from the community
mirrors in `download/community-mirrors.txt`, tried in random order, with
ziglang.org as the last resort. The index always comes from ziglang.org, so a
mirror cannot change the SHA256 a file is held to, and a file that fails any
check is fetched again from the next source. Each signature's `file:` field
must name its tarball; when `minisign` is installed the signature is also
verified against the Zig Software Foundation's public key.

It needs `curl`, `jq` and a SHA256 tool (and optionally `minisign`), and
honours `ZIG_INDEX_URL` and `ZIG_MIRRORS_URL`.

## Days since a date

`diff-days.bash` prints the whole days between today and the date set in
`past_date`, read as local midnight with GNU `date --date` or, on macOS,
`date -j -f`; it exits non-zero if neither can read it. `diff-days.pl` is a
Perl 5.34 port with the same output, using the core
`Time::Local` module to read the date as local midnight, as GNU `date` does,
and exiting non-zero for an invalid date.

## Archive hashes

`add-hashes.sh` writes a `<name>.sha256` next to each `.tar`, `.tgz`, `.txz` and
`.zip` in the current directory that does not have one yet. `add-hashes.pl` is a
Perl 5.34 port with the same output and files that hashes with the core
`Digest::SHA` module instead of `sha256sum`. Names holding a backslash, newline
or carriage return are escaped the way GNU `sha256sum` does it, so
`sha256sum -c` reads them back. In both, a file that cannot be read is
reported, leaves no `.sha256` (so a later run tries it again), and makes the
script exit non-zero.

## Installers and setup

`install-bun.bash` installs the latest Bun into `~/.bun/bin` (or
`$BUN_INSTALL/bin`), like Bun's own install script: it picks the same build
for the machine, adds the directory to your shell's startup file, and takes an
optional tag (`bun-v1.4.0`) and `debug-info` for the profile build. Unlike the
upstream script it checks the zip against the release's `SHASUMS256.txt`
before unpacking it, and it only fetches over HTTPS (`GITHUB` may point it at
another `https://` host).

`setup-docker.sh` (Debian or Ubuntu, and derivatives such as Mint) installs
Docker Engine from Docker's apt repository: it removes conflicting packages,
installs Docker's repository key after checking its fingerprint, adds the
repository for the machine's release and architecture, installs Docker with
the buildx and compose plugins, starts it, and adds you to the `docker` group.

`setup-zoom.sh` (Debian or Ubuntu, amd64) installs the Zoom client from Zoom's
own `.deb`, since Zoom runs no apt repository. Run it again to upgrade.

`install-extensions.bash` installs the VS Code extensions listed in it with
`code --install-extension`, and names any that failed.

## System maintenance

- `update-debian.sh` (Debian or Ubuntu) runs `apt update`, `dist-upgrade`,
  `autoclean` and `autoremove`.
- `update-src.sh` runs `git pull --rebase` in every git repository directly
  under the current directory and lists the ones whose pull failed.
- `check-git.sh` reports, for each directory under the current one, a missing
  `.git`, uncommitted changes, a detached HEAD, no upstream, unpushed or
  unpulled commits, and stashes.
- `clean-go.sh` empties Go's build, module, test and fuzz caches.
- `clean-pip.sh` shows pip's cache and purges it.
- `clean-windows-11.sh` deletes the `desktop.ini` files and `$RECYCLE.BIN`
  folders that a copied Windows profile leaves in `Desktop`, `Documents`,
  `Downloads`, `Movies`, `Music` and `Pictures` under the current directory.

## Backups and tarballs

`backup.bash` (Linux) archives your home directory into `$BACKUP_DIR`
(default `/var/tmp`) as `<user>-<host>-<date>.tar.zst`, or `.tar.gz` when it
falls back from `zstd` to `pigz` or `gzip`, and writes a `.sha256` beside it. It leaves out caches
and toolchains (`.cache`, `.cargo`, `.nv`, `.ollama`, `.rustup`), refuses a
target inside your home directory or without room for the uncompressed size,
and deletes a partial archive if `tar` fails.

`make-tarballs.bash` makes `~/<name>.tar.gz` of each directory in the current
directory, with spaces in the name turned into dashes. It never overwrites an
existing tarball and exits non-zero when it skipped or failed any.

## Package history

`deb-timeline.bash` (Debian or Ubuntu) collects the package history from all
of dpkg's and apt's logs, rotated and compressed ones included, oldest first,
into `dpkg_history.log` (installs, upgrades and removals) and
`apt_history.log` in the directory given (default: your home directory).

## System information

- `system-info.sh` (Linux) prints the board, product, serial number and BIOS
  details from `dmidecode`, and `inxi -M`. It needs `sudo`.
- `ls-tools.sh` (Debian or Ubuntu) shows which of a list of everyday packages
  are installed, with `dpkg -l`.
- `ls-devtools.bash` writes the versions of the compilers and build tools to
  `~/devtools.txt`.
- `ls-docker.sh` writes the Docker and Compose versions to `~/docker.txt`.
- `battery-status.bash` (Linux) prints each battery's status, charge, cycle
  count and health from `/sys/class/power_supply`.
- `battery-cycles.bash` (macOS) prints the battery's cycle count, and
  `ls-battery.sh` (macOS) its charge, with `pmset`.

## Disk, audio and CDs

- `best-block.bash [DIR]` (Linux) finds the `dd` block size that writes
  fastest to the disk holding `DIR` (default: the current directory). Each
  size writes `BEST_BLOCK_MIB` MiB (default 512), timed through `fdatasync`.
  Run it as root so the page cache is dropped between runs. It refuses tmpfs,
  which would measure memory.
- `get-volume.sh` and `set-volume.sh <0-100>` (macOS) read and set the output
  volume.
- `read-cd.sh <name>` (Linux) rips the CD in `/dev/sr0` to `<name>.bin` and
  `<name>.toc` with `cdrdao`, and `write-cd.sh <name>.toc` burns one back.

## Shell helpers and templates

- `common-commands.sh [HISTFILE]` prints your 20 most used commands from your
  zsh or bash history file.
- `test-ligatures.bash` prints common programming ligatures, spaced out and
  joined, to check a terminal font's rendering.
- `check-commands.bash` reports which commands in its list are installed.
- `repeat.bash` reruns a command, with a random 1-10 second pause, until it
  succeeds.
- `random-ops.bash <dir>` creates four files and four directories with random
  names in `dir`, logs them with UTC timestamps, then removes them.

`check-commands.bash` and `repeat.bash` are templates: edit the command list
or the command (`false` as shipped) to use them.
