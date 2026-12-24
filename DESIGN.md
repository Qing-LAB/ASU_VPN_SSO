# Design notes

Internals, for anyone reading or changing the code. The
[README](README.md) is the user-facing document; this one assumes you have it
open in another tab and are looking at the source.

One theme runs through the bug history, and it is worth naming before anything
else: **the failures here are things that report success while doing nothing.**
Matching a log line openconnect stopped printing. Chaining to a `vpnc-script`
path that does not exist on this distribution. Comparing whole `argv` elements
when `getopt` bundles short options. `pipx inject` skipping a pin because
*some* `setuptools` was already present, and exiting 0. In every case the exit
status said fine, the code was inert, and nothing noticed until it mattered.

The response is the same each time: **check the effect, not the exit status**,
and prefer asking the installed software over remembering what it does.

The short version of the design: **openconnect must always get to run
`vpnc-script` on the way out.** Almost every unusual decision here — relaying
output instead of sharing a pipe, the control pipe, `PR_SET_PDEATHSIG`, the
single-reaper rule, the generous signal graces — exists because the failure mode
is a machine with no working network until it reboots.

**Contents**

- [The contract](#the-contract)
- [Processes and privilege](#processes-and-privilege)
- [What happens on connect](#what-happens-on-connect)
- [The state machine](#the-state-machine)
- [Where state comes from](#where-state-comes-from)
- [Who owns the return path](#who-owns-the-return-path)
- [Concurrency](#concurrency)
- [Watching the tunnel](#watching-the-tunnel)
- [Two orderings that are load-bearing](#two-orderings-that-are-load-bearing)
- [Teardown](#teardown)
- [Exit codes](#exit-codes)
- [Invariants](#invariants)
- [How this is tested](#how-this-is-tested)
- [Changing things](#changing-things)

---

## The contract

[`asuvpn_contract.py`](asuvpn_contract.py) holds everything more than one
program has to know: the wire format the helper speaks to the tray, the verbs
the tray speaks back, the fields `asuvpn-notify` puts on the event socket, the
reasons `openconnect` reports, and the settings schema.

It exists because each of those had been restated wherever it was needed, and
most had drifted. Five message prefixes, each parsed by its own string test in
the tray — and one of them keyed on the *wording* "refusing", which four of the
seven refusals it then had did not use, so those reached the user as a bare
exit number. Two
unrelated config mechanisms, a line of text and the presence of a file. Nine
tunables split across two programs with no way for anyone to change them.

| Section | Defines |
| --- | --- |
| Messages | `MESSAGE_PREFIX`, `RELAY_PREFIX`, the five kinds, `encode_message` / `decode_message` / `encode_relay` |
| Control | the verbs the tray writes to the helper's stdin |
| Events | the variable names, the field order, `encode_event` / `decode_event` |
| openconnect | `REASON_STATES`, `INTERFACE_RE` |
| Settings | the schema, the parser, and the generator that writes the file |

### Loaded, not imported

`asuvpn-helper` and `asuvpn-notify` run isolated (`-I`) so that their own
directory is deliberately *not* on `sys.path` — that is what stops a `signal.py`
dropped beside them being executed as root. And `asuvpn-tray` is reached through
a symlink in `~/.local/bin`, so its `sys.path[0]` is that directory rather than
the one its siblings live in. An explicit path built from the resolved location
is the only form correct for all three.

Each program therefore carries a small loader (a dozen lines), and that
duplication is irreducible: code cannot be shared before the mechanism that
shares it has been loaded. It is the only thing in this project stated more
than once on purpose, and one line legitimately differs per program — the tray
resolves with `realpath` because of its symlink, the others use `abspath`; the
reference copy at the foot of `asuvpn_contract.py` says which is which. Every
loader (the selftest's generic sibling loader included) verifies the directory
and the file for write access by a second principal before executing anything
as root; unprivileged runs skip the check, because loading a file you own as
yourself crosses no boundary — and refusing there would break `--link` mode
from an ordinary umask-002 checkout.

### What is executed as root, and what checks it

Four things run or are loaded with privilege: `asuvpn-helper`, its directory,
`asuvpn-notify`, and `asuvpn_contract.py`. The contract joined that set when it
was introduced and was missed by both the helper's runtime list and the
self-test's — the loader checked it, so nothing broke, but a list that
enumerates "the programs I know about" stops covering a new file that runs with
the same privilege. Both lists name all four now.

Verified by tampering rather than by reading: making the contract
world-writable, making its directory world-writable, and replacing it with a
symlink to a writable file are each refused, the last because `os.stat` follows
the link and sees the target. A *shared group* is refused too, end to end: the
sandbox maps this user's `/etc/subgid` block, so `sec.sh` stages a file owned
by a second group and watches the real helper refuse — the loader path for the
contract, and exit 26 for the helper itself. Both assertions are
mutation-verified (neuter either layer and the scenario fails loudly).

### Settings belong to the user side

The helper runs as root, where `~` is root's home. It therefore never reads the
config file: the tray resolves the settings and passes what the helper needs as
explicit arguments (`--dpd`). A privileged process reading a file an
unprivileged account can write is a trust boundary crossed for no reason.

## Processes and privilege

Four programs, two privilege levels.

| Program | Runs as | Lifetime | Owns |
| --- | --- | --- | --- |
| `asuvpn-tray` | you | the desktop session | the UI, the state machine, the CLI, the single-instance socket |
| `asuvpn-helper` | **root**, via `pkexec` | one tunnel | `openconnect`'s lifetime, teardown, the event socket |
| `asuvpn-notify` | **root**, run by `openconnect` | one transition | reporting one event, then chaining to the real `vpnc-script` |
| `asuvpn-selftest` | you | one run | checking the install against the machine |
| `asuvpn_contract.py` | — | loaded by all four | the agreement between them; never executed as a program |

`openconnect-sso` and the Qt browser it opens run **as you**. The only thing
that crosses the privilege boundary is the session cookie, on stdin.

The channels connecting the pieces; everything else in this document rides on
one of them:

```mermaid
flowchart LR
    CLI["asuvpn<br/>(CLI verbs)"] <-->|"abstract socket asuvpn-tray-$UID<br/>SO_PEERCRED checked both ways"| TRAY["asuvpn-tray<br/>(you)"]
    TRAY -->|"stdin: cookie, then quit / reconnect;<br/>closing the pipe IS the disconnect"| HELPER["asuvpn-helper<br/>(root)"]
    HELPER -->|"stdout: [helper] KIND … / [vpn] …"| TRAY
    HELPER -->|"argv + cookie on stdin;<br/>SIGUSR2 nudge, SIGINT ladder, PDEATHSIG"| OC["openconnect<br/>(root)"]
    OC -->|"runs with reason= in env,<br/>at every transition"| NOTIFY["asuvpn-notify<br/>(root)"]
    NOTIFY -->|"one datagram: token, reason,<br/>dev, addr, dns → /run/asuvpn/…/events"| HELPER
    NOTIFY -->|"resolvectl: scope the link,<br/>its domains, then its servers"| RESOLVED["systemd-resolved<br/>(per-link DNS)"]
    NOTIFY -->|"exec — env intact except<br/>INTERNAL_IP4_DNS, dropped when<br/>DNS was handled above"| VPNC["real vpnc-script<br/>(routes)"]
```

The helper does not `exec` and step aside. It stays as `openconnect`'s parent
for the whole tunnel, because being the parent is what makes the control pipe
and `PR_SET_PDEATHSIG` work.

## What happens on connect

```mermaid
sequenceDiagram
    actor You
    participant Tray as asuvpn-tray, as you
    participant SSO as openconnect-sso, as you
    participant PK as pkexec
    participant Helper as asuvpn-helper, as root
    participant OC as openconnect, as root
    participant Notify as asuvpn-notify, as root

    You->>Tray: Connect
    Tray->>SSO: run with --authenticate=shell
    SSO-->>You: browser window for ASU SAML and Duo
    SSO-->>Tray: HOST, COOKIE, FINGERPRINT
    Tray->>PK: pkexec asuvpn-helper
    PK-->>You: polkit password dialog
    PK->>Helper: exec as root
    Tray->>Helper: cookie on stdin, pipe held open
    Helper->>OC: --cookie-on-stdin --script asuvpn-notify
    OC->>Notify: reason=connect, TUNDEV, INTERNAL_IP4_ADDRESS
    Notify->>Helper: datagram with token, reason, dev, addr, dns
    Notify->>Notify: exec the real vpnc-script for routes and DNS
    Helper-->>Tray: STATE connected dev=asuvpn0 addr=10.x.x.x
    Tray-->>You: Connected, 10.x.x.x
```

The cookie never appears on a command line, so `ps` cannot show it, and it is
never written to the log.

### Why openconnect-sso, and not openconnect's own external browser

openconnect can do SAML itself. `--external-browser=BROWSER` hands the login to
your ordinary browser, listens on `localhost:29786`, and collects the token when
the browser is redirected back — no embedded browser at all. Taking it would
delete most of what `bootstrap.sh` installs: PyQt6 and QtWebEngine, the Python
3.12 that `PyQt6-WebEngine<7` forces, the `uv`-managed environment and its
`setuptools<71` pin. Roughly a dozen apt packages and a ~hundred-megabyte
environment, for one flag.

**ASU's gateway refuses it.** Asked with only that capability on offer, it
answers:

```
<error id="108">Your AnyConnect version does not support the requested
authentication type.</error>
```

Asked with only `single-sign-on-v2`, it issues an `sso-v2-login` URL and the
sign-in proceeds. So the embedded browser is not a preference here, it is the
only method the gateway accepts, and openconnect-sso stays a dependency.

Two traps for whoever revisits this, both of which caught this project once:

The gateway echoes the client's own advertised capabilities back inside
`<opaque is-for="sg">`. Offering both methods and reading that block looks
exactly like the server endorsing external-browser — it is the server repeating
what it was told. The only honest test is to offer *one* method and see whether
it is accepted, which is what the numbers above are.

And the redirect is the likely reason it is off. The identity provider only ever
redirects to the gateway's own HTTPS endpoint (`sso-v2-login-final`, the SAML
ACS URL); it is the gateway that would then redirect to `http://localhost:29786`.
Cisco has to be configured to allow that plaintext local hop, and ASU's is not.

`asuvpn selftest` asks this question on every run — see *the gateway still
offers the sign-in method this applet uses*. If ASU ever switches, the
self-check says so before a user meets an unhelpful sign-in error.

### Why bootstrap asks whether the sign-in tool works, and why `uv` provides it

`openconnect-sso` lives in an environment of its own because it cannot run on
the system Python (it pins `lxml<5` and `PyQt6-WebEngine<7`, which have no
wheels for 3.13+). Two decisions about that environment came out of one failure.

After an upgrade to Ubuntu 26.04 the sign-in died at its first import, and
`bootstrap.sh` — whose whole job is to put an install right — reported that
every dependency was already present. Three things had gone, none of them by
anyone's choice: the upgrader removed `python3.12` (26.04 ships only 3.14) and
`pipx`, and disabled the deadsnakes PPA the first had come from. The environment
directory and the console script in `~/.local/bin` survived, and the check was
`[ -x ~/.local/bin/openconnect-sso ]`, which asked whether a file was there.
It was, and nothing behind it could run.

*Ask what matters, not what is cheap to ask.* The check is now whether the
tool's own interpreter imports `openconnect_sso` and `pkg_resources` — the same
question `asuvpn selftest` asks, so the two cannot disagree. A working install is
left alone whoever made it; a broken one is rebuilt.

*Own the interpreter.* The failure was a dependency on something the distribution
could take away. A system `python3.12` can be removed by an upgrade; one from a
PPA depends on the PPA publishing for the release (deadsnakes does not for
interim releases, and the upgrade disables third-party sources besides). So
`uv` fetches a Python of its own and builds the environment on that, all under
`$HOME` (`--managed-python` forbids it from adopting a system one). One tool, with
a known starting point, in place of a package manager, a PPA and a second
installer that each had to be right. It also removes the toolchain: `lxml`
installs from a wheel. The cost is that `uv` must be there. The user decides how: install it their own
way, or let `uv`'s official installer put it in `~/.local/bin`. An earlier draft
pinned a release URL and a SHA-256 in `bootstrap.sh` instead. That put the trust
in this repository, but it was a maintenance trap (constants that go stale), it
covered only two CPU/libc combinations, and it protected one link of a chain
whose other links — the Python build, `openconnect-sso` and its dependencies —
are not pinned either. So nothing is hardcoded now, and an existing `uv` is
never replaced.

Cleaning up after the old arrangement follows the same instinct. What a previous
version made is removed only once its replacement is verified — except an
environment already dead, which has nothing to protect and goes first — and what
was merely *used* (`pipx`, `python3.12`) is left, because it may be the system's.
`--yes` is deliberately not allowed to remove a third-party apt source: it means
"do not ask me about what you are adding", and a PPA that may be serving other
Pythons is not this script's to take away on a blanket yes.

### One principle, after three that disagreed

Everything `bootstrap.sh` installs goes into `$HOME`. What only the system can
provide is detected and reported, never installed without a yes, and a missing
piece never stops the parts that do not need it.

The last clause was false three different ways, and the three were ranked
exactly backwards by how much was wrong with the machine:

| the machine | what it got | should have got |
| --- | --- | --- |
| no package manager at all | report what is missing, carry on, **still build the sign-in tool** | this, and it was the only branch that said so out loud |
| `--no-deps` | app installed, **sign-in tool skipped** — so it could never connect | the sign-in tool, which only ever writes to `$HOME` |
| `apt` present but broken | **nothing at all**, exit 100 | the same as the first row |

The third row is the one that was reported: one retired NodeSource repository
on a machine whose Ubuntu archives were fine. `apt-get update` exits 100 when
any configured repository has no Release file, that ran under `set -e`, and
the EXIT trap turned the abort into "the dependency phase failed" — then
advised `--no-deps`, the one route guaranteed to produce an install that
cannot sign in. The advice was not merely unhelpful; it was the second row.

So the script is now three phases that run in order of what they *need*, not
of what matters, and none of them can end the run:

| phase | touches | needs | on failure |
| --- | --- | --- | --- |
| system packages | `/usr`, `sudo` | a package manager, network, a yes | names each gap and what it is for, carries on |
| sign-in tool | `$HOME` | `uv`, network | says so, carries on |
| the app | `~/.local` | nothing | the only real failure, and the only non-zero exit |

A partial `apt-get update` still refreshes every working repository, so the
lists the script then reads are current for the archives that matter — which
is why continuing is correct rather than merely kind. Whether a package can
actually be installed is a question `apt-get install` answers for itself, and
answers precisely: standing rule two, that a check is of the effect and not of
an exit status.

### `--no-sudo`, and why it is named for the verb

There are three places `bootstrap.sh` uses `sudo`: `apt-get update`,
`apt-get install`, and removing a stale deadsnakes apt source an earlier
version added. The flag that was meant to mean "leave my system alone"
governed the first two, because they are phase one; the third lives in phase
two, inside `retire_legacy`, and was reachable with the flag set. A promise
with an exception in it is not one, so it now covers all three, and the
property is exactly checkable: **a `--no-sudo` run invokes `sudo` zero times**,
which is what the test asserts, against the stub the harness already had.

The old name was `--no-deps`, and it was wrong in two independent ways.
"Dependencies" could mean the system packages, the sign-in tool or `uv`, and
it governs only the first — the sign-in tool is built either way now, because
it only ever writes to `$HOME`. And the behaviour the name described, *do not
reach for the system*, became the default, so the flag's remaining job is the
narrower *do not even ask*. It is still accepted, and says so once rather than
aliasing silently: a silent alias for a name that was wrong twice keeps the
confusion alive instead of ending it.

### What `--no-ui` drops, and what it must not

The tray applet is the only thing that needs the GTK bindings, AppIndicator
and the GNOME extension, so `--no-ui` stops *requiring* them rather than
installing them quietly — which is the honest answer on a server with no
desktop to put an icon in. It also skips the desktop launcher, so no menu
entry is written for a program that could not start.

It deliberately does **not** drop the Qt libraries, and the old package split
made that impossible to express: `APT_RUNTIME` held the GTK bindings and
`openconnect` together, so there was no way to ask for one without the other.
The lists are now `APT_CORE` (the tunnel), `APT_SIGNIN` (Qt) and `APT_UI`
(the tray), and only the last is optional. Signing in *is* a browser window:
`--browser-display-mode hidden` renders offscreen rather than skipping Qt, and
openconnect-sso says it works only with credentials already saved, so it is
not a headless path and those libraries are needed to connect at all.

### Mutations run against this

| break it like this | what should fail |
| --- | --- |
| restore the old one-line `apt_refresh` | a failing `apt-get update` is not fatal — **under `set -e`**, in its own process |
| drop the `WANT_UI` test in `missing_capabilities` | `--no-ui` stops requiring the GTK bindings |
| drop `APT_SIGNIN` from `apt_gaps` | `--no-ui` keeps the Qt sign-in libraries |
| set `SYSTEM_INSTALLED=1` on a failed `apt install` | a failure does not claim it installed anything |
| rewire `--no-sudo` to `WANT_UI` | each flag means one thing |
| drop the `ALLOW_SUDO` test in `retire_legacy` | `--no-sudo` leaves the apt source alone, and runs `sudo` zero times |
| stop marking `--no-deps` deprecated | the run says the old name has moved |
| stop naming `--no-ui` in the report | the report offers it when the tray is listed |

Two of those assertions were wrong when first written, and both were the same
mistake — a test that can only pass. `( set -e; … ) || true` runs the subshell
with errexit suppressed *inside* it, because the subshell is an operand of
`||`, so the inner `set -e` proves nothing; and the second call to
`apt_refresh` short-circuits on "already refreshed" unless `APT_UPDATED` is
put back to 0, so it never reaches the command that fails. The assertion now
runs in its own `bash -c`, with the positional parameters cleared — `.` with
arguments inherited makes bootstrap's own option parser die on the path it was
handed.

The harness had the same disease at a larger scale: cases that need local
function stubs run inside `( … )`, and `FAILED=1` set in a subshell is gone
when it ends, so the suite printed "all passed" over real failures. `check`
now also touches a file, and the summary looks for it.

## The state machine

Eight states, one table, one dispatcher. Everything that can happen — a user
verb, a script-contract event, a watchdog verdict, a helper exit — is a
**message**; `StateMachine.dispatch` looks the pair `(current state, message)`
up in the `TRANSITIONS` table at the top of `asuvpn-tray` and runs that row's
handler. Nothing else in the program assigns the state or the incident
bookkeeping. Watchers, workers and log readers only *inject* messages
(`dispatch` on the main loop, `post` from a thread) — the rule that replaced
the scattered hand-written conditionals whose disagreements produced the
worst bugs this project has had: a probe verdict stomping a user's
Disconnect, a timer racing an exit callback into a false FAILED, an
escalation skipping an untried free recovery.

A pair the table does not list is **dropped, and the drop is logged**
(`[tray] ignoring 'check' while disconnecting`) — silence was how late
verdicts once got to act. Every transition happens on the GLib main loop.

```mermaid
stateDiagram-v2
    [*] --> disconnected
    disconnected --> authenticating: connect, reconnect
    failed --> authenticating: connect, reconnect
    failed --> authenticating: rebuild — a dropped tunnel, autoreconnect on
    failed --> disconnected: disconnect (also how a pending rebuild is called off)
    authenticating --> connecting: sign-in ok, cookie to the helper
    authenticating --> failed: no saved password, keyring locked, sign-in failed
    authenticating --> failed: sign-in ran past signin-timeout
    authenticating --> disconnected: cancel, disconnect (no tunnel yet)
    connecting --> connected: tunnel-up (reason=connect)
    connected --> recovering: link-lost (reason=attempt-reconnect)
    recovering --> connected: tunnel-up (reason=reconnect)
    connected --> demoted: strikes(one source) ≥ health-strikes
    demoted --> demoted: tunnel-up — adopt only, incident kept
    demoted --> connected: the demoting source passes again
    connected --> disconnecting: disconnect, reconnect, quit
    recovering --> disconnecting: disconnect, cancel, quit, reconnect, connect
    demoted --> disconnecting: disconnect, reconnect, connect, quit, watchdog sign-in
    connecting --> disconnecting: cancel, disconnect
    disconnecting --> disconnected: helper exited
    disconnecting --> authenticating: helper exited, intent reconnect
    disconnecting --> failed: helper did not exit in time
    connecting --> failed: openconnect exited
    connected --> failed: tunnel dropped
    recovering --> failed: helper died mid-retry
    demoted --> failed: helper died while demoted
```

The any-state rows are not drawn, to keep the diagram readable: `quit`
works from every state (with a live tunnel it goes through `disconnecting`;
without one the applet just exits), the helper's exit is weighed wherever it
lands (a stale generation is only logged), the helper's informational
messages (device name, fatal or warning sentences) are remembered in any
state, and so is the tray's own failure-scan sentence (`problem` — built
from openconnect's output, not sent by the helper). A `cancel` — or a
`disconnect`, which reaches the same handler — during `authenticating`
normally ends in `disconnected`: the sign-in has no tunnel to tear down.
Rows that stay in place (a fresh address while `connected`, a repeat
link-lost while `recovering`, disconnect while already `disconnected`) are
not drawn either — the `demoted` self-loop is, because adopting without
promoting is the rule the diagram exists to show. And a connect that cannot
even start (no `openconnect-sso` to run) lands straight in `failed`,
skipping `authenticating`.

`RECOVERING` (openconnect re-establishing its own session) and `DEMOTED`
(established but not carrying traffic — the watchdog's verdict) used to hide
inside `connecting` behind a flag; the flag's scattered readers were where
the state bugs lived. Both display as "Connecting…" with their detail line,
exactly as before, so nothing a user sees changed. A `DEMOTED` tunnel is
still an established session: the menu offers Disconnect and Reconnect, and
the table maps `connect` there to a reconnect rather than a silent refusal.
(Making it a real state also surfaced a dead spot: the menu's own Reconnect
on a demoted tunnel used to be silently refused by the busy-state test — the
table row fixed what the flag had hidden.)

### The table as built

Every row, from `TRANSITIONS` at the top of `asuvpn-tray`. This is the
as-built table, not a proposal: it is generated from that dictionary rather
than transcribed, and regenerating it is part of adding a row (see *Changing
things*). `any` is the `ANY` wildcard — the row applies in every state.

| State | Message | Handler | What the row is for |
| --- | --- | --- | --- |
| `disconnected` | `connect` | `_tr_start_signin` | Rotate the log, open the browser sign-in. |
| `failed` | `connect` | `_tr_start_signin` | Same, and it clears a pending rebuild's promise. |
| `demoted` | `connect` | `_tr_connect_means_reconnect` | Connect on an established session means Reconnect — there is a tunnel to tear down first. |
| `disconnected` | `reconnect` | `_tr_start_signin` | Nothing to tear down; it is just a connect. |
| `failed` | `reconnect` | `_tr_start_signin` | Same, keeping the log that explains the failure. |
| `connected` | `reconnect` | `_tr_user_reconnect` | Tear the tunnel down, then sign in again — a Duo push and a password. A person asking hands the rebuild budget back, exactly as Connect does; the ladder calls the teardown row directly and keeps its count. |
| `demoted` | `reconnect` | `_tr_user_reconnect` | The expensive rung of the ladder when a person asks for it. |
| `recovering` | `reconnect` | `_tr_user_reconnect` | openconnect re-establishing is a reason the user might want a fresh session, not a reason to refuse one. The CLI has no menu to hide the verb, and dropping it left `--wait` polling a busy state. |
| `recovering` | `connect` | `_tr_connect_means_reconnect` | Same reading as on a demoted tunnel: there is a session to replace. |
| `authenticating` | `reconnect` | `_tr_user_reconnect` | Start over. The menu offers only Cancel here, but the CLI has no menu, and a dropped verb was answered `ok` while `--wait` polled a busy state to its timeout. |
| `authenticating` | `connect` | `_tr_start_signin` | Same, spelled the other way. |
| `connecting` | `reconnect` | `_tr_user_reconnect` | Same again, with a live helper: `_tr_start_signin` closes the tunnel before signing in. |
| `connecting` | `connect` | `_tr_start_signin` | Same. |
| `disconnected` | `disconnect` | `_tr_already_disconnected` | Idempotent: say so rather than guessing. |
| `failed` | `disconnect` | `_tr_teardown_disconnect` | Usually nothing to close, and it says so — but a teardown that timed out lands here still holding the helper, so this tries again rather than claiming success. Also how a pending rebuild is called off. |
| `authenticating` | `disconnect` | `_tr_cancel_attempt` | Kill the sign-in; nothing is established yet. |
| `connecting` | `disconnect` | `_tr_cancel_attempt` | Terminate pkexec, and tear down if a helper already lives. |
| `disconnecting` | `disconnect` | `_tr_stop_after_teardown` | The teardown is not interrupted; what follows it is. Mid-reconnect this is the only way to stop the sign-in that would otherwise come next — the verb used to be dropped while the IPC answered `ok`, and the reconnect carried on into a Duo push. |
| `connected` | `disconnect` | `_tr_teardown_disconnect` | The ordinary teardown, through the signal ladder. |
| `recovering` | `disconnect` | `_tr_teardown_disconnect` | Stop openconnect retrying and close the session. |
| `demoted` | `disconnect` | `_tr_teardown_disconnect` | A demoted tunnel still closes cleanly — the `discon.sh` scenario. |
| `authenticating` | `cancel` | `_tr_cancel_attempt` | Abandon an attempt in flight. |
| `connecting` | `cancel` | `_tr_cancel_attempt` | Same, plus teardown when a helper exists. |
| `recovering` | `cancel` | `_tr_cancel_attempt` | openconnect owns the retry; cancelling abandons the attempt. |
| `any` | `quit` | `_tr_quit_everything` | From any state: tear down, then exit. |
| `authenticating` | `auth-ok` | `_tr_start_tunnel` | Spawn the helper under pkexec and feed it the cookie on stdin. |
| `authenticating` | `auth-failed` | `_tr_signin_failed` | Keep the sentence; the badge says why. |
| `connecting` | `tunnel-up` | `_tr_tunnel_came_up` | Adopt device, address and resolver; announce **connected**. |
| `connecting` | `authorize-timeout` | `_tr_authorize_timed_out` | The polkit prompt went unanswered for `signin-timeout`: dismiss it and fail, keeping any rebuild's promise. |
| `recovering` | `tunnel-up` | `_tr_tunnel_came_up` | Adopt and announce **reconnected** — no sign-in was needed. |
| `connected` | `tunnel-up` | `_tr_refresh_address` | Only refresh the address if the tunnel was re-addressed. |
| `demoted` | `tunnel-up` | `_tr_adopt_only` | Adopt, but do **not** promote: openconnect asserting connected is what it asserted before the watchdog disagreed. |
| `connected` | `link-lost` | `_tr_link_lost` | openconnect is re-establishing; say so, it costs nothing. |
| `demoted` | `link-lost` | `_tr_hold_for_openconnect` | Stay demoted — promoting on a link event is what `adopt_only` prevents — but reset the strikes: the checks are failing because the link is down, and openconnect is already rebuilding it for free. |
| `recovering` | `link-lost` | `_tr_still_recovering` | Already announced; a line per retry would spam a long outage. |
| `connected` | `check` | `_tr_weigh_check` | Weigh a device, probe or DNS verdict; strike or clear. |
| `recovering` | `check` | `_tr_weigh_check` | Verdicts are set aside — openconnect owns its own recovery. |
| `demoted` | `check` | `_tr_weigh_check` | Only the demoting source can clear the demotion. |
| `any` | `device-named` | `_tr_remember_device` | Remember the tunnel device, re-validated on the way in. |
| `any` | `fatal` | `_tr_remember_fatal` | The helper refused before openconnect started; keep its sentence. |
| `any` | `problem` | `_tr_remember_problem` | A failure pattern matched in openconnect's output. |
| `any` | `warning` | `_tr_helper_warning` | Raise a desktop notification — most seriously, routing not restored. |
| `any` | `helper-exited` | `_tr_helper_exited` | The one place a tunnel's death is judged, and a rebuild armed. |
| `disconnecting` | `teardown-finished` | `_tr_teardown_finished` | Straight into the sign-in for a reconnect; no momentary DISCONNECTED. |
| `disconnecting` | `teardown-timeout` | `_tr_teardown_timed_out` | Refuse to start a second tunnel over a live one. |
| `failed` | `rebuild` | `_tr_rebuild_dropped` | Only for a tunnel that had carried traffic, capped at MAX_REBUILDS. |

A pair not in this table is dropped and the drop is logged. That is deliberate
and it is the reason the list is worth reading in full: the rows that are
*absent* carry as much meaning as the ones present. There is no
`(disconnecting, check)` row, so a watchdog verdict landing mid-teardown cannot
rewrite a requested disconnect — which it once did. There is no
`(connected, auth-ok)` row, so a sign-in that finished too late cannot start a
second tunnel over a live one.

The rebuild that produced this machine had a plan of record,
`STATE-MACHINE-PLAN.md`, which proposed the shape above and listed what must
not be lost. Every decision in it was made and every item in it became a row
here, an invariant below, or a check — so it was removed rather than left in
the tree proposing something that already exists. Git has it if the archaeology
is ever wanted; a proposal sitting beside the design is read as the design.

### What the menu offers, and why that list

The menu is a view of the table, not a second opinion about it. Every verb
shown in a state has a row for that `(state, message)` pair; a verb with no
row would be a button that logs `ignoring …` and does nothing.

| State | Verbs offered | Why those |
| --- | --- | --- |
| `disconnected`, `failed` | Connect | nothing to tear down |
| `failed`, rebuild owed | Connect, **Stop reconnecting** | something *is* pending, so there has to be a way to call it off that is not "change a setting". The row is `(failed, disconnect)`, which already did exactly this |
| `failed`, helper still alive | Connect, **Disconnect** | a teardown that timed out lands here holding a live root `openconnect`. The panel otherwise offered Connect and Quit, and Connect spent a Duo push to arrive at "a tunnel is already running" |
| `authenticating`, `connecting` | Cancel, and the CLI's Connect/Reconnect | the menu keeps Cancel as the only *button*, but the CLI has no menu and its verbs now have rows: dropping them answered `ok` and did nothing |
| `authenticating`, `connecting` | Cancel | an attempt is in flight and nothing is established yet |
| `recovering` | Cancel | openconnect owns the retry; stopping it is abandoning an attempt, not closing a session |
| `connected`, `demoted` | Disconnect, Reconnect | both are established sessions. Cancel is the wrong word for tearing one down, which is why `demoted` had to become a real state |
| `disconnecting` | none | teardown must not be interrupted, and there is nothing left to cancel |

That last row is why the separator above the verbs is a field rather than a
throwaway: with every verb hidden it sat straight against the next one, two
rules with nothing between them — a menu that looks like it lost its items
rather than one that has none to give. It is now shown and hidden with them.

Labels follow the state where the same row means two different things.
**Stop reconnecting** and **Disconnect** are one item and one handler: in
`failed` there is no tunnel to disconnect, and what the user is stopping is a
sign-in that has not happened yet.

The machine lives in `class StateMachine`, which `VpnTray` inherits. The
split is deliberate: the machine declares the exact surface it needs from
its host (the state fields, and stubs for `log`, `notify`, `_set_state`, the
workers), and `asuvpn selftest` subclasses it with recorded side effects and
drives the very table that ships — plus a check that every table row names a
real handler.

Both state sources — the script contract and the log-matching fallback — send
the *same* `tunnel-up` / `link-lost` messages, so one set of rows serves both
and the two can no longer drift apart (they had, once: one announced a
recovery as a fresh connection and neither said anything when the link
dropped).

The wording distinguishes what a transition costs. *VPN connection lost* and
*VPN reconnecting* are free — same session, no sign-in — while *VPN signing in
again* is the only one that will interrupt the user, so it is the only one
phrased as an action being taken on their behalf.

`failed` is a real state, not an error path: it keeps the last useful sentence
(`last_failure`) so the user is told *why*, and it shows the attention icon.

Two rules the table now makes structural rather than careful:

- **Nothing leaves `disconnecting` except its own teardown's outcome.** The
  rows that can fire there are `helper-exited`, `teardown-finished`,
  `teardown-timeout`, `quit`, and the any-state bookkeeping rows (device,
  fatal, problem, warning — none of which move the state); a late tunnel
  event or watchdog verdict finds no row and is dropped with a log line. (A
  late `reconnect` event once flipped the badge back to `connected`
  mid-teardown, and a probe strike once handed a user's Disconnect to the
  escalation ladder.)
- **`reconnect` stays busy the whole way through.** The teardown carries
  `intent = reconnect`, so the badge goes `disconnecting → authenticating`
  with no momentary gap for `asuvpn reconnect --wait` to mistake for
  completion.

## Where state comes from

Three sources, in strict order of authority.

| Source | Gives | Used |
| --- | --- | --- |
| **Script contract** (`asuvpn-notify` → helper → `[helper] STATE …`) | `reason`, device, assigned address | always, when the channel is up |
| **`/sys/class/net/<dev>/ifindex`** | proof the device is the one we created | teardown ownership only |
| **Log patterns** | a guess | fallback only. The *state* half is disabled the moment a real event arrives, and re-armed if the helper reports the event channel has died — its warning says the tray will fall back, and for a long time the tray did not. The *failure* half always runs: gating it behind the same latch once reported a post-connect failure as a bare "exited with status 1" |

`openconnect` runs `vpnc-script` at every transition with the state in the
environment. The mapping the helper applies:

| `reason` | Tray state | What you see |
| --- | --- | --- |
| `pre-init` | *(none)* | nothing — the tunnel is not configured yet |
| `connect` | `connected` | **Connected — 10.x.x.x** |
| `attempt-reconnect` | `recovering` | **Connecting… — link lost, retrying** |
| `reconnect` | `connected` | **Connected — 10.x.x.x** (address may have changed) |
| `disconnect` | *(deferred)* | left to the exit path, which knows whether you asked for it |

The wire itself carries only the contract's three words — `connected`,
`connecting`, `disconnected` (`STATE_*` in the contract). Which of the eight
machine states results depends on the state the word arrives in — that is
the transition table's job, and this table shows the healthy path: the same
`connected` word that promotes a `recovering` tunnel only *adopts* on a
`demoted` one.

### Why the contract and not the log

The log wording is not an interface. `openconnect` renamed its success line to
`Configured as …` in v8, and v9.12 contains no `Connected as` string at all — so
matching on that meant the applet could only reach `connected` when DTLS
happened to negotiate. On a network blocking UDP/443, the tunnel worked while
the tray sat in "Connecting…" forever.

The five `reason` values are inherited from vpnc, documented, and unchanged
across that rename. They are present in the installed binary — `connect` and
`reconnect` do not show up in `strings` output only because the linker
tail-merges them into `attempt-reconnect`:

```
attempt-reconnect  0x7420a
      reconnect    0x74212   = 0x7420a + 8
        connect    0x74214   = 0x74212 + 2
```

and the installed `/usr/share/vpnc-scripts/vpnc-script` enumerates exactly those
five in its own `case "$reason"` statement.

### Chaining, and why the script path is derived

Passing `--script` **replaces** openconnect's compiled-in default. That path
differs by distribution — `/usr/share/vpnc-scripts/vpnc-script` on Debian and
Ubuntu, `/etc/vpnc/vpnc-script` on Fedora and Arch, anything in a source build —
so it is read from `openconnect --version`, which reports it, rather than
assumed. Hardcoding it is the same mistake as hardcoding log text, with a worse
outcome: chain to a path that is not there and `sh` returns 127, `openconnect`
logs `Script … returned error 127` and carries on, and the tunnel comes up with
no routes and no DNS while the tray shows **Connected**.

If the resolved script is missing or not executable, the helper **does not
interpose at all** — no `--script` is passed, openconnect keeps its own default,
and state falls back to log matching. Losing state precision is a fair trade;
losing the routing table is not.

### Who owns DNS

Routing is the chained script's. DNS is not — and it is the one thing taken
away from it, because on this platform it gets it wrong in a way nothing
notices.

`vpnc-script` picks a resolver manager by grepping `/etc/nsswitch.conf` for
`resolve`. Ubuntu does not install `libnss-resolve`, so that word is absent
even though `systemd-resolved` is running and owns `/etc/resolv.conf` through
its stub. The grep fails, `RESOLVEDENABLED` stays `0`, the `resolvectl` branch
is skipped, the `/sbin/resolvconf` branch is skipped too (it is a symlink to
`resolvectl`, which that branch explicitly declines), and the chain lands on
`modify_resolvconf_generic` — which writes the tunnel's resolver into a file
`systemd-resolved` rewrites at the next link change. DNS works, then silently
stops, and every check in this project passes throughout. That is what the
resolver check below exists for, and this is what stops it happening.

```mermaid
flowchart TD
    START["reason=connect<br/>or reconnect"] --> ON{"helper set<br/>ASUVPN_DNS_DOMAINS?<br/>(dns = on)"}
    ON -->|no| STOCK["leave INTERNAL_IP4_DNS set:<br/>the real vpnc-script does<br/>whatever it always did"]
    ON -->|yes| RESOLVECTL{"resolvectl present<br/>and resolved answering?"}
    RESOLVECTL -->|no| STOCK
    RESOLVECTL -->|yes| SCOPE["default-route no<br/>domain &lt;dev&gt; &lt;domains&gt;<br/>dns &lt;dev&gt; &lt;servers&gt;"]
    SCOPE -->|any call fails| REVERT["revert the link"] --> STOCK
    SCOPE -->|all succeed| OWN["drop INTERNAL_IP4_DNS<br/>from the child's env"]
    OWN --> EXEC["exec the real vpnc-script:<br/>routes only, both its DNS<br/>branches now guarded off"]
    STOCK --> EXEC2["exec the real vpnc-script:<br/>routes and DNS, as before"]
```

The two exits are the whole design: DNS has exactly one owner on either path,
and the path that fails is the one this project did not write.

`asuvpn-notify` configures the link instead, in this order, which is the order
that is never briefly wrong:

| Call | Why here |
| --- | --- |
| `resolvectl default-route <dev> no` | scope before servers; a link with servers and no scope is a candidate for **every** lookup on the machine |
| `resolvectl domain <dev> <domains>` | a domain on a link both completes single-label names and routes matching queries to it — search and routing in one |
| `resolvectl dns <dev> <servers>` | last, when the link is already scoped |

Then `INTERNAL_IP4_DNS` is removed from the environment the real script
inherits. That is not a trick: `vpnc-script` guards **both** its DNS branches
on that one variable (`if [ -n "$INTERNAL_IP4_DNS" ]`, at the modify and the
restore alike), so removing it is how the script is told the job is done. The
guard being symmetric is what makes the handover safe in both directions.

Three rules keep it from being worse than what it replaces:

- **Fail back, never half.** No `resolvectl`, `systemd-resolved` not running, a
  call that fails — the variable stays and the stock script does what it always
  did. A failure after the first change reverts the link first, because servers
  without scope is the one state worse than doing nothing.
- **Never strip on the way out.** `disconnect` reverts the link but always
  leaves `INTERNAL_IP4_DNS` set. A previous connect may have fallen back and
  left a `/etc/resolv.conf` backup that only the stock restore can put back —
  and that restore is already a no-op when there is no backup, so letting it
  run always is the only choice correct in both cases.
- **The gateway decides which names are its own.** `CISCO_DEF_DOMAIN` and
  `CISCO_SPLIT_DNS` first. The `CISCO_` prefix is historical, inherited from
  vpnc long before openconnect spoke anything but Cisco: openconnect normalises
  **every** protocol it speaks — AnyConnect, Juniper/Pulse, GlobalProtect,
  Fortinet, Array — into these same two names rather than one set per gateway
  type, because `vpnc-script` is a fixed contract that predates all of them. So
  there is nothing protocol-specific to add, and the environment tier asserts
  the names are still in the installed library so a future rename cannot narrow
  split DNS silently. Only if the gateway names none does the local answer apply —
  the `dns-domains` setting, or the domain derived from the server address. The
  derivation is why nothing here is ASU-specific. If no domain can be found at
  all the link takes every lookup, which is what the replaced behaviour did, and
  the log says so.

The domains reach the script as one environment variable computed once by the
helper (`DNS_DOMAINS_VAR`), for the same reason the settings do: the helper runs
as root, the setting belongs to the user side, and the value cannot change
between transitions. Its **presence** is the switch — an empty value still means
"take DNS over", and says only that no fallback domain was configured. Absent
means the user set `dns = off`, or this is being run as a `vpnc-script` by hand;
either way the stock script keeps the job.

Every domain is matched against `DOMAIN_RE` before it becomes an argument, and
anything that fails is dropped rather than escaped. These are values a gateway
chose, about to reach a command line running as root.

### Framing

`openconnect`'s output and the helper's own messages share one pipe, so
everything from `openconnect` is prefixed `[vpn] ` and only `[helper] ` lines
are trusted. Without that, a VPN banner containing `[helper] WARNING:` could
raise a desktop notification with text the server chose, and
`[helper] STATE connected` could drive the badge.

Two smaller rules fall out of the same idea, both enforced where the line is
*built* rather than trusted from the sender:

- a device name that could not name a device is rejected, because it is about
  to become a path component under `/sys/class/net`;
- every field is collapsed to a single whitespace-free token, because a newline
  would end the line early and a **space** would silently add a second `addr=`
  — and parsing keeps the last one.

## Who owns the return path

The tunnel is not the only way off this machine, and the main routing table
cannot say so. It answers *where does this packet go?* from the destination
alone — and for a **reply**, the only correct answer depends on which interface
the request arrived on. A split tunnel makes those two answers differ, and
nothing reports it: the device is up, the routes are exactly what the gateway
asked for, DNS resolves, the watchdog is green, and every service this machine
offers to the outside stops answering.

It is the house failure mode. Three sightings, one defect:

| Request arrived on | Reply left by | Because |
| --- | --- | --- |
| the uplink, port-forwarded | the tunnel | the gateway pushed a prefix containing the peer |
| the uplink, port-forwarded | the tunnel | as above, a different pushed prefix |
| **the tunnel** | **the uplink** | a `/32` from DHCP is more specific than the pushed aggregate |

The third is the mirror image, and it is why the fix is stated as a symmetry
rather than as "keep replies off the tunnel". A patch that only pushed replies
toward the uplink would have fixed two of these and left the third, looking
correct while being half a fix — which is the same shape as every other bug in
this file.

### Why a source rule is safe

The first version of this section argued that a `from <address>` rule cannot
match locally-initiated traffic: the socket is unbound, so `saddr` is
unspecified when the rules are consulted. That is **wrong**, and it is worth
recording as wrong, because it is exactly the kind of claim this file exists to
stop being made. `ip route get` issues one lookup; `connect()` does not. With
the source unspecified the kernel resolves a route, takes the source it implies,
and **looks up again** with that source set — which is the whole reason the
standard multi-homing recipe works at all.

Measured in a namespace, packets counted at the device rather than inferred:

| | egress |
| --- | --- |
| no rules | `d0` |
| `from 192.0.2.1 table 100` (default via `d1`) | **`d1`** |
| rule removed again | `d0` |

So the rule reaches outbound traffic, and safety has to come from somewhere
else. It comes from **table fidelity**: each table reproduces the routes of the
interface its addresses live on, so the second lookup arrives at the answer the
main table would have given. The same topology, before and after:

| | before | after |
| --- | --- | --- |
| outbound to the internet | `up0` | `up0` |
| outbound to a pushed prefix | `tun0` | `tun0` |
| outbound to the LAN | `up0` | `up0` |
| **reply, bound to the uplink, to a peer inside a pushed prefix** | **`tun0`** | **`up0`** |

Three behaviours unchanged, one corrected. That is the claim, and it is a
measurement rather than a reading of the rules.

Two kernel properties make the fidelity requirement tractable, both measured
the same way:

- **A table that does not match falls through to main.** An empty table, or one
  missing a prefix, costs nothing — the lookup simply continues. Partial state
  degrades instead of breaking.
- **A default route shadows every more-specific route in main.** This is the
  one dangerous entry. A table holding only a default sends an on-link LAN peer
  to the gateway instead of straight out the wire.

So the rule is: a table carries a default route **only** together with the
device's more-specific routes. That is what "faithful" has to mean, and it is
the single thing an implementation can get wrong in a way that matters.

Which is why the install checks its own effect rather than its exit status.
Representative destinations are resolved before the rules go in and again
after; anything that moved where it was not supposed to move is a failed
install, and a failed install is rolled back in full. The rules are two:

```
from <uplink address>  lookup <table for that uplink>
from <tunnel address>  lookup <table for the tunnel>
```

Replies then leave by the interface their request arrived on, in both
directions, which is the property the main table could not express.

### Nothing is named, everything is probed

Interfaces are categorised by what they *do*, never by what they are called.
There is no list of name prefixes to keep current, and no assumption that an
uplink is ethernet or that there is one of it.

| Role | Established by | Deliberately not by |
| --- | --- | --- |
| the tunnel device | `TUNDEV`, which openconnect set | a name pattern, `POINTOPOINT`, `link_type` |
| the tunnel's addresses | `INTERNAL_IP4_ADDRESS` / `INTERNAL_IP6_ADDRESS`, confirmed against the device | reading the device alone |
| an **uplink** | it carries a default route in the pre-tunnel main table | `eno*` / `wl*`, or "not the tunnel" |
| an uplink's addresses | `scope: global`, less `tentative` and `deprecated` | assuming one address per interface |
| alive | the `LOWER_UP` flag | `operstate` |

"Carries a default route" is the criterion because it is the same property that
makes an interface able to answer an arbitrary remote peer. It generalises to a
machine with ethernet and wifi without a special case, and to a machine with
neither by producing no rules at all.

`operstate` is called out because it is the trap. A tun device reports
`UNKNOWN`, not `UP`, for its whole life — so the obvious liveness test excludes
the one device the tunnel half of this depends on, while reading perfectly
sensibly. `LOWER_UP` is the flag that means what `operstate` looks like it
means; it admits the tunnel, admits a live uplink, and rejects a bridge with no
carrier.

Discovery runs through `ip -j`, so the structure is parsed rather than
scraped — which is not the same as being safe from it. `ip route show dev X`
**omits the `dev` field from every route it prints**, because the query implies
it. The first working version read those routes back, failed to render a single
one, installed a rule for the tunnel and none for the uplink, and logged that
it had succeeded. It is put back explicitly now, and the copy is all-or-nothing
so that a group which cannot be read back is a failure rather than a silent
skip.

### Nothing about the topology is a constant

The only fixed numbers are the band to start looking in (`REPLY_TABLE_BASE`,
`REPLY_RULE_BASE`), how far up to look (`REPLY_BAND_SPAN`), the address cap, and
the readiness timeout. Every one of those is a bound or a starting point, never
an answer: the ids actually used are whichever in that band are found free, and
an occupied band is refused rather than reused.

Everything describing the machine is read off the machine:

| | Derived from |
| --- | --- |
| which interfaces are uplinks | having a default route in the pre-tunnel main table |
| what goes in an uplink's table | every route `ip` reports for that device |
| which addresses get a rule | the device's own global, non-tentative addresses |
| the tunnel device and its addresses | `TUNDEV` and the device itself |
| whether an interface is alive | its `LOWER_UP` flag |
| **the tunnel's catch-all route** | **the shape of the tunnel's own routes** |
| **whether the tunnel's table catches everything at all** | **whether any other interface had a default route for that family** |
| **the default route's probe** | **whichever candidate currently resolves through that device and is not covered by one of its own prefixes** |

These were assumptions first, and are worth naming as the kind of thing that
hides. The tunnel table wants one route matching everything -- copying the
gateway's pushed prefixes would catch only the peers already going the right
way -- and `default dev <tundev>` is correct for a point-to-point device whose
routes carry no gateway, which every tun device this has met does. That is a
property of those tunnels, not a law, so the device is asked and whatever shape
its own routes have is the shape the catch-all takes.

**But a catch-all is only safe while the rule above it can match nothing but a
reply**, and that is not always true. The rule names the tunnel's address, so
it catches a packet only when the kernel chose that address as the source --
which it does for a reply, and *also* for ordinary outbound traffic whenever
the tunnel holds the only address of that family the machine has. On a home
network with no IPv6 of its own, the tunnel's IPv6 address is the only one
there is: every outbound IPv6 connection then matched the rule and was handed
to a tunnel carrying only the gateway's prefixes, which dropped it in silence.

Silence is the expensive part. An error would have sent the client straight to
the other family; a black hole costs it the full connect timeout instead, and a
client holding an address of a family tries that family *first*. So the machine
did not break, it went slow -- 0.2s of stall per new host in a browser, tens of
seconds in anything without fallback logic, and only for dual-stack
destinations, which reads as "some sites are slow" rather than as a routing
fault. IPv4 escaped it for one reason: there was a second address to source
from, so the rule saw only replies.

The condition is therefore per family, and detected rather than assumed -- the
snapshot already answers it, since an interface is in there only because the
main table had a default route through it for that family. Where another way
out existed, the table gets the catch-all as before. Where the tunnel is the
only way out, the table gets **the tunnel's own routes, read off the device**:
replies to the peers the tunnel really reaches still return through it, and
anything else finds no route in that table, falls through to main, and fails at
once -- which is exactly what lets a client give up on that family and use the
one that works. A family whose device has no routes to mirror contributes no
group at all, because an empty table aborts the whole install and would take
the working uplink halves down with it.

The probe was a fixed documentation address, which is a probe of the default
route only while nothing more specific covers it. On a machine that routes that
space somewhere -- a lab, a blackhole -- it would have tested a different route
and reported the default's behaviour unchanged without ever having asked about
it. Candidates are now tried until one resolves through the right device, and
ones falling inside the device's own prefixes are skipped, because those
resolve on-link rather than through the default.

### Two things that cannot be known in advance

**Which of the uplink's routes are its own.** Not a single moment's answer,
and the first version assumed it was. The stock script does not only add tunnel
routes: a gateway pushing split-*excludes* -- "these destinations must not be
tunnelled" -- has them installed on the **uplink**, through its gateway, after
this program has taken its snapshot. Copying the snapshot alone misses every one
of them. Measured on ASU: three pre-tunnel routes on the uplink became fifteen
once the excludes landed.

It happened to be harmless there, which is the part worth distrusting. Every
exclude pointed at the same gateway the copied default already pointed at, so
replies reached the same next hop either way and nothing looked wrong. One
exclude with a different next hop would have been shadowed by that default,
silently, with no symptom until somebody noticed a destination answering from
the wrong place.

So the uplink's table is built from its routes **as they are at install time**,
with the snapshotted default added back only when the live view has lost one --
which is the full-tunnel case below, and the reason the snapshot is still taken.

**The uplink's default route, in a full tunnel.** The stock script *replaces* it
and keeps its own backup. So the helper captures it before it launches
`openconnect` — not for convenience, but because that is the only moment the
pre-tunnel value exists. In a split tunnel it survives in the main table and
could be read at any time; the snapshot is taken the same way in both cases
rather than having two paths and one of them rarely exercised.

**How many tables are needed.** The uplink count is discovered, so table ids and
rule priorities are allocated from a band, each verified empty before use. An id
already in use is refused with a line in the log, never reused — this is the one
place a wrong guess would quietly steal another tool's routing.

### A rule that names an address outlives the address

A rule is written `from <address>`. That is one literal address, and when DHCP
renews this machine onto another one the rule matches nothing. It does not
fail; it stops applying. The machine goes back to answering inbound connections
down the wrong interface, with nothing anywhere saying so — which is the exact
failure this feature exists to remove, reintroduced by the feature's own fix
going stale. A caveat in a document would not have been an answer to that.

So the helper re-reads the manifest every `REPLY_WATCH_INTERVAL` seconds and
compares the addresses it records against the addresses the machine holds. One
`ip -j addr show` per interval, and a rebuild only when one has actually gone.
The window where reply routing is silently off is then bounded by that interval
rather than by the life of the tunnel.

The watch stops on `closing`, the same event that says the socket close at
teardown is deliberate — two flags meaning "this session is ending" would be
two chances to disagree. It is set *before* the rules are removed, not after: a
watcher waking in between would reinstall what teardown is trying to take off,
and leave it behind for good.

### Teardown is the hard half

`vpnc-script` is **not** guaranteed to run on the way out. The ladder's last
rung is `SIGKILL`, and the table in [Teardown](#teardown) says plainly that no
script runs there. Anything undone from the `disconnect` transition is therefore
undone only most of the time, which for a routing rule is not a guarantee at
all.

So the helper owns both ends. It installs after the tunnel is up and removes
where it already deletes a leftover device and re-checks the default route —
the path that has three independent guards behind it, not the one that has a
hole.

What is removed is read from a manifest written into the session directory
under `/run/asuvpn`, beside [the DNS marker](#who-owns-dns) and for the same
reason: what was actually created is a **fact**, and re-deriving it at teardown
would be an inference drawn from a machine whose addresses may have changed
since. Only what this session recorded is ever removed, and each entry is
confirmed to still look like what was recorded before it goes. It is the role
that ifindex ownership plays for the device, applied to a rule.

Four deaths, four answers:

| What dies | What removes the rules |
| --- | --- |
| a clean disconnect | the helper, on its normal teardown path |
| `openconnect`, by any rung of the ladder including `SIGKILL` | the helper, after reaping it |
| the tray | the control pipe closes, the helper tears down, as above |
| **the helper itself** (`kill -9`, OOM) | nothing, in that moment; the next helper sweeps the manifest it finds |

The fourth is the residual, and it is survivable by construction rather than by
promise. The tunnel's table empties itself, because the kernel drops routes with
their device, so that rule falls through to main. The uplink's table still holds
what the uplink's routes were, which is what they still are. Neither survives a
reboot. A stale rule is therefore inert or correct, never wrong — and the sweep
is tidiness, not repair.

### Failing open, in every direction

| Situation | What happens |
| --- | --- |
| DHCP moves an address | noticed within 20s and the rules rebuilt; until then it falls through to main |
| an uplink disappears | its table is stale but still describes that uplink |
| the tunnel dies uncleanly | the kernel drops the routes with the device; the table is empty |
| no default route at all when the tunnel starts | no uplink is found and no rule is made |
| a table id is already in use | nothing is installed, and the log says which |
| the post-install check sees a destination move | the whole install is rolled back, tunnel untouched |
| the whole feature throws | it is caught, logged, and routing is left exactly as the stock script made it |

The last row is the invariant that outranks this entire section. This is an
addition to a machine's routing, and an addition that cannot be made is an
addition that is not made.

### What this deliberately does not do

**Connection marking.** `CONNMARK` plus an `fwmark` rule is the more correct
mechanism: replies would follow the interface the connection arrived on
regardless of addressing, surviving address changes and NAT that this does not.
It is rejected because it requires writing into the machine's packet filter —
`nftables`, possibly with `ufw` owning the ruleset and flushing it from under us
on reload. Taking a stake in the firewall is a large, stateful, poorly
revertible surface, and the failure mode this project is built around is a
machine with no working network until it reboots. A routing rule can be deleted;
a half-applied filter cannot always be. The margin is real and it is not worth
that.

**Excluding prefixes from the tunnel.** The address that needs the exception is
the *remote peer's*, which is not known in advance and changes between
connections. It cannot be configured around, and asking the user to try requires
them to have diagnosed this first.

**Changing what the stock script does.** Nothing here touches the main table.
The stock script's routing is still "configured exactly as it would have been";
this adds a policy layer above it that the stock script neither reads nor
writes. The installed `vpnc-script` uses no policy routing and no alternate
table — checked, not assumed — so the two cannot collide.

## Concurrency

### asuvpn-tray

The GLib main loop owns all state and all GTK. Everything else posts to it.

| Thread | Job | Notes |
| --- | --- | --- |
| main loop | state, UI, every transition | worker threads reach it only via `GLib.idle_add` |
| `_auth_thread` | runs `openconnect-sso`, parses HOST/COOKIE/FINGERPRINT | holds its `Popen` in a local, never re-reads `self.auth_proc` |
| `_pump` | drains sign-in stderr into the log | |
| `_tunnel_thread` | reads the helper's output, then reaps it | the **only** caller of `helper.wait()` |
| teardown workers | `_disconnect_thread`, `_reconnect_thread`, `_cancel_tunnel_thread`, `_quit_thread` | wait on an `Event`, never on `wait()` |
| probe worker | one TCP connect through the tunnel | spawned per probe; replies via `idle_add`, and `probe_in_flight` keeps them from stacking |
| IPC loop | accepts CLI connections, checks `SO_PEERCRED` | runs actions on the main loop and waits for them |

| Lock / primitive | Protects |
| --- | --- |
| `_log_lock` | the in-memory log tail and the log file |
| `_stdin_lock` | the helper's stdin, and the `(helper_proc, helper_exited)` pair — published together so a teardown cannot pair one generation's pipe with another's event |
| `_auth_lock` | the sign-in `Popen` handle, read exactly once |
| `helper_exited` (Event) | how teardown waits, instead of a second `wait()` |
| `_status` (tuple) | state and detail published as one object, so the IPC thread cannot read a new state beside an old detail |

`asuvpn-tray` is one file; its section markers are a working map:

| Marker in the file | Owns |
| --- | --- |
| `menu` | menu construction and the visibility rules per state |
| `log` | the scrubber, the in-memory tail, the file writer, rotation, the log window |
| `actions` | connect / disconnect / reconnect / cancel / quit |
| `phase 1: auth` | `openconnect-sso`, the keyring probe, the blank TOTP answer |
| `phase 2: tunnel` | the pkexec spawn, the reader thread, state events |
| `watchdog` | adoption, health checks, the probe, the demotion ladder |
| `teardown` | closing the control pipe, waiting, failure reporting |
| `autostart` | the login `.desktop` entry |
| `single instance IPC` | the abstract socket, peer checks, verb dispatch |
| `command line` | argparse, the verbs, the exit codes |

**Generation counters.** `helper_generation` and `auth_generation` are bumped on
every new tunnel and every new sign-in. A helper that is still dying must not be
able to report its exit over the top of its replacement — that would drop the
tray's only handle on a live root `openconnect`. Likewise a sign-in still in
flight must not start a tunnel on top of a newer one; `cancelled` alone is not
enough, because a new connect clears it.

### asuvpn-helper

| Thread | Job |
| --- | --- |
| main | parks in `Tunnel.reap()` — the **only** caller of `Popen.wait()` |
| `serve_events` | reads the datagram socket, emits `[helper] STATE …` |
| `watch_for_interface` | polls `/sys` for our device's ifindex, as a second source |
| `relay_output` | forwards `openconnect`'s output, prefixed |
| `watch_control_channel` | reads stdin; `quit` or EOF starts teardown |
| signal handler | spawns a `shutdown` worker — it runs on the main thread, which is parked |

### The one-reaper rule

CPython keeps a per-process `_waitpid_lock`. A **timed** wait acquires it
non-blockingly, so if another thread is already parked in a blocking
`Popen.wait()`, every timed wait times out no matter how fast the child exits.

This was not academic. A clean teardown looked like a hang and escalated all the
way to `SIGKILL` — which is precisely the thing that stops `vpnc-script` from
restoring the routing table. Hence: exactly one thread calls `wait()` per child,
and everyone else waits on an `Event`.

`preexec_fn` is used once, in the helper, and is safe only because the helper
has started no threads at that point. `parent_pid` is captured **before** the
`Popen`, because `preexec_fn` runs in the child and `os.getpid()` there returns
the child's own pid — which made the guard fire every time and killed
`openconnect` before it started.

## Watching the tunnel

### Why anything is needed

`openconnect` re-establishes the tunnel on its own when dead peer detection
fails, reusing the session cookie. That path is free — no sign-in, no Duo, no
polkit — and the applet should stay out of its way.

Two things defeat it, and both produce the same symptom: everything reports
connected and nothing flows.

**The server turns DPD off.** ASU negotiates `CSTP connected. DPD 0, Keepalive
0`. With no probes and no keepalives there is no mechanism to notice the far end
stopped answering, so `openconnect` waits forever. The helper therefore passes
`--force-dpd 30`, documented as using DPD "even if the server hasn't requested
it". Getting the interval wrong is cheap — a DPD failure re-establishes with the
same cookie — so this errs toward checking.

**The break is local.** A resume from suspend, a network change, or another
daemon rewriting the routing table can leave the socket healthy while the routes
that make the tunnel useful are gone. DPD passes, because the far end really is
answering. Nothing below the applet can see this.

### What is checked, and what is deliberately not

Every check runs on the GLib main loop every `health-interval` seconds (a
setting, like every tunable in this section) and is a couple of reads from
`/sys` and `/proc` — no packets, no subprocess. The probe and the resolver
check below are the exceptions: each runs on a worker thread, and the resolver
check spawns `resolvectl`. Two consecutive bad checks are
required (`health-strikes`), because routes are briefly absent while
`openconnect` reinstalls them during a legitimate reconnect.

Three of the four checks that suggest themselves first are **wrong**, and each
was tried against a live ASU tunnel before being discarded:

| Rejected check | Value on a healthy ASU tunnel |
| --- | --- |
| `operstate == "up"` | `unknown` — tun devices never report `up` |
| `IFF_RUNNING` (`0x40`) | clear; flags are `0x1091` |
| a default route via the device | absent — split tunnel, 53 IPv4 + 6 IPv6 routes and the default stays on WiFi |
| counters advancing | flat; an idle tunnel moves nothing |

What survives is true of every working tunnel and false of a broken one:

| Verdict | Meaning |
| --- | --- |
| `the tunnel device is gone` | `/sys/class/net/<dev>` no longer exists |
| `the tunnel device was replaced by a different one` | the name is back but the `ifindex` is not the one this session created |
| `the tunnel device is down` | `IFF_UP` clear |
| `no routes point at the tunnel any more` | zero routes in every family that could be read, and at least one could. Not `v4 == 0 and v6 == 0`, which looks like the same test: a kernel built without IPv6 has no `/proc/net/ipv6_route`, so that count is *unreadable* rather than zero and the comparison stayed false through an empty table. Unreadable is still never evidence of a fault. The case DPD cannot see |
| `the tunnel's IPv4 routes are gone` / `…IPv6…` | a family the tunnel was observed to have, wholly gone — `ip route flush dev X` removes only IPv4, and a summed count sat green through exactly that break on a live tunnel (2026-08-23) |

Every failing check and every recovery carries its facts into the log — a
quietly healthy check logs nothing, because a line every twenty seconds
forever would bury the log — so the next silent break arrives with evidence
attached rather than as a mystery.

Five words this section leans on: a **source** is one of the three independent
judges — `device` (kernel facts), `probe` (a packet), and `dns` (whether the
resolver the tunnel pushed is still in force); a **strike** is one
failing check from one source; a **demotion** takes the badge out of Connected
after `health-strikes` consecutive strikes from a single source; an
**incident** is one demotion, lasting until the *demoting* source passes
again; the **nudge** is the free `SIGUSR2` re-establish, spent once per
incident.

### The probe, for the blind spot they share

All of the above can pass while the tunnel carries nothing. So every
`probe-every` cycles the applet opens a TCP connection through the tunnel and
closes it, on a worker thread — `probe-timeout` seconds on the GLib main loop
would freeze the UI.

The target is derived by default, never hardcoded: `INTERNAL_IP4_DNS`,
forwarded from `asuvpn-notify` through the same script contract as everything
else. Whatever this tunnel says to resolve against ought to answer through
it. The `probe-target` setting overrides the derivation for the rare network
where the pushed resolver is not the right thing to ask.

**A refusal counts as alive.** Measured against a live ASU tunnel, one pushed
resolver completed the handshake in 29ms and the other answered with a RST in
20ms; both prove a packet crossed in each direction. Only a timeout means the
tunnel is black-holed, and `ENETUNREACH`-style errors return *inconclusive*
because the device checks already diagnose that better.

| Outcome | Verdict |
| --- | --- |
| connected | alive |
| `ConnectionRefusedError` | alive — a RST is a reply |
| timeout | **not carrying traffic** |
| other `OSError` | inconclusive; the device checks own it |

The sources keep separate strike counters, and a demotion is only undone by the
source that caused it. Sharing one counter would let the device check — which
still passes perfectly during a black hole, and during a DNS failure too —
promote the badge back every twenty seconds and flap it indefinitely.

That rule holds against openconnect's own word too. The `reconnect` event a
nudge produces adopts the tunnel — address, device, ifindex — but does **not**
promote the badge or reset the incident: openconnect asserting "connected" is
exactly what it asserted before the demoting source found otherwise, and the
source's own next pass (at most one probe cycle away) is what promotes.
Taking the event's word flapped the badge every two minutes against a live
tunnel whose routes were gone, refired the once-per-incident notification each
cycle, and kept the sign-in branch permanently out of reach.

### The resolver check, for the failure that passes everything

The device checks and the probe share one more blind spot, and it is not a
blind spot they share with each other: **DNS can be wrong while the tunnel is
perfect**. The device is up, the routes are installed, the probe's packet
crosses and comes back — and internal names resolve to whatever public DNS
says, because the resolver the VPN pushed is no longer on the tunnel's link.

This is not hypothetical; it is the failure that produced this section. A live
session ran for hours with `resolvectl dns asuvpn0` empty, every check passing,
an internal hostname resolving to a public address that answered nothing, and
reconnecting the VPN as the only known remedy. See [Who owns DNS](#who-owns-dns) for the cause.

So a third source asks `systemd-resolved`, on every health check, whether the
resolver this tunnel pushed is still configured on this tunnel's link. It runs
on a worker thread for the same reason the probe does — it is a subprocess and
a bus round trip, and a wedged `resolved` would otherwise freeze the applet.

| Outcome | Verdict |
| --- | --- |
| the pushed resolver is on the link | healthy |
| not on the link, but named in `/etc/resolv.conf` | healthy — the fallback is in force |
| in neither place | **DNS not configured** |
| `resolvectl` missing, `resolved` silent, device gone | inconclusive; not a verdict |
| the VPN pushed no resolver | nothing to check |

The question is "is this resolver in force", not "is it on the link". Which
mechanism installed it is `asuvpn-notify`'s business and it has two: when the
handover falls back, the stock script writes `/etc/resolv.conf` and the link
stays empty. Asserting only the preferred mechanism would demote a working
tunnel every twenty seconds and walk the ladder to an unattended sign-in — a
Duo push every five minutes for a tunnel with nothing wrong with it.

It **reads only**. Configuring a link needs root, and `asuvpn-notify` already
does it at the only moment it can be done correctly — which is also why the
ordinary ladder repairs this: the free re-establish runs the script again with
`reason=reconnect`, and the link is reconfigured. The expensive rung is never
reached for this failure in practice.

Only the resolver is asserted, not the domains beside it. It is the whole of
what makes the link resolve anything, it is the one value that reached the tray
from the tunnel itself, and a check that tests less is a check that cannot be
wrong about what it tests.

Both ends have to be comparing the same thing, and two ways they might not were
found by re-reading this after it was written. The helper took the probe target
straight off `INTERNAL_IP4_DNS.split()[0]` while `asuvpn-notify` installed
whatever `split_resolvers` accepted — so a gateway whose list led with something
that is not an address had the tray hunting the link for it forever. And
`split_resolvers` returned addresses as the gateway spelled them, while
`resolvectl` echoes back systemd's spelling, so an IPv6 resolver pushed as
`2001:0db8::1` and reported as `2001:db8::1` would read as missing. Each would
have demoted a healthy tunnel every twenty seconds and walked the ladder to an
unattended sign-in. Both are fixed at the source rather than at the comparison:
one function, canonical output, used by both ends. `parse_link_dns` takes
`addr#servername` — a DNS-over-TLS server — by its address for the same reason,
and is a separate function so the parsing can be tested without a resolvectl to
run.

Because it is cheap and local it runs on **every** check rather than every
`probe-every` cycle; there is nothing to ration when no packet leaves the
machine.

Demotion wording follows the source. `DEMOTED` means "established but not
usable", and the three sources are unusable in different ways — a tunnel whose
DNS was taken off the link is carrying traffic perfectly, so saying it is not
would be a lie. `DEMOTION_TEXT` keeps one phrase per source, and
`asuvpn selftest` holds the two maps to the same key set so a fourth source
cannot be added without one.

### Escalating, cheapest first

The two recoveries differ by a Duo push and a typed password, so they are not
interchangeable:

| Step | Cost | Rate limit |
| --- | --- | --- |
| `SIGUSR2` to `openconnect` via the control pipe | none — same session | once per incident; `nudge-min-gap`, default 120s, between incidents |
| stay demoted, say the free option is spent | none | once per incident |
| full sign-in (`reconnect`) | Duo approval **and** polkit password | `autoreconnect-min-gap`, default 300s; `MAX_REBUILDS`, three; `signin-timeout` on each half of it; on by default, and one untick from off |

```mermaid
stateDiagram-v2
    direction LR
    Healthy --> Demoted: strikes(one source) ≥ health-strikes
    Demoted --> Demoted: reconnect event — adopt dev and addr, keep the incident
    Demoted --> Nudged: one SIGUSR2, if the last nudge is ≥ nudge-min-gap ago
    Demoted --> Healthy: the demoting source passes
    Nudged --> Healthy: the demoting source passes
    Nudged --> SignIn: still demoted, autoreconnect on (the default), gap elapsed
    SignIn --> Healthy: fresh session up (a new tunnel starts with a clean slate)
```

The count on that last row was missing for a long time, and its absence was
the sharper of the two holes: the *cheaper* break — a tunnel gone outright —
was capped at three attempts, while the one that costs the same sign-in and
lasts longer had only spacing to bound it. A tunnel that comes up, passes as
usable, goes bad and does it again bought a Duo push and a polkit dialog every
five minutes, all day, with nobody at the keyboard to see them.

The cap alone would have been wrong, though, because the refund below is
judged at a tunnel's death and nothing here dies the ordinary way — the
teardown carries intent `reconnect`, which returns from the exit row before
the refund is reached. Three unrelated incidents would then have barred
unattended recovery for the rest of the session. So the ladder asks the same
question in the evidence it has: a tunnel that stayed **connected** longer
than `autoreconnect-min-gap` before going bad is a recovery that worked and
later met something new, not a flap, and it earns the budget back.

One budget, shared with the rebuild below rather than one each: both spend the
same Duo push, and a tunnel breaking in both shapes at once is not a reason to
be asked twice as often. The free nudge is never rationed by it — it costs
nothing, so a spent budget must not disable it.

These are positions within one incident, not machine states: `Demoted` and
`Nudged` are both the machine's `DEMOTED` (the nudge is bookkeeping inside
it), and `SignIn` runs `disconnecting → authenticating → connecting` like
any other reconnect — the fresh tunnel's `tunnel-up` promotes it, because a
new tunnel begins with no incident to clear.

### When the tunnel is gone, not merely useless

The ladder above escalates a tunnel that is **up** and useless. A tunnel that
is **gone** cannot enter it at all — there is no helper to nudge, no device to
watch, no check to strike — so for a long time `autoreconnect` did nothing
whatever for the most ordinary break there is. `openconnect` gives up after
its own `--reconnect-timeout` (300s by default), which any suspend or WiFi
outage longer than that produces; the applet landed on `failed` and stayed
there until somebody came back and clicked Connect, with the setting that
promises otherwise switched on.

The `(failed, rebuild)` row closes that. It is driven by the health tick,
because `failed` has no events of its own and there is no other timer, and
three separate bounds are what make retrying safe rather than rude:

| Bound | What it answers |
| --- | --- |
| `dropped`, armed only by an exit that followed real traffic | a rejected cookie, a dismissed authorization or an unmatched certificate pin will do the same thing the second time — so they are never retried, and every rebuild has to re-earn the flag the same way |
| `autoreconnect-min-gap`, shared with the ladder | the two automatic sign-ins cannot add up to more than the user allowed |
| `MAX_REBUILDS`, three, shared with the ladder | a network that is down stays down, and spacing alone would keep opening browser windows all afternoon |

The setting is read **at the drop** to arm it, and again before each attempt.
Those two are not the same reading on purpose: a box ticked hours after a
tunnel died should not open a browser window for it, while one unticked
mid-retry should stop the next one. Acting on the newer answer is right in
exactly the direction where it means doing less.

Two pieces of bookkeeping carry this, and they are cleared by different
things — which is the part that took two attempts to get right:

| Event | Flag (`dropped`) | Count (`rebuilds`) | Why |
| --- | --- | --- | --- |
| Connect, Disconnect, Cancel | cleared | cleared | a human took over; nothing may keep retrying behind them |
| Reconnect | — | — | `_act_teardown_reconnect` is shared with the ladder, and clearing from there would let a demotion sign-in refund the drop budget every time round. Nothing is lost: the last row refunds it anyway |
| the setting turned off | cleared | — | disarmed, not paused. Left armed, ticking the box again hours later opened a browser window for a tunnel that died before lunch |
| `MAX_REBUILDS` reached | cleared | — | said once, and the badge stops promising a rebuild that is not coming |
| reaching `connected` | cleared | **kept** | there is a tunnel, so nothing is owed — but every rebuild reaches this line, including the ones whose tunnel falls over seconds later |
| a session outliving the gap, judged at its death | — | cleared | it did not flap, so whatever produced it worked |
| a demoted tunnel that had been up longer than the gap, judged while it still stands | — | cleared | the same question the row above asks, in the evidence the ladder has: nothing on that path dies the ordinary way, so without this the cap would never be refunded |

That last pair is the load-bearing one. Refunding the count at `connected`
instead — which is where it obviously belongs, and where it first went — made
`MAX_REBUILDS` unreachable against exactly the flap it exists for: connect,
die, connect, die, one Duo push per gap forever. A tunnel has to *last* to
earn its attempts back, and how long is already written down as
`autoreconnect-min-gap`.

Calling one off from the panel needed nothing new in the machine. The
`(failed, disconnect)` row already cleared both and settled on `disconnected`
— it is how `asuvpn disconnect` has always stopped a rebuild — the menu
simply never offered the verb in that state, so the only way to stop one was
to untick a setting the user may want kept. The item is now shown while a
rebuild is owed, labelled **Stop reconnecting**: "Disconnect" is the wrong
word for a tunnel that is already gone, and what is being stopped is a
sign-in that has not happened yet.

Two of the three ways a rebuild is called off without a state change of its
own go through `_disarm`, which rewrites only the badge's trailing promise and
keeps the failure that caused it. Outside the log that detail is the only
record of *why*, and it reaches `asuvpn status` as well as the panel.

### The sign-in has to end

`openconnect-sso` opens a browser window and blocks on a Duo approval. Run
from the menu that is fine — somebody is looking at it. Run from a rebuild it
is not: with nobody at the keyboard it blocks for as long as the applet
lives, the badge sits at `authenticating`, the watchdog does not run in that
state, and only Cancel clears it. So `signin-timeout` (300s, held to
60–3600, deliberately with no off) kills the sign-in's process group exactly
the way Cancel does, and the blocking read of its stdout ends on the closed
pipe — a read that cannot be given a timeout of its own. The attempt is then
reported as `sign-in did not finish within Ns`, named for what happened
rather than for the signal it died of.

The waiting itself lives in a module-level `Deadline`, with the kill passed
in, for the same reason `parse_state_payload` sits at module level: the
failure it exists to prevent is a wait that never returns, and no test can
observe that by waiting for it. `asuvpn selftest` drives it against a real
child that would outlive the whole run, so a deadline that stopped firing
hangs the suite rather than passing quietly.

A nudge merely *held* by its gap keeps the incident in Demoted — the ladder
waits it out rather than escalating past it, because jumping to a sign-in
while the log says "holding the free re-establish" would buy with a Duo push
what a sub-two-minute wait gets for free.

The nudge travels down the **existing** control pipe, so it needs no new
privileged call — the helper is already root and already listening. It is
spent once per incident, with the timestamp guarding incidents that arrive
back to back. An earlier design used the timestamp alone, reasoning that a
per-incident flag would reset itself on the `reconnect` event each nudge
produces — which was true right up until the incident stopped resetting on
that event (see above): now "already nudged and still demoted" is precisely
the evidence the nudge cannot fix this break, and asking again every two
minutes was the loop a routes-lost tunnel actually exhibited.

Three details that are easy to get wrong, and were:

- **The log is not truncated on an automatic reconnect.** Connecting normally
  starts a fresh log, which is right when a person asked for one. It is wrong
  when the applet reconnected by itself: the lines explaining *why* are the only
  record of a breakage that was silent by definition, and wiping them leaves a
  fresh log saying nothing happened.
- **The rate-limit timestamps survive a reconnect.** Every automatic recovery
  arrives back through `_act_start_tunnel`, so resetting them there — which an
  earlier version did — cleared the limits on every cycle and let a tunnel that
  kept breaking take a `SIGUSR2` or a Duo push each time round.
- **A demoted tunnel is still an established one.** It has a helper and a
  device, so the menu offers Disconnect and Reconnect rather than Cancel, and
  `disconnect` tears it down instead of taking the abandon-the-attempt path.
  The CLI's `connect` delegates to `reconnect` there for the same reason —
  refusing silently, as a plain busy state does, read as "cannot connect"
  against a live demoted tunnel. Keying any of this purely on `CONNECTED`
  gets it wrong.

Every pass through the ladder logs the decision it took and the reason — the
nudge held and for how long, the free option already spent, sign-in off, or
sign-in waiting out its gap. A log that shows verdicts but not decisions reads
as a hang, which is how the first live routes-lost break read.

Teardown always outranks the watchdog: `disconnecting` has no row for a
verdict or for a reconnect, so nothing the ladder decides can interrupt a
disconnect or quit already under way.

Automatic sign-in is on by default and turned off via the menu or
`asuvpn autoreconnect off` — both edit the `autoreconnect` line of
`asuvpn.conf` in place. It is defaulted on rather than opt-in because of
*where it sits*: the rung is reached only once the free re-establish has been
spent on this incident and the tunnel is still carrying nothing, which is the
point at which the only remaining recovery is a human at the keyboard. What
the setting decides is whether the applet may spend a Duo push to avoid
needing one; turning it off stops at the demotion instead, which is a real
preference and stays one line away. The watchdog re-reads that file on every check, so a
running applet picks up the change without any message passing, and the menu
checkbox follows the file rather than its own memory. (An earlier mechanism
used the presence of a marker file; `install.sh` still deletes the leftover.)

## Two orderings that are load-bearing

**The exit message is posted before the event that releases teardown.** In
`_tunnel_thread`'s `finally`, `post(helper-exited)` comes before
`exited.set()`. The reconnect worker wakes on that event and posts
`teardown-finished`; with the old order it could win the race, so the exit
would be weighed *after* the reconnect had already begun, and a perfectly
healthy recovery would be reported as a failure.

**What the tunnel was is read before it is forgotten.** The `helper-exited`
row captures `was_connected` before `_reset_tunnel_state()`, because a
DEMOTED tunnel is no longer in `CONNECTED` but certainly was one, and
"connection dropped" explains its death better than an exit status does.

There is exactly one `_reset_tunnel_state()`, with four callers: `__init__`,
the tunnel starter, the `helper-exited` row, and the dead-helper branch of
the reconnect row. It was open-coded in three places and had already
diverged: the tunnel starter's copy omitted `tunnel_dns`, so a new tunnel
kept probing the *previous* one's resolver — an address with no reason to be
reachable through it. The incident half of it (`_clear_incident`) is shared
with mid-session adoption for the same reason.

## Teardown

Closing the control pipe **is** the disconnect signal. The tray holds the write
end, so disconnecting needs no second polkit prompt, and a crashed tray cannot
strand a root process.

The escalation ladder, deliberately generous:

| Signal | Grace | Runs `vpnc-script`? |
| --- | --- | --- |
| `SIGINT` | 15 s | yes |
| `SIGTERM` | 10 s | yes |
| `SIGKILL` | 5 s | **no** |

`teardown-timeout` defaults to 75 s so the tray outlasts the whole ladder plus
draining output and checking the routing table; the schema refuses values
below 35, because a wait shorter than the ladder reports every clean
disconnect as a failure while the helper is still fine.

Three independent guards, each covering a different death:

| What dies | What catches it |
| --- | --- |
| the tray (crash, `kill -9`, log out) | the control pipe closes; the helper sees EOF and tears down |
| the helper (OOM, `kill -9`) | `PR_SET_PDEATHSIG` makes the kernel send `openconnect` a `SIGINT` |
| `openconnect` itself | the helper reaps it, then deletes a leftover device and re-checks the default route |

Output is **relayed** rather than handed straight to the tray's pipe. That costs
a thread, but a dead tray can otherwise hit `openconnect` with `SIGPIPE` and
kill it *before* it restores routing.

Only *our* device is ever deleted, identified by the ifindex captured when
`openconnect` created it — not by name. Two helpers can race for the free name
`asuvpn0`; the loser must not delete the winner's live tunnel.

## Exit codes

### `asuvpn` (the CLI)

| Code | Meaning |
| --- | --- |
| `0` | the request was carried out; for `status` and `--wait`, connected |
| `1` | `status`/`--wait`: not connected. `disconnect`: the tunnel did not close. `quit`: still shutting down. `log`: no log yet |
| `2` | bad command line (argparse's own code) |
| `3` | `status` — or a `--wait` the applet vanished under: it is not running |
| `4` | a different server was asked for than the running applet is using |

### `asuvpn-helper`

These reach you as the tunnel's exit status. The helper emits each with a
`[helper] FATAL ` marker and the tray shows that sentence as the failure detail
instead of the number. The marker replaced a test for lines beginning with
"refusing", which four of the seven refusals it then had did not — so those
reached the user as a bare status code with the explanation sitting unread in
the log. Wording is not an interface, here either.

| Code | Meaning |
| --- | --- |
| `20` | `openconnect` is not installed |
| `21` | no session cookie arrived on stdin |
| `22` | the requested interface name could not name a device |
| `23` | the requested interface already exists; refusing to take over a device we did not create |
| `24` | no free `asuvpnN` name |
| `25` | a refused option: one that would detach `openconnect` from the helper (`--background`, `--syslog`, `--pid-file`), one that runs a program as root (`--csd-wrapper`), one that reads more options from a file (`--config`), one that leaves no device to tear down (`--script-tun`), one that ends the run before a tunnel exists (`--cookieonly`, `--authenticate`), a bundled short option, **or any unambiguous abbreviation of those** — `getopt_long` accepts `--backg`, so refusing only the full spelling refused nothing. `--script` is the one exact spelling that is permitted, being the extension point the helper itself chains through |
| `26` | the helper, its directory, `asuvpn-notify` or `asuvpn_contract.py` is writable by another principal |
| `27` | a negative dead-peer interval reached the helper; the config parser cannot produce one, so it came from a direct caller |
| `28` | `--host`, `--fingerprint` or `--ac-version` failed its rule in `ARGUMENT_RULES`, the one table of everything caller-controlled that reaches `openconnect`'s command line. `--host` becomes the last element of `openconnect`'s argv and `getopt_long` permutes, so a value starting with `-` is an *option* there — `-b` is `--background`, `--config=…` re-admits everything the blocklist refuses. `UNSUPPORTED_OPTIONS` only ever saw the passthrough arguments |
| other | `openconnect`'s own exit status; `128 + n` if it was killed by signal *n* |

### `asuvpn-selftest`

`0` if nothing failed, `1` otherwise. Warnings do not fail the run.

## Invariants

The properties the code exists to maintain. Each is enforced somewhere and,
where it can be, checked by `asuvpn selftest`.

| Invariant | Enforced by | Checked by |
| --- | --- | --- |
| `openconnect` always gets to run `vpnc-script` on the way out | escalation ladder, output relay, `PR_SET_PDEATHSIG` | teardown scenarios in the sandbox; `stubborn.sh` asserts the ladder's *order* against a peer that ignores `SIGINT` — `SIGTERM` only after the grace, `SIGKILL` not at all |
| No root process outlives the tray | control pipe, `PR_SET_PDEATHSIG`, no `--background` | `SIGKILL` the tray and look for survivors; `pdeath.sh` SIGKILLs the *helper* and asserts openconnect died with it |
| Only a device this session created is ever deleted | ifindex ownership, free-name selection | `--interface <existing>` is refused (exit 23, wiring tier), and the logic tier drives `verify_teardown` both ways: a foreign ifindex is left alone, our own is deleted |
| A device name never reaches the filesystem or `ip` unvalidated | `INTERFACE_RE`, checked at both ends — where produced and where consumed | logic + wiring tiers, with traversal and whitespace payloads |
| Replies leave by the interface their request arrived on | one rule per address, each pointing at a faithful copy of that interface's own routes | logic tier drives the categorising and rendering rules; the behaviour itself is measured in a network namespace, which is **not yet a shipped scenario** — see [Still unproven](#still-unproven) |
| Installing reply routing never moves ordinary traffic | every probe answered before the rules go in is asked again after, and any difference rolls the whole install back | mutation-verified by hand: drop the on-link route from the copy and the check catches the shadowed table and reverts. Not yet a shipped scenario |
| A reply-routing rule never outlives the tunnel that needed it | the helper removes them on every path out, including the `SIGKILL` rung where `vpnc-script` never runs; a helper killed outright leaves a manifest the next connect sweeps | the teardown call sits before `verify_teardown` on the single exit path; the sweep shares `prune_stale_channels` |
| Only rules this session created are ever removed | the manifest in `/run/asuvpn` records what was made; teardown reads it rather than re-deriving | the same discipline as ifindex ownership, and for the same reason: the machine's addresses can change in between |
| A value read from `ip -j` never reaches `ip`(8) unvalidated | `route_args` checks every field as an address, a prefix, a device name, a known scope or a bounded integer | logic tier, with option-like, traversal and shell-punctuation payloads |
| The variables the DNS handover reads still exist upstream | nothing enforces this; it is asserted rather than assumed | environment tier reads `CISCO_DEF_DOMAIN`, `CISCO_SPLIT_DNS` and `INTERNAL_IP4_DNS` out of the installed `libopenconnect`'s own strings |
| `openconnect` cannot forge a helper message | `[vpn] ` prefix on every relayed line | logic tier, with `\r` and `\n` payloads |
| A state event cannot inject a line or a field | reject impossible device names; collapse every field to one token | wiring tier, with space-and-`=` payloads |
| Only this user can drive the applet, and only this user's applet answers | `SO_PEERCRED` at both ends, failing closed | `ipc-gate.sh` stages a real second uid: refused with no reply, logged with the uid — and the same poke from our own uid answered, so the refusal is not vacuous |
| The cookie never reaches a command line or the log | `--cookie-on-stdin` only | grep the log and the journal |
| Interposing never costs routing | derive the script, step aside if unusable | environment tier |
| A stalled tunnel is noticed rather than shown as connected | `--force-dpd`, plus a watchdog for what DPD cannot see | logic tier, and a sandbox scenario where the device never appears |
| A tunnel that dies unattended is rebuilt, and a retry never becomes a loop | armed only by an exit that followed real traffic, capped at `MAX_REBUILDS`, sharing the ladder's rate limit | logic tier drives all three bounds on the shipping table, both directions of the setting included |
| A sign-in always ends | `signin-timeout` kills the process group; the blocking read ends on the closed pipe | logic tier; the setting has no off, so the guarantee has no hole |
| No unattended wait is unbounded | `signin-timeout` bounds the browser sign-in *and* the polkit prompt after it — a polkit agent does not time out, so `connecting` was the one state a rebuild could wedge in, and the watchdog does not run there | `authprompt.sh` stages a prompt nobody answers and asserts the applet leaves `connecting`, dismisses the dialog and says why; the logic tier drives the row |
| Recovery never costs a Duo push while a free option remains | `SIGUSR2` first — waited for if rate-limited, never skipped — the sign-in rung is unreachable until the nudge is spent | `escalate.sh` **asserts** exactly one nudge and one sign-in over 115s; the held-nudge rule in the logic tier |
| openconnect cannot drive the control channel | it is spawned with its own `stdin` pipe | `fdcheck.sh` asserts `/proc/<pid>/fd/0` of the two are distinct (the child's open mode is printed for the reader) |
| A refusal is reported as a sentence, not a number | `[helper] FATAL ` marker, set by the helper | wiring tier, by running six refused connects and one that must not be |
| Everything executed as root is unwritable by a second principal | every loader's bootstrap check, the helper's runtime list (exit 26), `install.sh`'s `go-w` sweep | environment tier, by making each file writable in turn, and end to end for a shared group in the sandbox (`sec.sh` b/b2) |
| The VPN's resolver stays in force for the life of the tunnel | per-link configuration through `systemd-resolved`, never written into `/etc/resolv.conf` (a symlink that bypasses resolved is pointed at its stub for the tunnel's life and put back); a third watchdog source asserts it every check and the ladder reconfigures it | logic tier drives every `resolver_health` verdict; the wiring tier drives `asuvpn-notify` against a stand-in `resolvectl` and asserts the call order, the revert on every failure, and that `INTERNAL_IP4_DNS` survives each one |
| The version the programs print is the version the wheel carries | `VERSION` in the contract is read at runtime by the menu, the log, `--version` and the self-test, and at build time by hatchling out of the same line; the release workflow refuses a tag that disagrees with it | CI builds the wheel, installs it, and compares the installed `asuvpn --version` with the artifact — a result, not a reading of `pyproject.toml` |
| No source, test or document names a real address or internal host | RFC 5737 / RFC 3849 space for every example; the only name under the endpoint's own domain is the shipped default | a grep in CI, and review. Deliberately **not** a self-check: `asuvpn selftest` answers "will this work on this machine", and a source-hygiene scan is a lint that has no business shipping to users |
| A domain from a gateway never reaches a root command line unvalidated | `DOMAIN_RE`, applied where the list is parsed | logic tier, with option-like, shell-punctuation and single-label payloads |
| `openconnect-sso` can still import `pkg_resources` | `setuptools<71` pinned with `uv tool install --with` | environment tier, by importing it |

## How this is tested

Three tiers in `asuvpn-selftest`, plus the scenario sandbox in
[tests/sandbox](tests/sandbox/README.md).

The shaping constraint: **conventional unit tests would not have caught any of
the bugs that actually hurt this project.** `Connected as`, the hardcoded script
path, `getopt` bundling — every one was a wrong assumption about the
*environment*, and a test checking the code against itself would have passed
while the code was dead. So the `environment` tier reads the installed
`libopenconnect`'s own string table and the installed `vpnc-script`'s own `case`
statement, and asks the binary for its default script path.

### The sandbox

Scenario tests live in [tests/sandbox](tests/sandbox/README.md) and run inside
an **unprivileged user + mount namespace**, with fakes bind-mounted over
`/usr/sbin/openconnect`, `/usr/bin/pkexec`, the real `openconnect-sso`, and the
`vpnc-script`. A guard refuses to start unless every one of them resolves to a
fake. The namespace also maps this user's `/etc/subgid` block, so a file owned
by a *second group* can be staged inside it — which is what lets the
shared-group refusal run end to end instead of only as a predicate truth table.

This replaced an arrangement based on symlinks, which twice let a test reach a
real binary — once opening the real ASU sign-in browser. A namespace cannot leak
that way: the real filesystem is never modified, and is byte-identical
afterwards.

The stand-in `openconnect` prints only lines that are either prefixed
`[stand-in] ` (harness telemetry, which no real line begins with) or copied
from the installed binary's catalogue, and it invokes `--script` the way the
real one does, so the contract is exercised rather than mocked around.
`asuvpn selftest` enforces the wording rule mechanically.

Every scenario asserts its outcome and exits 1 when it is not met — a
scenario that only prints proves nothing, and six of them once did exactly
that: their tray-readiness loop had never succeeded even once (`asuvpn
status` exits 1 while up-but-disconnected, and the loop tested for 0), and
the long sleeps that followed hid it. The readiness probe now treats any
answer but "not running" as up, and failing to come up at all fails the
scenario loudly, with the tray's stderr attached.

### Mutation testing

A suite that only ever passes proves nothing, so the checks are verified by
breaking the code on purpose:

| Mutation | Caught by |
| --- | --- |
| revert the bundled-short-option refusal | supervision-breaking options |
| make the field sanitiser a no-op | no event can emit more than one line |
| make the sanitiser leave spaces | no event can inject an extra field |
| drop the device-name validation | impossible device names are rejected |
| accept any event token | malformed events are discarded |
| stop scrubbing the token before the chained script | token is scrubbed |
| point the default script somewhere absent | default `vpnc-script` is executable |
| match on a message the binary no longer contains | fallback patterns still match |
| make the install directory world-writable | nothing run as root is writable |
| a `vpnc-script` with `case` branches missing two reasons | the default script handles every reason |
| an `openconnect-sso` venv without `pkg_resources` | `openconnect-sso` can import `pkg_resources` |
| teach the stand-in an invented line (`Connected as …`) | the stand-in only speaks lines from the installed catalogue |
| weaken the log scrubber back to colour codes only | hostile control sequences never reach the log |
| sum the route families again instead of counting each | a route family the tunnel had, wholly gone, is a verdict |
| test `v4 == 0 and v6 == 0` again, so an unreadable family hides an empty table | an empty table is a verdict even where IPv6 cannot be read |
| refund the rebuild count when a tunnel merely reaches connected | a flapping tunnel cannot outrun the rebuild limit |
| arm the rebuild on any exit, not only one that followed real traffic | a tunnel that never came up is not rebuilt |
| have the helper read `INTERNAL_IP4_DNS` with `str.split()` again | the resolver the tray is told is one the link could really hold |
| return resolvers as the gateway spelled them, not canonically | resolvers come back canonical, so both ends can compare them |
| keep the `#servername` suffix on a DNS-over-TLS server | a DNS-over-TLS server is recognised by its address |
| delete the `(failed, rebuild)` row | no handler is orphaned by the table, plus every rebuild check |
| drop `_clear_drop` from the cancel row | cancelling a rebuild hands the whole budget back |
| let `signin-timeout` accept 0, or any value at all | signin-timeout has no off, and no nonsense either |
| let the deadline watcher return without killing | a sign-in that never finishes is ended, not waited on |
| let the reconnect event promote a demoted badge | a reconnect event mid-demotion adopts the tunnel but not the badge |
| let a mid-demotion adoption reset the incident flags | an incident takes one nudge, then says the free option is spent |
| allow re-nudging within one incident | the same check — after winding the clock past the rate limit, so the flag and not the timestamp is what refuses |
| empty the demoted-connect handler so the verb is refused again | connect on a demoted tunnel means reconnect, and only there |
| reword the declined-action log line | a cycle that declines to act logs its decision and its reason |
| drop the rotation shift so `.1` is clobbered | the log rotates, keeps log-keep files, and starts fresh |
| neuter the contract's shared-group predicate | `sec.sh` (b2): the helper no longer exits 26 |
| neuter the loader's inline check as well | `sec.sh` (b): a group-shared contract executes |
| compare the event token as text again (crashes on non-ASCII) | unauthenticated and malformed events are discarded |
| make the output relay a no-op | every relayed line is exactly one line, and none was dropped |
| stop stripping comments from config lines | the generated config file parses back to the defaults, cleanly |
| un-wire the scrubber from the log's write path | the log file receives scrubbed lines only, and is born 0600 |
| create the log file with umask permissions | the same check, its 0600 half |
| let the scrubber pass C1 controls again | hostile control sequences never reach the log |
| let any source promote another source's demotion | a source that did not demote cannot promote |
| let the once-per-incident warning repeat | an incident takes one nudge, then says the free option is spent |
| escalate past a nudge that was only rate-limited | a held nudge is waited out, never escalated past |
| keep the old device's route families across a replacement | a replaced device forgets the old one's route families |
| let a probe verdict act during teardown | a probe verdict arriving mid-teardown changes nothing |
| let a probe exception escape its thread | an unusable probe target is inconclusive — and the harness records a crashed check as its own failure |
| delete the demoted-connect row from the table | connect on a demoted tunnel means reconnect, and only there |
| delete or repoint the mid-demotion event row | a reconnect event mid-demotion adopts the tunnel but not the badge |
| point a table row at a handler that does not exist | every transition row names a real handler |
| delete a row while its handler survives | no handler is orphaned by the table |
| drop the teardown-timeout floor from the schema | a teardown-timeout below the signal escalation is refused |
| stop scrubbing the captured failure sentence | a failure sentence is scrubbed before it becomes the detail |
| drop DEMOTED from the fallback scan gate | a fallback tunnel-up mid-demotion adopts but does not promote |
| let an addr-less line blank a known address | an addr-less fallback line does not blank a known address |
| drift the installers' hand-copied server default | the shell installers' server default matches the schema |
| count the log's size meter in characters again | the log-write-path check, its size-meter half |
| return the first `--force-dpd` instead of the last | the last `--force-dpd` wins, like every other option reader |
| drop the badge's rebuilding suffix from a failed sign-in | a failed rebuild attempt keeps the badge's promise |
| drop the suffix from a sign-in that cannot even start | a rebuild's failed start keeps the badge's promise |
| delete the stale-attempt guard on the sign-in's success row | a superseded sign-in cannot start a tunnel |
| delete the stale-attempt guard on its failure row | a superseded failure report changes nothing either |
| let a clear leave the strike count standing | a clear resets the strike count; blips do not accumulate |
| gate the failure scan behind the event latch again | a failure sentence is scrubbed — driven with events latched |
| map every helper message to NOTE, warnings included | a deliberate event-channel close is silent (its kind-counting half) |
| silence the no-default-route warning after teardown | a teardown that left no default route says so |
| always give the tunnel table a catch-all, whatever else the machine routes | a tunnel that is the only way out mirrors its own routes |
| always mirror, never catch all | a tunnel beside another way out still catches everything |
| stop restoring `dev` on the mirrored routes | the mirrored routes are read off the device, dev restored |
| emit a tunnel group with no routes to mirror | a family the tunnel has no routes for is left alone |
| drop the `preexec_fn` that arms the parent-death signal | `pdeath.sh`: openconnect outlived its dead helper |
| drop `asuvpn-notify` from the helper's refusal tuple | `sec.sh` (e2): a world-writable notify executed |
| drop the reconnect verb from the control channel | `watchdog-test.sh`: the nudge was logged but never delivered |
| revert the interface regex to `$`, so a trailing newline passes | unusable interface names are rejected (twice: the name lists, and the health-path leak check) |
| drop the probe-port floor from the schema | settings parse by type, and the problems count |
| widen the config regeneration back to every read error | one setting changes; the rest of the file is the user's |
| re-add a momentary DISCONNECTED to the reconnect handoff (both sites) | the teardown-to-sign-in handoff publishes no state of its own |
| neuter the RECOVERING stand-aside | a verdict during openconnect's own recovery is set aside |
| flip the ifindex comparison before root's `ip link delete` | only the device this session created is ever deleted |
| neuter the existing-interface refusal | a refused connect explains itself (the exit-23 case — with the refusal gone, the real openconnect actually ran) |
| refuse the negative dpd only after the event channel opens | `sec3.sh`: the refusal leaked a session channel |
| put `SIGKILL` first in the escalation ladder | `stubborn.sh`: exited 137 instead of walking the ladder |
| weaken the IPC gate to accept any readable peer | `ipc-gate.sh`: a foreign uid read the applet's state |
| break the helper-exited reconnect intent | `escalate.sh`: the announced sign-in never started a second tunnel |
| invert the closing flag's test, either direction | a deliberate event-channel close is silent; a surprise one warns |

The fallback-patterns row is the one that matters most: it is the check that
would have caught the original `Connected as` failure, and the stand-in row
closes the same hole from the test side — a fake can no longer drift into
wording the real binary cannot say.

### Not crying wolf

A check that reports a failure it cannot actually establish teaches people to
ignore the whole suite, so where certainty is not available the result is a
warning that says as much. The `vpnc-script` check is the example: the stock
script dispatches with `case "$reason" in`, but a custom one written with
`if [ "$reason" = connect ]` is equally valid and unparseable by us. So it
reports **ok** when every branch is found, **fail** when the script clearly
dispatches on `$reason` but skips some, and **warn** when it cannot tell.

### Still unproven

The ledger of what is proven live, what is proven only in the sandbox, and
what is untested is [IMPLEMENTATION_GUIDE.md](IMPLEMENTATION_GUIDE.md) —
update that file as items
close. (This section used to restate the list, went stale against the ledger
twice, and no longer tries.)

## Changing things

**Adding a state or a transition.** States are the constants above `ICONS`;
every message is an `MSG_*` constant; every behavior is a row in
`TRANSITIONS` plus a `_tr_*` handler on `StateMachine`. A row without a
handler fails the selftest's table check, and so does a handler no row
names — deleting a row cannot silently strand its code, because rows reach
handlers by computed name and no analyser sees that. A message arriving in a
state with no row is dropped and logged, never guessed at. If the handler
needs a new side effect from the host, add a raising stub to `StateMachine`'s
declared surface and the real method to `VpnTray` — an incomplete host fails
at the first call, not silently.

**Adding or updating a log pattern.** They live in `CONNECTED_MESSAGES`,
`RECONNECTING_MESSAGES` and `FAILURE_MESSAGES` in `asuvpn-tray`, as
`(literal, regex, still_expected)` triples. The literal is what
`asuvpn selftest` looks for in the installed binary — take it from
`strings libopenconnect.so.5`, never from memory. Set `still_expected` to
`False` for a pattern kept only for older releases.

**Adding a `reason`.** `REASON_STATES` in `asuvpn_contract.py` maps it to a
wire word — the contract's `STATE_*` constants, of which there are exactly
three: `connected`, `connecting`, `disconnected`. The tray turns those into
its eight machine states by context, so a new reason usually means a new
mapping, not a new word. The self-test asserts the map matches the
documented contract, so it will fail until you update it there too —
deliberately.

**Adding a CLI command.** Add it to `COMMANDS` and `COMMAND_HELP` in
`asuvpn-tray`, and handle it in `main()`. If it should drive a *running* applet,
it also needs a place in `serve_ipc`: `status` and `ping` are answered directly,
anything that changes state goes in the `actions` dict and is run on the main
loop. A command in neither is answered with `unknown command`, which is what a
CLI-only command such as `selftest` or `log` should be — those are intercepted
in `main()` before any applet is contacted.

**Blocking another `openconnect` option.** Add both spellings to
`UNSUPPORTED_OPTIONS` — the long form *and* its lone short form, the way
`-b` sits beside `--background`. `BUNDLED_SHORT_RE` refuses bundles
wholesale, but a bare short option sails past it, so listing only the long
form leaves the one-letter door open. Add a case to the self-test's
`refuse` list.

**Adding a transition.** After the row and its `_tr_*` handler, regenerate
*The table as built* above from `TRANSITIONS` — it is generated, not
transcribed, so a hand-edit is how it starts describing a program that does not
exist. Nothing checks this for you; that is deliberate, and *Adding a check*
below says why.

**Adding a setting.** One `Setting(...)` in `SCHEMA` in
`asuvpn_contract.py` is the whole of it: the generated config file, its
documentation and its defaults all come from that entry, and a config written
by an older version still loads because absent keys take defaults. If the
value has to reach the privileged side, pass it as an explicit helper argument
— the helper runs as root, where `~` is root's home, so it never reads a file
an unprivileged account can write. Add a row to the README's settings table;
`dns` and `dns-domains` are the worked example, including the case where the
option's *presence* rather than its value is the switch.

**Naming an address or a host.** Don't — not a real one. Every address in
every source, test and document belongs in RFC 5737 (`192.0.2.x`,
`198.51.100.x`, `203.0.113.x`) or RFC 3849 (`2001:db8::x`), and the only
hostname allowed under the endpoint's own domain is the shipped default in
`SCHEMA`. A CI grep catches the obvious cases and review catches the rest,
because the tempting thing to do with a live session's log is paste it into a
fixture, and that is how somebody's resolver ends up in a public repository.
It already had: the first
cut of the split-DNS work carried the real resolver into the tests and the
README, and the sandbox stand-in had imitated the real gateway's address for
far longer.

**Adding a check.** Give it a docstring saying what invariant it pins and,
where there was one, the bug that earned it — this project's checks exist
because something broke, and that story is what stops a later reader deleting
one that looks pedantic. Give every `r.check` a third argument too: the failure
detail, carrying the observed value and the consequence, because it is the only
thing printed when the check fails. Nothing enforces either — that is review's
job, and a check that reads the suite's own source would be policing taste
rather than behaviour. Then break the code on purpose and confirm the check
notices; add the row to the mutation table above.

**What a check may and may not do.** It exercises behaviour and asserts a
result or an invariant. It does **not** read source text, Markdown or packaging
metadata looking for patterns: `asuvpn selftest` ships to users and answers
"will this work on this machine", and a suite that greps its own repository
answers a question no user asked. Five such checks were written and removed the
same day. Hygiene of that kind belongs in CI or in review.

**Before committing.** `asuvpn selftest`, then the linters listed in the
README's [Checking it](README.md#checking-it) section. All are expected to be
clean.
