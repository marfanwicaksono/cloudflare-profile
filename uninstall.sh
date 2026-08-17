#!/usr/bin/env bash
# Remove per-project Cloudflare account switching.
#
# By default this removes only the *integration* — the shell hook. Your
# profiles and their credentials in ~/.cloudflare-profiles are left alone.
#
#   ./uninstall.sh            remove integration, keep all profile data
#   ./uninstall.sh --purge    also delete ~/.cloudflare-profiles
#
# --purge asks first, and refuses on a non-interactive stdin unless --yes is
# given. Unlike a Claude login, an API token cannot be re-obtained by logging
# in again — deleting it means minting a new one in the dashboard.

set -euo pipefail

PROFILE_ROOT="${CLOUDFLARE_PROFILE_ROOT:-$HOME/.cloudflare-profiles}"
BASHRC="$HOME/.bashrc"
BEGIN="# >>> cloudflare-profile >>>"
END="# <<< cloudflare-profile <<<"
PURGE=0
ASSUME_YES=0

for arg in "$@"; do
    case "$arg" in
      --purge) PURGE=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      -h|--help)
        echo "usage: ./uninstall.sh [--purge] [--yes]"
        echo "  --purge  also delete $PROFILE_ROOT (API tokens included)"
        echo "  --yes    do not prompt before purging"
        exit 0 ;;
      *) echo "unknown option: $arg" >&2; exit 1 ;;
    esac
done

say()  { printf '  %s\n' "$*"; }
step() { printf '\n%s\n' "$*"; }

step "1. Shell integration"
if grep -qF "$BEGIN" "$BASHRC" 2>/dev/null; then
    cp "$BASHRC" "$BASHRC.bak-cloudflare-profile-uninstall-$(date +%Y%m%d%H%M%S)"
    sed -i "\|^$BEGIN\$|,\|^$END\$|d" "$BASHRC"
    bash -n "$BASHRC" && say "removed from ~/.bashrc (parses OK)"
else
    say "nothing in ~/.bashrc"
fi

step "2. Profile data"
if [ "$PURGE" -eq 0 ]; then
    if [ -d "$PROFILE_ROOT" ]; then
        say "kept $PROFILE_ROOT"
        say "re-run with --purge to delete it, or remove it by hand"
        if [ -f "$PROFILE_ROOT/default/env" ]; then
            say ""
            say "nothing exports these any more. To go back to a global token:"
            say "  sed -n 's/^CLOUDFLARE_/export CLOUDFLARE_/p' \\"
            say "    $PROFILE_ROOT/default/env >> ~/.bashrc"
        fi
    else
        say "$PROFILE_ROOT does not exist"
    fi
else
    if [ ! -d "$PROFILE_ROOT" ]; then
        say "$PROFILE_ROOT does not exist"
    else
        say "about to delete $PROFILE_ROOT, containing:"
        for d in "$PROFILE_ROOT"/*/; do
            [ -d "$d" ] || continue
            name=${d%/}; name=${name##*/}
            what=""
            [ -s "$d/env" ] && what="api token"
            [ -f "$d/.wrangler/config/default.toml" ] && what="${what:+$what, }oauth login"
            [ -f "$d/cloudflared/cert.pem" ] && what="${what:+$what, }tunnel cert"
            say "  $name (${what:-empty})"
        done
        say "revoking them in the Cloudflare dashboard is a separate step."
        if [ "$ASSUME_YES" -eq 0 ]; then
            if [ ! -t 0 ]; then
                echo >&2
                echo "refusing to purge without a terminal to confirm at — pass --yes" >&2
                exit 1
            fi
            printf '\n  type the word purge to confirm: '
            read -r reply
            if [ "$reply" != "purge" ]; then
                say "not confirmed — nothing deleted"
                exit 0
            fi
        fi
        rm -rf "${PROFILE_ROOT:?}"
        say "deleted $PROFILE_ROOT"
    fi
fi

step "Done."
say "run 'exec bash' — wrangler and cloudflared now use the ambient environment"
