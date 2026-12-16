#!/bin/zsh
#
# display_mode.sh — keep the interdotensional theme in sync with the OS /
# terminal light/dark appearance.
#
# All theming work (writing the active theme, regenerating every tool's
# config, and running post-generate hooks such as reloading tmux) is delegated
# to `interdot`. This script only decides the *desired polarity* from the OS
# (or terminal / explicit argument) and asks interdot to match it — it no
# longer knows or hardcodes any theme names, so switching to a different theme
# pair "just works".
#
# Usage:
#   eval "$(/opt/scripts/utils/display_mode.sh)"           # auto-detect polarity
#   eval "$(/opt/scripts/utils/display_mode.sh toggle)"    # flip light <-> dark
#   eval "$(/opt/scripts/utils/display_mode.sh dark)"      # force dark counterpart
#   eval "$(/opt/scripts/utils/display_mode.sh light)"     # force light counterpart
#
# The script prints a small shell snippet on stdout for the caller to eval —
# that snippet reloads the *caller's* interactive shell so it picks up the new
# theme. Keep stdout limited to eval-able commands; progress and interdot's own
# diagnostics go to stderr, which the caller sees directly.
#
# NOTE: the snippet does not source anything — it `exec zsh`s. Re-sourcing
# ~/.zshrc re-runs the oh-my-zsh plugins, and zsh-autosuggestions and
# fast-syntax-highlighting then re-wrap each other's ZLE widget wrappers on every
# pass (each plugin's guard only recognizes its own wrapper); after ~15 passes
# every keystroke dies with "maximum nested function level reached" (FUNCNEST).
# Re-sourcing only the generated files avoids that, but it forces every generated
# file to stay idempotent forever — an invariant nothing can enforce. A fresh
# process needs neither: everything a flip changes is a FILE, and a new shell
# reads files. This is oh-my-zsh's own documented answer (its FAQ calls
# `source ~/.zshrc` "the common wrong suggestion"); `omz reload` is just
# `exec zsh` plus a compdump delete we don't want (3x slower, themes no
# completions).

set -u

INTERDOT_PATH="/opt/tools/interdotensional"

DETERMINE_SYSTEM="${0:A:h}/determine_system.sh"
[ -x "${DETERMINE_SYSTEM}" ] || DETERMINE_SYSTEM="/opt/scripts/utils/determine_system.sh"

# --- helpers -----------------------------------------------------------------

# Emit a raw line for the caller to eval (stdout is a shell script).
emit() { print -r -- "$1"; }

# Emit an `echo -e "<msg>"` so the message is shown when the caller evals us.
emit_echo() { print -r -- "echo -e \"$1\";"; }

usage() {
  cat >&2 <<'EOF'
Usage: eval "$(/opt/scripts/utils/display_mode.sh [light|dark|toggle])"

Sync the interdotensional theme with the current system/terminal appearance,
or explicitly switch polarity (light, dark, toggle), then reload zsh.
EOF
}

# Run interdot against our checkout. Prefer a globally-installed binary,
# otherwise fall back to `uv run` inside the project (checking common install
# locations when non-interactive shells omit ~/.local/bin from PATH), and
# finally the project virtualenv entry point. Returns 127 if none is available.
#
# Named `run_interdot` (not `interdot`) on purpose: `command -v interdot` below
# must probe for a real external binary, and it would otherwise match this very
# function and always report "found".
run_interdot() {
  if command -v interdot >/dev/null 2>&1; then
    command interdot -C "${INTERDOT_PATH}" "$@"
  elif command -v uv >/dev/null 2>&1; then
    uv run --directory "${INTERDOT_PATH}" interdot "$@"
  elif [ -n "${HOME:-}" ] && [ -x "${HOME}/.local/bin/uv" ]; then
    "${HOME}/.local/bin/uv" run --directory "${INTERDOT_PATH}" interdot "$@"
  elif [ -x "/opt/homebrew/bin/uv" ]; then
    /opt/homebrew/bin/uv run --directory "${INTERDOT_PATH}" interdot "$@"
  elif [ -x "/usr/local/bin/uv" ]; then
    /usr/local/bin/uv run --directory "${INTERDOT_PATH}" interdot "$@"
  elif [ -x "${INTERDOT_PATH}/.venv/bin/interdot" ]; then
    "${INTERDOT_PATH}/.venv/bin/interdot" -C "${INTERDOT_PATH}" "$@"
  else
    return 127
  fi
}

# Parse an OSC 11 terminal background reply (`]11;rgb:RRRR/GGGG/BBBB`) into
# "dark" or "light" using ITU-R BT.709 relative luminance.
parse_osc11_polarity() {
  local resp="$1"
  local -a match mbegin mend
  if [[ "${resp}" =~ '\]11;rgb:([0-9a-fA-F]+)/([0-9a-fA-F]+)/([0-9a-fA-F]+)' ]]; then
    local hr="${match[1]}" hg="${match[2]}" hb="${match[3]}"
    local max_r=$(( (1 << (4 * ${#hr})) - 1 ))
    local max_g=$(( (1 << (4 * ${#hg})) - 1 ))
    local max_b=$(( (1 << (4 * ${#hb})) - 1 ))
    local r=$(( 16#${hr} * 1000 / max_r ))
    local g=$(( 16#${hg} * 1000 / max_g ))
    local b=$(( 16#${hb} * 1000 / max_b ))
    local luma=$(( 2126 * r + 7152 * g + 722 * b ))
    if (( luma < 5000000 )); then
      print -r -- "dark"
    else
      print -r -- "light"
    fi
    return 0
  fi
  return 1
}

# Query the controlling terminal's actual background color via OSC 11, bounded
# by a standard VT100 DSR sentinel (`CSI 5 n` -> `CSI 0 n`) so terminals that
# do not answer OSC 11 return immediately instead of waiting out a timeout.
# Note: we intentionally do NOT send `CSI ? 996 n` here because headless
# servers without client-pushed theme colors (e.g. Rex server) report dark
# (`CSI ? 997;1 n`) even when the GUI client is in light mode, whereas OSC 11
# only replies when a real background color is known.
probe_tty_polarity() {
  [[ -t 0 && -r /dev/tty && -w /dev/tty && "${TERM:-dumb}" != "dumb" ]] || return 1
  (
    trap '' TTIN TTOU
    local old_stty="" resp="" ch=""
    exec 3<>/dev/tty 2>/dev/null || exit 1
    old_stty=$(stty -g <&3 2>/dev/null) || { exec 3<&- 3>&-; exit 1; }
    {
      stty raw -echo min 0 time 0 <&3 2>/dev/null || exit 1
      while IFS= read -rs -t 0.001 -k 1 -u 3 ch 2>/dev/null; do :; done
      print -rn -- $'\e]11;?\e\\\e[5n' >&3
      while IFS= read -rs -t 0.15 -k 1 -u 3 ch 2>/dev/null; do
        resp+="${ch}"
        [[ "${resp}" == *$'\e[0n' ]] && break
      done
      # Drain any trailing bytes (e.g. if a multiplexer answered DSR ahead of OSC 11).
      while IFS= read -rs -t 0.005 -k 1 -u 3 ch 2>/dev/null; do
        resp+="${ch}"
      done
    } always {
      [ -n "${old_stty}" ] && stty "${old_stty}" <&3 2>/dev/null
      exec 3<&- 3>&-
    }
    parse_osc11_polarity "${resp}"
  )
}

# Detect live macOS appearance.
# `defaults read -g AppleInterfaceStyle` reads only the static plist key: under
# Automatic appearance switching (`AppleInterfaceStyleSwitchesAutomatically`),
# WindowServer transitions between light and dark without reliably updating or
# deleting `AppleInterfaceStyle`, leaving `defaults read` stuck on stale "Dark"
# in daytime (or missing at night). Querying AppKit's live `effectiveAppearance`
# via JXA talks directly to WindowServer with zero TCC/Automation prompts.
detect_macos_polarity() {
  local result=""
  if [ "$(launchctl managername 2>/dev/null || true)" = "Aqua" ] && [ -x /usr/bin/osascript ]; then
    result=$(/usr/bin/osascript -l JavaScript -e \
      'ObjC.import("AppKit"); /dark/i.test($.NSApplication.sharedApplication.effectiveAppearance.name.js) ? "dark" : "light"' \
      2>/dev/null) || result=""
    if [ "${result}" = "dark" ] || [ "${result}" = "light" ]; then
      print -r -- "${result}"
      return 0
    fi
  fi

  # Headless / SSH session on macOS: try the outer client terminal first, then
  # fall back to the global defaults key.
  result=$(probe_tty_polarity 2>/dev/null) || result=""
  if [ "${result}" = "dark" ] || [ "${result}" = "light" ]; then
    print -r -- "${result}"
    return 0
  fi

  local style
  style=$(defaults read -g AppleInterfaceStyle 2>/dev/null || echo "Light")
  if [ "${style:l}" = "dark" ]; then
    print -r -- "dark"
  else
    print -r -- "light"
  fi
}

# Detect polarity on Linux / containers / remote SSH hosts.
# Note that `$ZSH_CUSTOM/interdot.zsh` exports `DISPLAY_MODE` from interdot's
# *already-active* theme polarity, so reading `DISPLAY_MODE` unconditionally is
# circular (`DESIRED` == `CURRENT`). Only treat `DISPLAY_MODE` as an explicit
# caller override when it differs from `CURRENT`; otherwise probe the live
# client terminal (OSC 11) and Linux desktop settings (`gsettings`) first.
detect_linux_polarity() {
  local current="$1"
  local dm="${DISPLAY_MODE:-}"
  if [ -n "${dm}" ] && [ "${dm:l}" != "${current}" ]; then
    if [ "${dm:l}" = "dark" ]; then
      print -r -- "dark"
    else
      print -r -- "light"
    fi
    return 0
  fi

  local result=""
  result=$(probe_tty_polarity 2>/dev/null) || result=""
  if [ "${result}" = "dark" ] || [ "${result}" = "light" ]; then
    print -r -- "${result}"
    return 0
  fi

  if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}${DBUS_SESSION_BUS_ADDRESS:-}" ] \
     && command -v gsettings >/dev/null 2>&1; then
    local scheme gtk
    scheme=$(gsettings get org.gnome.desktop.interface color-scheme 2>/dev/null || true)
    case "${scheme:l}" in
      *prefer-dark*)
        print -r -- "dark"
        return 0
        ;;
      *prefer-light*)
        print -r -- "light"
        return 0
        ;;
      *default*)
        gtk=$(gsettings get org.gnome.desktop.interface gtk-theme 2>/dev/null || true)
        if [[ "${gtk:l}" == *dark* ]]; then
          print -r -- "dark"
        else
          print -r -- "light"
        fi
        return 0
        ;;
    esac
  fi

  # Headless container / remote server with no OSC 11 reply (e.g. Rex remote):
  # fall back to DISPLAY_MODE (default Light), and signal via return 2 that no
  # external OS/terminal theme source could be queried.
  if [ "${dm:l}" = "dark" ]; then
    print -r -- "dark"
  else
    print -r -- "light"
  fi
  return 2
}

# --- 0. parse optional CLI argument ------------------------------------------

ARG_MODE=""
if [ $# -gt 1 ]; then
  usage
  emit_echo "[!] usage: display_mode.sh [light|dark|toggle]"
  exit 2
elif [ $# -eq 1 ]; then
  case "${1:l}" in
    -h|--help|help)
      usage
      [[ -t 1 ]] || emit ":"
      exit 0
      ;;
    dark|--dark)
      ARG_MODE="dark"
      ;;
    light|--light)
      ARG_MODE="light"
      ;;
    toggle|--toggle)
      ARG_MODE="toggle"
      ;;
    *)
      usage
      emit_echo "[!] unknown argument '${1}' (expected: light, dark, or toggle)"
      exit 2
      ;;
  esac
fi

# --- 1. current polarity, straight from interdot -----------------------------

# `interdot list themes` marks the active theme with `*` and tags it with its
# polarity, e.g.  `  * gruvbox-material-dark  [dark, ⇄ gruvbox-material-light]`.
# Grab the polarity of the active line — no theme names hardcoded here.
CURRENT=$(run_interdot --color=never list themes 2>/dev/null \
          | sed -nE 's/^[[:space:]]*\*[^[]*\[([a-z]+).*/\1/p')

if [ -z "${CURRENT}" ]; then
  emit_echo "[!] could not determine the active theme from interdot (is it installed?)"
  exit 1
fi

# --- 2. desired polarity, from argument or OS / terminal ---------------------

DETECT_RC=0
if [ "${ARG_MODE}" = "toggle" ]; then
  if [ "${CURRENT}" = "dark" ]; then
    DESIRED="light"
  else
    DESIRED="dark"
  fi
elif [ "${ARG_MODE}" = "dark" ] || [ "${ARG_MODE}" = "light" ]; then
  DESIRED="${ARG_MODE}"
else
  OS=$("${DETERMINE_SYSTEM}" --print 2>/dev/null) || OS=""
  [ -n "${OS}" ] || OS=$(uname)

  if [ "${OS}" = "Darwin" ]; then
    DESIRED=$(detect_macos_polarity)
  else
    DESIRED=$(detect_linux_polarity "${CURRENT}") || DETECT_RC=$?
  fi
fi

# --- 3. ask interdot to match the desired polarity ---------------------------

if [ "${CURRENT}" != "${DESIRED}" ]; then
  # Polarity mismatch: flip to the active theme's light/dark counterpart.
  # interdot rewrites general.yml, regenerates every config, and runs the
  # general.yml hooks (e.g. reloading tmux) for us.
  if run_interdot toggle >/dev/null; then
    emit_echo "[*] switched to the ${DESIRED} theme"
  else
    emit_echo "[!] interdot toggle failed (the active theme may have no light/dark pair)"
  fi
else
  # Already the right polarity: just make sure the generated configs are fresh.
  # This is a no-op when nothing changed, and hooks only fire on a real change.
  if run_interdot generate >/dev/null; then
    if [ "${DETECT_RC}" -eq 2 ]; then
      emit_echo "[*] ${DESIRED} theme already active; configs up to date (no host/terminal theme detected — pass 'light', 'dark', or 'toggle' to override)"
    else
      emit_echo "[*] ${DESIRED} theme already active; configs up to date"
    fi
  else
    emit_echo "[!] interdot generate failed"
  fi
fi

# --- 4. reload the caller's shell ---------------------------------------------

# Everything a theme flip changes is a file on disk; a fresh shell reads files.
# (tmux's own FZF_DEFAULT_OPTS is pushed by a general.yml hook, not from here:
# anything emitted after the exec would never run, and anything emitted before it
# would push the stale pre-flip value.)
#
# Only SUSPENDED jobs block the reload — exec silently orphans them into
# unreachable stopped processes, and unlike `exit` zsh prints no warning.
# Running background jobs survive exec fine, so they must not block a flip.
#
# `exec zsh` — bare, PATH-resolved. Never spell this with an absolute path: if
# the exec fails, the interactive shell dies outright.
emit_echo "[*] reloading this shell (exec zsh)"
emit 'if [[ -n ${(M)jobstates:#suspended*} ]]; then jobs -l; print -u2 "[!] suspended jobs above — shell NOT reloaded. Finish them, then run: exec zsh"; else exec zsh; fi'

exit 0
