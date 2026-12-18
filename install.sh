#!/usr/bin/env bash
# install.sh — add `source cmdcap.sh` to your shell rc file, once.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cmdcap_path="$script_dir/cmdcap.sh"

if [ ! -f "$cmdcap_path" ]; then
    echo "install.sh: cannot find cmdcap.sh next to this script" >&2
    exit 1
fi

# Pick an rc file: prefer the one matching $SHELL, fall back sensibly.
case "${SHELL:-}" in
    */zsh) rc_file="$HOME/.zshrc" ;;
    */bash) rc_file="$HOME/.bashrc" ;;
    *)
        if [ -n "${ZSH_VERSION:-}" ]; then
            rc_file="$HOME/.zshrc"
        else
            rc_file="$HOME/.bashrc"
        fi
        ;;
esac

line="source \"$cmdcap_path\""

if [ -f "$rc_file" ] && grep -qF "$cmdcap_path" "$rc_file"; then
    echo "install.sh: $rc_file already sources cmdcap.sh — nothing to do."
    exit 0
fi

{
    echo ""
    echo "# cmdcap — https://github.com/Aerex0/cmdcap"
    echo "$line"
} >> "$rc_file"

echo "install.sh: added cmdcap to $rc_file."
echo "Open a new terminal (or run: source $rc_file) to start using it."
