# TODO

List of identified issues and improvements for the `shell-utils` project.

## Security & Robustness
- [x] **Fix Insecure Temporary Directories**: ~~Replace fixed paths in `/tmp` with `mktemp` to prevent symlink attacks and collisions.~~ Done in `best-block.bash` (and `pkg-hist.bash`, since removed in favour of `deb-timeline.bash`).
- [x] **Improve Error Handling**: 
    - [x] Add `set -euo pipefail` to Bash scripts where appropriate. Every bash script has it (and every sh script `set -eu`), except `backup.bash`, which leaves out `-e` on purpose because tar's exit 1 is normal, and the sourced `mirror-common.bash`.
    - [x] Add explicit checks for `cd`, `mkdir`, and critical command successes. Strict mode covers them; scripts that must carry on past a failure (`add-hashes.sh`, `update-src.sh`, `install-extensions.bash`, `make-tarballs.bash`, `ls-devtools.bash`) check and report it themselves.
- [x] **Robust Globbing**: Two scripts bit on unmatched globs; both are fixed (audit done; `add-hashes.sh`/`battery-status.bash`/`check-git.sh` are safe):
    - [x] `update-src.sh:3` — ~~`for i in *; do ... cd "$i" || exit` bails on empty cwd and on the first regular file.~~ Now skips anything that is not a git repository and pulls with `git -C`.
    - [x] `make-tarballs.bash:3` — ~~`for dir in */; do` on an empty cwd produces a literal `*.tar.gz` file in `$HOME`.~~ Now skips the unmatched pattern, never overwrites an existing tarball (so `a b/` and `a-b/` no longer clobber each other), and removes a partial tarball when `tar` fails.

## Logic & Portability
- [x] **Dependency Verification**: Add checks to verify that external tools (e.g., `inxi`, `dmidecode`, `docker`, `pmset`) are installed before execution.
- [x] **OS-Specific Labeling**: 
    - [x] Update README to clearly categorize Linux-only vs. macOS-only scripts.
    - [x] Add guard clauses in scripts to exit gracefully if run on the wrong OS (e.g., `[[ "$OSTYPE" == "linux-gnu"* ]]`).
- [ ] **Hardcoded Paths**: Review scripts that write to `$HOME` (e.g., `ls-docker.sh`, `ls-devtools.bash`) and consider making output paths configurable via arguments or environment variables.

## Maintenance & Style
- [ ] **Standardize Extensions**: Decide on a consistent naming convention for `.sh` vs `.bash` or ensure extensions strictly match the shebang.
- [x] **Resolve `shellcheck` Suppressions**: ~~Address the existing `# shellcheck disable` comments.~~ The SC2045 ones went with `pkg-hist.bash`; the two left in `setup-docker.sh` (sourcing `/etc/os-release`, word-splitting a package list) are deliberate and commented.
- [ ] **Shebang Consistency**: Ensure all scripts have appropriate and consistent shebangs (e.g., `#!/usr/bin/env bash` for better portability).

