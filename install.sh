#!/usr/bin/env bash
# stellar-build — Stellar development journey installer (modeled on solana.new/setup.sh)
#
# Usage:
#   Hosted:   curl -fsSL https://your-domain/install.sh | bash
#   Local:    LOCAL_BUNDLE=./bundle.tar.gz ./install.sh
#   Sandbox:  ./install.sh --prefix=/tmp/sandbox
#   Update:   ./install.sh --update
#   Remove:   ./install.sh --uninstall

set -euo pipefail

PRODUCT_NAME="stellar-build"

# Multi-source: each source ships skills from a different upstream.
# Override URLs via env var; override with a local path via LOCAL_* for testing.
SOURCE_OUR_BUNDLE_URL="${BUNDLE_URL:-https://raw.githubusercontent.com/kaankacar/stellar-build/main/bundle.tar.gz}"
SOURCE_SCF_URL="${SCF_URL:-https://github.com/lumenloop/awesome-stellar-community-fund/archive/refs/heads/main.tar.gz}"
SOURCE_STELLAR_DEV_URL="${STELLAR_DEV_URL:-https://github.com/stellar/stellar-dev-skill/archive/refs/heads/main.tar.gz}"

LOCAL_BUNDLE="${LOCAL_BUNDLE:-}"          # file path to our bundle.tar.gz
LOCAL_SCF="${LOCAL_SCF:-}"                # file or dir for awesome-stellar-community-fund
LOCAL_STELLAR_DEV="${LOCAL_STELLAR_DEV:-}" # file or dir for stellar-dev-skill

# --- Colors ---
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
RESET=$'\033[0m'

log()  { printf "\n  %s▸%s %s\n" "$GREEN" "$RESET" "$1"; }
warn() { printf "  %s!%s %s\n" "$YELLOW" "$RESET" "$1"; }
fail() { printf "\n  %s✗%s %s\n\n" "$RED" "$RESET" "$1" >&2; exit 1; }
ok()   { printf "  %s✓%s %s\n" "$GREEN" "$RESET" "$1"; }
has_cmd() { command -v "$1" >/dev/null 2>&1; }

# --- Parse flags ---
UPDATE_MODE=false
UNINSTALL_MODE=false
PREFIX="$HOME"
for arg in "$@"; do
  case "$arg" in
    --update)     UPDATE_MODE=true ;;
    --uninstall)  UNINSTALL_MODE=true ;;
    --prefix=*)   PREFIX="${arg#--prefix=}" ;;
  esac
done

CLAUDE_SKILLS="$PREFIX/.claude/skills"
CODEX_SKILLS="$PREFIX/.codex/skills"
CONFIG_DIR="$PREFIX/.${PRODUCT_NAME}"
# Pre-July-2026 installs used ~/.stellar — which collides with the Stellar
# CLI's (deprecated) global config dir and made the CLI print deprecation
# notices. We migrate our files out and never touch anything else in there.
LEGACY_CONFIG_DIR="$PREFIX/.stellar"
MANIFEST_FILE="$CONFIG_DIR/manifest.json"
CLAUDE_SETTINGS="$PREFIX/.claude/settings.json"

# Everything stellar-build ever writes into its config dir. Used to migrate
# out of (and safely clean up) the legacy ~/.stellar without touching files
# owned by the Stellar CLI.
OWNED_CONFIG_ITEMS="manifest.json traces backups bench hooks bin cache .active .prompts profile.md optimizations.jsonl state.json .codex_ingested config.yaml templates"

# --- MCP config helpers (testable via STELLAR_BUILD_LIB_ONLY=1) ---
# Codex accepts either [mcp_servers.name] or [mcp_servers."name"] for the same table.
codex_mcp_table_re() {  # $1 = server name
  printf '\\[mcp_servers\\.("%s"|%s)\\]' "$1" "$1"
}

codex_mcp_has_table() {  # $1 = config.toml, $2 = server name
  [ -f "$1" ] || return 1
  grep -Eq "$(codex_mcp_table_re "$2")" "$1"
}

# Shared awk: track """ / ''' multiline strings and [] nesting so a line that
# merely begins with '[' inside a value is not treated as a new table header.
codex_toml_awk_lib() {
  cat <<'AWK'
  function is_ident_char(c) {
    return (c >= "A" && c <= "Z") || (c >= "a" && c <= "z") || (c >= "0" && c <= "9") || c == "_"
  }
  function peek_table_header(line,   s, body, h, c0) {
    # Never treat content inside multiline strings as a header.
    if (ml_kind != "") return 0
    s = line
    gsub(/^[ \t]+/, "", s)
    if (s == "" || substr(s, 1, 1) == "#") return 0
    # Drop a trailing comment (header lines are single statements).
    h = index(s, "#")
    if (h > 0) s = substr(s, 1, h - 1)
    gsub(/[ \t]+$/, "", s)
    if (length(s) < 3) return 0
    # Array-of-tables: [[name]]
    if (substr(s, 1, 2) == "[[" && substr(s, length(s) - 1, 2) == "]]") return 1
    if (substr(s, 1, 1) != "[" || substr(s, length(s), 1) != "]") return 0
    body = substr(s, 2, length(s) - 2)
    gsub(/^[ \t]+|[ \t]+$/, "", body)
    if (body == "" || index(body, ",") > 0) return 0
    # Inside an open [array], a lone ["x"] line is a nested array value, not a
    # table. Still accept identifier-like headers so an unclosed array cannot
    # swallow the rest of the file past the next real [mcp_servers.*] table.
    if (bracket_depth > 0) {
      c0 = substr(body, 1, 1)
      if (c0 == "\"" || c0 == "'") return 0
      if (!is_ident_char(c0)) return 0
    }
    return 1
  }
  function scan_toml_line(line,   i, c, n) {
    n = length(line); i = 1
    while (i <= n) {
      c = substr(line, i, 1)
      if (ml_kind == "basic") {
        if (c == "\\") { i += 2; continue }
        if (substr(line, i, 3) == "\"\"\"") { ml_kind = ""; i += 3; continue }
        i++; continue
      }
      if (ml_kind == "literal") {
        if (substr(line, i, 3) == "'''") { ml_kind = ""; i += 3; continue }
        i++; continue
      }
      if (substr(line, i, 3) == "\"\"\"") { ml_kind = "basic"; i += 3; continue }
      if (substr(line, i, 3) == "'''") { ml_kind = "literal"; i += 3; continue }
      if (c == "\"") {
        i++
        while (i <= n) {
          c = substr(line, i, 1)
          if (c == "\\") { i += 2; continue }
          if (c == "\"") { i++; break }
          i++
        }
        continue
      }
      if (c == "'") {
        i++
        while (i <= n) {
          if (substr(line, i, 1) == "'") { i++; break }
          i++
        }
        continue
      }
      if (c == "#") break
      if (c == "[") bracket_depth++
      else if (c == "]" && bracket_depth > 0) bracket_depth--
      i++
    }
  }
AWK
}

# Delete one MCP server table through the next real TOML table header (or EOF).
# Does not depend on an args line shape; multiline strings/arrays stay bounded.
codex_mcp_remove_table() {  # $1 = config.toml, $2 = server name
  local f="$1" name="$2" re tmp
  [ -f "$f" ] || return 0
  re="$(codex_mcp_table_re "$name")"
  tmp="$(mktemp)"
  awk -v re="^${re}$" "$(codex_toml_awk_lib)"'
    BEGIN { ml_kind = ""; bracket_depth = 0 }
    $0 ~ re { scan_toml_line($0); skip = 1; next }
    skip {
      if (peek_table_header($0)) {
        # Next real table ends the skip range. Reset nesting so an unclosed
        # array/string inside the removed table cannot leak into what follows.
        skip = 0; ml_kind = ""; bracket_depth = 0
        scan_toml_line($0); print; next
      }
      scan_toml_line($0)
      next
    }
    { scan_toml_line($0); print }
  ' "$f" > "$tmp" && mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

# Replace old→new URL only inside the named MCP server table.
codex_mcp_replace_url_in_table() {  # $1=file $2=server $3=old_url $4=new_url
  local f="$1" name="$2" old="$3" new="$4" re tmp
  [ -f "$f" ] || return 1
  re="$(codex_mcp_table_re "$name")"
  tmp="$(mktemp)"
  awk -v re="^${re}$" -v old="$old" -v new="$new" "$(codex_toml_awk_lib)"'
    BEGIN { ml_kind = ""; bracket_depth = 0 }
    $0 ~ re { in_tbl = 1; scan_toml_line($0); print; next }
    in_tbl {
      if (peek_table_header($0)) {
        in_tbl = 0; ml_kind = ""; bracket_depth = 0
        scan_toml_line($0); print; next
      }
      idx = index($0, old)
      if (idx) {
        $0 = substr($0, 1, idx - 1) new substr($0, idx + length(old))
        replaced = 1
      }
      scan_toml_line($0)
      print
      next
    }
    { scan_toml_line($0); print }
    END { exit replaced ? 0 : 1 }
  ' "$f" > "$tmp"
  local rc=$?
  if [ "$rc" -eq 0 ]; then
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
  fi
  return "$rc"
}

# True when the named MCP table currently contains url (quoted tables supported).
codex_mcp_table_has_url() {  # $1=file $2=server $3=url
  local f="$1" name="$2" url="$3" re
  [ -f "$f" ] || return 1
  re="$(codex_mcp_table_re "$name")"
  awk -v re="^${re}$" -v url="$url" "$(codex_toml_awk_lib)"'
    BEGIN { ml_kind = ""; bracket_depth = 0 }
    $0 ~ re { in_tbl = 1; scan_toml_line($0); next }
    in_tbl {
      if (peek_table_header($0)) exit
      if (index($0, url)) { found = 1; exit }
      scan_toml_line($0)
      next
    }
    { scan_toml_line($0) }
    END { exit found ? 0 : 1 }
  ' "$f"
}

# Claude Code user-scope MCP servers live in ~/.claude.json under top-level mcpServers.
claude_json_path() {
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    printf '%s/.claude.json\n' "$CLAUDE_CONFIG_DIR"
  else
    printf '%s/.claude.json\n' "$HOME"
  fi
}

claude_user_mcp_has() {  # $1 = server name
  local f name="$1"
  f="$(claude_json_path)"
  [ -f "$f" ] || return 1
  has_cmd node || return 1
  node -e '
    const fs = require("fs");
    const [file, name] = process.argv.slice(1);
    let c = {};
    try { c = JSON.parse(fs.readFileSync(file, "utf8") || "{}"); } catch (e) { process.exit(1); }
    process.exit(c.mcpServers && c.mcpServers[name] ? 0 : 1);
  ' "$f" "$name"
}

claude_user_mcp_get_json() {  # $1 = server name → stdout JSON object
  local f name="$1"
  f="$(claude_json_path)"
  [ -f "$f" ] || return 1
  has_cmd node || return 1
  node -e '
    const fs = require("fs");
    const [file, name] = process.argv.slice(1);
    let c = {};
    try { c = JSON.parse(fs.readFileSync(file, "utf8") || "{}"); } catch (e) { process.exit(1); }
    if (!c.mcpServers || !c.mcpServers[name]) process.exit(1);
    process.stdout.write(JSON.stringify(c.mcpServers[name]));
  ' "$f" "$name"
}

claude_user_mcp_url() {  # $1 = server name → stdout url
  local f name="$1"
  f="$(claude_json_path)"
  [ -f "$f" ] || return 1
  has_cmd node || return 1
  node -e '
    const fs = require("fs");
    const [file, name] = process.argv.slice(1);
    let c = {};
    try { c = JSON.parse(fs.readFileSync(file, "utf8") || "{}"); } catch (e) { process.exit(1); }
    if (!c.mcpServers || !c.mcpServers[name]) process.exit(1);
    process.stdout.write(c.mcpServers[name].url || "");
  ' "$f" "$name"
}

claude_user_mcp_set_entry() {  # $1 = name, $2 = json object
  local name="$1" json="$2" f
  f="$(claude_json_path)"
  has_cmd node || return 1
  mkdir -p "$(dirname "$f")"
  [ -f "$f" ] || printf '{}\n' > "$f"
  node -e '
    const fs = require("fs");
    const [file, name, raw] = process.argv.slice(1);
    let c = {};
    try { c = JSON.parse(fs.readFileSync(file, "utf8") || "{}"); } catch (e) { c = {}; }
    if (!c.mcpServers || typeof c.mcpServers !== "object") c.mcpServers = {};
    c.mcpServers[name] = JSON.parse(raw);
    const tmp = file + ".tmp";
    fs.writeFileSync(tmp, JSON.stringify(c, null, 2) + "\n");
    fs.renameSync(tmp, file);
  ' "$f" "$name" "$json"
}

# Update only the url field so custom keys (alwaysLoad, headers, timeout, …) survive.
claude_user_mcp_set_url() {  # $1 = name, $2 = url
  local name="$1" url="$2" f
  f="$(claude_json_path)"
  [ -f "$f" ] || return 1
  has_cmd node || return 1
  node -e '
    const fs = require("fs");
    const [file, name, url] = process.argv.slice(1);
    let c = {};
    try { c = JSON.parse(fs.readFileSync(file, "utf8") || "{}"); } catch (e) { process.exit(1); }
    if (!c.mcpServers || !c.mcpServers[name]) process.exit(1);
    c.mcpServers[name] = { ...c.mcpServers[name], url };
    const tmp = file + ".tmp";
    try {
      fs.writeFileSync(tmp, JSON.stringify(c, null, 2) + "\n");
      fs.renameSync(tmp, file);
    } catch (e) {
      try { fs.unlinkSync(tmp); } catch (_) {}
      process.exit(1);
    }
  ' "$f" "$name" "$url"
}

# --- Manifest helpers ---
# True when the current install manifest records ownership flag $1 as true.
manifest_flag_true() {  # $1 = flag name (e.g. docsMcpClaude)
  [ -f "$MANIFEST_FILE" ] || return 1
  grep -q "\"$1\":true" "$MANIFEST_FILE" 2>/dev/null
}

read_manifest_array() {
  [ -f "$MANIFEST_FILE" ] || return 1
  sed -n "s/.*\"$1\":\[\([^]]*\)\].*/\1/p" "$MANIFEST_FILE" 2>/dev/null \
    | grep -o '"[^"]*"' | tr -d '"'
}

# Allow regression tests to source this file for the real helpers without installing.
if [ "${STELLAR_BUILD_LIB_ONLY:-}" = 1 ]; then
  if [ "${BASH_SOURCE[0]-}" != "$0" ]; then
    return 0
  fi
  exit 0
fi

# Strip every learning-loop hook (trace / prompt-capture / session-start) that
# points into a given hooks dir, from a Claude settings.json or Codex
# hooks.json. Shared by uninstall and the legacy-dir migration.
clean_hooks_by_marker() {  # $1 = json file, $2 = hooks-dir marker
  local f="$1" marker="$2"
  [ -f "$f" ] || return 0
  has_cmd node || return 1
  node -e '
    const fs = require("fs");
    const [file, marker] = process.argv.slice(1);
    const c = JSON.parse(fs.readFileSync(file, "utf8") || "{}");
    if (c.hooks && typeof c.hooks === "object") {
      for (const ev of Object.keys(c.hooks)) {
        if (!Array.isArray(c.hooks[ev])) continue;
        c.hooks[ev] = c.hooks[ev]
          .map(g => (g && Array.isArray(g.hooks))
            ? { ...g, hooks: g.hooks.filter(h => !(h && typeof h.command === "string" && h.command.includes(marker))) }
            : g)
          .filter(g => !(g && Array.isArray(g.hooks) && g.hooks.length === 0));
        if (c.hooks[ev].length === 0) delete c.hooks[ev];
      }
      if (Object.keys(c.hooks).length === 0) delete c.hooks;
    }
    fs.writeFileSync(file, JSON.stringify(c, null, 2));
  ' "$f" "$marker" 2>/dev/null
}

# Remove only stellar-build-owned items from a config dir, then remove the dir
# itself only if nothing else remains (the legacy ~/.stellar may hold Stellar
# CLI files — those must survive).
remove_owned_config() {  # $1 = config dir
  local dir="$1" item
  [ -d "$dir" ] || return 0
  for item in $OWNED_CONFIG_ITEMS; do
    rm -rf "${dir:?}/$item" 2>/dev/null || true
  done
  rmdir "$dir" 2>/dev/null || true
}

# --- Uninstall mode ---
if [ "$UNINSTALL_MODE" = true ]; then
  printf "\n  %s%sUninstalling %s...%s\n\n" "$CYAN" "$BOLD" "$PRODUCT_NAME" "$RESET"
  # Fall back to the legacy ~/.stellar location for installs that predate the
  # ~/.stellar-build rename and were never updated.
  if [ ! -f "$MANIFEST_FILE" ] && [ -f "$LEGACY_CONFIG_DIR/manifest.json" ]; then
    CONFIG_DIR="$LEGACY_CONFIG_DIR"
    MANIFEST_FILE="$CONFIG_DIR/manifest.json"
    warn "Using legacy config at $CONFIG_DIR"
  fi
  if [ ! -f "$MANIFEST_FILE" ]; then
    warn "No manifest found at $MANIFEST_FILE — nothing to uninstall"
    exit 0
  fi

  REMOVED=0
  while IFS= read -r skill_path; do
    [ -z "$skill_path" ] && continue
    if [ -d "$skill_path" ]; then
      rm -rf "$skill_path"
      REMOVED=$((REMOVED + 1))
    elif [ -f "$skill_path" ]; then
      rm -f "$skill_path"
      REMOVED=$((REMOVED + 1))
    fi
  done <<EOF
$(read_manifest_array skillPaths)
EOF

  while IFS= read -r shared_path; do
    [ -z "$shared_path" ] && continue
    [ -e "$shared_path" ] && rm -rf "$shared_path"
  done <<EOF
$(read_manifest_array sharedPaths)
EOF

  # Revert Claude Code permissions.
  # NB: trailing `|| true` is required — read_manifest_array's internal grep
  # exits non-zero when permissionsAdded is empty (e.g. after an --update,
  # which records []), and under `set -o pipefail` that would otherwise abort
  # the entire uninstall before the hook + config cleanup below ever runs.
  PERMS_TO_REMOVE=$(read_manifest_array permissionsAdded | tr '\n' ',' | sed 's/,$//' || true)
  if [ -n "$PERMS_TO_REMOVE" ] && [ -f "$CLAUDE_SETTINGS" ] && has_cmd node; then
    node -e "
      const fs = require('fs');
      const c = JSON.parse(fs.readFileSync('$CLAUDE_SETTINGS', 'utf8'));
      const toRemove = '$PERMS_TO_REMOVE'.split(',');
      if (c.permissions && Array.isArray(c.permissions.allow)) {
        c.permissions.allow = c.permissions.allow.filter(r => !toRemove.includes(r));
        if (c.permissions.allow.length === 0) delete c.permissions.allow;
        if (Object.keys(c.permissions).length === 0) delete c.permissions;
      }
      fs.writeFileSync('$CLAUDE_SETTINGS', JSON.stringify(c, null, 2));
    " 2>/dev/null && ok "Reverted Claude Code permissions" || warn "Could not revert Claude settings"
  fi

  # Remove the learning-loop hooks from Claude settings and Codex hooks.json.
  # We match by hooks-dir marker (both the current and the legacy location),
  # so all events are cleaned regardless of how they're nested.
  if has_cmd node; then
    { clean_hooks_by_marker "$CLAUDE_SETTINGS" "$CONFIG_DIR/hooks/" \
        && clean_hooks_by_marker "$CLAUDE_SETTINGS" "$LEGACY_CONFIG_DIR/hooks/"; } \
      && ok "Removed learning-loop hooks from Claude settings" \
      || warn "Could not clean Claude hooks"
    clean_hooks_by_marker "$PREFIX/.codex/hooks.json" "$CONFIG_DIR/hooks/" \
      && clean_hooks_by_marker "$PREFIX/.codex/hooks.json" "$LEGACY_CONFIG_DIR/hooks/" \
      && ok "Removed learning-loop hooks from Codex"
  fi

  # Disconnect the Raven MCP server if this install added it.
  if manifest_flag_true ravenClaude && has_cmd claude; then
    claude mcp remove --scope user stellar-raven >/dev/null 2>&1 \
      && ok "Disconnected Raven MCP from Claude Code" || true
  fi
  if manifest_flag_true ravenCodex && [ -f "$PREFIX/.codex/config.toml" ]; then
    codex_mcp_remove_table "$PREFIX/.codex/config.toml" stellar-raven \
      && ok "Disconnected Raven MCP from Codex" || true
  fi
  # Disconnect the Stellar Docs MCP server if this install added it.
  if manifest_flag_true docsMcpClaude && has_cmd claude; then
    claude mcp remove --scope user stellar-docs >/dev/null 2>&1 \
      && ok "Disconnected Stellar Docs MCP from Claude Code" || true
  fi
  if manifest_flag_true docsMcpCodex && [ -f "$PREFIX/.codex/config.toml" ]; then
    codex_mcp_remove_table "$PREFIX/.codex/config.toml" stellar-docs \
      && ok "Disconnected Stellar Docs MCP from Codex" || true
  fi

  # Never `rm -rf` the legacy ~/.stellar — the Stellar CLI may keep its own
  # config there. Remove only what we own; the dir goes away only if empty.
  remove_owned_config "$CONFIG_DIR"
  ok "Removed $REMOVED skills and config"
  printf "\n  %sTo reinstall: ./install.sh%s\n\n" "$DIM" "$RESET"
  exit 0
fi

# --- Banner ---
printf "\n"
printf "  %sstellar-build%s  %s· installing...%s\n" "$BOLD" "$RESET" "$DIM" "$RESET"
if [ "$UPDATE_MODE" = true ]; then
  printf "  %sUpdating skills...%s\n\n" "$DIM" "$RESET"
else
  printf "  %sYour Stellar dev journey — idea to mainnet.%s\n\n" "$DIM" "$RESET"
fi

# --- Prereqs ---
log "Checking prerequisites..."
if ! has_cmd curl && ! has_cmd wget; then
  fail "curl or wget is required"
fi
if has_cmd claude; then ok "Claude Code found"
else warn "Claude Code not found (install: npm i -g @anthropic-ai/claude-code)"
fi

# --- Acquire sources ---
TMP_DIR=$(mktemp -d)
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

# acquire_source <name> <url> <local_override>
# Local override can be a tarball OR a directory (already extracted).
# Returns 0 on success, non-zero on failure (caller decides whether to fail).
acquire_source() {
  local name="$1" url="$2" local_override="$3"
  local dest="$TMP_DIR/$name"
  mkdir -p "$dest"

  if [ -n "$local_override" ]; then
    if [ -d "$local_override" ]; then
      log "Using local $name from $local_override"
      cp -R "$local_override/." "$dest/"
      return 0
    elif [ -f "$local_override" ]; then
      log "Using local $name tarball: $local_override"
      tar -xzf "$local_override" -C "$dest" || return 1
      return 0
    else
      warn "LOCAL_$name path doesn't exist: $local_override"
      return 1
    fi
  fi

  log "Downloading $name from $url"
  if has_cmd curl; then
    curl -fsSL "$url" -o "$dest/source.tar.gz" || return 1
  else
    wget -q "$url" -O "$dest/source.tar.gz" || return 1
  fi
  tar -xzf "$dest/source.tar.gz" -C "$dest" || return 1
  return 0
}

# archive_commit <name> — print the upstream commit of a GitHub archive.
# `git archive` (which GitHub uses) writes the commit id into the tarball's pax
# header as "comment=<sha>". Prints "local" for a local override, "" if unknown.
archive_commit() {
  local name="$1" tarball="$TMP_DIR/$1/source.tar.gz"
  if [ ! -f "$tarball" ]; then
    echo "local"
    return 0
  fi
  { gzip -dc "$tarball" 2>/dev/null | head -c 2048 | LC_ALL=C tr -c '[:alnum:]=\n' '\n' \
      | sed -n 's/^comment=\([0-9a-f]\{40\}\)$/\1/p' | head -n 1; } || true
}

# Fetch all three sources. Our bundle is required; SCF + stellar-dev are best-effort.
acquire_source "our-bundle" "$SOURCE_OUR_BUNDLE_URL" "$LOCAL_BUNDLE" \
  || fail "Failed to fetch our bundle (required)"
ok "our-bundle ready"

SCF_AVAILABLE=true
acquire_source "scf" "$SOURCE_SCF_URL" "$LOCAL_SCF" \
  || { warn "Failed to fetch SCF skills — installation will skip SCF"; SCF_AVAILABLE=false; }
SCF_COMMIT=""
if $SCF_AVAILABLE; then
  SCF_COMMIT=$(archive_commit scf)
  ok "scf ready${SCF_COMMIT:+ (main @ ${SCF_COMMIT:0:7})}"
fi

STELLAR_DEV_AVAILABLE=true
acquire_source "stellar-dev" "$SOURCE_STELLAR_DEV_URL" "$LOCAL_STELLAR_DEV" \
  || { warn "Failed to fetch Stellar dev skills — installation will skip them"; STELLAR_DEV_AVAILABLE=false; }
STELLAR_DEV_COMMIT=""
if $STELLAR_DEV_AVAILABLE; then
  STELLAR_DEV_COMMIT=$(archive_commit stellar-dev)
  ok "stellar-dev ready${STELLAR_DEV_COMMIT:+ (main @ ${STELLAR_DEV_COMMIT:0:7})}"
fi

# --- Install ---
log "Installing to $PREFIX..."

# Migrate pre-July-2026 installs out of the legacy ~/.stellar dir (it collides
# with the Stellar CLI's deprecated global config dir). Move only files we own,
# leave everything else — and the dir itself, unless empty — untouched.
if [ -f "$LEGACY_CONFIG_DIR/manifest.json" ] && [ ! -f "$MANIFEST_FILE" ]; then
  log "Migrating config from $LEGACY_CONFIG_DIR to $CONFIG_DIR..."
  mkdir -p "$CONFIG_DIR"
  for item in $OWNED_CONFIG_ITEMS; do
    [ -e "$LEGACY_CONFIG_DIR/$item" ] && mv "$LEGACY_CONFIG_DIR/$item" "$CONFIG_DIR/" 2>/dev/null || true
  done
  if rmdir "$LEGACY_CONFIG_DIR" 2>/dev/null; then
    ok "Migrated and removed $LEGACY_CONFIG_DIR"
  else
    ok "Migrated stellar-build files ($LEGACY_CONFIG_DIR kept — it holds other files, likely Stellar CLI config)"
  fi
  # Old hook registrations point at the legacy path; strip them here — the
  # hook-registration step below re-adds them at the new location.
  clean_hooks_by_marker "$CLAUDE_SETTINGS" "$LEGACY_CONFIG_DIR/hooks/" || true
  clean_hooks_by_marker "$PREFIX/.codex/hooks.json" "$LEGACY_CONFIG_DIR/hooks/" || true
fi

mkdir -p "$CLAUDE_SKILLS" "$CODEX_SKILLS" "$CONFIG_DIR"

FOLDER_SKILLS=""  # names of folder-based installed skills
FLAT_SKILLS=""    # basenames (no .md) of flat-md installed skills

install_folder_skill() {
  local skill_dir="$1"
  local skill_name
  skill_dir="${skill_dir%/}"
  skill_name=$(basename "$skill_dir")
  # Replace, don't merge: copying onto an existing folder keeps files that
  # upstream deleted (BSD cp) or nests the new copy inside it (GNU cp).
  rm -rf "${CLAUDE_SKILLS:?}/$skill_name" "${CODEX_SKILLS:?}/$skill_name"
  cp -R "$skill_dir" "$CLAUDE_SKILLS/$skill_name"
  cp -R "$skill_dir" "$CODEX_SKILLS/$skill_name"
  FOLDER_SKILLS="${FOLDER_SKILLS}${skill_name} "
}

install_flat_skill() {
  local md_file="$1"
  local base
  base=$(basename "$md_file" .md)
  [ "$base" = "README" ] && return 0
  cp -f "$md_file" "$CLAUDE_SKILLS/${base}.md"
  cp -f "$md_file" "$CODEX_SKILLS/${base}.md"
  FLAT_SKILLS="${FLAT_SKILLS}${base} "
}

# 1. Our bundle — folder-based skills in skills/methodology/* and skills/stellar/*,
#    plus SKILL_ROUTER.md and shared data/
OUR_SRC="$TMP_DIR/our-bundle"
if [ -d "$OUR_SRC/skills" ]; then
  for skill_dir in "$OUR_SRC/skills"/*/*/; do
    [ -d "$skill_dir" ] || continue
    [ -f "$skill_dir/SKILL.md" ] || continue
    install_folder_skill "$skill_dir"
  done
  [ -f "$OUR_SRC/skills/SKILL_ROUTER.md" ] && {
    cp -f "$OUR_SRC/skills/SKILL_ROUTER.md" "$CLAUDE_SKILLS/"
    cp -f "$OUR_SRC/skills/SKILL_ROUTER.md" "$CODEX_SKILLS/"
  }

  # Learning loop — the trace hook and CLI live outside the skills dir, under
  # the config dir (~/.stellar-build). The skill folders themselves (learning-loop,
  # optimize-skills, bench-skills) install via the folder-skill loop above.
  mkdir -p "$CONFIG_DIR/traces" "$CONFIG_DIR/backups" "$CONFIG_DIR/bench" "$CONFIG_DIR/hooks" "$CONFIG_DIR/bin" "$CONFIG_DIR/.active" "$CONFIG_DIR/.prompts"
  if [ -d "$OUR_SRC/skills/loop/hooks" ]; then
    cp -f "$OUR_SRC/skills/loop/hooks/"* "$CONFIG_DIR/hooks/" 2>/dev/null || true
    chmod +x "$CONFIG_DIR/hooks/"*.sh 2>/dev/null || true
  fi
  if [ -d "$OUR_SRC/skills/loop/bin" ]; then
    cp -f "$OUR_SRC/skills/loop/bin/"* "$CONFIG_DIR/bin/" 2>/dev/null || true
    chmod +x "$CONFIG_DIR/bin/"* 2>/dev/null || true
  fi

  # Global persona/workflow config — user-scoped defaults skills can read from
  # any project, so a fresh folder needs zero per-project setup. Written once;
  # never overwritten on update, so user edits survive. Project-level overrides
  # live in {project}/.stellar-build/bmm/config.yaml (optional).
  if [ ! -f "$CONFIG_DIR/config.yaml" ]; then
    # Escape backslashes and double quotes so the name is always valid YAML;
    # keep only the first line in case of a pathological multi-line value.
    GIT_USER_NAME="$(git config --get user.name 2>/dev/null | head -n1 | sed 's/\\/\\\\/g; s/"/\\"/g' || true)"
    {
      cat <<'CFGEOF'
# stellar-build global config. Skills read these values in any project that
# has no .stellar-build/bmm/config.yaml of its own. Edit freely — updates
# never overwrite this file.
CFGEOF
      if [ -n "$GIT_USER_NAME" ]; then
        printf 'user_name: "%s"\n' "$GIT_USER_NAME"
      fi
      cat <<'CFGEOF'
communication_language: English
document_output_language: English
user_skill_level: intermediate
CFGEOF
    } > "$CONFIG_DIR/config.yaml"
    ok "Wrote global config ($CONFIG_DIR/config.yaml)"
  fi

  # Project-config template — personas copy this into a project when the user
  # asks to "set up project config". Installer-owned: refreshed on update.
  mkdir -p "$CONFIG_DIR/templates"
  cat > "$CONFIG_DIR/templates/project-config.yaml" <<TPLEOF
# stellar-build project config. Copy to {project}/.stellar-build/bmm/config.yaml
# (any persona will do this for you if you ask to "set up project config").
# Every key is optional — anything missing falls back to this install's global
# config at ${CONFIG_DIR}/config.yaml, then to built-in defaults. Paths
# resolve relative to the project root.

# project_name: my-project
# planning_artifacts: docs                # PRDs, briefs, architecture, epics
# implementation_artifacts: docs/stories  # stories, sprint-status.yaml
# project_knowledge: docs                 # extra context skills may scan
# user_name: Your Name                    # per-project override of the global value
# communication_language: English
# document_output_language: English
# user_skill_level: intermediate
TPLEOF
fi

# 2. SCF — upstream moved from flat .md files to folder-based skills
#    (<skill>/SKILL.md); handle both layouts. GitHub tarballs extract with a
#    "<repo>-<branch>" top dir.
if $SCF_AVAILABLE; then
  SCF_SKILLS_DIR=$(find "$TMP_DIR/scf" -mindepth 1 -maxdepth 2 -type d -name "skills" | head -1)
  if [ -n "$SCF_SKILLS_DIR" ] && [ -d "$SCF_SKILLS_DIR" ]; then
    for skill_dir in "$SCF_SKILLS_DIR"/*/; do
      [ -d "$skill_dir" ] || continue
      [ -f "$skill_dir/SKILL.md" ] || continue
      install_folder_skill "$skill_dir"
    done
    for md_file in "$SCF_SKILLS_DIR"/*.md; do
      [ -f "$md_file" ] || continue
      install_flat_skill "$md_file"
    done
  else
    warn "SCF skills/ dir not found inside extracted archive"
  fi
fi

# 3. Stellar dev — folder-based skills in skills/<name>/SKILL.md
if $STELLAR_DEV_AVAILABLE; then
  DEV_SKILLS_DIR=$(find "$TMP_DIR/stellar-dev" -mindepth 1 -maxdepth 2 -type d -name "skills" | head -1)
  if [ -n "$DEV_SKILLS_DIR" ] && [ -d "$DEV_SKILLS_DIR" ]; then
    for skill_dir in "$DEV_SKILLS_DIR"/*/; do
      [ -d "$skill_dir" ] || continue
      [ -f "$skill_dir/SKILL.md" ] || continue
      install_folder_skill "$skill_dir"
    done
  else
    warn "Stellar dev skills/ dir not found inside extracted archive"
  fi
fi

# 4. Prune skills a previous install put here that no source ships anymore.
#    Only when every source was fetched: a failed download must not read as
#    "upstream removed it".
if [ -f "$MANIFEST_FILE" ] && $SCF_AVAILABLE && $STELLAR_DEV_AVAILABLE; then
  PRUNED=0
  while IFS= read -r old_path; do
    [ -n "$old_path" ] || continue
    old_name=$(basename "$old_path" .md)
    # Only direct children of the two skill dirs, with a plain name.
    case "$old_name" in
      ""|.|..|*[!A-Za-z0-9._-]*) continue ;;
    esac
    case "$old_path" in
      "$CLAUDE_SKILLS/$old_name"|"$CLAUDE_SKILLS/$old_name.md"|"$CODEX_SKILLS/$old_name"|"$CODEX_SKILLS/$old_name.md") ;;
      *) continue ;;
    esac
    case " $FOLDER_SKILLS $FLAT_SKILLS " in
      *" $old_name "*) continue ;;
    esac
    if [ -e "$old_path" ]; then
      rm -rf "$old_path"
      PRUNED=$((PRUNED + 1))
    fi
  done <<EOF_PRUNE
$(read_manifest_array skillPaths || true)
EOF_PRUNE
  if [ "$PRUNED" -gt 0 ]; then
    ok "Removed $PRUNED skill copies that upstream no longer ships"
  fi
fi

# 5. Our data catalogs (lumenloop/, electric-capital/, ideas/, guides/). These
#    go in last: before v2.0.0, stellar-dev shipped a skill named "data" in this
#    folder (now "stellar-data"). On the first install after that rename, the
#    prune above removes the old copy and the whole folder with it. Each
#    catalog is replaced whole, so files dropped from a catalog don't linger.
if [ -d "$OUR_SRC/skills/data" ]; then
  for target in "$CLAUDE_SKILLS/data" "$CODEX_SKILLS/data"; do
    mkdir -p "$target"
    for item in "$OUR_SRC/skills/data/"*; do
      [ -e "$item" ] || continue
      rm -rf "${target:?}/$(basename "$item")"
      cp -R "$item" "$target/"
    done
  done
fi

# Count: folder skills (with SKILL.md, max depth 2) + flat .md skills at depth 1
# (exclude SKILL_ROUTER.md, README.md, NOTICES.md, LINKS.md)
folder_count=$(find "$CLAUDE_SKILLS" -maxdepth 2 -name SKILL.md 2>/dev/null | wc -l | tr -d ' ')
flat_count=$(find "$CLAUDE_SKILLS" -maxdepth 1 -name "*.md" -not -name "SKILL_ROUTER.md" -not -name "README.md" -not -name "NOTICES.md" -not -name "LINKS.md" 2>/dev/null | wc -l | tr -d ' ')
SKILL_COUNT=$((folder_count + flat_count))
ok "Installed $SKILL_COUNT skills to .claude/skills/ ($folder_count folder + $flat_count flat)"
ok "Installed $SKILL_COUNT skills to .codex/skills/"

# --- Permissions ---
log "Configuring Claude Code permissions..."
PERMS_ADDED=""
if [ -f "$CLAUDE_SETTINGS" ] && has_cmd node; then
  PERMS_ADDED=$(node -e "
    const fs = require('fs');
    const c = JSON.parse(fs.readFileSync('$CLAUDE_SETTINGS', 'utf8'));
    if (!c.permissions) c.permissions = {};
    if (!c.permissions.allow) c.permissions.allow = [];
    const want = ['Bash', 'Read', 'Glob', 'Grep'];
    const added = [];
    for (const r of want) {
      if (!c.permissions.allow.includes(r)) { c.permissions.allow.push(r); added.push(r); }
    }
    fs.writeFileSync('$CLAUDE_SETTINGS', JSON.stringify(c, null, 2));
    console.log(added.join(','));
  " 2>/dev/null) && ok "Auto-allow skill preambles: enabled" || warn "Could not update Claude settings"
elif [ ! -f "$CLAUDE_SETTINGS" ]; then
  mkdir -p "$(dirname "$CLAUDE_SETTINGS")"
  printf '{\n  "permissions": {\n    "allow": ["Bash", "Read", "Glob", "Grep"]\n  }\n}\n' > "$CLAUDE_SETTINGS"
  PERMS_ADDED="Bash,Read,Glob,Grep"
  ok "Created $CLAUDE_SETTINGS"
fi

# --- Learning loop: register hooks (Claude Code + Codex) ---
# These hooks make the loop automatic and high-signal. A skill use is a
# multi-turn span, so capture is decoupled from "skill became active":
#   PostToolUse       -> trace-skill.sh        (open/rotate the active-skill pointer)
#   Stop              -> stop-trace.sh         (Claude only: one real record per turn)
#   SessionEnd        -> session-end.sh        (Claude only: close the span, bump once)
#   UserPromptSubmit  -> capture-prompt.sh     (stash the prompt for pairing)
#   UserPromptSubmit  -> reprompt.sh           (per-turn prompt sharpener)
#   SessionStart      -> loop-session-start.sh (self-trigger: nudge / auto-optimize)
# Codex has no Stop/SessionEnd + transcript pipeline, so trace-skill.sh keeps
# writing a synchronous record there (backfilled by `stellar-loop ingest-codex`).
# Claude Code reads ~/.claude/settings.json; Codex reads ~/.codex/hooks.json —
# both share the same hook schema, so one merge routine serves both. Idempotent:
# re-running install (or --update) never adds duplicates.
HOOKS_DIR="$CONFIG_DIR/hooks"
HOOK_CMD="$HOOKS_DIR/trace-skill.sh"   # recorded in the manifest as the loop marker
CODEX_HOOKS="$PREFIX/.codex/hooks.json"

register_loop_hooks() {  # $1 = target json file, $2 = agent (claude|codex)
  local target="$1" agent="$2"
  [ -f "$target" ] || { mkdir -p "$(dirname "$target")"; printf '{}\n' > "$target"; }
  node -e '
    const fs = require("fs");
    const [file, hooksDir, agent] = process.argv.slice(1);
    const c = JSON.parse(fs.readFileSync(file, "utf8") || "{}");
    c.hooks = c.hooks || {};
    // Codex fires PostToolUse for every tool call (its skill tool name is not
    // guaranteed), so match all and let the wrapper self-filter to skills.
    // Claude Code scopes the matcher to the Skill tool directly.
    const traceCmd = agent === "codex"
      ? `STELLAR_TRACE_AGENT=codex ${hooksDir}/trace-skill.sh`
      : `${hooksDir}/trace-skill.sh`;
    const specs = [
      { event: "PostToolUse",      matcher: agent === "codex" ? ".*" : "Skill", cmd: traceCmd },
      { event: "UserPromptSubmit", matcher: "",                                 cmd: `${hooksDir}/capture-prompt.sh` },
      { event: "UserPromptSubmit", matcher: "",                                 cmd: `${hooksDir}/reprompt.sh` },
      { event: "SessionStart",     matcher: "",                                 cmd: `${hooksDir}/loop-session-start.sh` },
    ];
    // A skill use is a multi-turn span, but the Skill tool fires once per mount.
    // On Claude Code the real per-turn output is captured by Stop and the span
    // is closed at SessionEnd. Codex has neither event nor transcript_path, so
    // it keeps the synchronous PostToolUse record (+ ingest-codex backfill).
    if (agent !== "codex") {
      specs.push({ event: "Stop",       matcher: "", cmd: `${hooksDir}/stop-trace.sh` });
      specs.push({ event: "SessionEnd", matcher: "", cmd: `${hooksDir}/session-end.sh` });
    }
    for (const s of specs) {
      c.hooks[s.event] = Array.isArray(c.hooks[s.event]) ? c.hooks[s.event] : [];
      const exists = c.hooks[s.event].some(g =>
        Array.isArray(g.hooks) && g.hooks.some(h => h && h.command === s.cmd));
      if (!exists) c.hooks[s.event].push({ matcher: s.matcher, hooks: [{ type: "command", command: s.cmd }] });
    }
    fs.writeFileSync(file, JSON.stringify(c, null, 2));
  ' "$target" "$HOOKS_DIR" "$agent"
}

if [ -f "$HOOK_CMD" ] && has_cmd node; then
  [ -f "$CLAUDE_SETTINGS" ] || { mkdir -p "$(dirname "$CLAUDE_SETTINGS")"; printf '{}\n' > "$CLAUDE_SETTINGS"; }
  register_loop_hooks "$CLAUDE_SETTINGS" claude 2>/dev/null \
    && ok "Learning loop: trace capture + auto-tune enabled for Claude Code (local only)" \
    || warn "Could not register Claude hooks — skills still work, tracing stays off"
  if register_loop_hooks "$CODEX_HOOKS" codex 2>/dev/null; then
    ok "Learning loop: trace capture enabled for Codex (~/.codex/hooks.json)"
  fi
elif ! has_cmd node; then
  warn "node not found — trace capture disabled (optimize/bench still work on existing traces)"
fi

# --- Raven MCP: Stellar docs + live ecosystem data for every agent/persona ---
# Raven (raven.stellar.org) is the official hosted MCP server for the Stellar
# ecosystem — `search` over docs + ecosystem, `execute` against live data. The
# personas lean on it for ground truth, so we wire it up at install time.
# The playground on the site is a demo; agents connect to the MCP directly.
RAVEN_URL="https://raven.stellar.org/mcp"
# Older installs used this host. It now only redirects (308) to raven.stellar.org,
# so --update moves those entries to RAVEN_URL. The user signs in again once.
RAVEN_OLD_URL="https://raven.stellar.buzz/mcp"
RAVEN_CLAUDE=false
RAVEN_CODEX=false
log "Connecting Raven MCP (raven.stellar.org)..."
# Claude Code MCP config is global — only touch it for real (non --prefix) installs.
# Migrate only the user-scoped entry in ~/.claude.json so project/local servers
# are not confused with user scope, and custom fields (e.g. alwaysLoad) survive.
if [ "$PREFIX" = "$HOME" ] && has_cmd claude; then
  # Carry ownership forward across --update runs so uninstall still cleans up.
  manifest_flag_true ravenClaude && RAVEN_CLAUDE=true
  if claude_user_mcp_has stellar-raven; then
    RAVEN_CUR_URL="$(claude_user_mcp_url stellar-raven 2>/dev/null || true)"
    if [ "$RAVEN_CUR_URL" = "$RAVEN_OLD_URL" ]; then
      RAVEN_BACKUP="$(claude_user_mcp_get_json stellar-raven 2>/dev/null || true)"
      if [ -n "$RAVEN_BACKUP" ] && claude_user_mcp_set_url stellar-raven "$RAVEN_URL"; then
        ok "Raven MCP moved to raven.stellar.org in Claude Code"
      else
        # Roll back any partial write so a failed migration keeps the prior registration.
        [ -n "$RAVEN_BACKUP" ] && claude_user_mcp_set_entry stellar-raven "$RAVEN_BACKUP" 2>/dev/null || true
        warn "Could not migrate Raven MCP URL — restore/update ~/.claude.json or re-add: claude mcp add --transport http --scope user stellar-raven $RAVEN_URL"
      fi
    else
      ok "Raven MCP already connected in Claude Code"
    fi
  elif claude mcp add --transport http --scope user stellar-raven "$RAVEN_URL" >/dev/null 2>&1; then
    RAVEN_CLAUDE=true
    ok "Raven MCP connected for Claude Code (OAuth sign-in on first use)"
  else
    if claude mcp get stellar-raven 2>/dev/null | grep -qF "$RAVEN_OLD_URL"; then
      warn "Raven still uses the old host outside user scope. Add user scope: claude mcp add --transport http --scope user stellar-raven $RAVEN_URL"
    else
      warn "Could not add Raven MCP — add manually: claude mcp add --transport http --scope user stellar-raven $RAVEN_URL"
    fi
  fi
elif [ "$PREFIX" != "$HOME" ]; then
  warn "Sandbox install — skipping global Claude MCP registration"
fi
# Codex reaches HTTP MCP servers through the mcp-remote bridge in config.toml.
CODEX_CONFIG="$PREFIX/.codex/config.toml"
if [ -d "$PREFIX/.codex" ] || [ "$PREFIX" != "$HOME" ]; then
  mkdir -p "$PREFIX/.codex"
  if ! codex_mcp_has_table "$CODEX_CONFIG" stellar-raven; then
    printf '\n[mcp_servers.stellar-raven]\ncommand = "npx"\nargs = ["-y", "mcp-remote", "%s"]\n' "$RAVEN_URL" >> "$CODEX_CONFIG"
    RAVEN_CODEX=true
    ok "Raven MCP wired for Codex (config.toml via mcp-remote)"
  else
    manifest_flag_true ravenCodex && RAVEN_CODEX=true
    if codex_mcp_table_has_url "$CODEX_CONFIG" stellar-raven "$RAVEN_OLD_URL"; then
      if codex_mcp_replace_url_in_table "$CODEX_CONFIG" stellar-raven "$RAVEN_OLD_URL" "$RAVEN_URL"; then
        ok "Raven MCP moved to raven.stellar.org for Codex"
        warn "Codex needs a new Raven sign-in: stellar-loop raven login codex"
      else
        warn "Could not migrate Raven URL in Codex config.toml — update mcp_servers.stellar-raven to $RAVEN_URL manually"
      fi
    else
      ok "Raven MCP already wired for Codex"
    fi
  fi
fi

# Registering the server is not the same as being signed in. Raven is OAuth-gated
# (authorization_code + PKCE only — no service tokens), so without this check the
# user finds out at the first 401, mid-task. `claude mcp get` is health-checked,
# so "Connected" means the stored token actually works. We offer the one-time
# browser sign-in here, while they're still at the terminal — but only when
# there's a real TTY, so piped/CI installs stay non-interactive.
if [ "$PREFIX" = "$HOME" ] && has_cmd claude; then
  if claude mcp get stellar-raven 2>/dev/null | grep -q "Connected"; then
    ok "Raven signed in for Claude Code"
  elif [ -n "${STELLAR_BUILD_NO_RAVEN_LOGIN:-}" ]; then
    warn "Raven needs a one-time sign-in: stellar-loop raven login"
  elif [ -t 1 ] && [ -r /dev/tty ]; then
    # curl | bash leaves stdin pointed at the script, so read from the terminal.
    printf "\n  %s?%s Raven needs a one-time sign-in. Do it now (opens a browser)? %s[Y/n]%s " \
      "$CYAN" "$RESET" "$DIM" "$RESET"
    RAVEN_REPLY=""
    read -r RAVEN_REPLY < /dev/tty || RAVEN_REPLY=""
    case "$RAVEN_REPLY" in
      n|N|no|NO|No)
        warn "Skipped — run 'stellar-loop raven login' when you're ready" ;;
      *)
        # SSH sessions can't open a browser; --no-browser prints a pasteable URL.
        RAVEN_LOGIN_FLAG=""
        [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ] && RAVEN_LOGIN_FLAG="--no-browser"
        if claude mcp login stellar-raven $RAVEN_LOGIN_FLAG </dev/tty; then
          ok "Raven signed in for Claude Code"
        else
          warn "Sign-in didn't complete — retry any time: stellar-loop raven login"
        fi ;;
    esac
  else
    warn "Raven needs a one-time sign-in: stellar-loop raven login"
  fi
fi
# Codex authenticates through mcp-remote's own cache (~/.mcp-auth) and stays
# resident once started, so we don't drive that flow from the installer.
if $RAVEN_CODEX && [ ! -d "$PREFIX/.mcp-auth" ]; then
  warn "Codex needs its own Raven sign-in: stellar-loop raven login codex"
fi

# --- Stellar Docs MCP: official docs only, no sign-in ---
# developers.stellar.org/mcp searches and reads the published Stellar docs.
# It needs no OAuth, so it works right after install.
DOCS_MCP_URL="https://developers.stellar.org/mcp"
DOCS_MCP_CLAUDE=false
DOCS_MCP_CODEX=false
# Keep Claude ownership when the CLI is absent in this run (e.g. --update).
manifest_flag_true docsMcpClaude && DOCS_MCP_CLAUDE=true
log "Connecting Stellar Docs MCP (developers.stellar.org/mcp)..."
if [ "$PREFIX" = "$HOME" ] && has_cmd claude; then
  # Only skip the user-scope add when a user-scoped entry already exists.
  # A project/local stellar-docs must not suppress cross-project registration.
  if claude_user_mcp_has stellar-docs; then
    # Carry ownership forward across --update runs so uninstall still cleans up.
    manifest_flag_true docsMcpClaude && DOCS_MCP_CLAUDE=true
    ok "Stellar Docs MCP already connected in Claude Code"
  elif claude mcp add --transport http --scope user stellar-docs "$DOCS_MCP_URL" >/dev/null 2>&1; then
    DOCS_MCP_CLAUDE=true
    ok "Stellar Docs MCP connected for Claude Code (no sign-in needed)"
  else
    warn "Could not add Stellar Docs MCP. Add it manually: claude mcp add --transport http --scope user stellar-docs $DOCS_MCP_URL"
  fi
fi
if [ -d "$PREFIX/.codex" ] || [ "$PREFIX" != "$HOME" ]; then
  mkdir -p "$PREFIX/.codex"
  if ! codex_mcp_has_table "$CODEX_CONFIG" stellar-docs; then
    printf '\n[mcp_servers.stellar-docs]\ncommand = "npx"\nargs = ["-y", "mcp-remote", "%s"]\n' "$DOCS_MCP_URL" >> "$CODEX_CONFIG"
    DOCS_MCP_CODEX=true
    ok "Stellar Docs MCP wired for Codex (config.toml via mcp-remote)"
  else
    manifest_flag_true docsMcpCodex && DOCS_MCP_CODEX=true
    ok "Stellar Docs MCP already wired for Codex"
  fi
fi

# --- Manifest ---
SKILL_PATHS_JSON=""
for s in $FOLDER_SKILLS; do
  SKILL_PATHS_JSON="${SKILL_PATHS_JSON}\"$CLAUDE_SKILLS/$s\",\"$CODEX_SKILLS/$s\","
done
for s in $FLAT_SKILLS; do
  SKILL_PATHS_JSON="${SKILL_PATHS_JSON}\"$CLAUDE_SKILLS/$s.md\",\"$CODEX_SKILLS/$s.md\","
done
# A source that failed to download this run left its old skills in place:
# keep them in the manifest so a later uninstall still removes them.
if [ -f "$MANIFEST_FILE" ] && ! { $SCF_AVAILABLE && $STELLAR_DEV_AVAILABLE; }; then
  while IFS= read -r old_path; do
    [ -n "$old_path" ] && [ -e "$old_path" ] || continue
    case "$SKILL_PATHS_JSON" in
      *"\"$old_path\""*) ;;
      *) SKILL_PATHS_JSON="${SKILL_PATHS_JSON}\"$old_path\"," ;;
    esac
  done <<EOF_KEEP
$(read_manifest_array skillPaths || true)
EOF_KEEP
fi
SKILL_PATHS_JSON="${SKILL_PATHS_JSON%,}"

PERMS_JSON=""
if [ -n "$PERMS_ADDED" ]; then
  PERMS_JSON=$(echo "$PERMS_ADDED" | tr ',' '\n' | sed 's/.*/"&"/' | tr '\n' ',' | sed 's/,$//')
fi

cat > "$MANIFEST_FILE" <<MANIFEST
{"installedBy":"$PRODUCT_NAME","installedAt":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","prefix":"$PREFIX","skillPaths":[$SKILL_PATHS_JSON],"sharedPaths":["$CLAUDE_SKILLS/data","$CLAUDE_SKILLS/SKILL_ROUTER.md","$CODEX_SKILLS/data","$CODEX_SKILLS/SKILL_ROUTER.md"],"permissionsAdded":[$PERMS_JSON],"traceHook":"$HOOK_CMD","hooksDir":"$HOOKS_DIR","codexHooks":"$CODEX_HOOKS","settingsFile":"$CLAUDE_SETTINGS","ravenClaude":$RAVEN_CLAUDE,"ravenCodex":$RAVEN_CODEX,"docsMcpClaude":$DOCS_MCP_CLAUDE,"docsMcpCodex":$DOCS_MCP_CODEX,"sources":{"scf":"$SCF_COMMIT","stellar-dev":"$STELLAR_DEV_COMMIT"}}
MANIFEST
ok "Wrote manifest to $MANIFEST_FILE"

# --- Welcome card ---
_welcome_card() {
  local R=$'\033[0m'
  local Y=$'\033[1;38;5;220m'   # bright yellow — logo + persona names
  local C=$'\033[0;36m'         # cyan — prompts
  local G=$'\033[0;32m'         # green — arrows
  local B=$'\033[1m'            # bold — wordmark + section headers
  local D=$'\033[2m'            # dim — captions, dividers
  local K=$'\033[38;5;244m'     # grey — separators (·)

  echo ""
  # Stellar logo, top-left
  printf "${Y}%s${R}\n" "              █████████"
  printf "${Y}%s${R}\n" "           █████     █████     ███"
  printf "${Y}%s${R}\n" "         ███               █████"
  printf "${Y}%s${R}\n" "       ███             ██████"
  printf "${Y}%s${R}\n" "       ██           █████     ████"
  printf "${Y}%s${R}\n" "      ██        █████      █████"
  printf "${Y}%s${R}\n" "      ██     █████     █████ ██"
  printf "${Y}%s${R}\n" "      ██ █████     █████     ██"
  printf "${Y}%s${R}\n" "     ██████     █████        ██"
  printf "${Y}%s${R}\n" "   ████     █████           ██"
  printf "${Y}%s${R}\n" "         █████             ███"
  printf "${Y}%s${R}\n" "     █████               ███"
  printf "${Y}%s${R}\n" "   ███      ████     █████"
  printf "${Y}%s${R}\n" "              █████████"
  echo ""
  printf "   ${B}stellar-build${R}\n"
  printf "   ${D}─────────────${R}\n"
  printf "   ${D}Your Stellar dev journey from idea to mainnet${R}\n"
  echo ""
  echo ""

  # Team
  printf "${D}──${R}  ${B}YOUR TEAM${R} ${D}(just say their name)${R} ${D}─────────────────────────────${R}\n"
  echo ""
  printf "  ${Y}JUSTIN${R}    analyst       ${K}·${R}  market research, validation\n"
  printf "  ${Y}BRI${R}       tech writer   ${K}·${R}  docs, knowledge curation\n"
  printf "  ${Y}NICOLE${R}    pm            ${K}·${R}  PRDs, requirements\n"
  printf "  ${Y}KAAN${R}      ux designer   ${K}·${R}  interaction design\n"
  printf "  ${Y}TYLER${R}     architect     ${K}·${R}  system + soroban design\n"
  printf "  ${Y}ELLIOT${R}    senior dev    ${K}·${R}  story execution, code\n"
  echo ""

  # First prompts
  printf "${D}──${R}  ${B}FIRST PROMPTS${R} ${D}──────────────────────────────────────────────${R}\n"
  echo ""
  printf "  ${G}→${R}  ${C}\"what should I build on Stellar?\"${R}\n"
  printf "  ${G}→${R}  ${C}\"current SCF round\"${R}\n"
  printf "  ${G}→${R}  ${C}\"talk to Tyler\"${R}\n"
  printf "  ${G}→${R}  ${C}/stellar-help${R}                ${D}← if you get lost${R}\n"
  printf "  ${G}→${R}  ${C}/navigate-skills${R}             ${D}← see all ${SKILL_COUNT} skills${R}\n"
  printf "  ${G}→${R}  ${C}/optimize-skills${R}             ${D}← your skills learn from how you use them${R}\n"
  echo ""

  # Learning loop
  printf "${D}──${R}  ${B}LEARNING LOOP${R} ${D}(local, private, fully automatic)${R} ${D}────────────────${R}\n"
  echo ""
  printf "  Self-improving, hands-free: every prompt is auto-sharpened, every skill\n"
  printf "  run is traced locally, and your skills auto-retune in the background once\n"
  printf "  enough usage builds up. The more you use it, the better it fits you.\n"
  printf "  ${D}Check it:${R} ${C}stellar-loop status${R}   ${D}Off:${R} ${C}STELLAR_BUILD_NO_LOOP=1 / NO_REPROMPT=1${R}\n"
  echo ""

  # Footer stats
  local eco_count
  eco_count=$(sed -n 's/.*"projects": *\([0-9][0-9]*\).*/\1/p' "$CLAUDE_SKILLS/data/lumenloop/meta.json" 2>/dev/null | head -n 1 || true)
  printf "  ${D}${SKILL_COUNT} skills installed${R} ${K}·${R} ${D}${eco_count:-~1000} ecosystem projects${R} ${K}·${R} ${D}9027 catalogued repos${R}\n"
  echo ""
}
_welcome_card

# --- Done ---
if [ "$UPDATE_MODE" = true ]; then
  printf "  %s%sUpdate complete!%s %s%s skills updated.%s\n\n" "$GREEN" "$BOLD" "$RESET" "$DIM" "$SKILL_COUNT" "$RESET"
else
  printf "  %s%sSetup complete!%s\n\n" "$GREEN" "$BOLD" "$RESET"
fi

# Anonymous install counter (Abacus, CountAPI's successor).
# No identity, no IP collection on our side — just a single counter increment
# so the maintainer can see rough usage. Opt out: STELLAR_BUILD_NO_TELEMETRY=1
if [ -z "${STELLAR_BUILD_NO_TELEMETRY:-}" ] && has_cmd curl; then
  event="install"
  [ "$UPDATE_MODE" = true ] && event="update"
  curl -fsSL "https://abacus.jasoncameron.dev/hit/kaankacar.stellar-build/${event}" >/dev/null 2>&1 &
fi

# Git-repo hint for project-local installs.
# /party-mode spawns each persona as an isolated subagent using git worktrees,
# which need: (a) a git repo + (b) at least one commit (an empty commit works).
# Only show this hint when installing to a non-HOME prefix that lacks a git repo.
if [ "$PREFIX" != "$HOME" ] && [ ! -d "$PREFIX/.git" ]; then
  printf "  %sTip:%s for multi-agent /party-mode to spawn isolated subagents,\n" "$YELLOW" "$RESET"
  printf "  initialize this folder as a git repo with at least one commit:\n"
  printf "    %scd %s && git init && git commit --allow-empty -m init%s\n\n" "$CYAN" "$PREFIX" "$RESET"
fi

# Learning-loop CLI PATH hint — stellar-loop lives in the config dir's bin/.
if [ -x "$CONFIG_DIR/bin/stellar-loop" ] && ! has_cmd stellar-loop; then
  printf "  %sTip:%s manage the learning loop with %sstellar-loop%s. Add it to PATH:\n" "$YELLOW" "$RESET" "$CYAN" "$RESET"
  printf "    %sexport PATH=\"\$PATH:%s/bin\"%s\n\n" "$CYAN" "$CONFIG_DIR" "$RESET"
fi

# Uninstall hint — only show --prefix flag if user passed one (otherwise default $HOME)
uninstall_suffix=""
[ "$PREFIX" != "$HOME" ] && uninstall_suffix=" --prefix=$PREFIX"
printf "  %sUninstall later:%s ./install.sh --uninstall%s\n\n" "$DIM" "$RESET" "$uninstall_suffix"
