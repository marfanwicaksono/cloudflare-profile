#!/usr/bin/env bash
# Install per-project Cloudflare account switching.
#
# Idempotent: safe to re-run after `git pull`. Touches two things —
#   1. ~/.bashrc              a marked block that sources shell/cloudflare-profile.sh
#   2. ~/.cloudflare-profiles created if absent, mode 700
#
# With --migrate-token it touches a third: any global `export CLOUDFLARE_API_TOKEN`
# in ~/.bashrc is moved into the `default` profile and commented out in place.
#
# Profile data (tokens, OAuth logins) always stays in ~/.cloudflare-profiles,
# never in this repo.
#
# There is no VSCode step, unlike claude-profile: nothing in the editor spawns
# wrangler behind your back — it runs from a terminal, which is a real bash.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_ROOT="${CLOUDFLARE_PROFILE_ROOT:-$HOME/.cloudflare-profiles}"
BASHRC="$HOME/.bashrc"
BEGIN="# >>> cloudflare-profile >>>"
END="# <<< cloudflare-profile <<<"
MIGRATE=0

for arg in "$@"; do
    case "$arg" in
      --migrate-token) MIGRATE=1 ;;
      -h|--help)
        echo "usage: ./install.sh [--migrate-token]"
        echo "  --migrate-token  move a global CLOUDFLARE_API_TOKEN out of ~/.bashrc"
        echo "                   into the 'default' profile, and comment it out there"
        exit 0 ;;
      *) echo "unknown option: $arg" >&2; exit 1 ;;
    esac
done

say()  { printf '  %s\n' "$*"; }
step() { printf '\n%s\n' "$*"; }

step "1. Scripts"
chmod +x "$REPO"/bin/* 2>/dev/null || true
say "executable: $(cd "$REPO/bin" && echo *)"

step "2. Profile data directory"
mkdir -p "$PROFILE_ROOT"
chmod 700 "$PROFILE_ROOT"
say "$PROFILE_ROOT (mode 700)"

step "3. Shell integration (~/.bashrc)"
cp "$BASHRC" "$BASHRC.bak-cloudflare-profile-$(date +%Y%m%d%H%M%S)"
say "backed up ~/.bashrc"

if grep -qF "$BEGIN" "$BASHRC"; then
    sed -i "\|^$BEGIN\$|,\|^$END\$|d" "$BASHRC"
    say "removed previous block"
fi

cat >> "$BASHRC" <<EOF
$BEGIN
export CLOUDFLARE_PROFILE_ROOT="$PROFILE_ROOT"
[ -f "$REPO/shell/cloudflare-profile.sh" ] && . "$REPO/shell/cloudflare-profile.sh"
$END
EOF
say "sources $REPO/shell/cloudflare-profile.sh"

bash -n "$BASHRC" && say "~/.bashrc parses OK"

step "4. Global credentials in ~/.bashrc"
# A global export beats every profile: wrangler prefers CLOUDFLARE_API_TOKEN
# over an OAuth login, and it reaches anything that skips the wrappers. So it
# is worth reporting even when the user does not want it moved.
if grep -qE '^[[:space:]]*(export[[:space:]]+)?CLOUDFLARE_(API_TOKEN|ACCOUNT_ID|API_KEY|EMAIL)=' "$BASHRC"; then
    if [ "$MIGRATE" -eq 0 ]; then
        say "found a global Cloudflare credential exported from ~/.bashrc:"
        grep -nE '^[[:space:]]*(export[[:space:]]+)?CLOUDFLARE_[A-Z_]+=' "$BASHRC" \
            | sed 's/=.*/=<value>/' | sed 's/^/    /'
        say "it overrides every profile for anything that bypasses the wrappers."
        say "move it into the 'default' profile with: ./install.sh --migrate-token"
    elif ! command -v python3 >/dev/null; then
        say "python3 not found — cannot migrate safely. Move the line by hand:"
        say "  from ~/.bashrc  to  $PROFILE_ROOT/default/env  (mode 600, no 'export')"
    else
        mkdir -p "$PROFILE_ROOT/default"
        chmod 700 "$PROFILE_ROOT/default"
        # A refusal here is a normal outcome, not a broken install — the shell
        # block is already in place and re-running is safe either way.
        if python3 - "$BASHRC" "$PROFILE_ROOT/default/env" <<'PY'
import os, re, sys

bashrc, envfile = sys.argv[1], sys.argv[2]
PATTERN = re.compile(
    r"^(\s*)(?:export\s+)?(CLOUDFLARE_(?:API_TOKEN|ACCOUNT_ID|API_KEY|EMAIL))=(.*)$"
)

with open(bashrc) as fh:
    lines = fh.readlines()

moved, kept = {}, []
for line in lines:
    m = PATTERN.match(line.rstrip("\n"))
    if not m:
        kept.append(line)
        continue
    indent, key, value = m.groups()
    # Values are copied verbatim, quotes and all: the env file is sourced by
    # bash exactly like ~/.bashrc was, so $(pass show ...) keeps working.
    moved[key] = value.strip()
    kept.append(f"{indent}# moved to {envfile} by cloudflare-profile\n")
    kept.append(f"{indent}# {line.lstrip()}")

if not moved:
    print("  nothing to move")
    sys.exit(0)

existing = ""
if os.path.exists(envfile):
    with open(envfile) as fh:
        existing = fh.read()

already = [k for k in moved if re.search(rf"^{k}=", existing, re.M)]
if already:
    print("  REFUSED: " + envfile)
    print("           already sets " + ", ".join(already))
    print("           merge the values by hand, then re-run")
    sys.exit(2)

fd = os.open(envfile, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
with os.fdopen(fd, "a") as fh:
    if not existing:
        fh.write("# Cloudflare credentials for profile \"default\".\n")
        fh.write("# Migrated out of ~/.bashrc by cloudflare-profile.\n")
    fh.write("\n")
    for key, value in moved.items():
        fh.write(f"{key}={value}\n")
os.chmod(envfile, 0o600)

with open(bashrc, "w") as fh:
    fh.writelines(kept)

print("  moved: " + ", ".join(moved))
PY
        then
            bash -n "$BASHRC" && say "~/.bashrc still parses OK"
            say "now set in $PROFILE_ROOT/default/env (mode 600), commented out in ~/.bashrc"
            say "unbound directories fall back to 'default', so nothing should change"
        else
            say "~/.bashrc left exactly as it was"
        fi
    fi
else
    say "no global Cloudflare credentials in ~/.bashrc — nothing to move"
fi

step "Done."
say "run 'exec bash', then 'cloudflare-profile list'"
if [ "$MIGRATE" -eq 1 ]; then
    say "'exec bash' matters here: this shell still has the old token exported"
fi
