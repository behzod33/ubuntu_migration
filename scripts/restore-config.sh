#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - restore-config.sh
#
# Restores configuration from the bundle's home/ directory into $HOME.
#  * never deletes anything in $HOME
#  * every file that gets replaced is backed up to ~/.migration-backups/<run>/
#  * absolute paths of the old home directory are rewritten to the new $HOME
#  * idempotent: unchanged files are not touched on re-runs
#
# Sections:
#   shell       zsh/bash dotfiles, .p10k.zsh, other dotfiles
#   omz-custom  ~/.oh-my-zsh/custom (run after Oh My Zsh is installed)
#   git         .gitconfig, .gitignore_global, ~/.config/git
#   ssh         ~/.ssh/config, known_hosts, *.pub  (+ permissions)
#   ssh-perms   fix ~/.ssh permissions
#   gpg-public  import public GPG keys
#   vscode      VS Code / VSCodium User settings, keybindings, snippets
#   xdg-config  whitelisted ~/.config entries (migration.conf)
#   fonts       ~/.local/share/fonts
#   bin         ~/.local/bin
#   systemd     ~/.config/systemd/user (+ re-enable units)
#   gnome       GNOME settings from config/gnome-settings.txt
#   fontcache   fc-cache -f
#   all         everything above in a sensible order
#
# Usage: scripts/restore-config.sh <section> [<section> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root
umt_init_tmp

if [[ ! -d "$UMT_HOME_DIR" ]]; then
  die "bundle directory $UMT_HOME_DIR not found - run collect.sh on the old machine first"
fi

restore_list() { # REL...
  local rel any=0
  for rel in "$@"; do
    if bundle_has "$rel"; then
      restore_home_path "$rel" yes
      any=1
    fi
  done
  ((any)) || return 1
}

restore_shell() {
  restore_list "${SHELL_DOTFILES[@]}" "${OTHER_DOTFILES[@]}" ||
    skip "no shell dotfiles in bundle"
}

restore_omz_custom() {
  local omz="$HOME/.oh-my-zsh"
  if [[ ! -d "$UMT_HOME_DIR/.oh-my-zsh/custom" ]]; then
    skip "no Oh My Zsh customizations in bundle"
    return 0
  fi
  if [[ ! -f "$omz/oh-my-zsh.sh" ]]; then
    warn "Oh My Zsh is not installed, skipping custom plugins/themes (run scripts/install-zsh.sh ohmyzsh)"
    return 0
  fi
  restore_home_path ".oh-my-zsh/custom" yes
}

restore_git() {
  restore_list "${GIT_DOTFILES[@]}" || true
  # core.excludesfile located elsewhere in $HOME
  if has_cmd git && [[ -f "$HOME/.gitconfig" ]]; then
    local ex
    ex="$(git config --global --get core.excludesfile 2>/dev/null || true)"
    ex="${ex/#\~/$HOME}"
    if [[ -n "$ex" && "$ex" == "$HOME/"* && ! -e "$ex" ]]; then
      if bundle_has "${ex#"$HOME"/}"; then
        restore_home_path "${ex#"$HOME"/}" yes
      else
        warn "core.excludesfile $ex is missing"
      fi
    fi
    ok "git user: $(git config --global user.name 2>/dev/null || echo '?') <$(git config --global user.email 2>/dev/null || echo '?')>"
  elif ! has_cmd git; then
    warn "git is not installed (config restored anyway)"
  else
    skip "no git configuration in bundle"
  fi
}

restore_ssh() {
  if [[ ! -d "$UMT_HOME_DIR/.ssh" ]]; then
    skip "no ~/.ssh data in bundle"
    return 0
  fi
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  local f rel
  for f in "$UMT_HOME_DIR/.ssh"/* "$UMT_HOME_DIR/.ssh"/.[!.]*; do
    [[ -e "$f" ]] || continue
    rel=".ssh/$(basename "$f")"
    if [[ "$(basename "$f")" == known_hosts* && -f "$HOME/$rel" ]]; then
      # Merge known_hosts instead of replacing.
      local merged="$UMT_TMP_DIR/known_hosts.merged"
      cat -- "$HOME/$rel" "$f" | awk '!seen[$0]++' >"$merged"
      if ! cmp -s "$merged" "$HOME/$rel"; then
        sync_into "$merged" "$HOME/$rel"
        ok "merged ~/$rel"
      fi
      continue
    fi
    restore_home_path "$rel" yes
  done
  fix_ssh_permissions quiet
}

fix_ssh_permissions() { # [quiet]
  local ssh="$HOME/.ssh" quiet=${1:-}
  if [[ ! -d "$ssh" ]]; then
    skip "~/.ssh does not exist"
    return 0
  fi
  chmod 700 "$ssh"
  find "$ssh" -type d -exec chmod 700 {} +
  find "$ssh" -type f -exec chmod 600 {} +
  find "$ssh" -type f \( -name '*.pub' -o -name 'known_hosts*' \) -exec chmod 644 {} +
  # Some tools refuse keys/config not owned by the user.
  if find "$ssh" ! -user "$(id -u)" -print -quit | grep -q .; then
    as_root chown -R "$(id -u):$(id -g)" "$ssh"
  fi
  ok "~/.ssh permissions fixed (dir 700, private/config 600, *.pub/known_hosts 644)"
  local pub missing=()
  for pub in "$ssh"/*.pub; do
    [[ -e "$pub" ]] || continue
    [[ -f "${pub%.pub}" ]] || missing+=("$(basename "${pub%.pub}")")
  done
  if ((${#missing[@]})) && [[ "$quiet" != quiet ]]; then
    warn "private keys still missing for: ${missing[*]} - copy them manually or use --with-secrets"
  fi
}

import_gpg_public() {
  local f="$UMT_CONFIG_DIR/gpg-public-keys.asc"
  if [[ ! -s "$f" ]]; then
    skip "no public GPG keys in bundle"
    return 0
  fi
  if ! has_cmd gpg; then
    warn "gpg not installed, skipping public key import"
    return 0
  fi
  if gpg --batch --import "$f" 2>/dev/null; then
    ok "public GPG keys imported"
  else
    warn "public GPG key import reported errors"
  fi
}

restore_vscode() {
  local flavour any=0
  for flavour in "${VSCODE_FLAVOURS[@]}"; do
    if [[ -d "$UMT_HOME_DIR/.config/$flavour/User" ]]; then
      restore_home_path ".config/$flavour/User" yes
      any=1
    fi
  done
  ((any)) || skip "no VS Code settings in bundle"
}

restore_xdg_config() {
  local rel any=0
  for rel in "${CONFIG_WHITELIST[@]}"; do
    if bundle_has ".config/$rel"; then
      restore_home_path ".config/$rel" yes
      any=1
    fi
  done
  ((any)) || skip "no whitelisted ~/.config entries in bundle"
}

restore_fonts() {
  if bundle_has ".local/share/fonts"; then
    restore_home_path ".local/share/fonts" no
  else
    skip "no user fonts in bundle"
  fi
}

restore_bin() {
  local src="$UMT_HOME_DIR/.local/bin" f
  if [[ ! -d "$src" ]]; then
    skip "no ~/.local/bin in bundle"
    return 0
  fi
  restore_home_path ".local/bin" yes
  # Exec bits may be lost when the bundle travelled over FAT/exFAT media.
  while IFS= read -r -d '' f; do
    if [[ "$(head -c 2 -- "$f" 2>/dev/null)" == '#!' ]] || file -b -- "$f" 2>/dev/null | grep -q ELF; then
      chmod u+x -- "$f"
    fi
  done < <(find "$HOME/.local/bin" -maxdepth 1 -type f -print0)
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) info "~/.local/bin is not in PATH yet: log in again; if it is still missing, add it in your shell rc file" ;;
  esac
}

restore_systemd() {
  local rel=".config/systemd/user" list="$UMT_CONFIG_DIR/systemd-user-enabled.txt" unit
  if [[ ! -d "$UMT_HOME_DIR/$rel" ]]; then
    skip "no user systemd units in bundle"
    return 0
  fi
  restore_home_path "$rel" yes
  if ! has_cmd systemctl || ! systemctl --user show-environment >/dev/null 2>&1; then
    warn "user systemd manager not reachable (no session bus?) - enable units later: systemctl --user enable <unit>"
    return 0
  fi
  systemctl --user daemon-reload
  while IFS= read -r unit; do
    if systemctl --user is-enabled --quiet "$unit" 2>/dev/null; then
      ok "unit $unit already enabled"
    elif systemctl --user enable "$unit" >/dev/null 2>&1; then
      ok "unit $unit enabled (starts at next login, or: systemctl --user start $unit)"
    else
      warn "could not enable user unit $unit"
    fi
  done < <(read_list "$list")
}

restore_gnome() {
  local list="$UMT_CONFIG_DIR/gnome-settings.txt" backup="$UMT_BACKUP_DIR/gnome-settings.txt"
  local schema key value old count=0
  local -a failed=()
  if [[ -z "$(read_list "$list")" ]]; then
    skip "no GNOME settings in bundle"
    return 0
  fi
  if [[ "${XDG_CURRENT_DESKTOP:-}" != *GNOME* ]] || ! has_cmd gsettings; then
    skip "not a GNOME session; after logging in to GNOME run: ./restore.sh --only gnome-settings"
    return 0
  fi
  while read -r schema key value; do
    if ! old="$(gsettings get "$schema" "$key" 2>/dev/null)"; then
      failed+=("$schema.$key")
      continue
    fi
    if [[ "$old" == "$value" ]]; then
      continue
    fi
    # Read the value back: without a session bus gsettings does not save it.
    if gsettings set "$schema" "$key" "$value" 2>/dev/null &&
       [[ "$(gsettings get "$schema" "$key")" != "$old" ]]; then
      mkdir -p "$UMT_BACKUP_DIR"
      printf '%s %s %s\n' "$schema" "$key" "$old" >>"$backup"
      count=$((count + 1))
    else
      failed+=("$schema.$key")
    fi
  done < <(read_list "$list")
  ok "GNOME settings changed: $count"
  if ((count)); then
    info "old values: $backup"
  fi
  if ((${#failed[@]})); then
    warn "GNOME settings not applied (not supported by this version?): ${failed[*]}"
  fi
}

refresh_font_cache() {
  if ! has_cmd fc-cache; then
    pkg_ensure fontconfig || { warn "fontconfig missing, cannot refresh font cache"; return 0; }
  fi
  if fc-cache -f >/dev/null 2>&1; then
    ok "font cache refreshed"
  else
    warn "fc-cache failed"
  fi
}

run_section() {
  case "$1" in
    shell)      restore_shell ;;
    omz-custom) restore_omz_custom ;;
    git)        restore_git ;;
    ssh)        restore_ssh ;;
    ssh-perms)  fix_ssh_permissions ;;
    gpg-public) import_gpg_public ;;
    vscode)     restore_vscode ;;
    xdg-config) restore_xdg_config ;;
    fonts)      restore_fonts ;;
    bin)        restore_bin ;;
    systemd)    restore_systemd ;;
    gnome)      restore_gnome ;;
    fontcache)  refresh_font_cache ;;
    all)
      local s
      for s in shell omz-custom git ssh gpg-public vscode xdg-config fonts bin systemd gnome ssh-perms fontcache; do
        section "restore-config: $s"
        run_section "$s"
      done ;;
    *) die "unknown section: $1" ;;
  esac
}

main() {
  if (($# == 0)); then
    sed -n '3,29p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
  fi
  local s
  for s in "$@"; do
    run_section "$s"
  done
  if [[ -d "$UMT_BACKUP_DIR" ]]; then
    info "replaced files were backed up to $UMT_BACKUP_DIR"
  fi
  umt_exit
}

main "$@"
