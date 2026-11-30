#!/usr/bin/env bash
# Deploy agent-agnostic skills + MCP to opencode, Codex, and Claude Code.
# Idempotent — safe to re-run. See PLAN.md for design.
set -euo pipefail

DOTFILES="${DOTFILES:-$HOME/dotfiles}"
PKG="agents"
AGENTS_SKILLS="$HOME/.agents/skills"
CUA_DRIVER_VERSION="0.33.0"

# Agents that do NOT read ~/.agents/skills get a per-skill symlink farm here.
BRIDGE_DIRS=( "$HOME/.claude/skills" )

hdr() { printf '\n== %s ==\n' "$*"; }
log() { printf '   %s\n' "$*"; }

# Windows runs this under Git Bash, which has no Stow.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) WINDOWS=1 ;;
  *) WINDOWS= ;;
esac

if [ -n "$WINDOWS" ]; then
  # Git Bash's ln -s silently copies unless told to make native symlinks.
  export MSYS="${MSYS:+$MSYS }winsymlinks:nativestrict"
  # jq.exe turns LF into CRLF on output unless asked for binary mode.
  jq() { command jq -b "$@"; }
  # The Cua installer adds this to the user PATH, which running shells miss.
  PATH="$(cygpath "$LOCALAPPDATA")/Programs/Cua/cua-driver/bin:$PATH"
fi

stow_ignored() {
  local pat
  while IFS= read -r pat; do
    case "$pat" in
      "") ;;
      */*) [[ $1 =~ $pat ]] && return 0 ;;
      *) [[ ${1##*/} =~ $pat ]] && return 0 ;;
    esac
  done <"$DOTFILES/$PKG/.stow-local-ignore"
  return 1
}

# Stow's tree folding: link each entry whose target is free or already ours,
# and descend into directories that already exist. Links are absolute because
# the checkout and $HOME can be on different drives.
stow_tree() (
  shopt -s dotglob nullglob
  for src in "$DOTFILES/$PKG$1"/*; do
    rel="$1/${src##*/}"
    dst="$HOME$rel"
    stow_ignored "$rel" && continue
    if [ -d "$src" ] && [ -d "$dst" ] && [ ! -L "$dst" ]; then
      stow_tree "$rel"
    elif { [ ! -e "$dst" ] && [ ! -L "$dst" ]; } || [[ $(readlink "$dst") == "$DOTFILES/$PKG/"* ]]; then
      ln -sfn "$src" "$dst"
    else
      printf 'conflict: %s exists and is not a link into %s\n' "$dst" "$DOTFILES/$PKG" >&2
      exit 1
    fi
  done
)

# 1. prereqs ------------------------------------------------------------------
# ~/.claude/skills as a REAL dir keeps the Case-2 child-symlink bridge layout
# (sidesteps the historical ~/.claude/skills-as-symlink discovery bug).
hdr "prereqs"
if [ -n "$WINDOWS" ]; then
  probe="$HOME/.agents-symlink-probe.$$"
  if ! ln -s "$DOTFILES/$PKG/install.sh" "$probe" 2>/dev/null; then
    printf 'Creating symlinks needs Developer Mode (Settings > System > For developers) or an elevated shell.\n' >&2
    exit 1
  fi
  rm -f "$probe"
fi
mkdir -p "$HOME/.claude/skills" "$HOME/.config/opencode" "$HOME/.codex"
log "ensured ~/.claude/skills, ~/.config/opencode, ~/.codex"

# Replacing an already-current app can leave its daemon using a deleted backup.
if [ "$(cua-driver --version 2>/dev/null || true)" = "cua-driver $CUA_DRIVER_VERSION" ]; then
  log "Cua Driver $CUA_DRIVER_VERSION already installed"
elif [ -n "$WINDOWS" ]; then
  CUA_DRIVER_RS_VERSION="$CUA_DRIVER_VERSION" powershell.exe -NoProfile -ExecutionPolicy Bypass \
    -Command 'irm https://cua.ai/driver/install.ps1 | iex'
  log "installed Cua Driver $CUA_DRIVER_VERSION"
else
  CUA_DRIVER_RS_VERSION="$CUA_DRIVER_VERSION" \
    /bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"
  log "installed Cua Driver $CUA_DRIVER_VERSION"
fi

OTEL_MCP_PACKAGE=$(jq -r '.mcpServers["otel-mcp"].args[0]' "$DOTFILES/$PKG/mcp/servers.json")
uvx --refresh --from "$OTEL_MCP_PACKAGE" python -c \
  'import importlib.metadata; print("opentelemetry-mcp " + importlib.metadata.version("opentelemetry-mcp"))'
log "installed $OTEL_MCP_PACKAGE"

OC_SOURCE="$DOTFILES/$PKG/.config/opencode"
if [ -f "$OC_SOURCE/package-lock.json" ]; then
  npm ci --ignore-scripts --prefix "$OC_SOURCE"
  log "installed OpenCode plugin dependencies"
fi

# 2. stow ---------------------------------------------------------------------
hdr "stow $PKG"
if [ -n "$WINDOWS" ]; then
  stow_tree ""
else
  stow -d "$DOTFILES" -t "$HOME" -R "$PKG"
fi
log "~/.agents -> $(readlink "$HOME/.agents")"
log "~/.agents/skills: $(find "$AGENTS_SKILLS" -maxdepth 1 -mindepth 1 -type d | wc -l | tr -d ' ') skills"

# 3. Claude (and other non-.agents agents) skills bridge ----------------------
hdr "skills bridge"
for dst in "${BRIDGE_DIRS[@]}"; do
  mkdir -p "$dst"
  # drop our previously-created links (so removed skills don't linger)
  find "$dst" -maxdepth 1 -type l | while read -r link; do
    case "$(readlink "$link")" in
      *"/.agents/skills/"*) rm -f "$link" ;;
    esac
  done
  n=0
  for s in "$AGENTS_SKILLS"/*/; do
    [ -d "$s" ] || continue
    ln -sfn "${s%/}" "$dst/$(basename "$s")"
    n=$((n + 1))
  done
  log "$dst: $n skills linked"
done

# 4. Codex: enable skills feature --------------------------------------------
hdr "codex skills flag"
CODEX_CFG="$HOME/.codex/config.toml"
[ -f "$CODEX_CFG" ] || : >"$CODEX_CFG"
if grep -qE '^[[:space:]]*skills[[:space:]]*=[[:space:]]*true' "$CODEX_CFG"; then
  log "already enabled"
elif grep -qE '^[[:space:]]*skills[[:space:]]*=' "$CODEX_CFG"; then
  log "WARNING: a 'skills =' key exists but is not 'true' — leaving as-is"
else
  cp "$CODEX_CFG" "$CODEX_CFG.agents-bak.$$"
  if grep -qE '^\[features\]' "$CODEX_CFG"; then
    awk '1; /^\[features\]/ && !ins {print "skills = true"; ins=1}' \
      "$CODEX_CFG" >"$CODEX_CFG.tmp" && mv "$CODEX_CFG.tmp" "$CODEX_CFG"
    log "added 'skills = true' under existing [features]"
  else
    printf '\n[features]\nskills = true\n' >>"$CODEX_CFG"
    log "appended [features] skills = true"
  fi
fi

# 5. MCP fan-out -------------------------------------------------------------
# Render mcp/servers.json (neutral mcpServers shape) into each tool's own config.
hdr "mcp fan-out"
SRC="$DOTFILES/$PKG/mcp/servers.json"
if [ ! -f "$SRC" ]; then
  log "no mcp/servers.json — skipping"
else
  # A stdio server is installed only where its command resolves on PATH.
  SERVERS="$(mktemp)"
  trap 'rm -f "$SERVERS"' EXIT
  missing=()
  while IFS=$'\t' read -r name cmd; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$name")
      log "skipped $name: $cmd not found on PATH"
    fi
  done < <(jq -r '.mcpServers | to_entries[] | select(.value.command) | "\(.key)\t\(.value.command)"' "$SRC")
  jq '.mcpServers |= with_entries(select(.key as $k | $ARGS.positional | index($k) | not))' \
    "$SRC" --args ${missing[@]+"${missing[@]}"} >"$SERVERS"

  # 5a. opencode -> .mcp in ~/.config/opencode/opencode.jsonc, which OpenCode
  # merges over the tracked opencode.json. Per machine, so kept out of the repo.
  OC="$HOME/.config/opencode/opencode.jsonc"
  [ -f "$OC" ] || printf '{}\n' >"$OC"
  jq --slurpfile src "$SERVERS" '
    def fixenv: gsub("\\$\\{(?<v>[A-Za-z_][A-Za-z0-9_]*)\\}"; "{env:\(.v)}");
    def fixval: if type=="string" then fixenv else . end;
    .mcp = ($src[0].mcpServers | with_entries(
      select((.value.clients // ["opencode", "claude", "codex"]) | index("opencode")) |
      .value |= (
      if (.type=="http" or .type=="sse" or has("url"))
      then {type:"remote", url:(.url|fixenv)}
           + (if .headers then {headers:(.headers|map_values(fixval))} else {} end)
      else {type:"local", command:([.command]+(.args//[])), enabled:true}
           + (if ((.env//{})|length)>0 then {environment:(.env|map_values(fixval))} else {} end)
      end)))
  ' "$OC" >"$OC.tmp" && mv "$OC.tmp" "$OC"
  log "opencode: $(jq '.mcp|length' "$OC") servers -> ~/.config/opencode/opencode.jsonc"

  # 5b. claude -> surgical .mcpServers merge into ~/.claude.json (stateful file!)
  CJ="$HOME/.claude.json"
  if [ -f "$CJ" ]; then
    cp "$CJ" "$CJ.agents-bak"
    jq --slurpfile src "$SERVERS" '
      .mcpServers =($src[0].mcpServers | with_entries(
        select((.value.clients // ["opencode", "claude", "codex"]) | index("claude")) |
        .value |= del(.clients)))
    ' "$CJ" >"$CJ.tmp" && mv "$CJ.tmp" "$CJ"
  else
    jq -n --slurpfile src "$SERVERS" '{mcpServers:($src[0].mcpServers | with_entries(
      select((.value.clients // ["opencode", "claude", "codex"]) | index("claude")) |
      .value |= del(.clients)))}' >"$CJ"
  fi
  log "claude: $(jq '.mcpServers|length' "$CJ") servers -> ~/.claude.json"

  # 5c. codex -> managed [mcp_servers.*] block in ~/.codex/config.toml (stateful!)
  # Preserve pre-existing [mcp_servers.*] outside the markers; do not emit
  # duplicate tables for those servers in the managed block.
  CC="$HOME/.codex/config.toml"
  BEGIN="# >>> agents-mcp (generated) >>>"
  END="# <<< agents-mcp <<<"
  [ -f "$CC" ] || : >"$CC"
  cp "$CC" "$CC.agents-bak"
  awk -v b="$BEGIN" -v e="$END" '$0==b{s=1} s&&$0==e{s=0;next} !s{print}' "$CC" >"$CC.tmp"
  existing=$(awk '/^\[mcp_servers\./ {
    name=$0
    sub(/^\[mcp_servers\./, "", name)
    sub(/\].*$/, "", name)
    sub(/\..*$/, "", name)
    print name
  }' "$CC.tmp" | jq -Rsc 'split("\n") | map(select(length > 0))')
  block=$(jq -r --argjson existing "$existing" '
    def esc: gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
    . as $root |
    .mcpServers |
    with_entries(select((.value.clients // ["opencode", "claude", "codex"]) | index("codex"))) |
    to_entries[] |
    ($root.clientAliases.codex[.key] // .key) as $name |
    select($existing | index($name) | not) |
    "[mcp_servers.\($name)]",
    ( .value as $v |
      if ($v.type=="http" or $v.type=="sse" or ($v|has("url")))
      then "url = \"\($v.url|esc)\""
      else "command = \"\($v.command|esc)\"",
           (if (($v.args//[])|length)>0 then "args = [" + ([$v.args[]|"\"\(.|esc)\""]|join(", ")) + "]" else empty end),
           (if (($v.env//{})|length)>0 then "env = { " + ([$v.env|to_entries[]|"\(.key) = \"\(.value|esc)\""]|join(", ")) + " }" else empty end)
      end ),
    ""
  ' "$SERVERS")
  printf '%s\n\n%s\n%s\n%s\n' "$(cat "$CC.tmp")" "$BEGIN" "$block" "$END" >"$CC"
  rm -f "$CC.tmp"
  log "codex: $(printf '%s\n' "$block" | grep -c '^\[mcp_servers\.' || true) servers -> ~/.codex/config.toml block"
fi

hdr "done"
