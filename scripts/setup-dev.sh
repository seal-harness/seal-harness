#!/usr/bin/env bash
# Install the tools the seal-harness developer path needs, without Nix.
#
#   ./scripts/setup-dev.sh                  # install what is missing
#   ./scripts/setup-dev.sh --print          # show the plan, install nothing
#   ./scripts/setup-dev.sh --with ollama    # opt-in extras
#
# It detects the platform, probes each tool, and installs what is missing with
# that platform's package manager: Homebrew on macOS, apt-get + GHCup + the
# official Node tarball on Ubuntu 24.04. Every step is reported on stderr, one
# line per step, so `2> plan.txt` captures the plan (`> plan.txt` captures
# nothing: stdout is not used). The script never edits a shell rc file — the
# `export` lines it prints are output, for you to paste.
#
# TEST-ONLY seam: SEAL_SETUP_OS_RELEASE overrides the /etc/os-release path the
# Linux platform check reads. It exists so the test suite can exercise the
# Ubuntu path on any host. It is not a supported way to run this script and no
# developer needs to set it.
#
# Trust model (design §8.5) — read before running:
#   * The GHCup bootstrap is fetched over HTTPS and piped to `sh`, running as
#     you: `curl … https://get-ghcup.haskell.org | sh`. It is the installer
#     GHCup documents on haskell.org, and its integrity rests on TLS to
#     get-ghcup.haskell.org and then to downloads.haskell.org — upstream's
#     bootstrap checks no published checksum for the ghcup binary itself. It is
#     not a root shell, but it is a network-to-shell pipe, and it is named as
#     such here. The script wraps it in `env -i` (keeping only PATH and HOME)
#     so no inherited variable — a proxy, a CA bundle, a GHCup relocation or
#     rc-edit switch — can redirect it, and it runs as you, not through sudo.
#   * Node's SHA256 check is transport integrity, not authenticity: the digest
#     comes from SHASUMS256.txt on the same host over the same TLS connection.
#   * sudo is used only for apt-get, with package names from this script's own
#     fixed table. No environment value or command-line argument reaches
#     sudo's argv.
#   * Never: an edit to any shell rc file, anything under ~/.seal, or any
#     secret read, printed or stored.
#
# Written for bash 3.2 — that is what macOS ships as /bin/bash, so no
# associative arrays, no ${var,,}, no mapfile.
set -euo pipefail

PROG="${0##*/}"

# The PATH this script was invoked with. The `export` lines printed at the end
# are compared against this snapshot, not against the PATH the script builds
# for itself: each platform branch prepends its tool directories so the probes
# and installs in this same invocation can find them, and a live check would
# find them already there and print nothing (design §8.4).
PATH0="$PATH"

# ── CLI state ───────────────────────────────────────────────────────────────
PRINT=0            # --print / -n: probe, report, install nothing
WITH_SEEN=0        # was --with given at all?
WITH=""            # the normalised, validated --with list (comma-joined)

# The opt-in extras are a closed list (design §8.1). `--with` is matched against
# it and never passed through to a command.
WITH_ALLOWED_NAMES="ollama agent-browser engram codegraph"

# ── output helpers ──────────────────────────────────────────────────────────
# Colour only when stderr is a terminal, so piped/CI output stays clean — the
# same rule scripts/install.sh follows.
if [ -t 2 ]; then
  C_DIM=$'\033[2m'; C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'
  C_YEL=$'\033[33m'; C_RST=$'\033[0m'
else
  C_DIM=''; C_RED=''; C_GRN=''; C_YEL=''; C_RST=''
fi

# Every line of the report goes to stderr, and stdout stays empty.
#
#   <tag padded to 7> <tool padded to 11>  <reason or command>
#
# The tag vocabulary is closed (design §8.4): [skip] [brew] [apt] [ghcup]
# [node] [npm] [with] [note] [fail], and [would] in --print mode. [note] is an
# annotation line: it is printed immediately before the step line it explains
# and counts for nothing.
emit() { # tag name detail
  local colour
  case "$1" in
    "[fail]")  colour="$C_RED" ;;
    "[skip]")  colour="$C_DIM" ;;
    "[note]")  colour="$C_YEL" ;;
    "[would]") colour="$C_DIM" ;;
    *)         colour="$C_GRN" ;;
  esac
  printf '%s%-7s%s %-11s  %s\n' "$colour" "$1" "$C_RST" "$2" "$3" >&2
}

# ── counting ────────────────────────────────────────────────────────────────
# Only step lines count: [fail] -> failed; [skip] -> skipped; [brew] [apt]
# [ghcup] [node] [npm] [with] -> installed. [note] and [would] never count.
# The one exception is a --with request answered by a [note] (Ollama on Ubuntu,
# engram/codegraph anywhere): requested but not installed, so it counts as one
# skipped with no [with] line. That rule lands with the --with work (WU-5d);
# the note/fail helpers below are the hooks it uses.
COUNT_INSTALLED=0
COUNT_SKIPPED=0
COUNT_FAILED=0
FAILED_LINES=""     # one line per failure, for the trailing Failed: block

step_found() { # name what path  -> `found <what> at <path>`, counted skipped
  step_skip "$1" "found $2 at $3"
}

step_skip() { # name reason
  COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
  emit "[skip]" "$1" "$2"
}

step_note() { # name detail  — an annotation, never counted
  emit "[note]" "$1" "$2"
}

# A step that would run, without running it: the --print form of step_install.
step_would() { # name cmd...
  local name="$1"
  shift
  emit "[would]" "$name" "$*"
}

# Run one install command with its output streamed to stderr as it runs (no
# capture file), then report the step. The line is printed AFTER the command so
# that a failure can say "see the output above" — and so that a failed step
# still produces exactly one step line, tagged [fail].
step_install() { # tag name cmd...
  local tag="$1"
  local name="$2"
  shift 2
  if [ "$PRINT" -eq 1 ]; then
    step_would "$name" "$@"
    return 0
  fi
  local rc=0
  "$@" >&2 || rc=$?
  if [ "$rc" -eq 0 ]; then
    COUNT_INSTALLED=$((COUNT_INSTALLED + 1))
    emit "$tag" "$name" "$*"
  else
    COUNT_FAILED=$((COUNT_FAILED + 1))
    emit "[fail]" "$name" "$* exited $rc"
    FAILED_LINES="${FAILED_LINES}  $(printf '%-7s' "$name") $* exited $rc (see the output above)"$'\n'
  fi
  # A failure must not abort the run: the remaining steps still run, and the
  # exit code at the end reports the failure.
  return 0
}

# A failure that is not an exited install command — a missing package manager,
# say. Counted and reported; the caller decides whether to go on.
step_fail() { # name reason
  COUNT_FAILED=$((COUNT_FAILED + 1))
  emit "[fail]" "$1" "$2"
}

summary() {
  if [ "$PRINT" -eq 1 ]; then
    # No Installed/failed counts in a dry run; the skipped count survives so a
    # dry run can still be asserted.
    printf 'Dry run — nothing was installed. skipped %d.\n' "$COUNT_SKIPPED" >&2
    return 0
  fi
  printf 'Installed %d, skipped %d, failed %d.\n' \
    "$COUNT_INSTALLED" "$COUNT_SKIPPED" "$COUNT_FAILED" >&2
  failed_block
}

failed_block() {
  [ -n "$FAILED_LINES" ] || return 0
  printf '\nFailed:\n' >&2
  printf '%s' "$FAILED_LINES" >&2
}

usage_error() { # message
  printf '%s: %s\n' "$PROG" "$*" >&2
  exit 1
}

usage() {
  # printf, not `cat` — and a literal newline, not `\n`: the script's external
  # commands are limited to uname, curl, tar and shasum/sha256sum (design §8),
  # and the test sandbox's PATH holds nothing else.
  printf '%s\n' \
    'Install the tools the seal-harness developer path needs, without Nix.' \
    '' \
    'Usage: setup-dev.sh [--print] [--with <tool>[,<tool>...]] [--help]' \
    '' \
    'Options:' \
    '  --print, -n         Probe what is installed and print the plan, tagged' \
    '                      [would], instead of running the install commands.' \
    '  --with <list>       Opt-in extras, comma-separated. One or more of:' \
    '                        ollama, agent-browser, engram, codegraph' \
    '  --help, -h          Show this help.' \
    '' \
    'The report goes to stderr; stdout is not used. `2>&1 | tee plan.txt` keeps' \
    'a copy. The script never edits your shell rc files — it prints the export' \
    'lines to add, and you paste them.' >&2
}

# ── --with ──────────────────────────────────────────────────────────────────
with_allowed_list() { # the closed list, as printed
  local out="" n
  for n in $WITH_ALLOWED_NAMES; do
    out="${out:+$out, }$n"
  done
  printf '%s' "$out"
}

with_is_allowed() {
  case " $WITH_ALLOWED_NAMES " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# Normalise and validate --with: split on commas, trim, drop empty tokens,
# dedupe, then check every remaining name against the closed list. Runs BEFORE
# platform detection and before any step, so an unknown name exits 1 with
# nothing run on either platform (design §8.1).
normalise_with() {
  [ "$WITH_SEEN" -eq 1 ] || return 0
  local rest="$WITH_LIST" token seen="" normalised=""
  while :; do
    case "$rest" in
      *,*) token="${rest%%,*}"; rest="${rest#*,}" ;;
      *)   token="$rest"; rest="" ;;
    esac
    # Trim leading/trailing whitespace. bash 3.2 has no ${var//pattern/}, so
    # this is the parameter-expansion form.
    token="${token#"${token%%[![:space:]]*}"}"
    token="${token%"${token##*[![:space:]]}"}"
    if [ -n "$token" ]; then
      if ! with_is_allowed "$token"; then
        usage_error "unknown --with name: $token (allowed: $(with_allowed_list))"
      fi
      case ",$seen," in
        *",$token,"*) ;;  # a duplicate: already in the list
        *) seen="${seen:+$seen,}$token"
           normalised="${normalised:+$normalised,}$token" ;;
      esac
    fi
    [ -n "$rest" ] || break
  done
  if [ -z "$normalised" ]; then
    usage_error "--with needs at least one tool name (allowed: $(with_allowed_list))"
  fi
  WITH="$normalised"
}

# ── argument parsing ────────────────────────────────────────────────────────
WITH_LIST=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage; exit 0 ;;
    -n|--print)
      PRINT=1; shift ;;
    --with)
      [ "$#" -ge 2 ] || usage_error "--with needs a value (allowed: $(with_allowed_list))"
      WITH_LIST="$2"; WITH_SEEN=1; shift 2 ;;
    *)
      usage_error "unknown argument: $1 (try --help)" ;;
  esac
done

normalise_with

# ── platform detection ──────────────────────────────────────────────────────
PLATFORM=""
OS_ID=""
OS_VERSION_ID=""

# The pinned unsupported-platform message (design §8.2): it names what was
# detected, says nothing was changed, and gives two ways forward.
unsupported_platform() { # what was detected
  printf '%s: unsupported platform: %s\n' "$PROG" "$1" >&2
  printf 'Nothing was changed.\n' >&2
  printf '\n' >&2
  printf 'This script supports macOS (with Homebrew) and Ubuntu 24.04.\n' >&2
  printf '  * install the tools by hand — the list is in README.md § Development\n' >&2
  printf '  * or use Nix — https://nixos.org/download\n' >&2
  exit 1
}

# Parse the os-release file. It is never sourced (design §8.2): sourcing would
# execute whatever the file contains. The parse is pure bash — the script's
# external dependency set is uname, curl, tar and shasum/sha256sum (design §8),
# so the platform gate runs no external command at all.
read_os_release() {
  local path line key value
  path="${SEAL_SETUP_OS_RELEASE:-/etc/os-release}"
  OS_ID=""
  OS_VERSION_ID=""
  [ -r "$path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}"
    value="${line#*=}"
    case "$value" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    case "$key" in
      ID)         OS_ID="$value" ;;
      VERSION_ID) OS_VERSION_ID="$value" ;;
    esac
  done < "$path"
}

detect_platform() {
  local uname_s
  uname_s="$(uname -s)"
  case "$uname_s" in
    Darwin)
      PLATFORM="darwin"
      return 0 ;;
    Linux)
      read_os_release
      case "$OS_ID:$OS_VERSION_ID" in
        ubuntu:24.04*)
          PLATFORM="ubuntu"
          return 0 ;;
      esac
      unsupported_platform \
        "Linux (ID=${OS_ID:-unknown}, VERSION_ID=\"${OS_VERSION_ID:-unknown}\")" ;;
    *)
      unsupported_platform "$uname_s" ;;
  esac
}

detect_platform

# ── the tool rows ───────────────────────────────────────────────────────────
# Each row is: probe the tool, then either step_found/step_skip it, or
# step_install it with the platform's command (step_install prints [would] and
# runs nothing under --print).

# Where a tool on PATH is, or non-zero when it is not there. `command -v` is a
# shell builtin, so probing runs no external command.
on_path() { # name -> prints the path, fails when absent
  command -v "$1" 2>/dev/null || return 1
}

# ── probes ──────────────────────────────────────────────────────────────────

# Is this node version inside the frontend lockfile's engines range?
# Range (frontend/package-lock.json): ^22.22.2 || ^24.15.0 || >=26.0.0
node_version_ok() { # major.minor.patch (no leading v)
  local v="$1" major minor patch
  major="${v%%.*}"
  v="${v#*.}"
  minor="${v%%.*}"
  v="${v#*.}"
  patch="${v%%[!0-9]*}"
  case "$major" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$minor" ] || minor=0
  [ -n "$patch" ] || patch=0
  case "$minor$patch" in *[!0-9]*) return 1 ;; esac
  if [ "$major" -ge 26 ]; then return 0; fi
  if [ "$major" -eq 24 ]; then [ "$minor" -ge 15 ]; return $?; fi
  if [ "$major" -eq 22 ]; then
    [ "$minor" -gt 22 ] && return 0
    [ "$minor" -eq 22 ] && [ "$patch" -ge 2 ] && return 0
  fi
  return 1
}

# The node version on PATH without the leading v, when it is in range.
node_ok_version() {
  local path v
  path="$(on_path node)" || return 1
  v="$("$path" -v 2>/dev/null)" || return 1
  v="${v#v}"
  node_version_ok "$v" || return 1
  printf '%s' "$v"
}

# The version `ghc --numeric-version` reports, or non-zero when it will not run.
ghc_version_of() { # path
  local v
  [ -n "$1" ] || return 1
  [ -x "$1" ] || return 1
  v="$("$1" --numeric-version 2>/dev/null)" || return 1
  [ -n "$v" ] || return 1
  printf '%s' "$v"
}

is_ghc_912() { # version
  case "$1" in 9.12.*) return 0 ;; *) return 1 ;; esac
}

# `hlint --version` prints "HLint v3.11, © …" — pull the bare version out.
hlint_version_of() { # path
  local raw v
  raw="$("$1" --version 2>/dev/null)" || return 1
  case "$raw" in
    *v*) v="${raw#*v}"; v="${v%%[!0-9.]*}" ;;
    *)   v="${raw%%[!0-9.]*}" ;;
  esac
  [ -n "$v" ] || return 1
  printf '%s' "$v"
}

# ── macOS: Homebrew ─────────────────────────────────────────────────────────
# The macOS tool table (design §8.3): Homebrew owns everything except the three
# the OS ships (curl, rsync, ssh). Node is tagged [node], not [brew]: the tag
# names the tool where the mechanism differs (design §8.4).
install_macos() {
  # brew is checked before anything else: `$(brew --prefix ghc@9.12)` under
  # `set -e` would abort 127 before a message could name the problem
  # (design rev 32 M19).
  local brew_path
  if ! brew_path="$(on_path brew)"; then
    step_fail "brew" "not found — https://brew.sh"
    return 0
  fi

  # The keg-only GHC's prefix. Not fatal when ghc@9.12 is not installed yet (a
  # fresh machine): the probe then falls through to PATH and the row installs.
  # Prepending this one directory puts the keg-only ghc on this script's own
  # PATH so the probe below can see it (design rev 31 M13: macOS gets this
  # only — nothing installs into $HOME/.local/bin here).
  local ghc_prefix prefix_out
  prefix_out="$("$brew_path" --prefix ghc@9.12 2>/dev/null || true)"
  ghc_prefix="$prefix_out"
  if [ -n "$ghc_prefix" ] && [ -d "$ghc_prefix/bin" ]; then
    PATH="$ghc_prefix/bin:$PATH"
  fi

  macos_row git      "$(on_path git || true)"      "brew install git"
  macos_ghc          "$ghc_prefix"
  macos_row cabal    "$(on_path cabal || true)"    "brew install cabal-install"
  macos_hlint        "$(on_path hlint || true)"
  macos_node         "$(on_path node || true)"
  macos_row age      "$(on_path age || true)"      "brew install age"
  macos_row openssl  "$(on_path openssl || true)"  "brew install openssl@3"
  macos_row ripgrep  "$(on_path rg || true)"       "brew install ripgrep"
  macos_row tmux     "$(on_path tmux || true)"     "brew install tmux"
  macos_row jq       "$(on_path jq || true)"       "brew install jq"
  macos_row sqlite3  "$(on_path sqlite3 || true)"  "brew install sqlite"
  macos_row qrencode "$(on_path qrencode || true)" "brew install qrencode"
  macos_row gh       "$(on_path gh || true)"       "brew install gh"
  # The three macOS ships: present → [skip]; missing is a [fail] with no
  # install command, because Homebrew is not where they come from.
  macos_os_tool curl
  macos_os_tool rsync
  macos_os_tool ssh
}

# One plain row: found at a path → [skip]; otherwise install with the command.
macos_row() { # name path-or-empty install-command
  if [ -n "$2" ]; then
    step_found "$1" "$1" "$2"
  else
    step_install "[brew]" "$1" $3
  fi
}

macos_ghc() { # ghc_prefix
  local prefix="$1" path v
  path="$(on_path ghc || true)"
  if [ -n "$path" ]; then
    if v="$(ghc_version_of "$path")"; then
      if is_ghc_912 "$v"; then
        step_found "ghc@9.12" "ghc $v" "$path"
        return 0
      fi
      # Found but too old: a [note], and the step still installs — never
      # [skip], so the skipped count stays honest (design §8.3).
      step_note "ghc@9.12" "found ghc $v — too old (need 9.12)"
    fi
  fi
  # The keg-only install is found through the prefix even when it is not on
  # the developer's PATH (design §8.3 probe: `command -v ghc` OR the prefix).
  if [ -n "$prefix" ] && [ -x "$prefix/bin/ghc" ]; then
    v="$(ghc_version_of "$prefix/bin/ghc" || true)"
    if [ -n "$v" ] && is_ghc_912 "$v"; then
      step_found "ghc@9.12" "ghc $v" "$prefix/bin/ghc"
      return 0
    fi
  fi
  step_install "[brew]" ghc@9.12 brew install ghc@9.12
}

macos_hlint() { # hlint-path-or-empty
  local path="$1" v
  if [ -z "$path" ]; then
    step_install "[brew]" hlint brew install hlint
    return 0
  fi
  v="$(hlint_version_of "$path" || true)"
  [ -n "$v" ] || v="unknown"
  # Any version is accepted (operator decision 6); a [note] reports the skew
  # against the Nix shell's 3.10.
  step_found "hlint" "hlint $v" "$path"
  if [ "$v" != "3.10" ]; then
    step_note "hlint" "$v — the Nix dev shell has 3.10; \`make lint\` may report a different hint"
  fi
}

macos_node() { # node-path-or-empty
  local path="$1" v
  if [ -n "$path" ]; then
    if v="$(node_ok_version)"; then
      step_found "node" "node v$v" "$path"
      return 0
    fi
    v="$("$path" -v 2>/dev/null || true)"
    step_note "node" "found node ${v:-unknown} — too old (need 22.22.2, 24.15 or 26)"
  fi
  step_install "[node]" node brew install node
}

macos_os_tool() { # name
  local path
  if path="$(on_path "$1")"; then
    step_found "$1" "$1" "$path"
  else
    step_fail "$1" "not found (macOS ships it; check PATH)"
  fi
}

install_ubuntu() {
  :
}

case "$PLATFORM" in
  darwin) install_macos ;;
  ubuntu) install_ubuntu ;;
esac

# ── closing notes and the export block ─────────────────────────────────────
# WU-5d adds here: the closing notes (ghcid, age-plugin-yubikey, engram,
# codegraph, agr, ollama on Ubuntu) and the `export` lines computed against
# PATH0 (macOS: $(brew --prefix ghc@9.12)/bin; Ubuntu: $HOME/.ghcup/bin then
# $HOME/.local/bin; both: $(npm prefix -g)/bin when it differs). Printed in
# --print mode too.

summary

if [ "$COUNT_FAILED" -gt 0 ]; then
  exit 1
fi
exit 0
