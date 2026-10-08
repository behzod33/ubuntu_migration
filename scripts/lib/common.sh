# shellcheck shell=bash
# =============================================================================
# Ubuntu Migration Toolkit - shared helpers.
# Source this file from other scripts; it is not meant to be executed.
# =============================================================================

if [[ -n "${_UMT_COMMON_LOADED:-}" ]]; then
  return 0
fi
_UMT_COMMON_LOADED=1

# --- Paths -------------------------------------------------------------------
UMT_ROOT="${UMT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
# shellcheck disable=SC2034 # used by sourcing scripts
UMT_SCRIPTS_DIR="$UMT_ROOT/scripts"
# Directory that holds the collected bundle (config/, home/, secrets/).
UMT_DATA_DIR="${UMT_DATA_DIR:-$UMT_ROOT}"
UMT_CONFIG_DIR="$UMT_DATA_DIR/config"
UMT_HOME_DIR="$UMT_DATA_DIR/home"
# shellcheck disable=SC2034
UMT_SECRETS_DIR="$UMT_DATA_DIR/secrets"
UMT_LOG_DIR="${UMT_LOG_DIR:-$UMT_DATA_DIR/logs}"
UMT_RUN_ID="${UMT_RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
UMT_BACKUP_DIR="${UMT_BACKUP_DIR:-$HOME/.migration-backups/$UMT_RUN_ID}"
UMT_REPORT_FILE="${UMT_REPORT_FILE:-}"
UMT_STEP="${UMT_STEP:-$(basename "$0" .sh)}"
export UMT_ROOT UMT_DATA_DIR UMT_LOG_DIR UMT_RUN_ID UMT_BACKUP_DIR

# Exit codes understood by restore.sh
readonly UMT_RC_SKIPPED=3
readonly UMT_RC_WARN=4

UMT_WARN_COUNT=0
UMT_OK_COUNT=0
UMT_SKIP_COUNT=0

# --- Colors ------------------------------------------------------------------
if [[ -t 1 || "${UMT_FORCE_COLOR:-0}" == 1 ]] && [[ -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'
  C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_BLUE=$'\e[34m'; C_CYAN=$'\e[36m'
else
  C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

# --- Logging -----------------------------------------------------------------
report_add() { # LEVEL MESSAGE
  if [[ -n "$UMT_REPORT_FILE" ]]; then
    printf '%s|%s|%s\n' "$1" "$UMT_STEP" "$2" >>"$UMT_REPORT_FILE" 2>/dev/null || true
  fi
}

section() { printf '\n%s==> %s%s\n' "$C_BOLD$C_CYAN" "$*" "$C_RESET"; }
info()    { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
debug()   { if [[ "${UMT_VERBOSE:-0}" == 1 ]]; then printf '%s[DBG ] %s%s\n' "$C_DIM" "$*" "$C_RESET"; fi; }
ok()      { UMT_OK_COUNT=$((UMT_OK_COUNT + 1)); printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
skip()    { UMT_SKIP_COUNT=$((UMT_SKIP_COUNT + 1)); printf '%s[SKIP]%s %s\n' "$C_DIM" "$C_RESET" "$*"; report_add SKIP "$*"; }
warn()    { UMT_WARN_COUNT=$((UMT_WARN_COUNT + 1)); printf '%sWARNING:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; report_add WARN "$*"; }
error()   { printf '%sERROR:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; report_add ERROR "$*"; }
die()     { error "$*"; exit 1; }

umt_on_err() { # rc line cmd
  printf '%sERROR:%s command failed (exit %s) at %s line %s: %s\n' \
    "$C_RED" "$C_RESET" "$1" "${UMT_STEP}" "$2" "$3" >&2
}
umt_enable_err_trap() {
  trap 'umt_on_err "$?" "$LINENO" "$BASH_COMMAND"' ERR
}

# Exit helper for sub-scripts: 0 = ok, 3 = everything skipped, 4 = warnings.
umt_exit() {
  if ((UMT_WARN_COUNT > 0)); then
    exit "$UMT_RC_WARN"
  elif ((UMT_OK_COUNT == 0 && UMT_SKIP_COUNT > 0)); then
    exit "$UMT_RC_SKIPPED"
  fi
  exit 0
}

# --- Generic helpers ---------------------------------------------------------
has_cmd() { command -v "$1" >/dev/null 2>&1; }

require_not_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    die "Do not run this as root/sudo. Run as your normal user; sudo is requested when needed."
  fi
}

as_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

# Print non-empty, non-comment lines of a list file (trimmed).
read_list() {
  local file=$1
  [[ -f "$file" ]] || return 0
  sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$file" | grep -vE '^(#|$)' || true
}

# Read KEY from config/meta.env (written by collect.sh).
meta_get() {
  local file="$UMT_CONFIG_DIR/meta.env"
  [[ -f "$file" ]] || return 0
  sed -n "s/^${1}=//p" "$file" | tail -n 1
}

load_migration_conf() {
  local conf="$UMT_ROOT/migration.conf"
  [[ -f "$conf" ]] || die "Missing $conf"
  # shellcheck source=../../migration.conf
  source "$conf"
}

human_size() { du -sh -- "$1" 2>/dev/null | cut -f1; }

# Private temporary working directory, removed on exit. Must be called in the
# main shell (not inside $(...)), before stage_copy is used.
umt_init_tmp() {
  if [[ -z "${UMT_TMP_DIR:-}" || ! -d "${UMT_TMP_DIR:-}" ]]; then
    UMT_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/umt.XXXXXX")"
    chmod 700 "$UMT_TMP_DIR"
    trap 'rm -rf -- "${UMT_TMP_DIR:-/nonexistent}"' EXIT
  fi
}

# --- APT helpers -------------------------------------------------------------
UMT_STATE_DIR="${UMT_STATE_DIR:-${TMPDIR:-/tmp}/umt-state-$(id -u)}"
export UMT_STATE_DIR

apt_update_once() {
  mkdir -p "$UMT_STATE_DIR"
  local stamp="$UMT_STATE_DIR/apt-updated"
  # Re-use an update done in the last 30 minutes by this toolkit.
  if [[ -f "$stamp" ]] && [[ -n "$(find "$stamp" -mmin -30 2>/dev/null)" ]]; then
    return 0
  fi
  info "Running apt-get update"
  if as_root apt-get update; then
    touch "$stamp"
  else
    warn "apt-get update reported errors (some repositories may be broken)"
  fi
}

apt_invalidate_update() { rm -f "$UMT_STATE_DIR/apt-updated"; }

dpkg_installed() {
  dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null | grep -qx installed
}

# Install packages that are not installed yet. Returns non-zero on failure.
apt_ensure() {
  local missing=() p
  for p in "$@"; do
    dpkg_installed "$p" || missing+=("$p")
  done
  if ((${#missing[@]} == 0)); then
    return 0
  fi
  apt_update_once
  info "apt install: ${missing[*]}"
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "${missing[@]}"
}

# --- Home path rewriting -----------------------------------------------------
# Config files from the old machine may contain absolute paths of the old home
# directory (e.g. /home/olduser/miniforge3). Rewrite them to the current $HOME.
_sed_re_escape()   { printf '%s' "$1" | sed -e 's/[][\.*^$+?(){}|/]/\\&/g'; }
_sed_repl_escape() { printf '%s' "$1" | sed -e 's/[\&]/\\&/g'; }

rewrite_home_paths() { # PATH (file or dir)
  local target=$1 old new old_re new_re f ts link dest d=$'\001'
  old="$(meta_get OLD_HOME)"
  new="$HOME"
  if [[ -z "$old" || "$old" == "$new" || ! -e "$target" ]]; then
    return 0
  fi
  old_re="$(_sed_re_escape "$old")"
  new_re="$(_sed_repl_escape "$new")"
  while IFS= read -r -d '' f; do
    [[ -L "$f" ]] && continue
    ts="$(stat -c %Y -- "$f")"
    sed -i -E "s${d}${old_re}([^A-Za-z0-9._-]|\$)${d}${new_re}\\1${d}g" -- "$f"
    touch -d "@$ts" -- "$f"
    debug "rewrote home path in $f"
  done < <(grep -rIlZ -F -- "$old" "$target" 2>/dev/null || true)

  # Absolute symlinks into the old home
  while IFS= read -r -d '' link; do
    dest="$(readlink -- "$link")"
    if [[ "$dest" == "$old" || "$dest" == "$old/"* ]]; then
      ln -sfn -- "$new${dest#"$old"}" "$link"
    fi
  done < <(find "$target" -type l -print0 2>/dev/null)
}

# Copy SRC (from bundle) to a staging area, rewrite home paths, print staged path.
stage_copy() {
  local src=$1 tmp
  [[ -n "${UMT_TMP_DIR:-}" ]] || die "internal: umt_init_tmp was not called"
  tmp="$(mktemp -d "$UMT_TMP_DIR/stage.XXXXXX")"
  cp -a -- "$src" "$tmp/"
  rewrite_home_paths "$tmp/$(basename -- "$src")"
  printf '%s\n' "$tmp/$(basename -- "$src")"
}

# Merge SRC into DEST without deleting anything at DEST. Every file that gets
# replaced is backed up into $UMT_BACKUP_DIR first. Idempotent.
sync_into() { # SRC DEST [extra rsync args...]
  local src=$1 dest=$2
  shift 2
  local rel="" backup
  if [[ "$dest" != "$HOME" ]]; then
    rel="${dest#"$HOME"/}"
  fi
  backup="$UMT_BACKUP_DIR${rel:+/$rel}"
  if [[ -d "$src" ]]; then
    mkdir -p -- "$dest"
    if has_cmd rsync; then
      rsync -a --checksum --backup --backup-dir="$backup" "$@" -- "$src"/ "$dest"/
    else
      [[ -e "$dest" ]] && mkdir -p -- "$backup" && cp -a -- "$dest"/. "$backup"/ 2>/dev/null || true
      cp -a -- "$src"/. "$dest"/
    fi
  else
    mkdir -p -- "$(dirname -- "$dest")"
    if [[ -f "$dest" && ! -L "$dest" ]] && cmp -s -- "$src" "$dest"; then
      return 0
    fi
    if [[ -e "$dest" || -L "$dest" ]]; then
      mkdir -p -- "$(dirname -- "$backup")"
      cp -a -- "$dest" "$backup"
      info "backup: ~/$rel -> $backup"
    fi
    cp -a --remove-destination -- "$src" "$dest"
  fi
}

bundle_has() { [[ -e "$UMT_HOME_DIR/$1" || -L "$UMT_HOME_DIR/$1" ]]; }

# Restore a single path (relative to $HOME) from the bundle's home/ directory.
# Returns 1 if the path is not in the bundle. Do not call it inside `if`/`||`
# (errexit is disabled there); check with bundle_has first.
restore_home_path() { # REL [rewrite=yes|no] [extra rsync args...]
  local rel=$1 rewrite=${2:-yes}
  shift 2 || shift $#
  local src="$UMT_HOME_DIR/$rel"
  if [[ ! -e "$src" && ! -L "$src" ]]; then
    return 1
  fi
  if [[ "$rewrite" == yes ]]; then
    src="$(stage_copy "$src")"
  fi
  sync_into "$src" "$HOME/$rel" "$@"
  ok "restored ~/$rel"
}

# --- Conda -------------------------------------------------------------------
find_conda() {
  local c
  for c in "${CONDA_EXE:-}" "${MINIFORGE_DIR:-$HOME/miniforge3}/bin/conda" \
           "$HOME/miniforge3/bin/conda" "$HOME/mambaforge/bin/conda" \
           "$HOME/miniconda3/bin/conda" "$HOME/anaconda3/bin/conda" \
           "/opt/conda/bin/conda" "/opt/miniforge3/bin/conda"; do
    if [[ -n "$c" && -x "$c" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  if has_cmd conda; then
    # `conda` may be a shell function; resolve the real binary.
    c="$(type -P conda || true)"
    if [[ -n "$c" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  fi
  return 1
}
