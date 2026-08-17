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
    local no_env=0
    [ "$1" = "--no-env" ] && { no_env=1; shift; }
    local dir="$1"; shift
    (
        # shellcheck disable=SC2086  # deliberate word splitting
        unset $_cf_credential_vars

        # wrangler has no config-dir variable of its own — it resolves
        # $XDG_CONFIG_HOME/.wrangler. Pointing XDG at the profile therefore
        # gives it a private OAuth token. Only done when the profile actually
        # holds one: XDG_CONFIG_HOME is read by every XDG-aware tool, so it is
        # not something to export around a whole `run` subtree for no reason.
        if [ -d "$dir/.wrangler" ]; then
            export XDG_CONFIG_HOME="$dir"
        fi

        if [ -f "$dir/cloudflared/cert.pem" ]; then
            export TUNNEL_ORIGIN_CERT="$dir/cloudflared/cert.pem"
        fi

        if [ "$no_env" -eq 0 ] && [ -f "$dir/env" ]; then
            _cf_check_perms "$dir/env"
            set -a
            # shellcheck disable=SC1091
            . "$dir/env"
            set +a
        fi

        export CLOUDFLARE_PROFILE="${dir##*/}"
        # `exec` does not consider shell functions, so this cannot recurse back
        # into the wrangler()/cloudflared() wrappers below.
        exec "$@"
    )
}

# Resolve the profile for $PWD, then run "$@" under it.
_cf_run() {
    local found name dir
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
    _cf_exec_in "$dir" "$@"
}

wrangler()    { _cf_run wrangler "$@"; }
cloudflared() { _cf_run cloudflared "$@"; }

cloudflare-profile() {
    local found name dir lister tok acct tmp
    lister="$_CLOUDFLARE_PROFILE_HOME/bin/cloudflare-profile-list"

    case "$1" in
      new)
        [ -z "$2" ] && { echo "usage: cloudflare-profile new <name>" >&2; return 1; }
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
        [ -z "$2" ] && { echo "usage: cloudflare-profile use <name>" >&2; return 1; }
        if [ ! -d "$CLOUDFLARE_PROFILE_ROOT/$2" ]; then
            echo "cloudflare-profile: no profile '$2' — create it with: cloudflare-profile new $2" >&2
            return 1
        fi
        echo "$2" > .cloudflare-profile && echo "$PWD -> profile '$2'"
        ;;

      token)
        name="${2:-}"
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
        echo "check it with: cloudflare-profile verify $name"
        ;;

      login)
        name="${2:-}"
        if [ -z "$name" ]; then
            found=$(_cf_resolve_profile); name=${found%%$'\t'*}
            [ -z "$name" ] && name=default
        fi
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"
        [ -d "$dir" ] || { echo "cloudflare-profile: no profile '$name'" >&2; return 1; }
        # Create .wrangler first: its presence is what makes _cf_exec_in point
        # XDG_CONFIG_HOME here, both now and on every later run.
        mkdir -p "$dir/.wrangler/config"
        echo "logging in to profile '$name' (config: $dir/.wrangler)"
        _cf_exec_in --no-env "$dir" wrangler login
        ;;

      run|exec)
        shift
        [ "$1" = "--" ] && shift
        [ -z "$1" ] && { echo "usage: cloudflare-profile run [--] <command> [args...]" >&2; return 1; }
        _cf_run "$@"
        ;;

      env)
        found=$(_cf_resolve_profile)
        name=${found%%$'\t'*}
        [ -z "$name" ] && name=default
        dir="$CLOUDFLARE_PROFILE_ROOT/$name"
        [ -d "$dir" ] || { echo "cloudflare-profile: no profile '$name'" >&2; return 1; }
        (
            # shellcheck disable=SC2086
            unset $_cf_credential_vars
            if [ -f "$dir/env" ]; then set -a; . "$dir/env"; set +a; fi
            if [ -f "$dir/cloudflared/cert.pem" ]; then
                TUNNEL_ORIGIN_CERT="$dir/cloudflared/cert.pem"
            fi
            printf '# profile %s — eval "$(cloudflare-profile env)" to apply to this shell\n' "$name"
            printf 'unset %s\n' "$_cf_credential_vars"
            for v in CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_KEY \
                     CLOUDFLARE_EMAIL TUNNEL_ORIGIN_CERT; do
                if [ -n "${!v}" ]; then printf 'export %s=%q\n' "$v" "${!v}"; fi
            done
            printf 'export CLOUDFLARE_PROFILE=%q\n' "$name"
            # Deliberately NOT emitted: XDG_CONFIG_HOME. Exporting it into an
            # interactive shell would relocate the config of every XDG-aware
            # tool (gh, gcloud, ...), not just wrangler.
            if [ -d "$dir/.wrangler" ] && [ ! -f "$dir/env" ]; then
                printf '# note: %s authenticates by OAuth, which needs XDG_CONFIG_HOME=%s.\n' "$name" "$dir"
                printf '#       That is per-command only — use `cloudflare-profile run` instead of eval.\n'
            fi
        )
        ;;

      verify)
        if [ -x "$lister" ]; then
            CLOUDFLARE_PROFILE_ROOT="$CLOUDFLARE_PROFILE_ROOT" "$lister" --verify "${2:-}"
        else
            echo "cloudflare-profile: helper not found at $lister" >&2; return 1
        fi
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
                if [ -n "$CLOUDFLARE_API_TOKEN" ]; then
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
                          |login [name]|run [--] <cmd>|env|verify [name]]
EOF
        return 1
        ;;
    esac
}
