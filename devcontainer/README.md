# devContainer

A container that replicates the host dev environment: zsh + oh-my-zsh driven by
the [interdotensional](https://github.com/embe221ed/interdotensional) theme
pipeline, tmux with [interdimux](https://github.com/embe221ed/interdimux),
[Rex](https://www.superlogical.com/rex/docs) remote-host server + config, the
neovim config from [embe221ed/dotfiles](https://github.com/embe221ed/dotfiles),
and the toolchains behind the LSP servers that config expects.

## Run

The image is self-contained. From anywhere, with nothing else installed:

```sh
docker run --rm -it dev-container:latest
```

That gives you the full environment — prompt, theme, tmux + interdimux, neovim,
LSPs — and lands you in `~`. The `❮dev❯` badge on the prompt is how you tell a
container shell from a host shell: it stays on lines that have already run (the
theme collapses those to a bare `❯`, which is exactly what the host shows), and
it is on `docker exec … bash` and `sudo -s` too.

`run_docker.sh` is a convenience wrapper, never a requirement. It adds only the
things the image cannot know about itself:

```sh
./run_docker.sh build              # build (passes your uid/gid through)
./run_docker.sh build --refresh    # …and pin every clone + Rex to current upstream HEADs
./run_docker.sh                    # run: $PWD at ~/work, your $TERM, ssh agent, state volume, Rex on :7297
./run_docker.sh live               # …plus /opt/dotfiles, /opt/scripts and /opt/tools bind-mounted
./run_docker.sh rex                # run as a dedicated Rex remote host (foreground, Ctrl+C saves sessions)
./run_docker.sh rex -d             # …same, detached in the background
./run_docker.sh rex live -d        # …detached with host repos bind-mounted
./run_docker.sh rex stop           # cleanly stop the detached Rex host (saves sessions)
./run_docker.sh rex logs -f        # follow Rex server logs
```

| Wrapper adds | Bare `docker run` instead gets | Worth a flag? |
|---|---|---|
| `-e TERM=$TERM` | `xterm-256color` from the image | only if the outer terminal is ghostty or rex and you want its exact terminfo. The wrapper checks the entry exists in the image first and falls back — tmux refuses to start on an unknown `TERM`, and `xterm-kitty` is not in the image |
| `-p 127.0.0.1:7297:7297` | Rex only inside the container | add `-p 127.0.0.1:7297:7297` (and `rex-server` as CMD for headless mode) to connect from Rex on the host |
| `$PWD` → `~/work` | empty `~/work` in the image | add `-v "$PWD:/home/embe221ed/work" -w /home/embe221ed/work` to work on a checkout |
| ssh agent | no agent | on Linux: `-v "$SSH_AUTH_SOCK:/ssh-agent" -e SSH_AUTH_SOCK=/ssh-agent`; on macOS Docker Desktop: `-v /run/host-services/ssh-auth.sock:/ssh-agent -e SSH_AUTH_SOCK=/ssh-agent -e SSH_AGENT_FIX_PERMS=1` |
| `dev-container-state` volume | state discarded on exit | add `-v dev-container-state:/home/embe221ed/.local/state` to keep zsh history, zoxide db, nvim shada/undo, and Rex host ID + saved sessions |

`COLORTERM` is *not* forwarded — the image asserts `COLORTERM=truecolor` itself.
Without it fast-syntax-highlighting loads `zsh/nearcolor` and quantises every
24-bit colour in the theme (and in the `❮dev❯` badge) down to 256.

## Using with Rex (Remote Host)

The image ships the official Linux `rex` package (server + CLI + `xterm-rex`
terminfo + OpenSSH terminfo guard + zsh completion), links your
`~/.config/rex/{init.lua,copy-mode.lua,copy-editor.lua}` from
`embe221ed/dotfiles`, and prebuilds `imux` where both tmux and Rex's remote
Interdimux integration expect it.

### 1. Start the container

Either as a dedicated headless Rex host (recommended — `rex server run` is PID 1
so `Ctrl+C` or `./run_docker.sh rex stop` sends `SIGTERM` and saves all Rex
sessions into the `dev-container-state` volume):

```sh
./run_docker.sh rex -d        # or omit -d for foreground, or add `live`
```

Or simply run `./run_docker.sh` / `./run_docker.sh live` — interactive shell
mode also starts the personal Rex server on `127.0.0.1:7297` automatically (set
`REX_PORT=none` to disable, or `REX_PORT=7298` to run a second container).

### 2. Add it as a remote host in Rex

- **Rex for Mac**: choose **Add Remote Host…** and enter:
  ```
  http://127.0.0.1:7297
  ```
- **Rex CLI & native Interdimux picker (`Cmd+K`)**:
  ```sh
  rex hosts add dev-container http://127.0.0.1:7297
  rex -S dev-container ls
  ```

Everything works out of the box inside remote Rex tabs/panes on the container:

- **`TERM=xterm-rex` + `COLORTERM=truecolor` + `DEV_CONTAINER=1`** (the
  Docker-blue `❮dev❯` prompt badge marks every container pane)
- **Your mounted `$PWD` is at `~/work`** (new Rex sessions open in `~` by default)
- **Remote Interdimux** (`Ctrl+b f` / `w` / `g` / `e` / `Shift+L`, and `Cmd+K`
  native picker on macOS) — including under `live` mode, where `INTERDIMUX_BIN`
  points at the container's Linux `/usr/local/bin/imux`
- **Remote keyboard copy mode** (`Ctrl+b [`) via container `nvim` + `rex capture` + OSC 52
- **`rex cp` and `rex forward`** between host and container
- **Session restore** across restarts when running `./run_docker.sh rex` with
  the `dev-container-state` volume

> **Security note (Rex TCP listener).** Because a local container has no
> Tailscale identity, Rex runs with `--allow-anonymous` on port `7297` inside
> the container. Always publish it strictly on loopback
> (`-p 127.0.0.1:7297:7297`, which `run_docker.sh` enforces) — never on
> `0.0.0.0`. Anyone who can reach that port has full shell access as the
> container user.

## Build

```sh
./run_docker.sh build
```

Or by hand — BuildKit is required (`TARGETARCH`, heredocs):

```sh
docker buildx build -f devContainer.dockerfile -t dev-container \
  --build-arg USER_UID=$(id -u) --build-arg USER_GID=$(id -g) .
```

> **The build clones `embe221ed/scripts` and `embe221ed/dotfiles` from GitHub.**
> Changes to `dotfiles`'s `zsh/*`, `nvim/*`, `rex/*` … only reach the image once
> they are **committed and pushed** — run `./run_docker.sh build --refresh` to
> pick up new upstream commits. `run_docker.sh live` (or `run_docker.sh rex live`)
> bind-mounts the host checkouts over the image's copies, which is the fast way
> to iterate without rebuilding.

The Rex and clone layers deliberately sit *below* every toolchain, so
`--refresh` (or any dotfile/Rex update) rebuilds only the last handful of cheap
layers — not CPython, rustup, Sui, node, Foundry, or ruby.

`$SSH_AUTH_SOCK` is forwarded when set (via `/run/host-services/ssh-auth.sock`
on macOS Docker Desktop), so `git push` works from inside the container against
SSH remotes. `$HOME/.local/state` is a named volume (`dev-container-state`), and
`~/.zshrc.local` points `HISTFILE` and `$_ZO_DATA_DIR` into it alongside Rex's
own `~/.local/state/rex`, so shell history, the zoxide database, nvim's
shada/undo, and Rex's host ID + saved sessions survive `--rm`.

> **Security note (`live` mode).** `live` mounts your real dotfiles read-write
> and forwards your ssh agent into a container that has NOPASSWD sudo. Code
> running in there can rewrite `/opt/dotfiles/zsh/zshrc`, which your *host*
> shell then sources. Use plain `run` or `rex` — not `live` — when the working
> directory holds code you do not trust.

## What's in it

| Component | Version / source | Why not the distro package |
|---|---|---|
| neovim | `NVIM_VERSION` (v0.12.7) | config needs `vim.lsp.config` (≥ 0.11) |
| tmux | built from source, `TMUX_VERSION` (3.8) | noble ships 3.4; interdimux needs ≥ 3.6 and the generated conf uses `new-pane` (3.7+) |
| fzf | `FZF_VERSION` (0.75.0) | noble ships 0.44; interdimux degrades silently below 0.74, `fzf --zsh` needs ≥ 0.48 |
| tree-sitter CLI | `TS_CLI_VERSION` (v0.27.2) | nvim-treesitter `main` and `tree-sitter-move-sui` ABI 15 need ≥ 0.27; apt has 0.20.8 |
| lua-language-server | `LUALS_VERSION` (3.19.2) | no apt package |
| Rex | `pkgs.superlogical.com` (`REX_CHANNEL=preview`) | official `.deb` with server, CLI, `xterm-rex` terminfo, and SSH guard |
| clangd | `clangd-20` from apt | newer LLVM than stock `clangd-18` |
| Python | pyenv, `PYTHON_VERSION` (3.14.10) | `interdotensional` needs ≥ 3.14; `@fzf-links-python` points at `~/.pyenv/shims/python3` |
| Rust | rustup + `rust-analyzer`, `rust-src`, `clippy`, `rustfmt` | `--profile minimal` alone leaves rustaceanvim with no server |
| Node | nvm (`v0.41.0`), LTS + solidity-ls, solhint, ts_ls, bash-ls | those LSPs are configured in `lsp.lua` but never start without node |
| Ruby | rbenv, `RUBY_VERSION` (4.0.10) + colorls | `ls`/`ll`/`la` are aliased to colorls |
| Sui / Move | `svm install latest` → `sui`, `move-analyzer` | the LSP for the primary audit language |
| Foundry | `foundryup` | `lsp.lua` uses `foundry.toml` as the solidity root marker |

Also baked in: the `tree-sitter-move-sui` grammar at
`/opt/tree-sitter-parsers/` (the path `languages.lua.sui` hardcodes), TPM with
all four tmux plugins pre-installed, interdimux's Rust core compiled to
`bin/imux` + `/usr/local/bin/imux` + `rust/target/release/imux`, Rex Lua configs
linked into `~/.config/rex/`, and a warmed lazy.nvim plugin set.

## Build args

| Arg | Default | Notes |
|---|---|---|
| `USER_UID` / `USER_GID` | `1337` | pass your own so bind mounts stay writable both ways |
| `WITH_SUI` | `1` | the largest single component (~400 MB) |
| `WITH_NODE` | `1` | node LTS + 4 npm language servers/linters |
| `WITH_RUBY` | `1` | needed for `colorls`, i.e. the `ls` alias |
| `WITH_FOUNDRY` | `1` | forge/cast/anvil |
| `WITH_GO` | `0` | `gopls` is configured (`GO_VERSION=1.27.4`) but Go isn't in the daily loop |
| `WITH_NVIM_WARMUP` | `1` | pre-installs plugins + parsers; skip for a faster build |
| `REX_CHANNEL` / `REX_REV` | `preview` / `latest` | Rex release channel and cache-busting revision (`build --refresh` updates `REX_REV`) |
| `SCRIPTS_REF` … `TSMOVE_REF`, `SVM_REF` | `HEAD` | `HEAD` = whatever the clone checked out (the repos don't share a default branch name — `interdotensional` is on `master`). Pass a SHA to pin and to bust the layer cache; `build --refresh` does this for you |
| `GIT_USER_NAME` / `GIT_USER_EMAIL` | host values | recorded in `docker history` — pass empty strings if you share the image |

Not installed, deliberately: `jdtls` (~400 MB JDK), `texlab`, the Cadence
language server (`flow`). Their `lsp.lua` blocks are inert but cost nothing.
Binary-exploitation tooling lives in `pwn/binexp/docker-ctf-pwn` instead — that
image needs `--cap-add=SYS_PTRACE`, which shouldn't be granted here.

## Verifying an image

```sh
locale                                                    # LANG=C.UTF-8
tmux -V; fzf --version; tree-sitter --version             # 3.8 / ≥0.75 / ≥0.27
rex version; rex config check; rex terminfo status        # xterm-rex ready, config ok
sh /opt/dotfiles/install.sh --check                       # all links + generated slots ok
zsh -ic 'echo $ZSH_THEME $DISPLAY_MODE $SAVEHIST'         # theme Dark 50000
zsh -ic 'print -l $path' | sort | uniq -d                 # empty — typeset -U works
ls -la ~/.oh-my-zsh/custom/themes/theme.zsh-theme         # symlink from `interdot link`
~/.tmux/plugins/interdimux/scripts/interdimux.sh --doctor
nvim --headless '+Lazy! check' +qa                        # nothing pending => warm
for b in rust-analyzer move-analyzer clangd lua-language-server \
         nomicfoundation-solidity-language-server bash-language-server \
         typescript-language-server pyrefly forge rex imux; do
  printf '%-45s %s\n' "$b" "$(command -v $b || echo MISSING)"; done
```
