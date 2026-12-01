#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - install-zsh.sh
#
#   zsh       install zsh (system package)
#   ohmyzsh   fresh Oh My Zsh install (git clone; existing install is kept)
#   plugins   re-clone custom plugins/themes recorded in
#             config/omz-custom-repos.txt (+ powerlevel10k and well-known
#             plugins referenced in ~/.zshrc)
#   chsh      make zsh the login shell (only if it was on the old machine,
#             or UMT_FORCE_CHSH=1; disable with UMT_NO_CHSH=1)
#
# Usage: scripts/install-zsh.sh <command> [<command> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root

OMZ_DIR="${ZSH:-$HOME/.oh-my-zsh}"
[[ "$OMZ_DIR" == "$HOME/"* ]] || OMZ_DIR="$HOME/.oh-my-zsh"
OMZ_CUSTOM="$OMZ_DIR/custom"
OMZ_REPO="${OMZ_REPO:-https://github.com/ohmyzsh/ohmyzsh.git}"

install_zsh() {
  if has_cmd zsh; then
    ok "zsh already installed ($(zsh --version))"
    return 0
  fi
  pkg_ensure zsh || die "failed to install zsh"
  ok "zsh installed"
}

install_ohmyzsh() {
  has_cmd git || pkg_ensure git || die "git is required for Oh My Zsh"
  if [[ -f "$OMZ_DIR/oh-my-zsh.sh" ]]; then
    ok "Oh My Zsh already installed at $OMZ_DIR"
    return 0
  fi
  if [[ -e "$OMZ_DIR" ]]; then
    # Something (e.g. only custom/) exists but not the framework: move aside.
    local bak="$UMT_BACKUP_DIR/.oh-my-zsh.partial"
    mkdir -p "$UMT_BACKUP_DIR"
    mv -- "$OMZ_DIR" "$bak"
    info "incomplete $OMZ_DIR moved to $bak"
  fi
  info "cloning Oh My Zsh into $OMZ_DIR"
  git clone --depth=1 "$OMZ_REPO" "$OMZ_DIR"
  if [[ -d "${bak:-}/custom" ]]; then
    sync_into "$bak/custom" "$OMZ_CUSTOM"
  fi
  ok "Oh My Zsh installed (fresh)"
}

clone_custom() { # KIND NAME URL [BRANCH]
  local kind=$1 name=$2 url=$3 branch=${4:-} dest
  dest="$OMZ_CUSTOM/$kind/$name"
  if [[ -d "$dest/.git" ]]; then
    ok "$kind/$name already present"
    return 0
  fi
  if [[ -e "$dest" ]]; then
    mkdir -p "$UMT_BACKUP_DIR/omz-custom/$kind"
    mv -- "$dest" "$UMT_BACKUP_DIR/omz-custom/$kind/$name"
  fi
  mkdir -p "$OMZ_CUSTOM/$kind"
  local -a args=(clone --depth=1)
  if [[ -n "$branch" && "$branch" != HEAD ]]; then
    args+=(--branch "$branch")
  fi
  if git "${args[@]}" "$url" "$dest" >/dev/null 2>&1 || git clone --depth=1 "$url" "$dest" >/dev/null 2>&1; then
    ok "cloned $kind/$name"
  else
    warn "failed to clone $kind/$name from $url"
  fi
}

install_plugins() {
  if [[ ! -f "$OMZ_DIR/oh-my-zsh.sh" ]]; then
    warn "Oh My Zsh is not installed, skipping custom plugins/themes"
    return 0
  fi
  local repos="$UMT_CONFIG_DIR/omz-custom-repos.txt" kind name url branch entry
  local -A done_=()
  if [[ -f "$repos" ]]; then
    while read -r kind name url branch; do
      [[ -n "$url" ]] || continue
      clone_custom "$kind" "$name" "$url" "$branch"
      done_["$kind/$name"]=1
    done < <(read_list "$repos")
  fi

  # Well-known plugins/themes referenced in .zshrc but not recorded as repos.
  local zshrc="$HOME/.zshrc"
  if [[ -f "$zshrc" ]]; then
    for entry in "${OMZ_KNOWN_REPOS[@]}"; do
      IFS='|' read -r kind name url <<<"$entry"
      [[ -n "${done_["$kind/$name"]:-}" ]] && continue
      [[ -e "$OMZ_CUSTOM/$kind/$name" ]] && continue
      if grep -qE "(^|[^A-Za-z0-9_-])$name([^A-Za-z0-9_-]|$)" "$zshrc"; then
        clone_custom "$kind" "$name" "$url"
      fi
    done
  fi
  if ((UMT_OK_COUNT == 0)); then
    skip "no custom plugins/themes to install"
  fi
}

change_shell() {
  if [[ "${UMT_NO_CHSH:-0}" == 1 ]]; then
    skip "login shell change disabled (--no-chsh)"
    return 0
  fi
  local zsh_path old_shell current
  zsh_path="$(command -v zsh || true)"
  if [[ -z "$zsh_path" ]]; then
    warn "zsh is not installed, cannot change login shell"
    return 0
  fi
  old_shell="$(meta_get LOGIN_SHELL)"
  if [[ "${UMT_FORCE_CHSH:-0}" != 1 && "$old_shell" != *zsh ]]; then
    skip "login shell on old machine was '${old_shell:-unknown}', not changing"
    return 0
  fi
  current="$(getent passwd "$USER" | cut -d: -f7)"
  if [[ "$current" == "$zsh_path" || "$(basename "$current")" == zsh ]]; then
    ok "login shell is already zsh"
    return 0
  fi
  grep -qxF "$zsh_path" /etc/shells || echo "$zsh_path" | as_root tee -a /etc/shells >/dev/null
  if as_root usermod -s "$zsh_path" "$USER"; then
    ok "login shell changed to $zsh_path (effective after next login)"
  else
    warn "could not change login shell; run: chsh -s $zsh_path"
  fi
}

main() {
  if (($# == 0)); then
    echo "Usage: $(basename "$0") zsh|ohmyzsh|plugins|chsh ..." >&2
    exit 2
  fi
  local cmd
  for cmd in "$@"; do
    case "$cmd" in
      zsh)     install_zsh ;;
      ohmyzsh) install_ohmyzsh ;;
      plugins) install_plugins ;;
      chsh)    change_shell ;;
      *) die "unknown command: $cmd" ;;
    esac
  done
  umt_exit
}

main "$@"
