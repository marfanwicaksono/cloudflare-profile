# cloudflare-profile

Per-project Cloudflare accounts on one machine. Bind a directory to an account
with a `.cloudflare-profile` file; every `wrangler` or `cloudflared` launch from
inside it uses that account automatically.

```
$ cd ~/some-work-project
$ cloudflare-profile list
    personal  token …9f2c  …3b7a01e4
  * work      oauth        -          also holds a token, unused (auth=oauth)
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
            auth                             token | oauth, if it holds both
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

A profile may hold a token *and* a login at once — see
[Token or login, per profile](#token-or-login-per-profile) for which one it
then presents.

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
is exported only where it changes the answer, and only for the duration of one
command: when the login is the credential in use, when one is about to be
written by `login`, and when a profile has nothing usable and must be kept away
from the machine-wide config. **A profile running on a token never sets it.**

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

### Token or login, per profile

Any profile can authenticate either way, `default` included, and a profile is
free to hold both — a token for scripted deploys, a login for interactive work
on the same account. Wrangler alone would always pick the token, so `auth`
records which one the profile presents:

```bash
cloudflare-profile auth                 # what does this directory use?
cloudflare-profile auth oauth           # switch this directory's profile
cloudflare-profile auth default token   # switch a named one
cloudflare-profile auth default auto    # back to "token if there is one"
```

| `auth` | What the profile presents |
| --- | --- |
| `auto` *(default, no file)* | the token if it has one, otherwise the login |
| `token` | the API token in `env`; the login is kept but unused |
| `oauth` | the `wrangler login`; the token is kept but withheld |

It is one word in `<profile>/auth`, absent meaning `auto`. `token` and `login`
set it for you when the choice becomes ambiguous — storing a token in a profile
that has a login switches it to `token`, and logging in switches it to `oauth`
— because each is a plain statement of which credential you meant.

To try the other one without committing to it:

```bash
cloudflare-profile run --oauth -- wrangler whoami
cloudflare-profile run --token -- wrangler whoami
```

`verify` checks **every** credential a profile holds, not just the live one, so
you can tell whether the one you are about to switch to still works:

```
$ cloudflare-profile verify work
  work token (held, unused): Example Org  …3b7a01e4
  work oauth (in use):       Example Org  …3b7a01e4
```

A mode it cannot honour — `auth=oauth` on a profile with no login — is a
refusal to guess, not a fallback. The command still runs, but with **no**
credential at all and a warning on stderr, because the alternative is deploying
as an account you did not pick.

That care extends one step further. A profile with nothing usable also gets
`XDG_CONFIG_HOME` pointed at an empty directory, so wrangler cannot quietly
fall back to a machine-wide `~/.config/.wrangler` login that has nothing to do
with this project.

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

A `PATH` shim would not help: `npx` resolves the npm global package directly
rather than searching `PATH`, so it walks straight past one. Verified by putting
a fake `wrangler` first in `PATH` — `npx wrangler` ignored it.

`doctor` runs each path and reports which account it actually reaches, so you
can see the coverage rather than infer it:

```
$ cloudflare-profile doctor
profile: default (no .cloudflare-profile here or above)
using:   token

  ✓  shell integration              wrangler is a function
  ✓  ambient credentials            none in this shell
  ✓  legacy ~/.wrangler             absent — OAuth isolation intact
  ✓  credentials file               /home/you/.cloudflare-profiles/default/env is mode 600

  invocation paths                              account
  ✓  wrangler                       you@example.com
  ·  npx wrangler                   not authenticated — prefix with 'cloudflare-profile run --'
  ✓  cloudflare-profile run -- npx  you@example.com
  ✓  run -- sh -c (npm-script path) you@example.com
```

`·` on the bare `npx` row is the healthy result: an unwrapped invocation should
reach *nothing*, not some other account. If that row shows an account instead,
it is marked `!` — something is authenticating outside the profile system, and
`doctor` names it. `--offline` skips the four probes, which each cost a wrangler
startup and a network call.

---

## Usage

| Command | Effect |
| --- | --- |
| `cloudflare-profile` | Which profile does the current directory resolve to? |
| `cloudflare-profile list` | All profiles, how each authenticates, which account |
| `cloudflare-profile new <name>` | Create a profile and its `env` template |
| `cloudflare-profile token [name]` | Paste an API token into a profile (not echoed, not in history) |
| `cloudflare-profile login [name]` | `wrangler login` isolated to that profile |
| `cloudflare-profile auth [name] [mode]` | Show or set which credential a profile presents |
| `cloudflare-profile use <name>` | Bind the current directory to a profile |
| `cloudflare-profile run [--token\|--oauth] -- <cmd>` | Run any command under this directory's profile |
| `cloudflare-profile verify [name\|--all]` | Ask the Cloudflare API who every credential really is |
| `cloudflare-profile doctor` | Check every invocation path and report which account it reaches |
| `cloudflare-profile env` | Print the exports, for `eval` into the current shell |
| `wrangler` / `cloudflared` | Auto-selecting the profile for this directory |

### Add an account

```bash
cloudflare-profile new client-x
cloudflare-profile token client-x        # paste a token from the dashboard
# or
cloudflare-profile login client-x        # browser OAuth, isolated to this profile
# or both, and pick:
cloudflare-profile auth client-x oauth

cd ~/some-project
cloudflare-profile use client-x
```

On a headless machine, `login` passes flags straight through to wrangler:

```bash
cloudflare-profile login client-x --browser false        # print the URL
cloudflare-profile login client-x --callback-host 0.0.0.0  # reachable callback
```

Name and `[name]` are optional on `token`, `login`, `auth` and `verify` — they
default to whatever the current directory resolves to. `verify --all` sweeps
every profile instead, at one API round trip per credential.

`wrangler login` typed directly in a bound directory is routed to
`cloudflare-profile login` for the same profile. Left alone it would write the
new token wherever the current auth mode happens to point — which for a profile
with no usable credential is an empty directory nothing reads, so the login
would appear to succeed and then be ignored.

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
| Which credential a profile presents (`auth`) | **per profile** |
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

**A credential line that resolves to nothing is not a credential.** Only the
running process knows what `$(pass show …)` returned, so the decision is made
twice: from the text of the file to draw the table, and again from the real
environment before the command runs. If a token turns out empty — a locked
gpg-agent, a renamed entry, a hand-blanked line — the profile drops to *no
credentials* with a warning on stderr, rather than letting wrangler fall through
to a machine-wide `~/.config/.wrangler` login. Where a file sets the same
variable twice, the last assignment wins, exactly as sourcing it would.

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

Every command that relies on isolation warns when that directory is present,
and `doctor` reports it, because isolation that is silently inert is worse than
none at all.

**`profile X is set to oauth auth but holds no oauth credential`** — the `auth`
file asks for a credential the profile does not have. The command runs
unauthenticated rather than falling back to the other one, on purpose.

```bash
cloudflare-profile auth X          # what it is set to, and what it holds
cloudflare-profile login X         # give it the missing login
cloudflare-profile auth X auto     # or stop insisting
```

**`wrangler login` cannot open a browser** — expected on a headless box. Pass
the flags through: `--browser false` prints the URL to open elsewhere, and
`--callback-host 0.0.0.0` makes the temporary callback server reachable from
the machine where you open it. Port 8976 by default.

**A stray `.cloudflare-profile` above your project** — resolution walks up to
`/`, so a leftover file in `~` captures everything beneath it.
`cloudflare-profile` prints the exact file in use.

---

## Tests

```bash
./tests/auth-matrix.sh
```

Every combination of what a profile holds against what its `auth` is set to,
asserting that three things agree: the shell, the table, and the environment a
launched process actually receives. The first two are separate implementations
of the same rules — shell for speed at launch, python for the table — so they
are the pair that drifts. Runs in a temp directory, touches neither
`~/.cloudflare-profiles` nor `~/.bashrc`, and makes no network calls.

## License

MIT — see [LICENSE](LICENSE).
