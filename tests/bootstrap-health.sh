#!/usr/bin/env bash
# bootstrap.sh decides whether to rebuild the sign-in tool by asking whether it
# works. These cases are the ones that decision got wrong: an OS upgrade
# removes the interpreter an environment was built on and leaves the console
# script behind, so "is the file there" says yes over an install that cannot
# start. Hermetic: fake environments in a scratch directory, no network, no
# sudo, nothing outside it touched. Needs only a python3.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAILED=0
FAILED_FLAG="$T/.a-check-failed"
check() {                        # $1 description, rest: command that must succeed
  local what="$1"; shift
  if "$@"; then echo "  ok   $what"; return 0; fi
  echo "  FAIL $what"
  FAILED=1
  # Also on disk, because some cases below run inside ( ... ) to keep their
  # function stubs local, and a variable set in a subshell is gone when it
  # ends. A suite that cannot be failed from inside a subshell reports "all
  # passed" over real failures, which is worse than having no suite: this was
  # live for exactly one commit and caught by a deliberately broken case.
  : > "$FAILED_FLAG"
  return 0
}
no() { ! "$@"; }

# shellcheck source=bootstrap.sh
. "$HERE/../bootstrap.sh"
set +e  # the functions under test report by status; this script asserts on it
PY3="$(command -v python3)"

# A minimal "environment": bin/python, a console script, and (optionally) the
# two modules sso_healthy imports, made importable through PYTHONPATH.
mkenv() {                        # $1 name, $2 interpreter-kind: ok | missing-modules | dangling | stub
  local d="$T/$1" kind="$2"
  mkdir -p "$d/bin" "$d/mods"
  case "$kind" in
    dangling) ln -s "$T/nonexistent/python3" "$d/bin/python" ;;
    *)        ln -s "$PY3" "$d/bin/python" ;;
  esac
  case "$kind" in
    stub) printf '#!/bin/sh\n'"'''exec' /x/python \"\$0\" \"\$@\"\n' '''"'\n' > "$d/bin/openconnect-sso" ;;
    *)    printf '#!%s\nprint(1)\n' "$d/bin/python" > "$d/bin/openconnect-sso" ;;
  esac
  chmod +x "$d/bin/openconnect-sso"
  echo "$d/bin/openconnect-sso"
}
withmods() { mkdir -p "$T/mods"; : > "$T/mods/openconnect_sso.py"; : > "$T/mods/pkg_resources.py"; }
nomods()   { rm -rf "$T/mods"; mkdir -p "$T/mods"; }

echo "sso_healthy"
withmods; export PYTHONPATH="$T/mods"
check "a working environment is healthy"            sso_healthy "$(mkenv good ok)"
check "a console script behind uv's sh stub still resolves" sso_healthy "$(mkenv stub stub)"
nomods
check "THE UPGRADE CASE: interpreter exists, modules gone -> unhealthy" no sso_healthy "$(mkenv gone missing-modules)"
withmods
check "an interpreter that no longer exists -> unhealthy" no sso_healthy "$(mkenv dangling dangling)"
check "a script that does not exist -> unhealthy"        no sso_healthy "$T/nope"
# Raises rather than being absent: a host python may ship the real one.
echo 'raise ImportError("no pkg_resources")' > "$T/mods/pkg_resources.py"
check "setuptools without pkg_resources -> unhealthy"    no sso_healthy "$(mkenv nopkg ok)"
unset PYTHONPATH

echo "have_openconnect"
# A Debian user's PATH has no sbin. Skipped on a machine with no openconnect at
# all, where there is nothing for the lookup to find.
if [ -x /usr/sbin/openconnect ] || [ -x /sbin/openconnect ]; then
  SAVED="$PATH"; PATH=/usr/bin:/bin
  # shellcheck disable=SC2016  # expanded by the inner shell, on purpose
  check "openconnect in /usr/sbin counts although PATH lacks it" \
    bash -c 'p=$1; set --; . "$p"; have_openconnect' _ "$HERE/../bootstrap.sh"
  PATH="$SAVED"
fi

echo "apt_present (multiarch)"
# dpkg-query answers once per architecture; stubbed so no real dpkg is needed.
# shellcheck disable=SC2329  # called by apt_present, which shellcheck cannot see
dpkg-query() { printf 'installed\ninstalled\n'; }
check "a library installed for two architectures counts as present" apt_present libgl1
# shellcheck disable=SC2329
dpkg-query() { printf 'not-installed\n'; }
check "a package that is not installed does not"  no apt_present libgl1
unset -f dpkg-query

echo "retire_legacy"
can_ask() { return 0; }
confirm() { return 1; }
export HOME="$T/home" PIPX_HOME="$T/pipx" APT_SOURCES_DIR="$T/apt"
mkdir -p "$HOME/.local/bin" "$PIPX_HOME/venvs/openconnect-sso" "$PIPX_HOME/venvs/other" "$APT_SOURCES_DIR"
: > "$PIPX_HOME/venvs/openconnect-sso/pipx_metadata.json"
: > "$PIPX_HOME/venvs/other/pipx_metadata.json"
ln -s "$T/uv-tool/openconnect-sso" "$HOME/.local/bin/openconnect-sso"
: > "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"
: > "$APT_SOURCES_DIR/google-chrome.sources"
SUDO_LOG="$T/sudo.log"; : > "$SUDO_LOG"
sudo() { echo "$*" >> "$SUDO_LOG"; command rm "${@:2}" 2>/dev/null; return 0; }
retire_legacy >/dev/null 2>&1
check "the old pipx environment for this package is removed" no test -e "$PIPX_HOME/venvs/openconnect-sso"
check "another pipx package is left alone"           test -e "$PIPX_HOME/venvs/other"
check "uv's console script link is not unlinked"     test -L "$HOME/.local/bin/openconnect-sso"
check "declining leaves the apt source in place"     test -e "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"
check "...and runs nothing as root"                  test ! -s "$SUDO_LOG"
confirm() { return 0; }
retire_legacy >/dev/null 2>&1
check "accepting removes the deadsnakes source"      no test -e "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"
check "an unrelated apt source is never touched"     test -e "$APT_SOURCES_DIR/google-chrome.sources"
can_ask() { return 1; }
: > "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"
retire_legacy >/dev/null 2>&1
check "--yes never removes a third-party apt source"  test -e "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"

# --no-sudo is a promise about the whole run, not about phase one. This is the
# third place the script uses sudo and it lives in phase *two*, so the flag
# used to leave it uncovered: "do not touch my system" could still be followed
# by a prompt to delete an apt source.
can_ask() { return 0; }
confirm() { return 0; }          # would say yes, if it were ever asked
: > "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"
: > "$SUDO_LOG"
ALLOW_SUDO=0
retire_legacy >/dev/null 2>&1
check "--no-sudo leaves the apt source alone"        test -e "$APT_SOURCES_DIR/deadsnakes-ubuntu-ppa-noble.sources"
check "...without invoking sudo even once"           test ! -s "$SUDO_LOG"
ALLOW_SUDO=1
can_ask() { return 0; }
if grep -q 'python3.12' <<<"$(retire_legacy 2>&1)"; then
  echo "  FAIL never advise removing python3.12"; FAILED=1; : > "$FAILED_FLAG"
else
  echo "  ok   never advises removing python3.12 (it is the system python on 24.04)"
fi

echo "ensure_uv: the user's choice"
export HOME="$T/uvhome"; mkdir -p "$HOME"
CURL_LOG="$T/curl.log"; INST_LOG="$T/installer.log"
reset_uv() { rm -rf "$HOME/.local" "$CURL_LOG" "$INST_LOG"; mkdir -p "$HOME"; }
# A stand-in for curl that "downloads" an installer which records its
# environment and makes a uv reporting $FAKE_UV_VERSION.
# shellcheck disable=SC2329  # called by install_uv_official
curl() {
  local out="" url=""
  while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; http*) url="$1"; shift ;; *) shift ;; esac; done
  echo "$url" >> "$CURL_LOG"
  cat > "$out" <<INSTEOF
#!/bin/sh
echo "UNMANAGED=\$UV_UNMANAGED_INSTALL NOPATH=\$UV_NO_MODIFY_PATH" >> "$INST_LOG"
mkdir -p "\$UV_UNMANAGED_INSTALL"
printf '#!/bin/sh\necho "uv %s (fake)"\n' "$FAKE_UV_VERSION" > "\$UV_UNMANAGED_INSTALL/uv"
chmod +x "\$UV_UNMANAGED_INSTALL/uv"
INSTEOF
}
find_uv() { return 1; }               # a machine with no uv
FAKE_UV_VERSION=9.9.9

reset_uv; ASSUME_YES=0
check "no terminal and no --yes: the answer is manual"        test "$(ask_uv_choice </dev/null 2>/dev/null)" = manual
ASSUME_YES=1
check "--yes: the answer is install"                          test "$(ask_uv_choice 2>/dev/null)" = install
ASSUME_YES=0

ask_uv_choice() { echo manual; }
# shellcheck disable=SC2218  # defined by the sourced bootstrap.sh; stubbed again further down
( ensure_uv ) >"$T/out.txt" 2>&1; rc=$?
check "choosing to install it yourself stops the run"         test "$rc" -ne 0
check "...and tells you how, with the official installer"     grep -q 'astral.sh/uv/install.sh' "$T/out.txt"
check "...and where every other option is listed"             grep -q 'docs.astral.sh' "$T/out.txt"
check "...and downloads nothing at all"                       test ! -e "$CURL_LOG"

ask_uv_choice() { echo install; }
reset_uv
# shellcheck disable=SC2218  # defined by the sourced bootstrap.sh; stubbed again further down
( ensure_uv; echo "UV=$UV" > "$T/uvvar.txt" ) >/dev/null 2>&1; rc=$?
check "choosing the official installer succeeds"              test "$rc" -eq 0
check "...fetching uv's own installer URL"                    grep -qx 'https://astral.sh/uv/install.sh' "$CURL_LOG"
check "...into ~/.local/bin, with PATH editing off"           grep -qx "UNMANAGED=$HOME/.local/bin NOPATH=1" "$INST_LOG"
check "...and uv is where ensure_uv says it is"               grep -qx "UV=$HOME/.local/bin/uv" "$T/uvvar.txt"
check "...touching no shell startup file"                     test ! -e "$HOME/.bashrc" -a ! -e "$HOME/.profile" -a ! -e "$HOME/.zshrc"

reset_uv; FAKE_UV_VERSION=0.1.0
# shellcheck disable=SC2218  # defined by the sourced bootstrap.sh; stubbed again further down
( ensure_uv ) >"$T/out.txt" 2>&1; rc=$?
check "an installed uv that is too old is refused"            test "$rc" -ne 0
FAKE_UV_VERSION=9.9.9

reset_uv
# shellcheck disable=SC2329
find_uv() { echo "$T/present-uv"; }
printf '#!/bin/sh\necho "uv 9.9.9"\n' > "$T/present-uv"; chmod +x "$T/present-uv"
ask_uv_choice() { echo "ASKED" >> "$T/asked.log"; echo install; }
rm -f "$T/asked.log"
# shellcheck disable=SC2218  # defined by the sourced bootstrap.sh; stubbed again further down
( ensure_uv ) >/dev/null 2>&1
check "a uv that is already there is used without asking"     test ! -e "$T/asked.log"
check "...and nothing is downloaded"                          test ! -e "$CURL_LOG"
unset -f curl find_uv ask_uv_choice
export HOME="$T/home"

echo "install.sh: exit status of the closing self-check"
# The self-check finding problems is advisory by default -- installing before
# bootstrap.sh has run is a legitimate order, and a bare CI runner has no
# openconnect -- so it must not turn into a failed install. --strict is how a
# caller asks for the verdict. Run against a copy whose self-check always fails.
INSTSRC="$T/instsrc"; mkdir -p "$INSTSRC"
cp "$HERE"/../asuvpn-tray "$HERE"/../asuvpn-helper "$HERE"/../asuvpn-notify \
   "$HERE"/../asuvpn_contract.py "$HERE"/../asuvpn.svg "$HERE"/../install.sh "$INSTSRC/"
printf '#!/bin/sh\nexit 1\n' > "$INSTSRC/asuvpn-selftest"; chmod +x "$INSTSRC/asuvpn-selftest"
run_install() {                  # $@ = install.sh flags; sets RC
  rm -rf "$T/ihome"; mkdir -p "$T/ihome"
  env -i HOME="$T/ihome" PATH="$PATH" bash "$INSTSRC/install.sh" "$@" >/dev/null 2>&1; RC=$?
}
run_install
check "a failing self-check does not fail the install"          test "$RC" -eq 0
run_install --strict
check "--strict turns the same failure into exit 3"             test "$RC" -eq 3
printf '#!/bin/sh\nexit 0\n' > "$INSTSRC/asuvpn-selftest"
run_install --strict
check "--strict with a passing self-check is exit 0"            test "$RC" -eq 0

echo "ordering: when the old pipx environment goes"
# A fake uv that records whether the old environment still existed at the
# moment it was asked to build, then builds a working one.
PIPXENV="$PIPX_HOME/venvs/openconnect-sso"
FAKEUV="$T/fakeuv"
cat > "$FAKEUV" <<UVEOF
#!/bin/sh
case "\$1 \$2" in
  "tool dir") echo "$HOME/.local/bin" ;;
  "tool install")
    if [ -e "$PIPXENV" ]; then echo "old-env-present" >> "$T/order.log"; else echo "old-env-absent" >> "$T/order.log"; fi
    mkdir -p "$T/uvtool/bin"; ln -sf "$PY3" "$T/uvtool/bin/python"
    printf '#!/bin/sh\n' > "$T/uvtool/bin/openconnect-sso"; chmod +x "$T/uvtool/bin/openconnect-sso"
    ln -sfn "$T/uvtool/bin/openconnect-sso" "$HOME/.local/bin/openconnect-sso" ;;
esac
UVEOF
chmod +x "$FAKEUV"
ensure_uv() { UV="$FAKEUV"; }
PIPX_CALLS="$T/pipx.log"
# shellcheck disable=SC2329
pipx() { echo "$*" >> "$PIPX_CALLS"; command rm -rf "$PIPXENV"; command rm -f "$HOME/.local/bin/openconnect-sso"; }
confirm() { return 1; }
rm -rf "$APT_SOURCES_DIR"; mkdir -p "$APT_SOURCES_DIR"
withmods; export PYTHONPATH="$T/mods"; SAVED_PATH="$PATH"; PATH=/usr/bin:/bin

reset_world() {                  # $1 = kind of the old pipx env: dangling | ok
  rm -rf "$PIPX_HOME" "$T/uvtool" "$HOME/.local/bin/openconnect-sso" "$T/order.log" "$PIPX_CALLS"
  mkdir -p "$PIPX_HOME/venvs"
  mkenv "pipx/venvs/openconnect-sso" "$1" >/dev/null
  : > "$PIPXENV/pipx_metadata.json"
  ln -s "$PIPXENV/bin/openconnect-sso" "$HOME/.local/bin/openconnect-sso"
}

RESET=0; reset_world dangling
install_openconnect_sso >/dev/null 2>&1
check "a DEAD old environment is gone before uv builds"   grep -qx old-env-absent "$T/order.log"
check "...removed with pipx while pipx's link was still its own" grep -q 'uninstall openconnect-sso' "$PIPX_CALLS"
check "...and the new install is the one now linked"      sso_healthy "$HOME/.local/bin/openconnect-sso"

RESET=1; reset_world ok
install_openconnect_sso >/dev/null 2>&1
check "a WORKING old environment is still there when uv builds" grep -qx old-env-present "$T/order.log"
check "...and removed once the new one is verified"       no test -e "$PIPXENV"
check "...WITHOUT pipx, which would unlink uv's script"   test ! -e "$PIPX_CALLS"
check "...so uv's console script survives"                sso_healthy "$HOME/.local/bin/openconnect-sso"

RESET=0; reset_world ok
UV_FETCHED=0; ensure_uv() { UV_FETCHED=1; UV="$FAKEUV"; }
install_openconnect_sso >/dev/null 2>&1
check "a working install with no reset is left entirely alone" test -e "$PIPXENV"
check "...and uv is never asked to build"                 test ! -e "$T/order.log"
check "...and uv is not even downloaded to find that out" test "$UV_FETCHED" -eq 0
ensure_uv() { UV="$FAKEUV"; }
PATH="$SAVED_PATH"; unset PYTHONPATH; unset -f pipx


# The one principle, asserted: a phase that cannot do its work says so and
# lets the next one run. Every case below is a way the old script ended the
# run early instead.

echo "apt_refresh: a broken third-party repository is not this project's fault"
# The real report: one dead NodeSource repo for an end-of-life Node, on a
# machine whose Ubuntu archives were perfectly fine. apt-get update exits 100,
# and under set -e that used to kill bootstrap before it installed anything at
# all -- including the two phases that never touch apt.
(
  # shellcheck disable=SC2329  # called by apt_refresh, which shellcheck cannot see
  sudo() {
    printf "E: The repository 'https://deb.nodesource.com/node_18.x jammy Release' no longer has a Release file.\n" >&2
    return 100
  }
  APT_UPDATED=0; rc=0
  apt_refresh >"$T/refresh.out" 2>"$T/refresh.err" || rc=$?
  check "a failing 'apt-get update' is NOT fatal"         test "$rc" -eq 0
  check "...it names the repository that actually failed" grep -q nodesource "$T/refresh.err"
  check "...and says the failure is not this project's"   grep -q "none of them is this project" "$T/refresh.err"
  check "...and does not re-run update after a failure"   test "$APT_UPDATED" -eq 1
  # The assertion above is on a return code, and this harness runs with set +e
  # -- so it would still pass against a version that aborts the script. The
  # production condition is set -e, which is what actually killed bootstrap on
  # the machine that reported this, so it is asserted directly: run the real
  # thing under set -e and see whether the next line is ever reached.
  rm -f "$T/alive.txt"
  # Its own bash, not a subshell. Two traps are in the way of doing this the
  # obvious way, and an earlier version of this assertion fell into both:
  #
  #   `( set -e; ... ) || true` does not test set -e at all. A subshell that is
  #   an operand of || runs with errexit suppressed *inside* it, so the inner
  #   `set -e` changes nothing and the assertion passes against the very code
  #   it is meant to catch.
  #
  #   APT_UPDATED must start at 0, or the call short-circuits on "already
  #   refreshed" and never reaches the command that fails.
  #   `. "$1"` inherits the caller's positional parameters, so bootstrap's own
  #   option parser sees the path it was handed and dies on "unknown option".
  #   `set --` clears them first.
  bash -c '
    set -euo pipefail
    src="$1"; out="$2"; set --
    . "$src"
    sudo() { printf "E: dead repo\n" >&2; return 100; }
    APT_UPDATED=0
    apt_refresh >/dev/null 2>&1
    echo alive > "$out"
  ' _ "$HERE/../bootstrap.sh" "$T/alive.txt" >/dev/null 2>&1 || true
  check "...and UNDER set -e the next line still runs"    test -f "$T/alive.txt"
)

echo "apt_install_missing: reports a failure, never exits on one"
(
  # shellcheck disable=SC2329  # both are called by apt_install_missing
  apt_present() { return 1; }
  # shellcheck disable=SC2329
  sudo() { case "${2:-}" in update) return 0 ;; *) return 100 ;; esac; }
  rc=0
  apt_install_missing somepkg >/dev/null 2>&1 || rc=$?
  check "a failed apt install returns non-zero"           test "$rc" -ne 0
  check "...and does not claim it installed anything"     test "${SYSTEM_INSTALLED:-0}" -eq 0
)
(
  # shellcheck disable=SC2329
  apt_present() { return 1; }
  # shellcheck disable=SC2329
  sudo() { return 0; }
  apt_install_missing somepkg >/dev/null 2>&1
  check "a successful install records that it happened"   test "$SYSTEM_INSTALLED" -eq 1
)

echo "--no-ui removes the tray's requirements rather than hiding them"
# shellcheck disable=SC2329  # every one is called by missing_capabilities
stub_caps() {
  have_gtk_bindings()   { return 1; }
  have_openconnect()    { return 1; }
  have_pkexec()         { return 1; }
  have_tray_extension() { return 1; }
}
(
  stub_caps; WANT_UI=1
  got="$(missing_capabilities | tr '\n' ' ')"
  check "with the UI wanted, gtk is required"             grep -q gtk <<<"$got"
  check "...and so is the GNOME tray extension"           grep -q tray-extension <<<"$got"
  check "...and openconnect, which is never optional"     grep -q openconnect <<<"$got"
)
(
  stub_caps; WANT_UI=0
  got="$(missing_capabilities | tr '\n' ' ')"
  check "with --no-ui, gtk is not required"               no grep -q gtk <<<"$got"
  check "...nor the GNOME tray extension"                 no grep -q tray-extension <<<"$got"
  check "...but openconnect still is"                     grep -q openconnect <<<"$got"
  check "...and so is a way to reach root"                grep -q pkexec <<<"$got"
)
(
  # Qt is what signs in, not what draws a tray icon, so --no-ui must not drop
  # it: openconnect-sso's 'hidden' browser mode needs saved credentials and is
  # not a headless path.
  # shellcheck disable=SC2329  # called by apt_gaps
  apt_present() { return 1; }
  WANT_UI=0; got="$(apt_gaps | tr '\n' ' ')"
  check "--no-ui keeps the Qt sign-in libraries"          grep -q libnss3 <<<"$got"
  check "...and openconnect"                              grep -q openconnect <<<"$got"
  check "...but drops the GTK bindings"                   no grep -q python3-gi <<<"$got"
  WANT_UI=1; got="$(apt_gaps | tr '\n' ' ')"
  check "without --no-ui the GTK bindings are back"       grep -q python3-gi <<<"$got"
)

echo "report_missing explains what each gap is for"
(
  stub_caps; WANT_UI=1
  report_missing apt >/dev/null 2>"$T/report.err"
  check "it says what the tray packages are for"          grep -q "tray applet" "$T/report.err"
  check "...marks the tunnel itself as required"          grep -q "required" "$T/report.err"
  check "...offers --no-ui when the tray is listed"       grep -q -- "--no-ui" "$T/report.err"
  check "...and says the sign-in tool never needs sudo"   grep -q "never needs sudo" "$T/report.err"
)
(
  stub_caps; WANT_UI=0
  report_missing apt >/dev/null 2>"$T/report2.err"
  check "with --no-ui it does not offer --no-ui again"    no grep -q -- "--no-ui" "$T/report2.err"
)

echo "flags: one meaning each"
flagval() {                      # $1 variable to print, rest: the command line
  local var="$1"; shift
  bash -c 'src="$1"; shift; . "$src" "$@" >/dev/null 2>&1; eval printf "%s" \"\$'"$var"'\"' \
    _ "$HERE/../bootstrap.sh" "$@"
}
check "the UI is on by default"                           test "$(flagval WANT_UI)" = 1
check "--no-ui turns it off"                              test "$(flagval WANT_UI --no-ui)" = 0
check "--cli is the same switch"                          test "$(flagval WANT_UI --cli)" = 0
check "by default sudo may be offered"                    test "$(flagval ALLOW_SUDO)" = 1
check "--no-sudo turns that off"                          test "$(flagval ALLOW_SUDO --no-sudo)" = 0
check "--no-system-packages is kept as a name for it"     test "$(flagval ALLOW_SUDO --no-system-packages)" = 0
check "--no-deps still works, as the same thing"          test "$(flagval ALLOW_SUDO --no-deps)" = 0
check "...and is marked so the run can say so"            test "$(flagval DEPRECATED_NO_DEPS --no-deps)" = 1
check "...while --no-sudo is not marked deprecated"       test "$(flagval DEPRECATED_NO_DEPS --no-sudo)" = 0
check "--server still carries its value"                  test "$(flagval SERVER --server vpn.example.edu)" = vpn.example.edu

echo
if [ "$FAILED" -eq 0 ] && [ ! -e "$FAILED_FLAG" ]; then
  echo "bootstrap-health: all passed"
else
  echo "bootstrap-health: FAILED"; exit 1
fi
