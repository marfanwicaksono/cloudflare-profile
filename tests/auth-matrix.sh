#!/usr/bin/env bash
# Every combination of "what a profile holds" x "what its auth is set to".
#
# Three things must agree for each case, or the tool lies to you about which
# account you are deploying as:
#
#   1. cloudflare-profile auth      what the shell says it will use
#   2. cloudflare-profile-list      what the table says it will use
#   3. the actual process env       what wrangler would really see
#
# The first two are separate implementations of the same rules — shell for
# speed at launch, python for the table — so they are the ones that drift.
#
# Runs entirely in a temp dir; touches neither ~/.cloudflare-profiles nor
# ~/.bashrc. No network.

# `cloudflare-profile` is defined by sourcing the shell integration below;
# one block deliberately redefines it as a stub to observe a call. shellcheck
# sees only the late definition and thinks every earlier call is forward.
# shellcheck disable=SC2218

set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CLOUDFLARE_PROFILE_ROOT="$TMP/profiles"
mkdir -p "$CLOUDFLARE_PROFILE_ROOT"

# The condition every profile has to survive: a global credential already in
# the environment, which wrangler would otherwise prefer over anything else.
export CLOUDFLARE_API_TOKEN=AMBIENT_MUST_NOT_LEAK

# shellcheck disable=SC1091
. "$REPO/shell/cloudflare-profile.sh"

pass=0; fail=0
check() { # <label> <expected> <actual>
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf '  FAIL  %-34s expected %-6s got %s\n' "$1" "$2" "$3"
    fi
}

make_profile() { # <name> <holds: none|token|oauth|both> <mode: auto|token|oauth>
    local name=$1 holds=$2 mode=$3 dir="$CLOUDFLARE_PROFILE_ROOT/$1"
    mkdir -p "$dir"
    case "$holds" in
      token|both)
        printf 'CLOUDFLARE_API_TOKEN=TOKEN_%s\nCLOUDFLARE_ACCOUNT_ID=1111222233334444aaaabbbbccccdddd\n' \
               "$name" > "$dir/env"
        chmod 600 "$dir/env" ;;
    esac
    case "$holds" in
      oauth|both)
        mkdir -p "$dir/.wrangler/config"
        printf 'oauth_token = "OAUTH_%s"\nexpiration_time = "2030-01-01T00:00:00.000Z"\n' \
               "$name" > "$dir/.wrangler/config/default.toml" ;;
    esac
    if [ "$mode" != auto ]; then printf '%s\n' "$mode" > "$dir/auth"; fi
    mkdir -p "$TMP/work/$name"
    printf '%s\n' "$name" > "$TMP/work/$name/.cloudflare-profile"
    return 0
}

# The lister's own view, straight from its inspect(), rather than by scraping
# the table it prints — the table's formatting is not what must match.
lister_effective() {
    python3 - "$REPO/bin/cloudflare-profile-list" "$1" <<'PY'
import importlib.util, sys
from importlib.machinery import SourceFileLoader
# The helper is an extensionless executable, so it needs an explicit loader.
loader = SourceFileLoader("cfl", sys.argv[1])
spec = importlib.util.spec_from_loader("cfl", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
print(mod.inspect(sys.argv[2])["effective"])
PY
}

# What a launched process would actually be handed.
observed_auth() { # <workdir> [run flags...]
    local wd=$1; shift
    local out
    out=$(cd "$wd" && cloudflare-profile run "$@" -- env 2>/dev/null)
    local xdg
    if printf '%s' "$out" | grep -q "AMBIENT_MUST_NOT_LEAK"; then
        echo "LEAKED"
        return
    fi
    # Must be a non-empty VALUE, not merely the line: `CLOUDFLARE_API_TOKEN=`
    # is nothing to wrangler, and matching it here hid a real bug.
    if printf '%s' "$out" | grep -qE '^CLOUDFLARE_API_TOKEN=.+'; then
        echo token
        return
    fi
    # Ask what wrangler would actually find, rather than trusting that XDG
    # being set means a login is there: it is also set to wall a profile off
    # from ~/.config/.wrangler when it has nothing usable.
    xdg=$(printf '%s' "$out" | sed -n 's/^XDG_CONFIG_HOME=//p')
    if [ -n "$xdg" ] && grep -qs '^oauth_token' "$xdg/.wrangler/config/default.toml"; then
        echo oauth
    elif [ -z "$xdg" ] && grep -qs '^oauth_token' "$HOME/.config/.wrangler/config/default.toml"; then
        # No isolation and a machine-wide login exists: wrangler would use it.
        echo "MACHINE-WIDE"
    else
        echo none
    fi
}

printf '\n%s\n' "auth matrix — holds x setting"
printf '%s\n' "-------------------------------------------------------------"
printf '  %-8s %-8s %-8s  %s\n' HOLDS SETTING EXPECT "shell / list / process"

# holds  setting  expected credential in use
CASES="
none  auto  none
none  token none
none  oauth none
token auto  token
token token token
token oauth none
oauth auto  oauth
oauth token none
oauth oauth oauth
both  auto  token
both  token token
both  oauth oauth
"

while read -r holds setting expect; do
    [ -z "$holds" ] && continue
    name="${holds}-${setting}"
    make_profile "$name" "$holds" "$setting"

    shell_says=$(cd "$TMP/work/$name" && cloudflare-profile auth 2>/dev/null \
                 | sed -n 's/^using: *//p')
    list_says=$(lister_effective "$name")
    process_says=$(observed_auth "$TMP/work/$name")

    check "$name shell"   "$expect" "$shell_says"
    check "$name list"    "$expect" "$list_says"
    check "$name process" "$expect" "$process_says"

    printf '  %-8s %-8s %-8s  %s / %s / %s\n' \
           "$holds" "$setting" "$expect" "$shell_says" "$list_says" "$process_says"
done <<< "$CASES"

printf '\n%s\n' "one-off overrides on a profile holding both"
printf '%s\n' "-------------------------------------------------------------"
check "both-token, run --oauth" oauth "$(observed_auth "$TMP/work/both-token" --oauth)"
check "both-oauth, run --token" token "$(observed_auth "$TMP/work/both-oauth" --token)"
check "both-oauth, run --auto"  token "$(observed_auth "$TMP/work/both-oauth" --auto)"
printf '  run --oauth -> %s, run --token -> %s, run --auto -> %s\n' \
       "$(observed_auth "$TMP/work/both-token" --oauth)" \
       "$(observed_auth "$TMP/work/both-oauth" --token)" \
       "$(observed_auth "$TMP/work/both-oauth" --auto)"

printf '\n%s\n' "XDG_CONFIG_HOME is scoped to oauth profiles only"
printf '%s\n' "-------------------------------------------------------------"
xdg_of() { (cd "$TMP/work/$1" && cloudflare-profile run -- env 2>/dev/null | sed -n 's/^XDG_CONFIG_HOME=//p'); }
check "token profile leaves XDG alone" "" "$(xdg_of both-token)"
check "empty profile is walled off"    "$CLOUDFLARE_PROFILE_ROOT/none-auto" "$(xdg_of none-auto)"
check "forbidden login is walled off"  "$CLOUDFLARE_PROFILE_ROOT/oauth-token/.no-auth" "$(xdg_of oauth-token)"
check "oauth profile points XDG at it" "$CLOUDFLARE_PROFILE_ROOT/both-oauth" "$(xdg_of both-oauth)"
printf '  token profile XDG: %s\n' "$(xdg_of both-token)<unset if empty>"
printf '  oauth profile XDG: %s\n' "$(xdg_of both-oauth)"

printf '\n%s\n' "switching a profile with cloudflare-profile auth"
printf '%s\n' "-------------------------------------------------------------"
cd "$TMP/work/both-auto" || exit 1
cloudflare-profile auth oauth > /dev/null
check "after 'auth oauth'" oauth "$(observed_auth "$TMP/work/both-auto")"
check "  and the list agrees" oauth "$(lister_effective both-auto)"
cloudflare-profile auth token > /dev/null
check "after 'auth token'" token "$(observed_auth "$TMP/work/both-auto")"
cloudflare-profile auth auto > /dev/null
check "after 'auth auto'" token "$(observed_auth "$TMP/work/both-auto")"
check "  auto removes the file" absent \
      "$([ -f "$CLOUDFLARE_PROFILE_ROOT/both-auto/auth" ] && echo present || echo absent)"
cloudflare-profile auth both-oauth token > /dev/null
check "'auth <name> <mode>' names a profile" token "$(lister_effective both-oauth)"

printf '\n%s\n' "a garbled auth file falls back to auto rather than failing"
printf '%s\n' "-------------------------------------------------------------"
printf 'nonsense\n' > "$CLOUDFLARE_PROFILE_ROOT/both-auto/auth"
check "garbled -> auto -> token" token "$(observed_auth "$TMP/work/both-auto" 2>/dev/null)"
check "  list agrees"            token "$(lister_effective both-auto)"

printf '\n%s\n' "doctor reports the ambient credential this test runs under"
printf '%s\n' "-------------------------------------------------------------"
cd "$TMP/work/token-auto" || exit 1
doc=$(cloudflare-profile doctor --offline 2>&1)
check "doctor exits clean"        0      "$?"
check "  flags the ambient token" found  "$(printf '%s' "$doc" | grep -q '!  ambient credentials' && echo found || echo missing)"
check "  skips the probes"        found  "$(printf '%s' "$doc" | grep -q 'skipped (--offline)' && echo found || echo missing)"
check "  reports the credential"  found  "$(printf '%s' "$doc" | grep -q 'mode 600' && echo found || echo missing)"

printf '\n%s\n' "env prints what a run would actually use"
printf '%s\n' "-------------------------------------------------------------"
# `env` is a second implementation of the same decision, so it drifts the same
# way _cf_exec_in did: keyed on "effective" it leaks the token for a profile
# set to oauth whose login is missing.
# Dedicated profiles: earlier blocks deliberately mutate the matrix ones.
make_profile env-both-oauth  both  oauth
make_profile env-token-only  token auto
make_profile env-token-oauth token oauth
env_token() { (cd "$TMP/work/$1" && cloudflare-profile env 2>/dev/null | grep -c '^export CLOUDFLARE_API_TOKEN='); }
check "token profile exports it"        1 "$(env_token env-token-only)"
check "oauth-mode profile withholds it" 0 "$(env_token env-both-oauth)"
check "oauth mode, no login: withholds" 0 "$(env_token env-token-oauth)"

printf '\n%s\n' "a token line whose value is empty is not a token"
printf '%s\n' "-------------------------------------------------------------"
# The static check reads the TEXT of env; only the process knows what the
# value became. Getting this wrong drops the run onto ~/.config/.wrangler.
empty_case() { # <name> <env line>
    local name=$1 line=$2 dir="$CLOUDFLARE_PROFILE_ROOT/$1"
    mkdir -p "$dir"; printf '%s\n' "$line" > "$dir/env"; chmod 600 "$dir/env"
    mkdir -p "$TMP/work/$name"; printf '%s\n' "$name" > "$TMP/work/$name/.cloudflare-profile"
}
empty_case empty-static  'CLOUDFLARE_API_TOKEN='
empty_case empty-quoted  'CLOUDFLARE_API_TOKEN=""'
empty_case empty-dynamic 'CLOUDFLARE_API_TOKEN=$(true)'
empty_case empty-unset   'CLOUDFLARE_API_TOKEN="$NO_SUCH_VARIABLE_HERE"'
for c in empty-static empty-quoted empty-dynamic empty-unset; do
    check "$c is not a credential" none "$(observed_auth "$TMP/work/$c")"
    check "  and it is walled off"  "$CLOUDFLARE_PROFILE_ROOT/$c" \
          "$( (cd "$TMP/work/$c" && cloudflare-profile run -- env 2>/dev/null | sed -n 's/^XDG_CONFIG_HOME=//p') )"
done

printf '\n%s\n' "the LAST assignment wins, as bash sourcing does"
printf '%s\n' "-------------------------------------------------------------"
d="$CLOUDFLARE_PROFILE_ROOT/relast"; mkdir -p "$d"
printf 'CLOUDFLARE_API_TOKEN=REAL_ONE\nCLOUDFLARE_API_TOKEN=\n' > "$d/env"; chmod 600 "$d/env"
mkdir -p "$TMP/work/relast"; echo relast > "$TMP/work/relast/.cloudflare-profile"
check "re-blanked token: shell"   none "$(cd "$TMP/work/relast" && cloudflare-profile auth | sed -n 's/^using: *//p')"
check "re-blanked token: list"    none "$(lister_effective relast)"
check "re-blanked token: process" none "$(observed_auth "$TMP/work/relast")"

printf '\n%s\n' "an empty oauth_token is not a login"
printf '%s\n' "-------------------------------------------------------------"
d="$CLOUDFLARE_PROFILE_ROOT/emptyoauth"; mkdir -p "$d/.wrangler/config"
printf 'oauth_token = ""\n' > "$d/.wrangler/config/default.toml"
mkdir -p "$TMP/work/emptyoauth"; echo emptyoauth > "$TMP/work/emptyoauth/.cloudflare-profile"
check "empty oauth_token: shell" none "$(cd "$TMP/work/emptyoauth" && cloudflare-profile auth | sed -n 's/^using: *//p')"
check "empty oauth_token: list"  none "$(lister_effective emptyoauth)"

printf '\n%s\n' "a trailing comment is not part of the value"
printf '%s\n' "-------------------------------------------------------------"
d="$CLOUDFLARE_PROFILE_ROOT/cmt"; mkdir -p "$d"
printf 'CLOUDFLARE_API_TOKEN=abc123 # work token\n' > "$d/env"; chmod 600 "$d/env"
mkdir -p "$TMP/work/cmt"; echo cmt > "$TMP/work/cmt/.cloudflare-profile"
shell_val=$(cd "$TMP/work/cmt" && cloudflare-profile run -- env 2>/dev/null | sed -n 's/^CLOUDFLARE_API_TOKEN=//p')
py_val=$(python3 - "$REPO/bin/cloudflare-profile-list" cmt <<'PY'
import importlib.util, sys
from importlib.machinery import SourceFileLoader
loader = SourceFileLoader("cfl", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("cfl", loader))
loader.exec_module(mod)
print(mod.inspect(sys.argv[2])["token"])
PY
)
check "bash sources the value"      abc123 "$shell_val"
check "python reads the same value" abc123 "$py_val"

printf '\n%s\n' "wrangler login is routed to cloudflare-profile login"
printf '%s\n' "-------------------------------------------------------------"
# Otherwise the token is written wherever the current mode points — for a
# profile with nothing usable, that is the wall directory nothing reads.
saved=$(declare -f cloudflare-profile)
cloudflare-profile() { echo "ROUTED:$*"; }
routed=$(cd "$TMP/work/token-auto" && wrangler login --browser false 2>&1)
eval "$saved"
check "wrangler login routes" "ROUTED:login --browser false" "$routed"

printf '\n%s\n' "login does not warn about the login it is creating"
printf '%s\n' "-------------------------------------------------------------"
d="$CLOUDFLARE_PROFILE_ROOT/freshlogin"; mkdir -p "$d/.wrangler/config"; printf 'oauth\n' > "$d/auth"
check "with --no-warn: silent" "" "$(_cf_exec_in --no-env --no-warn --mode oauth "$d" true 2>&1)"
check "without it: warns"      found \
      "$(_cf_exec_in --no-env --mode oauth "$d" true 2>&1 | grep -q 'holds no oauth credential' && echo found || echo missing)"

printf '\n%s\n' "verify defaults to this directory's profile"
printf '%s\n' "-------------------------------------------------------------"
d="$CLOUDFLARE_PROFILE_ROOT/verifyme"; mkdir -p "$d"
printf 'CLOUDFLARE_API_TOKEN=$(true)\n' > "$d/env"; chmod 600 "$d/env"   # dynamic: no network
mkdir -p "$TMP/work/verifyme"; echo verifyme > "$TMP/work/verifyme/.cloudflare-profile"
vout=$(cd "$TMP/work/verifyme" && cloudflare-profile verify 2>&1)
check "names this profile"        found "$(printf '%s' "$vout" | grep -q 'verifyme' && echo found || echo missing)"
check "does not sweep the others" absent \
      "$(printf '%s' "$vout" | grep -q 'token-auto' && echo present || echo absent)"

printf '\n%s\n' "no-argument forms survive set -u"
printf '%s\n' "-------------------------------------------------------------"
# This whole script runs under `set -u`, so an unguarded "$1" or "${!var}"
# aborts the function rather than printing. Caught exactly that once already.
for sub in "" status list auth env; do
    out=$(cloudflare-profile $sub 2>&1); rc=$?
    label=${sub:-<none>}
    check "cloudflare-profile $label" 0 "$rc"
    check "  produced output"       yes "$([ -n "$out" ] && echo yes || echo no)"
    check "  no unbound variable"   ok  "$(printf '%s' "$out" | grep -q 'unbound variable' && echo bad || echo ok)"
done

printf '\n%s\n' "-------------------------------------------------------------"
printf '  %d passed, %d failed\n\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
