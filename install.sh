#!/usr/bin/env bash
# install.sh — hook cmdcap into your shell(s).
#
#   ./install.sh                 set up your login shell, plus any other of
#                                bash/zsh/fish you already have a config for
#   ./install.sh --shell fish    only this shell (repeatable)
#   ./install.sh --uninstall     remove cmdcap from every shell config
#
# Safe to run more than once.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
comment="# cmdcap — https://github.com/Aerex0/cmdcap"

usage() { sed -n '2,9s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }

only=()
uninstall=
while [ $# -gt 0 ]; do
    case "$1" in
        --shell) shift; only+=("${1:?--shell needs bash, zsh or fish}") ;;
        --shell=*) only+=("${1#--shell=}") ;;
        --uninstall) uninstall=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "install.sh: unknown option '$1'" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

os=$(uname -s)

# The shell you actually log in with. $SHELL isn't reliable: it's often
# inherited from whatever launched this script.
login_shell() {
    local s=
    case "$os" in
        Darwin) s=$(dscl . -read "/Users/$(id -un)" UserShell 2>/dev/null | awk '{print $2}') ;;
        *) command -v getent >/dev/null && s=$(getent passwd "$(id -un)" | cut -d: -f7) ;;
    esac
    [ -n "$s" ] || s=${SHELL:-}
    basename "${s:-bash}"
}

rc_file() {
    case "$1" in
        # macOS terminals start login shells, which read .bash_profile
        bash) if [ "$os" = Darwin ]; then echo "$HOME/.bash_profile"; else echo "$HOME/.bashrc"; fi ;;
        zsh) echo "${ZDOTDIR:-$HOME}/.zshrc" ;;
        fish) echo "${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" ;;
    esac
}

source_line() {
    case "$1" in
        fish) echo "source \"$script_dir/cmdcap.fish\"" ;;
        *) echo "source \"$script_dir/cmdcap.sh\"" ;;
    esac
}

# Rewrite a file in place (keeps symlinks, e.g. dotfiles managed by stow).
rewrite() {
    local file=$1 tmp
    tmp=$(mktemp)
    cat > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

remove_from() {
    local rc=$1
    [ -f "$rc" ] || return 0
    grep -qE 'cmdcap\.(sh|fish)' "$rc" || return 0
    { grep -vF "$comment" "$rc" || true; } \
        | { grep -vE '^[[:space:]]*source .*/cmdcap\.(sh|fish)"?[[:space:]]*$' || true; } \
        | rewrite "$rc"
    echo "  removed from $rc"
}

pkg_hint() {
    local pkg=$1
    if command -v pacman >/dev/null; then echo "sudo pacman -S $pkg"
    elif command -v apt-get >/dev/null; then echo "sudo apt install $pkg"
    elif command -v dnf >/dev/null; then echo "sudo dnf install $pkg"
    elif command -v zypper >/dev/null; then echo "sudo zypper install $pkg"
    elif command -v apk >/dev/null; then echo "sudo apk add $pkg"
    elif command -v xbps-install >/dev/null; then echo "sudo xbps-install $pkg"
    elif command -v brew >/dev/null; then echo "brew install $pkg"
    else echo "install '$pkg' with your package manager"
    fi
}

# --- which shells ----------------------------------------------------------
login=$(login_shell)
shells=()
if [ ${#only[@]} -gt 0 ]; then
    shells=("${only[@]}")
elif [ -n "$uninstall" ]; then
    shells=(bash zsh fish)
else
    case "$login" in bash|zsh|fish) shells+=("$login") ;; esac
    for s in bash zsh fish; do
        [ "$s" = "$login" ] && continue
        command -v "$s" >/dev/null && [ -f "$(rc_file "$s")" ] && shells+=("$s")
    done
fi

for s in "${shells[@]}"; do
    case "$s" in bash|zsh|fish) ;; *)
        echo "install.sh: '$s' isn't supported (bash, zsh and fish are)." >&2; exit 2 ;;
    esac
done

if [ -n "$uninstall" ]; then
    echo "Removing cmdcap:"
    for s in "${shells[@]}"; do remove_from "$(rc_file "$s")"; done
    echo "Done. Open a new terminal for it to take effect."
    exit 0
fi

if [ ${#shells[@]} -eq 0 ]; then
    echo "install.sh: your login shell is '$login', which cmdcap doesn't support (bash, zsh and fish are)." >&2
    echo "Use --shell bash|zsh|fish to set one up anyway." >&2
    exit 1
fi

# --- install ---------------------------------------------------------------
echo "Login shell: $login"
for s in "${shells[@]}"; do
    rc=$(rc_file "$s")
    line=$(source_line "$s")
    if [ -f "$rc" ] && grep -qF "$line" "$rc"; then
        echo "  $s: already set up in $rc"
        continue
    fi
    # an older/other copy of cmdcap? replace it
    remove_from "$rc" >/dev/null
    mkdir -p "$(dirname "$rc")"
    touch "$rc"
    if [ "$s" = fish ]; then
        # First thing in config.fish: the shell restarts itself inside
        # script(1) at that point, so nothing above it would run twice.
        { printf '%s\n%s\n\n' "$comment" "$line"; cat "$rc"; } | rewrite "$rc"
    else
        printf '\n%s\n%s\n' "$comment" "$line" >> "$rc"
    fi
    echo "  $s: added to $rc"
done

# --- check what it needs ---------------------------------------------------
warn() { echo "  ! $*"; }
echo "Checking dependencies:"
ok=1
for s in "${shells[@]}"; do
    if [ "$s" = fish ]; then
        command -v script >/dev/null || { warn "fish needs 'script': $(pkg_hint util-linux)"; ok=; }
        command -v bash >/dev/null || { warn "fish needs bash: $(pkg_hint bash)"; ok=; }
    fi
    if [ "$s" = bash ] && command -v bash >/dev/null; then
        v=$(bash -c 'echo $((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]))')
        if [ "$v" -lt 404 ]; then
            warn "bash $(bash -c 'echo $BASH_VERSION') is older than 4.4; capture works but is less exact. A newer bash: $(pkg_hint bash)"
        fi
    fi
done
if [ -n "${WAYLAND_DISPLAY:-}" ] && ! command -v wl-copy >/dev/null; then
    warn "no wl-copy for your Wayland session: $(pkg_hint wl-clipboard)"; ok=
elif [ -z "${WAYLAND_DISPLAY:-}" ] && [ -n "${DISPLAY:-}" ] && ! command -v xclip >/dev/null && ! command -v xsel >/dev/null; then
    warn "no xclip/xsel for your X session: $(pkg_hint xclip)"; ok=
fi
[ -n "$ok" ] && echo "  all good"

echo
echo "Open a new terminal, run a command, then 'cmdcap'. 'cmdcap doctor' shows what it detected."
