# shellcheck shell=bash
# Cloudflare per-project accounts — shell integration.
#
# Sourced from ~/.bashrc by install.sh. Looks for a `.cloudflare-profile` file
# in the current directory or any parent; its contents name a profile under
# $CLOUDFLARE_PROFILE_ROOT, whose credentials are applied to that one command.
# Nothing found -> the `default` profile if it exists, otherwise the ambient
# environment is left exactly as it is.

# Where profile data (API tokens, OAuth logins, tunnel certs) lives.
# Never inside the git repo — these directories hold live credentials.
: "${CLOUDFLARE_PROFILE_ROOT:=$HOME/.cloudflare-profiles}"

# Where this repo lives, so the helper scripts can be found.
_CLOUDFLARE_PROFILE_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"

# Every variable Cloudflare tooling reads credentials from. A profile clears
# the lot before applying its own, because wrangler prefers an inherited
# CLOUDFLARE_API_TOKEN over any OAuth login — one stray export in ~/.bashrc
# would otherwise pin every profile to a single account, silently.
_cf_credential_vars="CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_KEY CLOUDFLARE_EMAIL CF_API_TOKEN CF_ACCOUNT_ID CF_API_KEY CF_EMAIL TUNNEL_ORIGIN_CERT"

# Names under $CLOUDFLARE_PROFILE_ROOT that are support files, not profiles.
_cf_reserved_name() {
    case "$1" in
      bin) return 0 ;;
      *)   return 1 ;;
    esac
}

_cf_check_perms() {
    local f="$1" mode
    mode=$(stat -c '%a' "$f" 2>/dev/null) || return 0
    case "$mode" in
      600|400) ;;
      *) printf 'cloudflare-profile: warning: %s is mode %s, expected 600 — run: chmod 600 %s\n' \
                "$f" "$mode" "$f" >&2 ;;
    esac
}

# Does this profile hold each kind of credential? Kept as two one-liners
# because the same two questions are asked by the mode logic, the wrappers and
# bin/cloudflare-profile-list, and they must all answer them identically.
_cf_has_token() {
    [ -f "$1/env" ] || return 1
    local last
    # The LAST assignment, not any: sourcing the file takes the last one, and
    # so does the python helper. Grepping for "a line exists" would call a
    # profile whose token was later blanked a token profile.
    last=$(grep -E '^[[:space:]]*(export[[:space:]]+)?CLOUDFLARE_(API_TOKEN|API_KEY)=' "$1/env" \
           | tail -1 | sed 's/^[^=]*=//')
    [ -n "$last" ]
}

_cf_has_oauth() {
    [ -f "$1/.wrangler/config/default.toml" ] || return 1
    # A non-empty quoted value, matching what the python helper extracts —
    # a bare `oauth_token =` is not a login.
    grep -qE '^[[:space:]]*oauth_token[[:space:]]*=[[:space:]]*"[^"]+"' "$1/.wrangler/config/default.toml"
}

# Is there a credential in THIS environment that wrangler would actually
# accept? Its own rule (getAuthFromEnv in wrangler-dist/cli.js): an empty
# token is no token, and the global-key path needs the email as well.
_cf_runtime_credential() {
    if [ -n "${CLOUDFLARE_API_TOKEN:-}" ] || [ -n "${CF_API_TOKEN:-}" ]; then return 0; fi
    if [ -n "${CLOUDFLARE_API_KEY:-}" ] && [ -n "${CLOUDFLARE_EMAIL:-}" ]; then return 0; fi
    if [ -n "${CF_API_KEY:-}" ] && [ -n "${CF_EMAIL:-}" ]; then return 0; fi
    return 1
}

# Which credential a profile is *set* to present, from <profile>/auth:
#   token   the API token in <profile>/env
#   oauth   the wrangler login in <profile>/.wrangler
#   auto    token if it has one, otherwise the login  (the default; no file)
# A profile may hold both — wrangler would silently prefer the token, so this
# is how you say otherwise.
_cf_auth_mode() {
    local dir="$1" mode=""
    if [ -r "$dir/auth" ]; then
        mode=$(tr -d '[:space:]' < "$dir/auth")
    fi
    case "$mode" in
      token|oauth|auto) printf '%s\n' "$mode" ;;
      "")               printf 'auto\n' ;;
      *)                printf 'auto\n'
                        printf 'cloudflare-profile: %s/auth says "%s", expected token|oauth|auto — using auto\n' \
                               "$dir" "$mode" >&2 ;;
    esac
    return 0
}

# What the next command will actually authenticate with: token, oauth or none.
# Optional $2 overrides the recorded mode, for one-off --token / --oauth runs.
_cf_effective_auth() {
    local dir="$1" mode="${2:-}"
    if [ -z "$mode" ]; then mode=$(_cf_auth_mode "$dir"); fi
    case "$mode" in
      token) if _cf_has_token "$dir"; then echo token; else echo none; fi ;;
      oauth) if _cf_has_oauth "$dir"; then echo oauth; else echo none; fi ;;
      *)     if _cf_has_token "$dir"; then echo token
             elif _cf_has_oauth "$dir"; then echo oauth
             else echo none; fi ;;
    esac
    return 0
}

# Record a mode and report what it changed, because "which account am I about
# to deploy as" is the one thing this tool exists to keep unambiguous.
_cf_set_auth() {
    local dir="$1" mode="$2" name before after
    name="${dir##*/}"
    before=$(_cf_effective_auth "$dir")
    if [ "$mode" = auto ]; then
        rm -f "$dir/auth"
    else
        printf '%s\n' "$mode" > "$dir/auth"
    fi
    after=$(_cf_effective_auth "$dir")
    if [ "$before" = "$after" ]; then
        printf "profile '%s': auth=%s (using %s)\n" "$name" "$mode" "$after"
    else
        printf "profile '%s': auth=%s (now using %s, was %s)\n" "$name" "$mode" "$after" "$before"
    fi
    if [ "$after" = none ]; then
        printf "cloudflare-profile: warning: profile '%s' holds no %s credential\n" "$name" "$mode" >&2
    fi
    return 0
}

# One line of `doctor` output. A symbol rather than a word so the eye lands on
# the row that needs attention.
_cf_doctor_row() { # <ok|warn|bad|skip> <label> <detail>
    local sym
    case "$1" in
      ok)   sym="✓" ;;
      warn) sym="!" ;;
      bad)  sym="✗" ;;
      *)    sym="·" ;;
    esac
    printf '  %s  %-30s %s\n' "$sym" "$2" "$3"
    return 0
}

# Run one way of invoking wrangler and report which account it reached.
# Takes a command *string* because the whole point is to test the exact line a
# user would type, including whether a shell function is involved — which is
# also why the bare `wrangler` probe cannot be wrapped in `timeout`: that would
# exec the binary directly and bypass the very function under test.
_cf_probe() { # <command string> -> <email> | none | error
    local out
    out=$(eval "$1" 2>&1)
    case "$out" in
      *"not authenticated"*|*"Please run \`wrangler login\`"*)
        echo none ;;
      *"associated with the email"*)
        printf '%s\n' "$out" \
          | sed -n 's/.*associated with the email \([^ ,]*\)[.,].*/\1/p' | head -1 ;;
      *"You are logged in"*)
        echo "logged in" ;;
      *)
        echo error ;;
    esac
    return 0
}

_cf_resolve_profile() {
    # echoes "<name>\t<dir>" for the nearest .cloudflare-profile, or nothing
    local d="$PWD" name
    while [ -n "$d" ] && [ "$d" != "/" ]; do
        if [ -r "$d/.cloudflare-profile" ]; then
            name=$(tr -d '[:space:]' < "$d/.cloudflare-profile")
            [ -n "$name" ] && printf '%s\t%s\n' "$name" "$d"
            return
        fi
        d=${d%/*}
    done
    if [ -r "/.cloudflare-profile" ]; then
        name=$(tr -d '[:space:]' < "/.cloudflare-profile")
        [ -n "$name" ] && printf '%s\t%s\n' "$name" "/"
    fi
    # Explicit: "no profile here" is a normal result, not a failure. Returning
    # the test's exit status would make `found=$(_cf_resolve_profile)` abort
    # any caller running under `set -e`.
    return 0
}

# Run "$@" with the credentials of the profile in $1 applied, in a subshell so
# nothing leaks back into the interactive shell. --no-env skips the token file,
# which `login` needs: wrangler refuses OAuth while CLOUDFLARE_API_TOKEN is set.
_cf_exec_in() {
    local no_env=0 mode="" warn=1 dir eff
    while [ $# -gt 0 ]; do
        case "${1:-}" in
          --no-env)  no_env=1; shift ;;
          --no-warn) warn=0; shift ;;
          --mode)    mode="$2"; shift 2 ;;
          *)         break ;;
        esac
    done
    dir="$1"; shift
    if [ -z "$mode" ]; then mode=$(_cf_auth_mode "$dir"); fi
    eff=$(_cf_effective_auth "$dir" "$mode")

    # Silent only for auto: an explicit choice that cannot be honoured is a
    # misconfiguration, and the command would otherwise run unauthenticated.
    if [ "$eff" = none ] && [ "$mode" != auto ] && [ "$warn" -eq 1 ]; then
        printf "cloudflare-profile: profile '%s' is set to %s auth but holds no %s credential\n" \
               "${dir##*/}" "$mode" "$mode" >&2
    fi

    (
        # shellcheck disable=SC2086  # deliberate word splitting
        unset $_cf_credential_vars

        if [ "$no_env" -eq 0 ] && [ -f "$dir/env" ]; then
            _cf_check_perms "$dir/env"
            # The env file is the user's data, not part of this script, so a
            # caller running under `set -u` must not abort on a line like
            # TOKEN="$MAYBE_UNSET" — it resolves to empty, and the runtime
            # check below is what decides whether that counts.
            local had_u=0
            case $- in *u*) had_u=1 ;; esac
            set -a; set +u
            # shellcheck disable=SC1091
            . "$dir/env"
            set +a
            [ "$had_u" -eq 1 ] && set -u
        fi

        # The profile may keep a token for other tools while presenting its
        # login to wrangler — but wrangler prefers a token over any login, so
        # in oauth mode the token has to go. Keyed on the *mode*, not on what
        # is effective: "use the login" still means "do not use the token" when
        # the login turns out to be missing. CLOUDFLARE_ACCOUNT_ID stays — it
        # picks which account to act on, and is not a credential.
        if [ "$eff" = oauth ] || [ "$mode" = oauth ]; then
            unset CLOUDFLARE_API_TOKEN CLOUDFLARE_API_KEY CLOUDFLARE_EMAIL \
                  CF_API_TOKEN CF_API_KEY CF_EMAIL
        fi

        # Everything above decided from the TEXT of the env file. Now that it
        # has been sourced, ask what is really here. `CLOUDFLARE_API_TOKEN=`,
        # or a $(pass show ...) whose agent is locked, reads as a token to a
        # grep but is nothing to wrangler — and "token" is the one mode that
        # deliberately leaves XDG alone, so believing it would drop the command
        # onto the machine-wide ~/.config/.wrangler login.
        if [ "$eff" = token ] && ! _cf_runtime_credential; then
            eff=none
            printf "cloudflare-profile: profile '%s' has a credential line in env that resolved to nothing — running unauthenticated\n" \
                   "${dir##*/}" >&2
        fi

        # wrangler has no config-dir variable of its own — it resolves
        # $XDG_CONFIG_HOME/.wrangler, which is where its OAuth token lives.
        # XDG_CONFIG_HOME is read by every XDG-aware tool, so it is set only
        # where it changes the answer, and never for a plain token profile.
        if [ "$eff" = oauth ] || [ "$mode" = oauth ]; then
            # In use, or about to be: `login` relies on this to write the token
            # into the profile rather than into ~/.config.
            export XDG_CONFIG_HOME="$dir"
        elif [ "$eff" = none ]; then
            # Nothing usable here. Left alone, wrangler would read the
            # machine-wide ~/.config/.wrangler and could deploy as whoever this
            # machine happens to be logged in as — the exact accident this tool
            # exists to prevent. Point it somewhere with no credentials in it.
            if _cf_has_oauth "$dir"; then
                # The profile's own login is precisely what it was told not to
                # use, so the profile directory itself will not do.
                mkdir -p "$dir/.no-auth"
                export XDG_CONFIG_HOME="$dir/.no-auth"
            else
                # Empty profile: nothing to leak, and pointing here means a
                # bare `wrangler login` lands in the profile where it belongs.
                export XDG_CONFIG_HOME="$dir"
            fi
        fi

        # Every bit of isolation above runs through XDG_CONFIG_HOME, and
        # wrangler ignores it outright when ~/.wrangler exists. Silently
        # inert isolation is worse than none, so say so.
        if [ -n "${XDG_CONFIG_HOME:-}" ] && [ -d "$HOME/.wrangler" ]; then
            printf 'cloudflare-profile: warning: ~/.wrangler exists, so wrangler ignores XDG_CONFIG_HOME — this profile is NOT isolated\n' >&2
        fi

        if [ -f "$dir/cloudflared/cert.pem" ]; then
            export TUNNEL_ORIGIN_CERT="$dir/cloudflared/cert.pem"
        fi

        export CLOUDFLARE_PROFILE="${dir##*/}"
        export CLOUDFLARE_PROFILE_AUTH="$eff"
        # `exec` does not consider shell functions, so this cannot recurse back
        # into the wrangler()/cloudflared() wrappers below.
        exec "$@"
    )
}

# Resolve the profile for $PWD, then run "$@" under it.
_cf_run() {
    local found name dir mode=""
    if [ "${1:-}" = "--mode" ]; then mode="$2"; shift 2; fi
    found=$(_cf_resolve_profile)
    name=${found%%$'\t'*}

    if [ -z "$found" ]; then
        # Unbound directory: fall through to `default` if that profile exists,
        # so a token migrated out of ~/.bashrc keeps working everywhere it did
        # before. No default profile -> run untouched, as if this were not
        # installed at all.
        if [ -d "$CLOUDFLARE_PROFILE_ROOT/default" ]; then
            name=default
        else
            command "$@"
            return
        fi
    elif [ ! -d "$CLOUDFLARE_PROFILE_ROOT/$name" ]; then
        # Refuse rather than fall back: falling back would deploy to the wrong
        # account, which is not something you notice until after it happened.
        printf 'cloudflare-profile: profile %s not found in %s\n' \
               "$name" "$CLOUDFLARE_PROFILE_ROOT" >&2
        printf "cloudflare-profile: run 'cloudflare-profile new %s' first, or fix %s\n" \
               "$name" "${found#*$'\t'}/.cloudflare-profile" >&2
        return 1
    fi

    dir="$CLOUDFLARE_PROFILE_ROOT/$name"
    if [ -n "$mode" ]; then
        _cf_exec_in --mode "$mode" "$dir" "$@"
    else
        _cf_exec_in "$dir" "$@"
    fi
}

wrangler() {
    # `wrangler login` in a bound directory means "log this profile in", which
    # is what cloudflare-profile login does. Left to _cf_run it would write the
    # token wherever the current auth mode happens to point — for a profile
    # with no usable credential, that is the empty wall directory, where the
    # login would sit unread and the user would believe they had logged in.
    if [ "${1:-}" = login ]; then
        shift
        cloudflare-profile login "$@"
        return
    fi
    _cf_run wrangler "$@"
}

cloudflared() { _cf_run cloudflared "$@"; }

cloudflare-profile() {
    local found name dir lister tok acct tmp eff mode holds
    lister="$_CLOUDFLARE_PROFILE_HOME/bin/cloudflare-profile-list"

    # Every positional is guarded with :- throughout this function: a caller
    # running under `set -u` would otherwise abort on a bare subcommand.
    case "${1:-}" in
      new)
        [ -z "${2:-}" ] && { echo "usage: cloudflare-profile new <name>" >&2; return 1; }
        _cf_reserved_name "$2" && {
            echo "cloudflare-profile: '$2' is reserved (not a profile)" >&2; return 1; }
        dir="$CLOUDFLARE_PROFILE_ROOT/$2"
        mkdir -p "$dir" || return 1
        chmod 700 "$dir"
        if [ ! -f "$dir/env" ]; then
            (umask 077; cat > "$dir/env" <<EOF
# Cloudflare credentials for profile "$2".
# Sourced by cloudflare-profile before running wrangler / cloudflared.
# Keep this file mode 600 — it holds live credentials.
#
# CLOUDFLARE_API_TOKEN=cfut_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
# CLOUDFLARE_ACCOUNT_ID=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
#
# It is sourced by bash, so a secret manager works just as well:
# CLOUDFLARE_API_TOKEN=\$(pass show cloudflare/$2)
EOF
            )
        fi
        echo "created $dir"
        echo "give it an account with either:"
        echo "  cloudflare-profile token $2     # paste an API token (not echoed)"
        echo "  cloudflare-profile login $2     # browser OAuth, isolated to this profile"
        ;;

      use)
        [ -z "${2:-}" ] && { echo "usage: cloudflare-profile use <name>" >&2; return 1; }
        if [ ! -d "$CLOUDFLARE_PROFILE_ROOT/$2" ]; then
            echo "cloudflare-profile: no profile '$2' — create it with: cloudflare-profile new $2" >&2
            return 1
        fi
        echo "$2" > .cloudflare-profile && echo "$PWD -> profile '$2'"
        ;;

      token)
        shift
        name="${1:-}"
        if [ -z "$name" ]; then
            found=$(_cf_resolve_profile); name=${found%%$'\t'*}
            [ -z "$name" ] && name=default
        fi
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"
        [ -d "$dir" ] || { echo "cloudflare-profile: no profile '$name'" >&2; return 1; }
        # read -s keeps the token out of ~/.bash_history, which is the whole
        # reason this subcommand exists rather than "edit the file yourself".
        read -rsp "API token for '$name' (input hidden): " tok; echo
        [ -z "$tok" ] && { echo "cloudflare-profile: nothing entered, unchanged" >&2; return 1; }
        read -rp  "Account ID for '$name' (optional, Enter to skip): " acct
        tmp=$(mktemp) || return 1
        grep -v -e '^CLOUDFLARE_API_TOKEN=' -e '^CLOUDFLARE_ACCOUNT_ID=' "$dir/env" > "$tmp" 2>/dev/null
        printf 'CLOUDFLARE_API_TOKEN=%s\n' "$tok" >> "$tmp"
        [ -n "$acct" ] && printf 'CLOUDFLARE_ACCOUNT_ID=%s\n' "$acct" >> "$tmp"
        mv "$tmp" "$dir/env" && chmod 600 "$dir/env"
        unset tok
        echo "wrote $dir/env (mode 600)"
        # Storing a token is a statement of intent. If the profile also holds a
        # login, say which one wins now rather than leaving it to precedence.
        if _cf_has_oauth "$dir" && [ "$(_cf_auth_mode "$dir")" != token ]; then
            _cf_set_auth "$dir" token
        fi
        echo "check it with: cloudflare-profile verify $name"
        ;;

      login)
        shift
        # login [name] [wrangler flags...] — anything starting with '-' is for
        # wrangler, so `login default --browser false` works on a headless box.
        name=""
        if [ -n "${1:-}" ] && [ "${1#-}" = "${1:-}" ]; then name="$1"; shift; fi
        if [ -z "$name" ]; then
            found=$(_cf_resolve_profile); name=${found%%$'\t'*}
            [ -z "$name" ] && name=default
        fi
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"
        [ -d "$dir" ] || { echo "cloudflare-profile: no profile '$name'" >&2; return 1; }
        # Create .wrangler first: --mode oauth points XDG_CONFIG_HOME here for
        # the login itself, so the token lands in the profile and not in ~.
        mkdir -p "$dir/.wrangler/config"
        echo "logging in to profile '$name' (config: $dir/.wrangler)"
        # --no-warn: a first login has no login yet by definition, and the
        # command being run is the fix for that.
        _cf_exec_in --no-env --no-warn --mode oauth "$dir" wrangler login "$@" || return 1
        # Logging in is a statement of intent: if the profile also holds a
        # token, wrangler would go on silently preferring it. Record otherwise.
        if _cf_has_token "$dir" && [ "$(_cf_auth_mode "$dir")" != oauth ]; then
            _cf_set_auth "$dir" oauth
        fi
        ;;

      run|exec)
        shift
        # --token / --oauth override this profile's recorded auth for one run,
        # which is how you test the credential a profile is not currently using.
        mode=""
        while [ $# -gt 0 ]; do
            case "$1" in
              --token) mode=token; shift ;;
              --oauth) mode=oauth; shift ;;
              --auto)  mode=auto;  shift ;;
              --)      shift; break ;;
              *)       break ;;
            esac
        done
        if [ -z "${1:-}" ]; then
            echo "usage: cloudflare-profile run [--token|--oauth|--auto] [--] <command> [args...]" >&2
            return 1
        fi
        if [ -n "$mode" ]; then _cf_run --mode "$mode" "$@"; else _cf_run "$@"; fi
        ;;

      auth)
        shift
        # auth                 show the current directory's profile
        # auth <mode>          set it            (token | oauth | auto)
        # auth <name>          show a named one
        # auth <name> <mode>   set a named one
        name=""; mode=""
        case "${1:-}" in
          token|oauth|auto)
            # A bare mode word is a mode unless a profile is actually called
            # that, in which case the name wins and the mode comes next.
            if [ -d "$CLOUDFLARE_PROFILE_ROOT/$1" ]; then name="$1"; else mode="$1"; fi
            shift ;;
          "") ;;
          *)  name="$1"; shift ;;
        esac
        if [ -n "${1:-}" ]; then mode="$1"; shift; fi
        if [ -z "$name" ]; then
            found=$(_cf_resolve_profile); name=${found%%$'\t'*}
            [ -z "$name" ] && name=default
        fi
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"
        [ -d "$dir" ] || { echo "cloudflare-profile: no profile '$name'" >&2; return 1; }
        if [ -z "$mode" ]; then
            eff=$(_cf_effective_auth "$dir")
            holds=""
            if _cf_has_token "$dir"; then holds="token"; fi
            if _cf_has_oauth "$dir"; then holds="${holds:+$holds, }oauth"; fi
            printf 'profile: %s\n' "$name"
            printf 'auth:    %s\n' "$(_cf_auth_mode "$dir")"
            printf 'using:   %s\n' "$eff"
            printf 'holds:   %s\n' "${holds:-nothing}"
        else
            case "$mode" in
              token|oauth|auto) _cf_set_auth "$dir" "$mode" ;;
              *) echo "usage: cloudflare-profile auth [name] [token|oauth|auto]" >&2; return 1 ;;
            esac
        fi
        ;;

      env)
        found=$(_cf_resolve_profile)
        name=${found%%$'\t'*}
        [ -z "$name" ] && name=default
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"
        [ -d "$dir" ] || { echo "cloudflare-profile: no profile '$name'" >&2; return 1; }
        mode=$(_cf_auth_mode "$dir")
        eff=$(_cf_effective_auth "$dir")
        (
            # shellcheck disable=SC2086
            unset $_cf_credential_vars
            if [ -f "$dir/env" ]; then set -a; . "$dir/env"; set +a; fi
            # Exactly the rule _cf_exec_in applies, and keyed the same way — on
            # the mode, not on what ends up effective. "Use the login" means
            # "do not use the token" even when the login is missing, and what
            # `env` prints has to be what a real run would do or it is a lie.
            if [ "$eff" = oauth ] || [ "$mode" = oauth ]; then
                unset CLOUDFLARE_API_TOKEN CLOUDFLARE_API_KEY CLOUDFLARE_EMAIL
            fi
            if [ -f "$dir/cloudflared/cert.pem" ]; then
                TUNNEL_ORIGIN_CERT="$dir/cloudflared/cert.pem"
            fi
            printf '# profile %s (%s) — eval "$(cloudflare-profile env)" to apply to this shell\n' "$name" "$eff"
            printf 'unset %s\n' "$_cf_credential_vars"
            for v in CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_KEY \
                     CLOUDFLARE_EMAIL TUNNEL_ORIGIN_CERT; do
                if [ -n "${!v:-}" ]; then printf 'export %s=%q\n' "$v" "${!v}"; fi
            done
            printf 'export CLOUDFLARE_PROFILE=%q\n' "$name"
            # Deliberately NOT emitted: XDG_CONFIG_HOME. Exporting it into an
            # interactive shell would relocate the config of every XDG-aware
            # tool (gh, gcloud, ...), not just wrangler.
            if [ "$eff" = oauth ]; then
                printf '# note: %s authenticates by OAuth, which lives in %s/.wrangler\n' "$name" "$dir"
                printf '#       and needs XDG_CONFIG_HOME. That is per-command only, so use\n'
                printf '#       `cloudflare-profile run` rather than eval for this profile.\n'
            fi
        )
        ;;

      doctor)
        shift
        net=1
        case "${1:-}" in --offline|--quick|-q) net=0 ;; esac

        found=$(_cf_resolve_profile)
        name=${found%%$'\t'*}
        [ -z "$name" ] && name=default
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"

        if [ -z "$found" ]; then
            printf 'profile: %s (no .cloudflare-profile here or above)\n' "$name"
        else
            printf 'profile: %s (from %s/.cloudflare-profile)\n' "$name" "${found#*$'\t'}"
        fi
        if [ -d "$dir" ]; then
            printf 'using:   %s\n\n' "$(_cf_effective_auth "$dir")"
        else
            printf 'using:   WARNING %s does not exist\n\n' "$dir"
        fi

        if [ "$(type -t wrangler)" = function ]; then
            _cf_doctor_row ok "shell integration" "wrangler is a function"
        else
            _cf_doctor_row bad "shell integration" "not a function — run 'exec bash'"
        fi

        holds=""
        for eff in $_cf_credential_vars; do
            if [ -n "${!eff:-}" ]; then holds="${holds:+$holds }$eff"; fi
        done
        if [ -z "$holds" ]; then
            _cf_doctor_row ok "ambient credentials" "none in this shell"
        else
            _cf_doctor_row warn "ambient credentials" "$holds set — bypasses every profile"
        fi

        # Documented in the README, and the one thing that silently defeats
        # OAuth isolation: wrangler prefers ~/.wrangler over $XDG_CONFIG_HOME.
        if [ -d "$HOME/.wrangler" ]; then
            _cf_doctor_row warn "legacy ~/.wrangler" "exists — OAuth profiles would share one login"
        else
            _cf_doctor_row ok "legacy ~/.wrangler" "absent — OAuth isolation intact"
        fi

        # The fallback an unwrapped command lands on. Not an error in itself,
        # but it is what "not authenticated" turns into when it is present.
        if _cf_has_oauth "$HOME/.config"; then
            # shellcheck disable=SC2088  # prose for the reader, not a path
            _cf_doctor_row warn "machine-wide login" \
                "~/.config/.wrangler holds a login — unwrapped commands use it"
        else
            _cf_doctor_row ok "machine-wide login" "none — unwrapped commands reach nothing"
        fi

        if [ -f "$dir/.no-auth/.wrangler/config/default.toml" ]; then
            _cf_doctor_row warn "stray login in the wall" \
                "$dir/.no-auth holds a login nothing reads — delete it"
        fi

        if [ -f "$dir/env" ]; then
            mode=$(stat -c '%a' "$dir/env" 2>/dev/null)
            case "$mode" in
              600|400) _cf_doctor_row ok  "credentials file" "$dir/env is mode $mode" ;;
              *)       _cf_doctor_row bad "credentials file" "mode $mode — chmod 600 $dir/env" ;;
            esac
        fi

        if [ "$net" -eq 0 ]; then
            printf '\n  invocation paths skipped (--offline)\n'
            return 0
        fi

        printf '\n  invocation paths                              account\n'

        # The wrapped path first: everything else is judged against it.
        acct=$(_cf_probe 'wrangler whoami')
        case "$acct" in
          none)  _cf_doctor_row bad "wrangler" "not authenticated" ;;
          error) _cf_doctor_row bad "wrangler" "could not be run" ;;
          *)     _cf_doctor_row ok  "wrangler" "$acct" ;;
        esac

        if ! command -v npx >/dev/null 2>&1; then
            _cf_doctor_row skip "npx wrangler" "npx not installed"
        else
            tok=$(_cf_probe 'timeout 120 npx wrangler whoami')
            case "$tok" in
              none)
                # The expected and desired result: unwrapped invocations get
                # nothing rather than silently reaching some other account.
                _cf_doctor_row skip "npx wrangler" \
                    "not authenticated — prefix with 'cloudflare-profile run --'" ;;
              error)
                _cf_doctor_row skip "npx wrangler" "could not be run" ;;
              *)
                _cf_doctor_row warn "npx wrangler" \
                    "$tok — authenticated OUTSIDE the profile system" ;;
            esac

            tmp=$(_cf_probe 'cloudflare-profile run -- timeout 120 npx wrangler whoami')
            if [ "$tmp" = "$acct" ]; then
                _cf_doctor_row ok "cloudflare-profile run -- npx" "$tmp"
            else
                _cf_doctor_row bad "cloudflare-profile run -- npx" \
                    "$tmp — does not match the wrapped account"
            fi
        fi

        # How an npm script sees it: sh -c never sources ~/.bashrc.
        tmp=$(_cf_probe "cloudflare-profile run -- timeout 120 sh -c 'wrangler whoami'")
        if [ "$tmp" = "$acct" ]; then
            _cf_doctor_row ok "run -- sh -c (npm-script path)" "$tmp"
        else
            _cf_doctor_row bad "run -- sh -c (npm-script path)" \
                "$tmp — does not match the wrapped account"
        fi
        ;;

      verify)
        shift
        if [ ! -x "$lister" ]; then
            echo "cloudflare-profile: helper not found at $lister" >&2; return 1
        fi
        # Defaults to this directory's profile, like `token`, `login` and
        # `auth` do. --all is the every-profile sweep, which costs one API
        # round trip per credential and is rarely what you meant.
        case "${1:-}" in
          --all) name="" ;;
          "")    found=$(_cf_resolve_profile); name=${found%%$'\t'*}
                 [ -z "$name" ] && name=default ;;
          *)     name="$1" ;;
        esac
        CLOUDFLARE_PROFILE_ROOT="$CLOUDFLARE_PROFILE_ROOT" "$lister" --verify "$name"
        ;;

      list|ls)
        if [ -x "$lister" ]; then
            # Resolve here rather than in the helper so there is one definition
            # of "which profile applies", shared with the wrappers and `status`.
            found=$(_cf_resolve_profile)
            name=${found%%$'\t'*}
            CLOUDFLARE_PROFILE_ROOT="$CLOUDFLARE_PROFILE_ROOT" \
            CLOUDFLARE_ACTIVE_PROFILE="${name:-default}" "$lister"
        else
            # Fallback if the helper is missing: names and auth presence only.
            if [ -d "$CLOUDFLARE_PROFILE_ROOT" ]; then
                for dir in "$CLOUDFLARE_PROFILE_ROOT"/*/; do
                    [ -d "$dir" ] || continue
                    name=${dir%/}; name=${name##*/}
                    _cf_reserved_name "$name" && continue
                    if [ -s "$dir/env" ] || [ -f "$dir/.wrangler/config/default.toml" ]; then
                        echo "  $name (has credentials)"
                    else
                        echo "  $name (NO credentials)"
                    fi
                done
            fi
        fi
        ;;

      ""|status)
        found=$(_cf_resolve_profile)
        if [ -z "$found" ]; then
            if [ -d "$CLOUDFLARE_PROFILE_ROOT/default" ]; then
                echo "profile: default (no .cloudflare-profile here or above)"
                echo "config:  $CLOUDFLARE_PROFILE_ROOT/default"
                if [ -x "$lister" ]; then
                    echo "account: $(CLOUDFLARE_PROFILE_ROOT="$CLOUDFLARE_PROFILE_ROOT" "$lister" --account default)"
                fi
            else
                echo "profile: none (no .cloudflare-profile here or above, no default profile)"
                echo "config:  unchanged — wrangler uses ~/.config/.wrangler and the ambient environment"
                if [ -n "${CLOUDFLARE_API_TOKEN:-}" ]; then
                    echo "account: ambient CLOUDFLARE_API_TOKEN is set in this shell"
                fi
            fi
        else
            name=${found%%$'\t'*}
            echo "profile: $name (from ${found#*$'\t'}/.cloudflare-profile)"
            echo "config:  $CLOUDFLARE_PROFILE_ROOT/$name"
            if [ ! -d "$CLOUDFLARE_PROFILE_ROOT/$name" ]; then
                echo "account: WARNING - $CLOUDFLARE_PROFILE_ROOT/$name does not exist"
            elif [ -x "$lister" ]; then
                echo "account: $(CLOUDFLARE_PROFILE_ROOT="$CLOUDFLARE_PROFILE_ROOT" "$lister" --account "$name")"
            fi
        fi
        ;;

      *)
        cat >&2 <<'EOF'
usage: cloudflare-profile [status|list|new <name>|use <name>|token [name]
                          |login [name] [wrangler flags]
                          |auth [name] [token|oauth|auto]
                          |run [--token|--oauth] [--] <cmd>|env
                          |verify [name|--all]|doctor [--offline]]
EOF
        return 1
        ;;
    esac
}
