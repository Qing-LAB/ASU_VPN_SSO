#!/usr/bin/env bash
# Setup, and repair, for the ASU VPN applet and command line. Safe to re-run:
# it asks the machine what is wrong and fixes only that.
#
# ONE PRINCIPLE, and every decision below follows from it:
#
#   Everything this script installs goes into your home directory. What only
#   the system can provide is detected and reported -- never installed unless
#   you say yes -- and a piece that is missing never stops the parts that do
#   not need it.
#
# That replaces three rules that used to disagree. A machine with no package
# manager was handled gracefully (report, carry on, still build the sign-in
# tool); `--no-deps` skipped the sign-in tool as well, although it only ever
# writes to $HOME; and a machine whose apt was merely *broken* -- one dead
# third-party repository was enough -- died before installing anything at all,
# which is the worst of the three on the machine with the least wrong with it.
# All three are now the same path.
#
#   ./bootstrap.sh                          # install or repair
#   ./bootstrap.sh --no-ui                  # command line only, no tray applet
#   ./bootstrap.sh --reset                  # rebuild the sign-in environment anyway
#   ./bootstrap.sh --server vpn.other.edu   # a different endpoint
#   ./bootstrap.sh --yes                    # never prompt; answers yes to everything asked
#   ./bootstrap.sh --no-sudo                # use sudo zero times: report what is missing
#   ./bootstrap.sh --link                   # run from this checkout, do not copy
#
# What the system must provide, and what it is for. Nothing here is installed
# without a yes; `asuvpn selftest` asks the same questions afterwards.
#
#   openconnect          the tunnel itself. A C program that makes a tun
#                        device; there is no version of it that lives in $HOME.
#   pkexec (or sudo)     how the helper gets the root a tun device needs.
#   the Qt libraries     dlopened by the sign-in browser. Needed to *connect*,
#                        not only to see a tray icon -- openconnect-sso signs
#                        in through a real browser window, and its 'hidden'
#                        mode works only with credentials already saved. So
#                        --no-ui does not drop these.
#   the GTK bindings     the tray applet, and only the tray applet. This is
#   + AppIndicator       what --no-ui drops.
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER="sslvpn.asu.edu"
ASSUME_YES=0
RESET=0
INSTALL_ARGS=()
NEEDS_RELOGIN=0
# The tray applet is built unless asked otherwise. On a headless machine there
# is nothing for it to appear in, and its packages are the only ones a command
# line user never needs -- so this is the one switch that changes what is
# *required*, rather than what is done about it.
WANT_UI=1
# Whether this script may use sudo at all. It never does without a yes in any
# case; this says not even to offer, and makes the promise exact: with it set,
# a run invokes sudo zero times. Named for what you observe rather than for
# what it skips -- "deps" meant three different things (system packages, the
# sign-in tool, uv) and this governs only the first.
ALLOW_SUDO=1
# Set by the old spelling of the flag above, so the run can say so once.
DEPRECATED_NO_DEPS=0
# Set only when apt actually installed something this run. verify_bindings
# reads it to tell "they were missing and you were told" from "we installed
# them and they still do not import", which is a bug and not a report.
# Declared here, beside the options that govern it: the first version of this
# sat three hundred lines below the flag that set it, and reset it every run.
SYSTEM_INSTALLED=0
# What each phase ended up doing, for the one report at the end. A phase sets
# its own and never exits: that is the principle, in variables.
STATUS_SYSTEM="not needed"
STATUS_SIGNIN="not reached"
STATUS_APP="not reached"

# openconnect-sso needs Python 3.12: it pins lxml <5 and PyQt6-WebEngine <7,
# and neither has wheels for 3.13+. The applet itself runs on the system
# python3 and never sees this one.
#
# uv provides it, and is the only tool that does. Not apt and not a PPA: the
# interpreter and the environment live under $HOME, so no distribution upgrade
# can take them away -- which is exactly what the upgrade to Ubuntu 26.04 did
# to the python3.12 and pipx this script used to depend on, leaving an
# environment that existed on disk and could not start. Not a system python3.12
# either (--managed-python below): a half-removed one is how that happened.
PY=3.12

# openconnect-sso 0.8.1 has no [full] extra (uv says so); keyring support is a
# hard dependency. setuptools must stay pinned: openconnect-sso still imports
# pkg_resources, which current setuptools no longer ships. <71 is the
# known-good bound, not the exact boundary -- measured: 78.1.1 still has it,
# 83.0.0 does not. --with makes the pin part of the install itself, so it
# cannot be skipped the way `pipx inject` skipped it (exit 0, nothing done).
SSO_SPEC='openconnect-sso'
SETUPTOOLS_PIN='setuptools<71'

# What uv must be at least, when the machine already has one. Nothing is pinned
# beyond that: a uv the user installs, or one from uv's own installer, is taken
# as it comes.
UV_MIN="0.5.0"
UV_INSTALLER_URL="https://astral.sh/uv/install.sh"
UV_DOCS_URL="https://docs.astral.sh/uv/getting-started/installation/"

# Split by what needs them, because --no-ui has to be able to drop a set
# without guessing. The old split was APT_RUNTIME + APT_QT, which put
# openconnect -- the one package you cannot connect without -- in the same list
# as the tray's GTK bindings, so there was no way to ask for one without the
# other.
#
# Needed to connect at all, tray or no tray.
APT_CORE=(openconnect)
# Shared libraries Qt6 WebEngine dlopens for the sign-in browser window. Still
# core: signing in *is* a browser window. `--browser-display-mode hidden`
# renders offscreen rather than skipping Qt, and openconnect-sso says it works
# only with saved credentials, so it is not a way around these.
APT_SIGNIN=(libnss3 libxcomposite1 libxdamage1 libxrandr2 libxkbcommon-x11-0 libxcb-cursor0
        libgl1 libegl1 libxtst6 libdbus-1-3 fontconfig)
# The tray applet, from the *system* python3. Dropped entirely by --no-ui.
APT_UI=(python3-gi gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 gir1.2-notify-0.7)

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ! \033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror\033[0m %s\n' "$*" >&2; exit 1; }

# Whether a person is there to answer. confirm() would say "re-run with --yes"
# on no terminal, which is the wrong advice for the one question --yes must not
# answer (removing a third-party apt source), so that question asks this first.
can_ask() { [ "$ASSUME_YES" -eq 0 ] && [ -t 0 ]; }

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  [ -t 0 ] || { warn "not a terminal; re-run with --yes to accept: $1"; return 1; }
  read -r -p "$1 [y/N] " reply
  case "$reply" in [yY]*) return 0 ;; *) return 1 ;; esac
}

# README says "Uses sudo", and a reader can take that as "run it with sudo".
# That installs everything into /root: the programs, the launcher, the CLI
# symlink, a root-owned pipx venv, and an edited /root/.bashrc -- then prints
# "Launch ASU VPN from the Activities overview" to a user whose own session
# has none of it. The script asks for sudo where it needs it, per command.
if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ]; then
  printf '\033[1;31merror\033[0m %s\n' \
    "run this as yourself, not with sudo." >&2
  printf '  %s\n' \
    "It installs into your own home directory and asks for sudo only for" \
    "the system packages. Under sudo, \$HOME is /root and everything would" \
    "land there instead:" \
    "" \
    "    ./bootstrap.sh${*:+ $*}" >&2
  exit 1
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --server) SERVER="${2:?--server needs a value}"; shift 2 ;;
    --server=*) SERVER="${1#*=}"; shift ;;
    --no-ui|--cli) WANT_UI=0; shift ;;
    --no-sudo|--no-system-packages) ALLOW_SUDO=0; shift ;;
    # Accepted rather than refused: it is in the README of every version that
    # shipped, and in the advice the old failure path printed, so a script
    # somewhere still passes it. It does say so, though -- a silent alias for
    # a name that was wrong twice over (it governs one of the three things
    # "deps" could mean, and the behaviour it used to name is now the default)
    # would keep the confusion alive instead of ending it.
    --no-deps)
      ALLOW_SUDO=0
      DEPRECATED_NO_DEPS=1
      shift ;;
    --reset) RESET=1; shift ;;
    --link) INSTALL_ARGS+=(--link); shift ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -f "$SRC_DIR/asuvpn-tray" ] || die "run this from a checkout of the repository"

# --------------------------------------------------- what is actually needed
#
# Asked as capabilities, not as package names, and asked before anything is
# installed. Two reasons:
#
#   1. A machine that already has these needs no packages, and therefore no
#      password. That is the common case on any GNOME desktop -- python3-gi and
#      polkit ship with the desktop -- so often the only gap is openconnect, and
#      sometimes there is no gap at all. "Is it there" is free to ask; "is this
#      Ubuntu" is not the same question and gets that case wrong.
#   2. The names differ per distribution and the capability does not. Naming the
#      capability lets a Fedora user be told `python3-gobject` instead of a
#      Debian name that means nothing to them.
#
# These are the same questions `asuvpn selftest` asks afterwards, so bootstrap
# and the self-check cannot disagree about whether an install is complete.

have_gtk_bindings() {
  /usr/bin/python3 - >/dev/null 2>&1 <<'GI_CHECK'
import gi
for name, version in (("Gtk", "3.0"), ("AyatanaAppIndicator3", "0.1"),
                      ("Notify", "0.7")):
    gi.require_version(name, version)
GI_CHECK
}
# openconnect installs to /usr/sbin, which a normal user's PATH lacks on Debian;
# a PATH-only test called it missing on every run there, and went to sudo for a
# package that was installed. The applet looks in the sbin directories itself.
have_openconnect() {
  command -v openconnect >/dev/null 2>&1 ||
    [ -x /usr/sbin/openconnect ] || [ -x /sbin/openconnect ]
}

is_gnome() {
  # XDG_CURRENT_DESKTOP alone was the test, and it is unset over ssh and on a
  # VT -- so `ssh host ./bootstrap.sh` on a GNOME desktop decided it was not
  # GNOME and skipped the extension the tray icon needs, silently.
  case "${XDG_CURRENT_DESKTOP:-}" in *GNOME*) return 0 ;; esac
  command -v gnome-shell >/dev/null 2>&1
}

have_tray_extension() {
  # GNOME hides AppIndicator icons without an extension, so on GNOME this is a
  # dependency like any other and belongs in the capability list. It was not
  # in it, which is how the "everything is already present" fast path could
  # finish with a cheerful "done" on a machine whose tray icon would never
  # appear. Any appindicator extension counts, not only Ubuntu's.
  is_gnome || return 0
  [ -d /usr/share/gnome-shell/extensions/ubuntu-appindicators@ubuntu.com ] && return 0
  grep -qi appindicator <<<"$(gnome-extensions list 2>/dev/null)"
}
have_pkexec()      { command -v pkexec >/dev/null 2>&1; }
# The sign-in tool is asked whether it works, never whether a file is there.
# This used to be `[ -x ~/.local/bin/openconnect-sso ]`, and an OS upgrade that
# removed the interpreter behind it left a symlink that still passed: the script
# said "every dependency is already present" and repaired nothing, over an
# install that died at import. Same question `asuvpn selftest` asks, so the two
# cannot disagree.
find_sso() {
  command -v openconnect-sso 2>/dev/null && return 0
  [ -x "$HOME/.local/bin/openconnect-sso" ] && { echo "$HOME/.local/bin/openconnect-sso"; return 0; }
  return 1
}

# The interpreter that runs a console script. The python beside the real script
# first, because uv writes an `sh` stub instead of a shebang when the path is
# long or has a space in it; the shebang only for an install pip made.
sso_python() {                   # $1 = console script
  local real dir first py
  real="$(readlink -f "$1" 2>/dev/null)" || return 1
  dir="$(dirname "$real")"
  [ -x "$dir/python" ] && { echo "$dir/python"; return 0; }
  first="$(head -1 "$real" 2>/dev/null)"
  case "$first" in "#!"*) py="$(printf '%s' "${first#\#!}" | awk '{print $1}')" ;; *) return 1 ;; esac
  [ -n "$py" ] && [ -x "$py" ] && { echo "$py"; return 0; }
  return 1
}

sso_healthy() {                  # $1 = console script (default: whichever is found)
  local sso="${1:-}" py
  [ -n "$sso" ] || sso="$(find_sso)" || return 1
  py="$(sso_python "$sso")" || return 1
  "$py" -W ignore -c 'import openconnect_sso, pkg_resources' >/dev/null 2>&1
}
have_sso() { sso_healthy; }


# What provides each capability, per package manager. Reporting only: nothing
# outside the apt path is installed automatically, because only the apt path is
# exercised in CI and a wrong package name run through sudo on someone's
# machine is a worse outcome than a list they paste themselves.
capability_packages() {          # $1 capability, $2 manager
  case "$1:$2" in
    gtk:apt)    echo "python3-gi gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 gir1.2-notify-0.7" ;;
    tray-extension:apt)    echo "gnome-shell-extension-appindicator" ;;
    tray-extension:dnf)    echo "gnome-shell-extension-appindicator" ;;
    tray-extension:pacman) echo "gnome-shell-extension-appindicator" ;;
    tray-extension:zypper) echo "gnome-shell-extension-appindicator" ;;
    gtk:dnf)    echo "python3-gobject gtk3 libappindicator-gtk3 libnotify" ;;
    gtk:pacman) echo "python-gobject gtk3 libappindicator-gtk3 libnotify" ;;
    gtk:zypper) echo "python3-gobject typelib-1_0-Gtk-3_0 libappindicator3-1 typelib-1_0-Notify-0_7" ;;
    openconnect:*) echo "openconnect" ;;
    pkexec:apt) echo "policykit-1" ;;
    pkexec:*)   echo "polkit" ;;
    *) echo "" ;;
  esac
}

# Asked in one place, so bootstrap, the final report and `asuvpn selftest`
# cannot disagree about what this machine still needs. --no-ui removes the two
# capabilities that exist only for the tray: not "install them anyway and stay
# quiet", but "this machine was never going to want them", which is the honest
# answer on a server with no desktop to put an icon in.
missing_capabilities() {
  local missing=()
  if [ "${WANT_UI:-1}" -eq 1 ]; then
    have_gtk_bindings || missing+=("gtk")
  fi
  have_openconnect    || missing+=("openconnect")
  have_pkexec         || missing+=("pkexec")
  if [ "${WANT_UI:-1}" -eq 1 ]; then
    have_tray_extension || missing+=("tray-extension")
  fi
  printf '%s\n' "${missing[@]+"${missing[@]}"}"
}

# apt first, so a Debian derivative carrying another manager still takes the
# path this project tests.
detect_manager() {
  command -v apt-get >/dev/null 2>&1 && { echo apt;    return 0; }
  command -v dnf     >/dev/null 2>&1 && { echo dnf;    return 0; }
  command -v pacman  >/dev/null 2>&1 && { echo pacman; return 0; }
  command -v zypper  >/dev/null 2>&1 && { echo zypper; return 0; }
  echo ""; return 1
}

install_command() {              # $1 manager, rest: packages
  local manager="$1"; shift
  case "$manager" in
    dnf)    echo "sudo dnf install $*" ;;
    pacman) echo "sudo pacman -S --needed $*" ;;
    zypper) echo "sudo zypper install $*" ;;
    apt)    echo "sudo apt install $*" ;;
    *)      echo "install these with your package manager: $*" ;;
  esac
}

# What to say on a distribution this script does not install for. Only the gaps
# are listed: a machine already carrying GTK and polkit should be told about
# openconnect and nothing else.
# The one place a missing system package is described, used by every path
# that ends with one: no package manager, a manager this script does not drive,
# a declined offer, or an install that failed. They used to print different
# things, or nothing.
report_missing() {               # $1 manager (may be empty)
  local manager="$1" cap pkgs all=() split=() ui_listed=0
  warn "this machine still needs these, and this script will not install them"
  warn "without being asked. What each is for:"
  while read -r cap; do
    [ -n "$cap" ] || continue
    case "$cap" in gtk|tray-extension) ui_listed=1 ;; esac
    pkgs="$(capability_packages "$cap" "${manager:-unknown}")"
    # Splitting on whitespace is the intent -- capability_packages returns a
    # space-separated list -- so it is done deliberately rather than by leaving
    # an expansion unquoted and hoping the reader knows which it was.
    if [ -n "$pkgs" ]; then
      read -ra split <<<"$pkgs"
      all+=("${split[@]}")
    fi
    printf "        %-14s %-52s %s\n" "$cap" \
      "${pkgs:-<name unknown for this distribution>}" "$(capability_purpose "$cap")" >&2
  done < <(missing_capabilities)
  [ ${#all[@]} -gt 0 ] &&
    warn "  $(install_command "${manager:-unknown}" "${all[@]}")"
  if [ "$ui_listed" -eq 1 ]; then
    warn "the ones marked 'tray applet' are needed only for the icon: --no-ui"
    warn "drops them and installs the command line alone."
  fi
  warn "openconnect-sso itself is built by uv, under your home directory, on"
  warn "any distribution -- it is not in the list above and never needs sudo."
  return 0
}

# Why a capability is in the list, so the report explains rather than names.
capability_purpose() {
  case "$1" in
    gtk)            echo "tray applet" ;;
    tray-extension) echo "tray applet (GNOME hides the icon without it)" ;;
    openconnect)    echo "the tunnel itself -- required" ;;
    pkexec)         echo "how the helper gets root -- required" ;;
    *)              echo "" ;;
  esac
}

# --------------------------------------------------------------- apt helpers

apt_known()   { apt-cache show "$1" >/dev/null 2>&1; }
# One status line per architecture, so a machine with multiarch enabled (i386
# for wine or steam) answers "installedinstalled" for a library present in both
# -- and an equality test on the whole string called those missing, and went to
# apt, and so to sudo, for packages that were already there. Any installed
# line counts.
apt_present() { grep -qx installed <<<"$(dpkg-query -W -f='${db:Status-Status}\n' "$1" 2>/dev/null)"; }

# The fixed-name packages this machine is missing, for the sets it actually
# wants. dpkg only, so asking costs neither a password nor a network round
# trip -- which is what lets this run before anything is offered.
apt_gaps() {
  local pkg
  for pkg in "${APT_CORE[@]}" "${APT_SIGNIN[@]}"; do
    apt_present "$pkg" || echo "$pkg"
  done
  if [ "${WANT_UI:-1}" -eq 1 ]; then
    for pkg in "${APT_UI[@]}"; do
      apt_present "$pkg" || echo "$pkg"
    done
  fi
  apt_present libasound2t64 || apt_present libasound2 || echo libasound2t64
}

# Some package names differ across releases; take the first one this one has.
apt_first_available() {
  local pkg
  for pkg in "$@"; do
    if apt_known "$pkg"; then printf '%s\n' "$pkg"; return 0; fi
  done
  return 1
}

APT_UPDATED=0
# `apt-get update` exits 100 when any configured repository is unreachable or
# has no Release file -- and a machine that has collected a third-party source
# over the years (a Node repo for a version now end-of-life was the real case)
# fails here forever, for a reason that has nothing to do with this project.
#
# It used to be fatal, under `set -e`, which is the worst outcome available: a
# dead repository somebody else added stopped the sign-in tool and the app,
# neither of which needs apt at all. A partial update still refreshes every
# working repository, so the lists this script then reads are current for the
# archives that matter.
#
# So: run it, say what failed, carry on. Whether a package can be installed is
# a question `apt-get install` answers for itself, and answers precisely --
# this is standing rule two, that a check is of the effect and not of an exit
# status.
apt_refresh() {
  if [ "$APT_UPDATED" -eq 1 ]; then return 0; fi
  APT_UPDATED=1
  # Captured, not redirected to a file: a redirect on a `sudo` command is
  # performed by the calling shell rather than by root (SC2024). Here it would
  # have worked -- the file was the user's own -- but a reader cannot tell that
  # at a glance, and neither can shellcheck.
  local out rc=0
  out="$(sudo apt-get update -qq 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  warn "'apt-get update' reported errors; continuing with the lists this"
  warn "machine already has. Only these repositories failed:"
  sed -n 's/^E:/        E:/p' <<<"$out" >&2
  warn "none of them is this project's. If a package below cannot be found,"
  warn "that is the reason, and fixing or removing the source above is the cure."
  return 0
}

# Returns non-zero rather than exiting: the caller decides, and under this
# script's one principle the answer is always "report it and carry on with the
# parts that do not need it".
apt_install_missing() {
  local pkg missing=()
  for pkg in "$@"; do
    [ -n "$pkg" ] && ! apt_present "$pkg" && missing+=("$pkg")
  done
  [ ${#missing[@]} -eq 0 ] && return 0
  say "installing: ${missing[*]}"
  apt_refresh
  sudo apt-get install -y "${missing[@]}" || {
    warn "apt could not install: ${missing[*]}"
    return 1
  }
  SYSTEM_INSTALLED=1
  return 0
}

# ------------------------------------------------------------------------ uv

find_uv() {
  command -v uv 2>/dev/null && return 0
  [ -x "$HOME/.local/bin/uv" ] && { echo "$HOME/.local/bin/uv"; return 0; }
  return 1
}

version_at_least() {             # $1 have, $2 need
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

# The user's call, not ours: install uv themselves, or let uv's own installer do
# it. Prints "install" or "manual" -- the menu goes to stderr so only the word is
# captured. --yes is the answer for someone who has said not to ask; no terminal
# without --yes is "manual", because nobody is there to agree.
ask_uv_choice() {
  local reply
  if [ "$ASSUME_YES" -eq 1 ]; then echo install; return 0; fi
  if [ ! -t 0 ]; then echo manual; return 0; fi
  {
    printf '\n'
    printf '  uv was not found. It builds the sign-in tool (openconnect-sso) on a Python 3.12\n'
    printf '  of its own, entirely under your home directory.\n\n'
    printf '    [i]  let this script run uv'"'"'s official installer (%s)\n' "$UV_INSTALLER_URL"
    printf '         It installs into ~/.local/bin and edits none of your shell files.\n'
    printf '    [m]  I will install uv myself -- show me how\n\n'
  } >&2
  read -r -p "  Choose [i/m] (default m): " reply
  case "$reply" in [iI]*) echo install ;; *) echo manual ;; esac
}

uv_manual_instructions() {
  warn "install uv in whichever way suits this machine, then re-run ./bootstrap.sh:"
  warn "    curl -LsSf $UV_INSTALLER_URL | sh      # uv's official installer"
  warn "    pipx install uv                                  # or, if you use pipx"
  warn "    ...or your distribution's own package, where it has one"
  warn "  every option: $UV_DOCS_URL"
  warn "  (--yes lets this script run the official installer for you instead)"
}

# uv's official installer, fetched to a file first rather than piped into a
# shell, and pointed at ~/.local/bin with UV_UNMANAGED_INSTALL -- which, per the
# installer itself, also turns off its edits to shell startup files and its
# self-updater. It verifies the archive it downloads against checksums it
# carries; this script adds nothing to that and pins nothing of its own.
install_uv_official() {
  local tmp have
  if ! command -v curl >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1 && [ "${ALLOW_SUDO:-1}" -eq 1 ]; then
      apt_install_missing curl ca-certificates || true
    fi
    command -v curl >/dev/null 2>&1 || {
      warn "curl is needed to fetch uv's installer; install curl, or install uv"
      warn "yourself ($UV_DOCS_URL)"
      return 1
    }
  fi
  tmp="$(mktemp -d)"
  say "fetching uv's installer from $UV_INSTALLER_URL"
  if ! curl -fsSL --retry 2 --max-time 120 -o "$tmp/install.sh" "$UV_INSTALLER_URL"; then
    rm -rf "$tmp"
    warn "could not download $UV_INSTALLER_URL -- is the network up? (a proxy needs https_proxy set)"
    return 1
  fi
  mkdir -p "$HOME/.local/bin"
  say "running it: uv goes into ~/.local/bin, nothing else on the system is touched"
  if ! UV_UNMANAGED_INSTALL="$HOME/.local/bin" UV_NO_MODIFY_PATH=1 sh "$tmp/install.sh"; then
    rm -rf "$tmp"
    warn "uv's installer failed; install uv yourself ($UV_DOCS_URL), then re-run"
    return 1
  fi
  rm -rf "$tmp"
  UV="$HOME/.local/bin/uv"
  have="$("$UV" --version 2>/dev/null | awk '{print $2}')" || {
    warn "uv was installed but will not run here; install it another way ($UV_DOCS_URL)"
    return 1
  }
  version_at_least "${have:-0}" "$UV_MIN" || {
    warn "the uv that was installed is $have, older than $UV_MIN; update it ('uv self update')"
    return 1
  }
  say "uv $have installed in ~/.local/bin"
}

# One tool, found or installed into $HOME, so the starting point is known and
# nothing is added to the system. An existing uv is used as it is and never
# replaced -- it is the user's.
ensure_uv() {
  local have
  if UV="$(find_uv)"; then
    have="$("$UV" --version 2>/dev/null | awk '{print $2}')"
    version_at_least "${have:-0}" "$UV_MIN" || {
      warn "uv $have at $UV is older than $UV_MIN; update it ('uv self update'), then re-run"
      return 1
    }
    say "uv ${have} ($UV)"
    return 0
  fi
  case "$(ask_uv_choice)" in
    install) install_uv_official ;;
    *)
      uv_manual_instructions
      warn "uv is required for the sign-in tool; install it, then re-run."
      return 1 ;;
  esac
}

# ------------------------------------------------------------- openconnect-sso

# Build or repair the sign-in environment. Judged by effect: healthy means it
# imports, so a working install -- whoever made it -- is left alone, and a dead
# one is replaced whatever killed it. --reset replaces it regardless.
install_openconnect_sso() {
  local sso target found
  # Ask first, fetch second. A working install -- a pipx one from an earlier
  # version of this script, say -- needs no uv, and downloading one to find
  # that out would be the exact surprise "leave a working install alone" rules
  # out.
  if [ "$RESET" -eq 0 ] && sso="$(find_sso)" && sso_healthy "$sso"; then
    say "openconnect-sso works ($sso)"
    return 0
  fi
  ensure_uv || return 1
  if sso="$(find_sso)"; then
    if [ "$RESET" -eq 1 ]; then
      say "--reset: rebuilding openconnect-sso ($sso) from scratch"
    else
      warn "openconnect-sso at $sso does not work; replacing it"
    fi
  fi
  # An old pipx environment that is already dead goes first: there is nothing in
  # it to lose, and `pipx uninstall` is only safe *before* uv's console script
  # exists, since it unlinks ~/.local/bin/openconnect-sso by name. A working
  # one stays until the replacement is verified (retire_legacy, below), so a
  # failed rebuild cannot leave a machine with neither.
  if [ -f "$(legacy_pipx_venv)/pipx_metadata.json" ] &&
     ! sso_healthy "$(legacy_pipx_venv)/bin/openconnect-sso"; then
    retire_pipx_env before
  fi

  say "building openconnect-sso on Python $PY with uv (a minute or two)"
  # --managed-python: a Python uv fetched and owns, never a system one -- a
  # half-removed system python3.12 is what this exists to stop depending on.
  # --force replaces a console script left by pipx or pip; --reinstall only on
  # an explicit reset, since a repair has no reason to trust the old files.
  local flags=(--force --managed-python --python "$PY" --with "$SETUPTOOLS_PIN")
  [ "$RESET" -eq 1 ] && flags+=(--reinstall)
  "$UV" tool install "${flags[@]}" "$SSO_SPEC" || {
    warn "uv could not build openconnect-sso"
    return 1
  }

  # Verified at the path uv just wrote, not at whatever PATH finds first: a
  # stale copy earlier on PATH must not be able to vouch for this one.
  target="$("$UV" tool dir --bin)/openconnect-sso"
  sso_healthy "$target" || {
    warn "openconnect-sso was rebuilt but still cannot start; run: $target --help"
    return 1
  }
  say "openconnect-sso OK ($target)"
  # Where the applet will look: PATH, then ~/.local/bin. A custom uv bin dir
  # (UV_TOOL_BIN_DIR, XDG_BIN_HOME) outside both leaves it unfindable.
  found="$(find_sso || true)"
  if [ -z "$found" ]; then
    warn "$target is not on PATH or in ~/.local/bin, so the applet cannot find it"
  elif [ "$(readlink -f "$found")" != "$(readlink -f "$target")" ]; then
    warn "$found comes first and shadows it; remove that one"
  fi
  retire_legacy
}

# -------------------------------------------------------------- old installs

legacy_pipx_venv() {
  echo "${PIPX_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/pipx}/venvs/openconnect-sso"
}

# Remove the environment an earlier version of this script made with pipx.
# pipx_metadata.json is what says it is pipx's, so nothing else is ever touched.
#
#   before  the uv build has not run: `pipx uninstall` is allowed, and is the
#           clean way, because the console script it unlinks is still pipx's.
#   after   uv's script is in place under the same name, so pipx must not be
#           asked to unlink anything -- only the directory goes.
#
# Either way the directory is removed by hand at the end: pipx may be gone (the
# upgrade that broke this removed it), or may refuse a broken venv.
retire_pipx_env() {              # $1 = before | after
  local venv; venv="$(legacy_pipx_venv)"
  [ -f "$venv/pipx_metadata.json" ] || return 0
  say "removing the old pipx environment for openconnect-sso ($venv)"
  if [ "$1" = before ] && command -v pipx >/dev/null 2>&1; then
    pipx uninstall openconnect-sso >/dev/null 2>&1 || true
  fi
  rm -rf "$venv"
}

# What earlier versions of this script left behind, removed only once the
# replacement is verified -- never before, so a failed rebuild cannot leave a
# machine with neither. (A dead old environment is the exception and goes
# first; see install_openconnect_sso.) Everything here is a thing this script
# itself made. What it merely used (pipx, python3.12, a toolchain) stays: the
# user may use those for other work, so they are named, never removed.
retire_legacy() {
  local f stale=()

  retire_pipx_env after

  for f in "${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"/deadsnakes*; do
    [ -e "$f" ] && stale+=("$f")
  done
  if [ ${#stale[@]} -gt 0 ]; then
    say "an earlier version of this script added the deadsnakes PPA; nothing here uses it now:"
    printf '        %s\n' "${stale[@]}"
    # --yes does not reach this: it means "do not ask me about what I am
    # adding", and a third-party apt source that may be serving other Pythons
    # is not this script's to remove on a blanket yes. Only a typed y does.
    #
    # Neither does --no-sudo, and that was a real gap: this is the third place
    # the script uses sudo, it lives in phase *two*, and the flag used to
    # govern only phase one -- so "do not touch my system" could still be
    # followed by a prompt to delete an apt source. A promise with an
    # exception in it is not one.
    if [ "${ALLOW_SUDO:-1}" -eq 0 ]; then
      warn "left in place (--no-sudo). To remove it yourself:"
      warn "    sudo rm -- ${stale[*]}"
    elif can_ask && confirm "Remove ${#stale[@]} apt source file(s) listed above?"; then
      sudo rm -f -- "${stale[@]}"
      APT_UPDATED=0
    else
      warn "left in place. To remove it yourself: sudo rm -- ${stale[*]}"
    fi
  fi

  # pipx only. python3.12 is deliberately not named: on Ubuntu 24.04 it is the
  # system python3, and a line telling someone to remove it is how a desktop
  # gets uninstalled.
  apt_present pipx 2>/dev/null &&
    warn "pipx is still installed; this app no longer uses it (sudo apt remove pipx, if nothing else does)"
  return 0
}

# ------------------------------------------------------------------- checking

# The tray's own prerequisites, checked after anything was installed. Never
# fatal: the command line, the settings file and the self-check all work
# without a single one of these, so refusing to install the app over a missing
# tray icon would be the script taking more from the user than the fault did.
verify_bindings() {
  [ "${WANT_UI:-1}" -eq 1 ] || return 0
  if ! have_gtk_bindings; then
    # The one case that is a bug rather than a report: apt said it installed
    # them in this very run and python still cannot import them.
    if [ "${SYSTEM_INSTALLED:-0}" -eq 1 ]; then
      warn "the system python3 still has no GTK bindings after apt installed"
      warn "them in this run. That is a bug in this script -- please report it."
    else
      warn "no GTK bindings for the system python3: the tray applet will not"
      warn "start until they are installed. The asuvpn command line and"
      warn "'asuvpn selftest' work without them, and --no-ui stops this being"
      warn "mentioned at all."
    fi
    return 0
  fi
  /usr/bin/python3 - <<'PY' || {
import sys
import gi
missing = []
for name, version in (("Gtk", "3.0"), ("AyatanaAppIndicator3", "0.1"), ("Notify", "0.7")):
    try:
        gi.require_version(name, version)
    except ValueError:
        missing.append(f"{name} {version}")
if missing:
    print("missing typelibs: " + ", ".join(missing), file=sys.stderr)
    sys.exit(1)
PY
    warn "the system python3 has gi but is missing a typelib the tray needs;"
    warn "the command line is unaffected."
    return 0
  }
  say "GTK and AppIndicator bindings OK"
}

enable_extension() {
  command -v gnome-extensions >/dev/null || return 0
  grep -q ubuntu-appindicators <<<"$(gnome-extensions list --enabled 2>/dev/null)" && return 0
  # gnome-shell does not notice an extension installed moments ago, so this
  # lists nothing on the very run that installed it. Say so instead of
  # silently doing nothing and leaving the user without a tray icon.
  if ! grep -q ubuntu-appindicators <<<"$(gnome-extensions list 2>/dev/null)"; then
    [ "$NEEDS_RELOGIN" -eq 1 ] &&
      warn "the AppIndicator extension was just installed; log out and back in, then re-run this script"
    return 0
  fi
  say "enabling the AppIndicator GNOME extension (a dconf setting)"
  gnome-extensions enable ubuntu-appindicators@ubuntu.com 2>/dev/null ||
    warn "could not enable it; turn on AppIndicator in the Extensions app"
}

# ----------------------------------------------------------------------- main

# Sourced, not run, by tests/bootstrap-health.sh: the functions above are what
# it exercises, and nothing below should happen to the machine running it.
[ "${BASH_SOURCE[0]}" != "$0" ] && return 0

# Three phases, in the order of what they need, and NOT in the order of what
# matters. Each says what happened and returns; none can end the run.
#
# The EXIT trap that used to guard this is gone, with the aborts it reported.
# It turned any death in the dependency pass into "the dependency phase
# failed", and sent the reader to `--no-deps` -- a flag that skipped the
# sign-in tool as well, so following the advice produced an install that could
# never connect. What the trap was really for, a half-finished run that says
# nothing, is now the report at the end: it runs whatever happened.

# ----------------------------------------------------------------- phase one
# The system. Detected always, offered only with a yes, installed never
# without one -- and unable to stop phases two and three, neither of which
# needs a package manager, a network or a password.
phase_system() {
  local manager gaps polkit_pkg="" alsa_pkg="" tray_ext="" want=()
  gaps="$(missing_capabilities)"
  if [ -z "$gaps" ]; then
    STATUS_SYSTEM="already complete"
    say "no system package is missing -- nothing to install, no password needed"
    if [ "$WANT_UI" -eq 1 ]; then enable_extension; fi
    return 0
  fi

  manager="$(detect_manager || true)"
  report_missing "$manager"

  if [ "$ALLOW_SUDO" -eq 0 ]; then
    STATUS_SYSTEM="listed above, not offered (--no-sudo)"
    return 0
  fi
  # Only the apt path is exercised in CI, and a wrong package name run through
  # sudo on someone's machine is worse than a list they paste themselves.
  if [ "$manager" != "apt" ]; then
    STATUS_SYSTEM="listed above; automatic install is Debian/Ubuntu only"
    return 0
  fi
  if ! can_ask && [ "$ASSUME_YES" -eq 0 ]; then
    STATUS_SYSTEM="listed above; nobody was there to ask"
    warn "no terminal and no --yes, so nothing was installed."
    return 0
  fi
  if ! confirm "Install the packages listed above with apt (needs sudo)?"; then
    STATUS_SYSTEM="listed above, declined"
    warn "left alone. The command above installs them whenever you like, and"
    warn "nothing here has to be run again afterwards."
    return 0
  fi

  apt_refresh
  command -v pkexec >/dev/null || polkit_pkg="$(apt_first_available pkexec policykit-1 || true)"
  alsa_pkg="$(apt_first_available libasound2t64 libasound2 || true)"
  want=("${APT_CORE[@]}" "${APT_SIGNIN[@]}" "$polkit_pkg" "$alsa_pkg")
  if [ "$WANT_UI" -eq 1 ]; then
    want+=("${APT_UI[@]}")
    if ! have_tray_extension; then
      tray_ext="$(apt_first_available gnome-shell-ubuntu-extensions gnome-shell-extension-appindicator || true)"
      if [ -n "$tray_ext" ]; then want+=("$tray_ext"); fi
    fi
  fi
  if apt_install_missing "${want[@]}"; then
    STATUS_SYSTEM="installed with apt"
  else
    STATUS_SYSTEM="apt could not install everything -- see above"
  fi
  if [ -n "$tray_ext" ]; then NEEDS_RELOGIN=1; fi
  if [ "$WANT_UI" -eq 1 ]; then enable_extension; fi
  return 0
}

# ----------------------------------------------------------------- phase two
# The sign-in tool: $HOME only, no sudo, no package manager. Which is exactly
# why it runs whatever phase one did, including nothing at all. The old
# structure put this inside the dependency block, so `--no-deps` skipped it
# and a broken apt never reached it -- on the machine that reported this, both
# routes left a user with an app that could not sign in.
phase_signin() {
  if install_openconnect_sso; then
    STATUS_SIGNIN="ready"
  else
    STATUS_SIGNIN="not built -- see above"
  fi
  return 0
}

# --------------------------------------------------------------- phase three
# The app: ~/.local, nothing fetched, nothing needed from the phases above. It
# runs even when both of them failed, so a run always leaves something behind.
# The one phase whose failure is a real failure, and the only one that sets a
# non-zero exit status.
phase_app() {
  verify_bindings
  local ui_args=()
  if [ "$WANT_UI" -eq 1 ]; then
    say "installing the app, the launcher and the asuvpn command"
  else
    say "installing the app and the asuvpn command (--no-ui: no launcher)"
    ui_args=(--no-ui)
  fi
  SELFTEST_RC=0
  bash "$SRC_DIR/install.sh" --strict --server "$SERVER" \
       "${ui_args[@]+"${ui_args[@]}"}" \
       "${INSTALL_ARGS[@]+"${INSTALL_ARGS[@]}"}" || SELFTEST_RC=$?
  case "$SELFTEST_RC" in
    0) STATUS_APP="installed, self-check passed" ;;
    3) STATUS_APP="installed, self-check found problems" ;;
    *) STATUS_APP="FAILED (exit $SELFTEST_RC)"; return "$SELFTEST_RC" ;;
  esac
  return 0
}

# Printed whatever happened, which is the point: the old script announced
# "done" over a failed phase, or said nothing at all when one aborted.
final_report() {
  printf '\n'
  say "what this run did"
  printf '\n'
  printf '      system packages   %s\n' "$STATUS_SYSTEM"
  printf '      sign-in tool      %s\n' "$STATUS_SIGNIN"
  printf '      the app           %s\n' "$STATUS_APP"
  printf '\n'
  if [ "$WANT_UI" -eq 0 ]; then
    printf '      (--no-ui: the tray applet was not set up, and its packages\n       are not in the list above.)\n\n'
  fi
  if [ "$ALLOW_SUDO" -eq 0 ]; then
    printf '      (--no-sudo: sudo was not used, and was not offered.)\n\n'
  fi
  if [ "$DEPRECATED_NO_DEPS" -eq 1 ]; then
    printf '      --no-deps now means --no-sudo, and nothing else: the sign-in\n'
    printf '      tool it used to skip is built either way, since it only ever\n'
    printf '      writes to your home directory.\n\n'
  fi
  if [ "$NEEDS_RELOGIN" -eq 1 ]; then
    printf '      The AppIndicator extension was just installed: log out and\n       back in before the tray icon can appear.\n\n'
  fi
  return 0
}

phase_system
phase_signin
APP_RC=0
phase_app || APP_RC=$?
final_report

if [ "$APP_RC" -ne 0 ]; then
  warn "the app did not install. Nothing above needs to be undone; fix what"
  warn "install.sh reported and run this script again."
  exit "$APP_RC"
fi

# Everything the app needs that is still absent, asked once more now that the
# phases have had their turn. `asuvpn` and `asuvpn selftest` exist either way.
REMAINING="$(missing_capabilities)"
if [ -n "$REMAINING" ] || [ "$STATUS_SIGNIN" != "ready" ]; then
  if [ -n "$REMAINING" ]; then
    # Listed again, as it is *now*. The list phase one printed was what this
    # machine was missing before anything ran, so pointing back at it after a
    # successful install names packages that are no longer missing -- and the
    # reader cannot tell which. Asking again costs one dpkg query per package
    # and is the only answer that is true when it is read.
    report_missing "$(detect_manager || true)"
  fi
  cat <<EOF
  The command line is installed and works now:

      asuvpn selftest       # what this machine still needs, checked live
      asuvpn --version

  Connecting needs what is listed above. Install it in your own time -- this
  script does not have to be run again afterwards.

EOF
  exit 0
fi

if [ "$SELFTEST_RC" -eq 3 ]; then
  warn "installed, but the self-check above found problems -- this is not a"
  warn "working install yet. 'asuvpn selftest' repeats the report. If it names"
  warn "openconnect-sso, './bootstrap.sh --reset' rebuilds that from nothing."
  exit 1
fi

if [ "$WANT_UI" -eq 1 ]; then
  printf '  Launch "ASU VPN" from the Activities overview, or from a terminal:\n\n'
else
  printf '  Installed as a command line only (--no-ui):\n\n'
fi
cat <<EOF
      asuvpn connect        # sign in and connect
      asuvpn status         # what state is it in
      asuvpn disconnect

      asuvpn selftest       # check this install against this machine

  Nothing else to set up: signing in happens in your browser, on ASU's own
  login page with Duo, and no password is stored anywhere.

  The one exception is if you have told openconnect-sso a username, so it can
  fill that page in for you. It then wants the matching password in your login
  keyring, and this applet will not guess a blank one. "asuvpn selftest" says
  so plainly if that applies to you; this is how to store it:

      openconnect-sso --server $SERVER --user YOUR_ASURITE --authenticate=shell

EOF
