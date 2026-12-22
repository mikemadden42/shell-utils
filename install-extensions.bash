#!/bin/bash
set -euo pipefail

# Array of extensions to install
extensions=(
	charliermarsh.ruff
	davidanson.vscode-markdownlint
	dimitarnonov.jellybeans-theme
	esbenp.prettier-vscode
	frhtylcn.pythonsnippets
	golang.go
	jdinhlife.gruvbox
	ms-python.python
	ms-vscode.theme-tomorrowkit
	nimsaem.nimvscode
	redhat.vscode-xml
	redhat.vscode-yaml
	rust-lang.rust-analyzer
	ryanolsonx.zenburn
	tamasfe.even-better-toml
	vscodevim.vim
	wholroyd.jinja
)

if ! command -v code >/dev/null; then
	echo "Error: the VS Code 'code' command is not on your PATH." >&2
	exit 1
fi

echo "Starting VS Code extension installation..."

# Loop through the array and install each extension
failed=()
for extension in "${extensions[@]}"; do
	echo "Installing: $extension"
	code --install-extension "$extension" --force || failed+=("$extension")
done

if ((${#failed[@]})); then
	echo "Error: these extensions failed to install: ${failed[*]}" >&2
	exit 1
fi
echo "All extensions have been installed!"
