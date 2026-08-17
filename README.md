# cloudflare-profile

Per-project Cloudflare accounts on one machine. Bind a directory to an account
with a `.cloudflare-profile` file; every `wrangler` or `cloudflared` launch from
inside it uses that account automatically.

```
$ cd ~/some-work-project
$ cloudflare-profile list
    personal  token …9f2c  …3b7a01e4
  * work      oauth        -
    default   token …4c07  …7b2e9d10
```

`*` marks the profile active in the current directory.

The same idea as `claude-profile`, applied to a tool that keeps its credentials
somewhere else and hands them to more than one program.

---

## Install

```bash
git clone <this-repo> ~/git/cloudflare-profile
cd ~/git/cloudflare-profile
./install.sh                    # --migrate-token to also empty ~/.bashrc
exec bash
```

Idempotent — re-run it after a `git pull`. It touches two things:

| | |
| --- | --- |
| `~/.bashrc` | a marked block sourcing `shell/cloudflare-profile.sh` |
| `~/.cloudflare-profiles/` | created if absent, mode 700 |

`.bashrc` is backed up before editing. There is **no VSCode step**, unlike
claude-profile — nothing in the editor spawns wrangler behind your back, so
there is no extension-host launch path to intercept.

### `--migrate-token`

A global `export CLOUDFLARE_API_TOKEN=…` in `~/.bashrc` defeats this tool
entirely: wrangler prefers an inherited token over any OAuth login, and the
export reaches every process, wrapped or not. `--migrate-token` moves any
`CLOUDFLARE_API_TOKEN` / `ACCOUNT_ID` / `API_KEY` / `EMAIL` line into
`~/.cloudflare-profiles/default/env` (mode 600) and comments it out in place.

Values move verbatim, so `CLOUDFLARE_API_TOKEN=$(pass show cloudflare/me)` keeps
working — the env file is sourced by bash exactly like `~/.bashrc` was.

Nothing else changes: unbound directories fall back to the `default` profile,
which now holds that same token.

## Uninstall

```bash
./uninstall.sh            # remove the integration, keep profiles and tokens
./uninstall.sh --purge    # also delete ~/.cloudflare-profiles
```

`--purge` lists what it is about to destroy and asks for confirmation. A
revoked-by-deletion API token cannot be recovered by logging in again, the way
an OAuth session can — you would mint a new one in the dashboard.

---

## Layout

Code and credentials are deliberately separate. `~/.cloudflare-profiles/` holds
live tokens, so it is never part of the repo:

```
~/git/cloudflare-profile/           <- this repo, safe to commit
  install.sh  uninstall.sh
  shell/cloudflare-profile.sh       sourced by ~/.bashrc
  bin/cloudflare-profile-list       reads account identity for `list` / `verify`

~/.cloudflare-profiles/             <- data, never committed, mode 700
  default/  env                     API token + account id, mode 600
  work/     env
            .wrangler/config/default.toml    OAuth login, if used
            cloudflared/cert.pem             tunnel origin cert, if used
```

---

## How it works

Cloudflare has no single `CLOUDFLARE_CONFIG_DIR`. Credentials arrive by three
different routes, and a profile is just a directory holding whichever ones it
needs:

| Auth style | What the profile holds | How it is applied |
| --- | --- | --- |
| API token | `env` with `CLOUDFLARE_API_TOKEN` | sourced into the command's environment |
| OAuth (`wrangler login`) | `.wrangler/config/default.toml` | `XDG_CONFIG_HOME=<profile>` |
| Tunnels | `cloudflared/cert.pem` | `TUNNEL_ORIGIN_CERT=<profile>/cloudflared/cert.pem` |

### Why `XDG_CONFIG_HOME` for OAuth

Wrangler has no config-directory variable of its own. It resolves the global
config path as `$XDG_CONFIG_HOME/.wrangler` — with one exception:

```js
function getGlobalWranglerConfigPath() {
  const configDir = mod_esm_default(".wrangler").config();      // $XDG_CONFIG_HOME/.wrangler
  const legacyConfigDir = path.join(os.homedir(), ".wrangler");
  if (isDirectory(legacyConfigDir)) return legacyConfigDir;     // legacy wins outright
  return configDir;
}
```

So **if `~/.wrangler` exists as a directory, `XDG_CONFIG_HOME` is ignored** and
every profile shares one OAuth login. Check with `ls -d ~/.wrangler`; if it is
there, move it aside before relying on OAuth profiles.

`XDG_CONFIG_HOME` is a blunt instrument — every XDG-aware tool reads it — so it
is exported **only when the profile actually contains a `.wrangler` directory**,
and only for the duration of one command. A token-only profile never sets it.

### The precedence trap

An API token beats an OAuth login, wherever the token comes from. Wrangler is
explicit about it:

> You are logged in with an API Token. Unset the CLOUDFLARE_API_TOKEN in the
> environment to log in via OAuth.

That is why every profiled command starts by clearing the whole credential set —
`CLOUDFLARE_API_TOKEN`, `_ACCOUNT_ID`, `_API_KEY`, `_EMAIL`, the legacy `CF_*`
spellings, and `TUNNEL_ORIGIN_CERT` — before applying its own. Without that, one
stray export in a parent shell silently pins every profile to a single account,
and you find out at `wrangler deploy`.

`cloudflare-profile login` clears them too, which is what makes an OAuth login
possible while a token profile exists.

### Terminal

`wrangler()` and `cloudflared()` shell functions shadow the binaries. Each walks
up from `$PWD` for the nearest `.cloudflare-profile`, then runs the real binary
in a subshell with that profile's credentials applied. `exec` does not consider
shell functions, so this cannot recurse.

Nothing found → the `default` profile if one exists, otherwise the command runs
with the environment untouched, exactly as if this were not installed.

### What a shell function cannot reach

This is the real difference from claude-profile. There, shadowing one binary is
near-total coverage. Here it is not:

```bash
wrangler deploy              # wrapped
npx wrangler deploy          # NOT wrapped — npx runs its own binary
npm run deploy               # NOT wrapped — npm scripts run under sh -c,
                             #   which never sources ~/.bashrc
```

For those, use the runner, which applies the same resolution to any command:

```bash
cloudflare-profile run -- npm run deploy
cloudflare-profile run -- npx wrangler tail
cloudflare-profile run -- terraform apply
```

---

## Usage

| Command | Effect |
| --- | --- |
| `cloudflare-profile` | Which profile does the current directory resolve to? |
| `cloudflare-profile list` | All profiles, how each authenticates, which account |
| `cloudflare-profile new <name>` | Create a profile and its `env` template |
| `cloudflare-profile token [name]` | Paste an API token into a profile (not echoed, not in history) |
| `cloudflare-profile login [name]` | `wrangler login` isolated to that profile |
| `cloudflare-profile use <name>` | Bind the current directory to a profile |
| `cloudflare-profile run -- <cmd>` | Run any command under this directory's profile |
| `cloudflare-profile verify [name]` | Ask the Cloudflare API who a profile actually is |
| `cloudflare-profile env` | Print the exports, for `eval` into the current shell |
| `wrangler` / `cloudflared` | Auto-selecting the profile for this directory |

### Add an account

```bash
cloudflare-profile new client-x
cloudflare-profile token client-x        # paste a token from the dashboard
# or
cloudflare-profile login client-x        # browser OAuth, isolated to this profile

cd ~/some-project
cloudflare-profile use client-x
```

Name and `[name]` are optional on `token`, `login` and `verify` — they default
to whatever the current directory resolves to.

### Bind a project

```bash
cd ~/my-project
cloudflare-profile use work     # writes ./.cloudflare-profile containing "work"
wrangler whoami                 # now on the work account
```

Subdirectories inherit it. Anywhere without a `.cloudflare-profile` above it
falls through to the `default` profile.

### Check before deploying

```bash
$ cd ~/my-project/src
$ cloudflare-profile
profile: work (from /home/you/my-project/.cloudflare-profile)
config:  /home/you/.cloudflare-profiles/work
account: token …9f2c account …3b7a01e4
```

`list` and `status` read the files directly and never touch the network, so a
token revoked in the dashboard still looks healthy there. `verify` is the live
check:

```bash
$ cloudflare-profile verify work
  work: Example Org  …3b7a01e4 <- CLOUDFLARE_ACCOUNT_ID
```

A narrowly scoped token cannot list accounts; that is reported as
`token active (too narrowly scoped to list accounts)`, which is a pass.

### One-off override

```bash
CLOUDFLARE_API_TOKEN=… command wrangler deploy
```

`command` skips the shell function, so nothing re-resolves and nothing is
cleared.

---

## What is isolated, and what is shared

| | Scope |
| --- | --- |
| API token / OAuth login / account id | **per profile** |
| Tunnel origin cert | **per profile** |
| `wrangler.toml` and everything in the repo | per repo, as always |
| `wrangler` logs, metrics, dev registry | **shared**, unless the profile uses OAuth |

That last row is a side effect worth knowing: `XDG_CONFIG_HOME` relocates
*everything* wrangler keeps globally, not just the OAuth token. An OAuth profile
therefore gets its own `logs/`, `metrics.json` and dev-server `registry/` under
`~/.cloudflare-profiles/<name>/.wrangler/`. Token-only profiles keep using
`~/.config/.wrangler/` for those.

The one practical consequence: `wrangler dev`'s service registry — how two local
workers find each other — is per config dir. Two workers you run together should
be in the same profile, or both token-only.

---

## Other things worth knowing

**The binding is shell-scoped, not filesystem-scoped.** Anything launching
wrangler without the shell hook or the runner — cron, systemd, a bare `sh -c`,
CI — gets the ambient environment regardless of directory. Convenience, not a
security boundary.

**`.cloudflare-profile` in git.** It contains only a profile name, so it is safe
to commit if the whole team shares the convention. It is *not* a secret, and it
is not a substitute for `account_id` in `wrangler.toml`.

**`env` files are sourced, not parsed.** That is deliberate — it buys you
`CLOUDFLARE_API_TOKEN=$(pass show …)` — but it also means the file runs as code.
The wrapper warns if one is not mode 600. `cloudflare-profile list` reports such
a value as `token (dynamic)` rather than evaluating it to draw a table.

**Scope your tokens.** A profile is an account boundary, not a permission
boundary. A token with `Edit Cloudflare Workers` on one account is still that
token in every directory bound to the profile.

**`cloudflare-profile env` omits `XDG_CONFIG_HOME` on purpose.** Eval'ing it into
an interactive shell would relocate the config of every XDG-aware tool you then
run — `gh`, `gcloud`, and so on. For OAuth profiles, use `run` instead.

---

## Troubleshooting

**`cloudflare-profile: profile <name> not found`** — the `.cloudflare-profile`
names a profile that does not exist, usually a typo. It refuses to run rather
than falling back, because the fallback would deploy to the wrong account and
you would not notice until afterwards.

```bash
cloudflare-profile list          # valid names
cloudflare-profile new <name>    # or create it
```

**The wrong account deployed**

```bash
cloudflare-profile              # what resolves here?
type wrangler                   # should say "wrangler is a function"
env | grep -c CLOUDFLARE_       # should be 0 in an ordinary shell
```

If `type wrangler` reports a file, `~/.bashrc` was not sourced — run `exec bash`.
If the env grep is non-zero, something still exports a global credential; see
`--migrate-token`.

**It worked in the terminal but not in `npm run deploy`** — expected. npm scripts
run under `sh -c` and never see the function. Use `cloudflare-profile run -- npm
run deploy`, or put the resolution in the script itself.

**`wrangler login` says you are logged in with an API token** — the profile has
both. `cloudflare-profile login` clears the token for that one command, so use
it rather than bare `wrangler login`.

**OAuth profiles all show the same account** — check for `~/.wrangler`:

```bash
ls -d ~/.wrangler     # if this exists, it overrides XDG_CONFIG_HOME entirely
```

**A stray `.cloudflare-profile` above your project** — resolution walks up to
`/`, so a leftover file in `~` captures everything beneath it.
`cloudflare-profile` prints the exact file in use.

---

## License

MIT — see [LICENSE](LICENSE).
