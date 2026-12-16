#!/usr/bin/env bash
# Build and run the dev container.
#
#   ./run_docker.sh build [--refresh] [extra docker args…]
#   ./run_docker.sh [run] [extra docker args…]
#   ./run_docker.sh live [extra docker args…]          # run with host repos bind-mounted
#   ./run_docker.sh rex [live] [-d|--detach] [args…]   # run as a Rex remote host
#   ./run_docker.sh rex stop                           # stop detached Rex host (saves sessions)
#   ./run_docker.sh rex logs [docker logs args…]       # inspect Rex host logs
#
# This script is a convenience, never a requirement. The image is self-contained:
#
#   docker run --rm -it dev-container:latest
#   docker run --rm -d -p 127.0.0.1:7297:7297 dev-container:latest rex-server
#
# works from anywhere and gives you the full environment — prompt, theme, tmux,
# Rex, nvim, LSPs. What this script adds on top is only the host-coupled parts,
# none of which the image can set for itself: your real $TERM, your ssh agent,
# loopback port publishing for Rex, the current directory mounted at ~/work, and
# a named volume so shell history, Rex sessions, and nvim state outlive --rm.
#
# --refresh pins every clone (and Rex's preview release) to current upstream
# HEADs, which both makes the build reproducible and busts Docker's layer cache
# (otherwise a rebuild silently reuses a weeks-old checkout). The Rex and clone
# layers sit below every toolchain, so a refresh is cheap — it does not rebuild
# python/rust/sui/node/foundry/ruby.
set -euo pipefail

IMAGE="${IMAGE:-dev-container}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_NAME="${CONTAINER_USER:-embe221ed}"
HOME_IN="/home/${USER_NAME}"
CONTAINER_HOSTNAME="${CONTAINER_HOSTNAME:-dev-container}"
CONTAINER_NAME="${CONTAINER_NAME:-dev-container-rex}"
REX_PORT_EXPLICIT="${REX_PORT+set}"
REX_PORT="${REX_PORT:-7297}"

# This script is `set -euo pipefail` and the refs below are built inside an array
# assignment, so a failing command substitution kills the whole run before docker
# is ever invoked — with no clue as to which repo failed. Say which.
head_of() {
  git ls-remote "https://github.com/embe221ed/$1" HEAD | cut -f1 |
    grep -E '^[0-9a-f]{40}$' || { echo "cannot resolve HEAD of embe221ed/$1" >&2; exit 1; }
}

rex_rev_of() {
  local channel="${1:-preview}"
  local rev
  rev=$(curl -fsSL "https://blob.superlogical.com/api/releases/rex/${channel}" 2>/dev/null \
    | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1) || true
  printf '%s' "${rev:-latest}"
}

port_in_use() {
  local port="$1"
  if command -v nc >/dev/null 2>&1; then
    nc -z 127.0.0.1 "$port" >/dev/null 2>&1
  else
    (exec 3<>"/dev/tcp/127.0.0.1/${port}") >/dev/null 2>&1
  fi
}

ssh_agent_args() {
  if [[ -z "${SSH_AUTH_SOCK:-}" ]]; then
    return 0
  fi
  # Docker Desktop on macOS cannot bind-mount the host launchd socket into a
  # non-root container cleanly; use its VM proxy socket and relax permissions
  # inside the container's VM namespace only.
  if [[ "$(uname -s)" == Darwin ]] && [[ "$(docker context show 2>/dev/null || true)" == *desktop* ]]; then
    printf '%s\n' \
      -v /run/host-services/ssh-auth.sock:/ssh-agent \
      -e SSH_AUTH_SOCK=/ssh-agent \
      -e SSH_AGENT_FIX_PERMS=1
  else
    printf '%s\n' \
      -v "${SSH_AUTH_SOCK}:/ssh-agent" \
      -e SSH_AUTH_SOCK=/ssh-agent
  fi
}

live_mount_args() {
  printf '%s\n' \
    --mount "type=bind,source=${DOTFILES:-/opt/dotfiles},target=/opt/dotfiles" \
    --mount "type=bind,source=${SCRIPTS:-/opt/scripts},target=/opt/scripts" \
    --mount "type=bind,source=${INTERDOT:-/opt/tools/interdotensional},target=/opt/tools/interdotensional" \
    --mount "type=bind,source=${INTERDIMUX:-/opt/tools/interdimux},target=/opt/tools/interdimux" \
    --mount "type=volume,target=/opt/tools/interdotensional/.venv" \
    -e INTERDIMUX_BIN=/usr/local/bin/imux
}

cmd_build() {
  local refs=()
  if [[ -n "${REX_CHANNEL:-}" ]]; then
    refs+=(--build-arg "REX_CHANNEL=${REX_CHANNEL}")
  fi
  if [[ "${1:-}" == "--refresh" ]]; then
    shift
    echo "resolving upstream HEADs…" >&2
    refs+=(
      --build-arg "SCRIPTS_REF=$(head_of scripts)"
      --build-arg "DOTFILES_REF=$(head_of dotfiles)"
      --build-arg "INTERDOT_REF=$(head_of interdotensional)"
      --build-arg "INTERDIMUX_REF=$(head_of interdimux)"
      --build-arg "TSMOVE_REF=$(head_of tree-sitter-move-sui)"
      --build-arg "SVM_REF=$(head_of svm)"
      --build-arg "REX_REV=$(rex_rev_of "${REX_CHANNEL:-preview}")"
    )
  fi
  docker buildx build \
    -f "$DIR/devContainer.dockerfile" \
    -t "$IMAGE" \
    --build-arg "USER_UID=$(id -u)" \
    --build-arg "USER_GID=$(id -g)" \
    "${refs[@]}" \
    "$@" \
    "$DIR"
}

# TERM is passed through so the generated tmux conf's `default-terminal "$TERM"`
# matches the outer terminal; both xterm-ghostty and xterm-rex terminfo entries
# are compiled into the image and ncurses-term covers alacritty/wezterm/foot/
# rio/contour. It is *checked* first because tmux exits with "missing or
# unsuitable terminal" on an entry the container does not have (xterm-kitty is
# the common one), which would be a strictly worse session than the image's own
# xterm-256color default.
#
# COLORTERM is deliberately not forwarded: the image sets COLORTERM=truecolor
# itself, because fast-syntax-highlighting falls back to zsh/nearcolor without it
# and quantises the whole 24-bit theme to 256 colours.
#
# dev-container-state is a named volume for $HOME state that is worth keeping
# across `--rm` runs: shell history, the zoxide database, nvim's shada/undo, and
# Rex's host identity + saved sessions (~/.local/state/rex).
cmd_run() {
  local term="${TERM:-xterm-256color}"
  if [[ "$term" != xterm-256color ]] \
     && ! docker run --rm "$IMAGE" infocmp "$term" >/dev/null 2>&1; then
    echo "note: no terminfo for '$term' in $IMAGE — using xterm-256color" >&2
    term=xterm-256color
  fi

  local ssh_args=()
  while IFS= read -r line; do ssh_args+=("$line"); done < <(ssh_agent_args)

  local rex_args=()
  if [[ -z "$REX_PORT" || "$REX_PORT" == "none" || "$REX_PORT" == "0" ]]; then
    rex_args+=(-e REX_AUTOSTART=0)
  elif [[ -z "$REX_PORT_EXPLICIT" ]] && port_in_use "$REX_PORT"; then
    echo "note: 127.0.0.1:${REX_PORT} already in use — skipping Rex port (set REX_PORT=<port> for another)" >&2
    rex_args+=(-e REX_AUTOSTART=0)
  else
    rex_args+=(-p "127.0.0.1:${REX_PORT}:7297" -e REX_SERVER_AUTOSTART=1)
    echo "rex: http://127.0.0.1:${REX_PORT}" >&2
  fi

  docker run --rm -it \
    --hostname "$CONTAINER_HOSTNAME" \
    -e TERM="$term" \
    -v dev-container-state:"${HOME_IN}/.local/state" \
    "${ssh_args[@]}" \
    "${rex_args[@]}" \
    --mount type=bind,source="$PWD",target="${HOME_IN}/work" \
    -w "${HOME_IN}/work" \
    "$@" \
    "$IMAGE"
}

# Shadow the image's clones with the live host checkouts. interdotensional's
# output/ is gitignored, so without this the container regenerates its own copy
# and `interdot toggle` on the two sides drifts apart.
#
# NOTE the anonymous volume over interdotensional/.venv: `uv run --directory`
# would otherwise rebuild the *host's* virtualenv in place, against a different
# interpreter, and leave it broken for the host.
#
# NOTE INTERDIMUX_BIN=/usr/local/bin/imux: on macOS the bind-mounted
# /opt/tools/interdimux holds a host Mach-O binary; pointing INTERDIMUX_BIN at
# the image's Linux ELF binary keeps both tmux and Rex Interdimux working.
#
# SECURITY: this mounts your real dotfiles read-write and forwards your ssh
# agent into a container that has NOPASSWD sudo. Anything running in here can
# rewrite /opt/dotfiles/zsh/zshrc, which your host shell then sources.
# Use plain `run` — not `live` — when the working directory holds code you do
# not trust.
cmd_live() {
  local mounts=()
  while IFS= read -r line; do mounts+=("$line"); done < <(live_mount_args)
  cmd_run "${mounts[@]}" "$@"
}

# Run the container as a dedicated Rex remote host (`rex-server` as PID 1).
# Ctrl+C (foreground) or `./run_docker.sh rex stop` (detached) sends SIGTERM to
# `rex server run`, which saves all sessions to dev-container-state before exit.
cmd_rex() {
  case "${1:-}" in
    stop)
      shift
      docker stop "$@" "$CONTAINER_NAME"
      return 0
      ;;
    logs)
      shift
      docker logs "$@" "$CONTAINER_NAME"
      return 0
      ;;
  esac

  local detach=0 live=0 extra=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      live|--live) live=1; shift ;;
      -d|--detach) detach=1; shift ;;
      *) extra+=("$1"); shift ;;
    esac
  done

  if [[ -z "$REX_PORT" || "$REX_PORT" == "none" || "$REX_PORT" == "0" ]]; then
    echo "error: rex mode requires a host port (REX_PORT cannot be empty/none/0)" >&2
    exit 1
  fi

  local ssh_args=()
  while IFS= read -r line; do ssh_args+=("$line"); done < <(ssh_agent_args)

  local extra_mounts=()
  if [[ "$live" == "1" ]]; then
    while IFS= read -r line; do extra_mounts+=("$line"); done < <(live_mount_args)
  fi

  local mode_args=()
  if [[ "$detach" == "1" ]]; then
    mode_args+=(-d)
  elif [[ -t 0 && -t 1 ]]; then
    mode_args+=(-it)
  else
    mode_args+=(-i)
  fi

  local has_name=0 arg
  for arg in "${extra[@]}"; do
    case "$arg" in --name|--name=*) has_name=1 ;; esac
  done
  if [[ "$has_name" == "0" ]]; then
    mode_args+=(--name "$CONTAINER_NAME")
  fi

  local run_args=(
    --rm
    "${mode_args[@]}"
    --hostname "$CONTAINER_HOSTNAME"
    -p "127.0.0.1:${REX_PORT}:7297"
    -v dev-container-state:"${HOME_IN}/.local/state"
    "${ssh_args[@]}"
    "${extra_mounts[@]}"
    --mount "type=bind,source=$PWD,target=${HOME_IN}/work"
    -w "${HOME_IN}/work"
    "${extra[@]}"
    "$IMAGE"
    rex-server
  )

  if [[ "$detach" == "1" ]]; then
    docker run "${run_args[@]}" >/dev/null
    local i
    for ((i = 0; i < 50; i++)); do
      if port_in_use "$REX_PORT"; then
        break
      fi
      sleep 0.1
    done
    cat <<INFO
dev-container Rex host running (${CONTAINER_NAME})
  Rex app (Add Remote Host…): http://127.0.0.1:${REX_PORT}
  Rex CLI / Interdimux:       rex hosts add ${CONTAINER_HOSTNAME} http://127.0.0.1:${REX_PORT}
  Logs:                       ./run_docker.sh rex logs -f
  Stop (saves sessions):      ./run_docker.sh rex stop
INFO
  else
    cat >&2 <<INFO
Starting dev-container Rex host (${CONTAINER_NAME})…
  Rex app (Add Remote Host…): http://127.0.0.1:${REX_PORT}
  Rex CLI / Interdimux:       rex hosts add ${CONTAINER_HOSTNAME} http://127.0.0.1:${REX_PORT}
  Press Ctrl+C to save sessions and stop.
INFO
    exec docker run "${run_args[@]}"
  fi
}

case "${1:-run}" in
  build) shift; cmd_build "$@" ;;
  live)  shift; cmd_live "$@" ;;
  rex)   shift; cmd_rex "$@" ;;
  run)   shift; cmd_run "$@" ;;
  *)     cmd_run "$@" ;;
esac
