#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - setup-gnome.sh
#
# Makes GNOME on the new machine look and behave like on the old one.
#   packages  install the GNOME Shell extensions, themes and fonts used on the
#             old machine (GNOME_EXTENSION_MAP, GNOME_LOOK_MAP; needs sudo)
#   locale    language and keyboard layout of the old machine for the system
#             and the login screen (needs sudo)
#   settings  GNOME settings, enabled extensions, dconf directories (terminal
#             profiles) and file templates; needs a GNOME session
#
# Usage: scripts/setup-gnome.sh <command> [<command> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root

SETTINGS_LIST="$UMT_CONFIG_DIR/gnome-settings.txt"
EXTENSIONS_LIST="$UMT_CONFIG_DIR/gnome-extensions.txt"
SETTINGS_BACKUP="$UMT_BACKUP_DIR/gnome-settings.txt"

# --- Helpers -----------------------------------------------------------------
# Items of a GVariant string array: ['a', 'b'] -> a, b (one per line).
gvariant_items() { grep -o "'[^']*'" <<<"$1" | tr -d "'" || true; }

# Arguments -> GVariant string array.
gvariant_array() {
  if (($# == 0)); then
    echo "@as []"
    return 0
  fi
  local out="" item
  for item in "$@"; do
    out+="${out:+, }'$item'"
  done
  echo "[$out]"
}

contains() { # ITEM LIST...
  local item=$1 x
  shift
  for x in "$@"; do
    [[ "$x" == "$item" ]] && return 0
  done
  return 1
}

unquote() { local v="${1#\'}"; echo "${v%\'}"; }

in_gnome_session() {
  [[ "${XDG_CURRENT_DESKTOP:-}" == *GNOME* ]] && has_cmd gsettings
}

# Package of this family from a "...|fedora|arch" table row (fields 2 and 3).
family_column() { # FEDORA ARCH
  case "$PKG_FAMILY" in
    fedora) echo "$1" ;;
    arch)   echo "$2" ;;
  esac
}

# Row of GNOME_EXTENSION_MAP for an old uuid: "new|fedora|arch".
extension_row() { # UUID
  local entry old rest
  for entry in "${GNOME_EXTENSION_MAP[@]}"; do
    IFS='|' read -r old rest <<<"$entry"
    if [[ "$old" == "$1" ]]; then
      echo "$rest"
      return 0
    fi
  done
  echo "$1|-|-"
}

extension_installed() { # UUID
  [[ -d "/usr/share/gnome-shell/extensions/$1" || -d "$HOME/.local/share/gnome-shell/extensions/$1" ]]
}

# Theme and font names used in the settings: Yaru-dark -> Yaru, "Ubuntu 11" -> Ubuntu.
look_name() { # SCHEMA KEY VALUE (prints nothing for other keys)
  local value
  value="$(unquote "$3")"
  case "$1 $2" in
    "org.gnome.desktop.interface gtk-theme"|"org.gnome.desktop.interface icon-theme"|\
    "org.gnome.desktop.interface cursor-theme"|"org.gnome.desktop.sound theme-name")
      echo "${value%%-*}" ;;
    "org.gnome.desktop.interface font-name"|"org.gnome.desktop.interface document-font-name"|\
    "org.gnome.desktop.interface monospace-font-name")
      sed -E 's/ [0-9.]+$//' <<<"$value" ;;
  esac
}

theme_dir_exists() { # KIND(themes|icons|sounds) NAME
  local d
  for d in "/usr/share/$1" "/usr/local/share/$1" "$HOME/.local/share/$1" "$HOME/.$1"; do
    [[ -d "$d/$2" ]] && return 0
  done
  return 1
}

# Is the theme or font of this setting installed? (Other settings: yes.)
look_available() { # SCHEMA KEY VALUE
  local value family
  value="$(unquote "$3")"
  case "$1 $2" in
    "org.gnome.desktop.interface gtk-theme")      theme_dir_exists themes "$value" ;;
    "org.gnome.desktop.interface icon-theme"|\
    "org.gnome.desktop.interface cursor-theme")   theme_dir_exists icons "$value" ;;
    "org.gnome.desktop.sound theme-name")         theme_dir_exists sounds "$value" ;;
    "org.gnome.desktop.interface "*font-name)
      family="$(look_name "$1" "$2" "$3")"
      has_cmd fc-list && [[ -n "$(fc-list ":family=$family" family 2>/dev/null)" ]] ;;
    *) return 0 ;;
  esac
}

# --- packages ----------------------------------------------------------------
add_packages() { # "PKG PKG ..." or "-"
  local -a list=()
  if [[ -n "$1" && "$1" != - ]]; then
    read -ra list <<<"$1"
    wanted+=("${list[@]}")
  fi
}

install_packages() {
  if [[ "$PKG_FAMILY" != fedora && "$PKG_FAMILY" != arch ]]; then
    skip "extensions and themes are installed only on Fedora and Arch based systems"
    return 0
  fi
  if ! has_cmd gnome-shell; then
    skip "GNOME is not installed here: extensions and themes are not installed"
    return 0
  fi
  local -a wanted=() missing=() available=() rest=()
  local uuid new fedora arch pkgs schema key value name entry n f a
  while read -r uuid; do
    IFS='|' read -r new fedora arch <<<"$(extension_row "$uuid")"
    [[ "$new" == - ]] && continue
    pkgs="$(family_column "$fedora" "$arch")"
    add_packages "$pkgs"
  done < <(read_list "$EXTENSIONS_LIST")
  while read -r schema key value; do
    name="$(look_name "$schema" "$key" "$value")"
    [[ -n "$name" ]] || continue
    for entry in "${GNOME_LOOK_MAP[@]}"; do
      IFS='|' read -r n f a <<<"$entry"
      if [[ "$n" == "$name" ]]; then
        pkgs="$(family_column "$f" "$a")"
        add_packages "$pkgs"
      fi
    done
  done < <(read_list "$SETTINGS_LIST")

  if ((${#wanted[@]} == 0)); then
    skip "no GNOME extensions, themes or fonts to install"
    return 0
  fi
  mapfile -t wanted < <(printf '%s\n' "${wanted[@]}" | sort -u)
  local p
  for p in "${wanted[@]}"; do
    pkg_installed "$p" || missing+=("$p")
  done
  if ((${#missing[@]} == 0)); then
    ok "GNOME extensions, themes and fonts already installed: ${wanted[*]}"
    return 0
  fi
  pkg_supported || return 1
  pkg_update_once || return 1
  mapfile -t available < <(pkg_filter_available "${missing[@]}")
  if ((${#available[@]})); then
    info "$PKG_MANAGER install: ${available[*]}"
    if pkg_install_raw "${available[@]}"; then
      ok "installed: ${available[*]}"
    else
      warn "failed to install: ${available[*]}"
    fi
  fi
  for p in "${missing[@]}"; do
    contains "$p" "${available[@]}" || rest+=("$p")
  done
  ((${#rest[@]})) || return 0
  if [[ "$PKG_FAMILY" == arch && "${UMT_USE_AUR:-0}" == 1 ]]; then
    if aur_install "${rest[@]}"; then
      ok "installed from the AUR: ${rest[*]}"
    else
      warn "failed to install from the AUR: ${rest[*]}"
    fi
  elif [[ "$PKG_FAMILY" == arch ]]; then
    warn "only in the AUR: ${rest[*]} - run again with --aur (needs paru or yay)"
  else
    warn "not in the repositories: ${rest[*]}"
  fi
}

# --- locale ------------------------------------------------------------------
# Generate the locale if it is missing (ru_RU.UTF-8 -> /etc/locale.gen).
ensure_locale() { # LOCALE
  local want="$1" norm charset esc
  # locale -a prints ru_RU.utf8 for ru_RU.UTF-8.
  norm="${want,,}"
  norm="${norm/utf-8/utf8}"
  if locale -a 2>/dev/null | awk '{ print tolower($0) }' | grep -qxF "$norm"; then
    return 0
  fi
  if [[ "$PKG_FAMILY" == fedora ]]; then
    pkg_ensure "glibc-langpack-${want%%_*}"
    return
  fi
  if [[ ! -f /etc/locale.gen ]] || ! has_cmd locale-gen; then
    warn "cannot generate locale $want (no /etc/locale.gen or locale-gen)"
    return 1
  fi
  charset="${want#*.}"
  [[ "$charset" != "$want" ]] || charset=UTF-8
  esc="${want//./\\.}"
  if ! grep -qE "^${esc}[[:space:]]" /etc/locale.gen; then
    mkdir -p "$UMT_BACKUP_DIR"
    cp -- /etc/locale.gen "$UMT_BACKUP_DIR/locale.gen"
    if grep -qE "^#[[:space:]]*${esc}[[:space:]]" /etc/locale.gen; then
      as_root sed -i -E "s/^#[[:space:]]*(${esc}[[:space:]])/\\1/" /etc/locale.gen
    else
      printf '%s %s\n' "$want" "$charset" | as_root tee -a /etc/locale.gen >/dev/null
    fi
  fi
  info "generating locale $want"
  as_root locale-gen
}

current_localectl() { # FIELD
  localectl status 2>/dev/null | sed -n "s/^ *$1: *//p" | head -n1 | sed 's/ *(unset)$//'
}

setup_locale() {
  local sys_lang user_lang layout model variant options cur
  sys_lang="$(meta_get SYS_LANG)"
  user_lang="$(meta_get USER_LANG)"
  layout="$(meta_get X11_LAYOUT)"
  model="$(meta_get X11_MODEL)"
  variant="$(meta_get X11_VARIANT)"
  options="$(meta_get X11_OPTIONS)"
  if [[ -z "$sys_lang$user_lang$layout" ]]; then
    skip "no language information in the bundle (run collect.sh again on the old machine)"
    return 0
  fi
  if ! has_cmd localectl; then
    skip "localectl not found"
    return 0
  fi
  local lang
  for lang in $(printf '%s\n' "$sys_lang" "$user_lang" | grep -v '^$' | sort -u); do
    if [[ "$lang" == C || "$lang" == C.* || "$lang" == POSIX ]]; then
      continue
    fi
    ensure_locale "$lang" || warn "locale $lang is not available"
  done

  cur="$(current_localectl 'System Locale' | sed -n 's/^LANG=//p')"
  if [[ -n "$sys_lang" && "$cur" != "$sys_lang" ]]; then
    if as_root localectl set-locale "LANG=$sys_lang"; then
      ok "system language: $sys_lang (was ${cur:-unset})"
    else
      warn "could not set the system language to $sys_lang"
    fi
  elif [[ -n "$sys_lang" ]]; then
    ok "system language is already $sys_lang"
  fi

  # The language of the GNOME session is stored by AccountsService.
  if [[ -n "$user_lang" ]] && has_cmd busctl; then
    local obj
    obj="/org/freedesktop/Accounts/User$(id -u)"
    cur="$(busctl --system get-property org.freedesktop.Accounts "$obj" org.freedesktop.Accounts.User Language 2>/dev/null |
           sed -n 's/^s "\(.*\)"$/\1/p')"
    if [[ "$cur" != "$user_lang" ]]; then
      if as_root busctl --system call org.freedesktop.Accounts "$obj" org.freedesktop.Accounts.User SetLanguage s "$user_lang" >/dev/null 2>&1; then
        ok "user language: $user_lang (was ${cur:-system default})"
      else
        warn "could not set the user language (Settings > System > Region & Language)"
      fi
    fi
  fi

  # Keyboard layout of the login screen and of X11 sessions. --no-convert:
  # the text console keeps its own keymap.
  if [[ -n "$layout" ]]; then
    cur="$(current_localectl 'X11 Layout')"
    if [[ "$cur" == "$layout" && "$(current_localectl 'X11 Options')" == "$options" ]]; then
      ok "keyboard layout is already $layout"
    elif as_root localectl --no-convert set-x11-keymap "$layout" "$model" "$variant" "$options"; then
      ok "keyboard layout: $layout${options:+ ($options)} (was ${cur:-unset})"
    else
      warn "could not set the keyboard layout $layout"
    fi
  fi
}

# --- settings ----------------------------------------------------------------
desktop_file_exists() { # ID
  local dirs d
  dirs="${XDG_DATA_HOME:-$HOME/.local/share}:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
  dirs+=":/var/lib/flatpak/exports/share:$HOME/.local/share/flatpak/exports/share"
  local IFS=:
  for d in $dirs; do
    [[ -n "$d" && -f "$d/applications/$1" ]] && return 0
  done
  return 1
}

# Name of a favorite app on this system, if it is installed.
find_desktop_id() { # ID
  local -a candidates=("$1")
  local entry old new c
  # Snap: firefox_firefox.desktop -> firefox.desktop
  [[ "$1" =~ ^[^_]+_(.+\.desktop)$ ]] && candidates+=("${BASH_REMATCH[1]}")
  # Installed by the app itself: org.telegram.desktop._<hash>.desktop
  [[ "$1" =~ ^(.+)\._[0-9a-f]+\.desktop$ ]] && candidates+=("${BASH_REMATCH[1]}.desktop")
  for entry in "${FAVORITE_APP_ALIASES[@]}"; do
    IFS='|' read -r old new <<<"$entry"
    if [[ "$old" == "$1" ]]; then
      read -ra c <<<"$new"
      candidates+=("${c[@]}")
    fi
  done
  for c in "${candidates[@]}"; do
    if desktop_file_exists "$c"; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

translate_favorites() { # GVARIANT
  local -a out=()
  local id new
  while read -r id; do
    [[ -n "$id" ]] || continue
    if new="$(find_desktop_id "$id")"; then
      contains "$new" "${out[@]}" || out+=("$new")
    else
      MISSING_FAVORITES+=("$id")
    fi
  done < <(gvariant_items "$1")
  gvariant_array "${out[@]}"
}

save_old_value() { # SCHEMA KEY OLD
  mkdir -p "$UMT_BACKUP_DIR"
  printf '%s %s %s\n' "$1" "$2" "${3:-@unset}" >>"$SETTINGS_BACKUP"
}

# Settings of extensions whose schema is not installed: written with dconf.
dconf_set() { # SCHEMA KEY VALUE ; 0 = changed, 1 = failed, 2 = unchanged
  local path old
  has_cmd dconf || return 1
  path="/$(tr . / <<<"$1")/$2"
  old="$(dconf read "$path" 2>/dev/null || true)"
  [[ "$old" == "$3" ]] && return 2
  if dconf write "$path" "$3" 2>/dev/null && [[ "$(dconf read "$path")" != "$old" ]]; then
    save_old_value "$1" "$2" "$old"
    return 0
  fi
  return 1
}

restore_settings() {
  local schema key value old count=0 rc
  local -a failed=() no_look=()
  MISSING_FAVORITES=()
  while read -r schema key value; do
    if ! look_available "$schema" "$key" "$value"; then
      no_look+=("$(unquote "$value")")
      continue
    fi
    if [[ "$schema $key" == "org.gnome.shell favorite-apps" ]]; then
      value="$(translate_favorites "$value")"
    fi
    if ! old="$(gsettings get "$schema" "$key" 2>/dev/null)"; then
      rc=0
      dconf_set "$schema" "$key" "$value" || rc=$?
      case "$rc" in
        0) count=$((count + 1)) ;;
        1) failed+=("$schema.$key") ;;
      esac
      continue
    fi
    if [[ "$old" == "$value" ]]; then
      continue
    fi
    # Read the value back: without a session bus gsettings does not save it.
    if gsettings set "$schema" "$key" "$value" 2>/dev/null &&
       [[ "$(gsettings get "$schema" "$key")" != "$old" ]]; then
      save_old_value "$schema" "$key" "$old"
      count=$((count + 1))
    else
      failed+=("$schema.$key")
    fi
  done < <(read_list "$SETTINGS_LIST")
  ok "GNOME settings changed: $count"
  if ((count)); then
    info "old values: $SETTINGS_BACKUP"
  fi
  if ((${#no_look[@]})); then
    warn "themes/fonts not installed, kept the current ones: $(printf '%s\n' "${no_look[@]}" | sort -u | paste -sd, -)"
  fi
  if ((${#MISSING_FAVORITES[@]})); then
    info "favorite apps not installed here (left out of the dock): ${MISSING_FAVORITES[*]}"
  fi
  if ((${#failed[@]})); then
    warn "GNOME settings not applied (not supported by this version?): ${failed[*]}"
  fi
}

enable_extensions() {
  local uuid new rest old_enabled old_disabled count=0
  local -a enabled=() disabled=() missing=()
  if [[ -z "$(read_list "$EXTENSIONS_LIST")" ]]; then
    skip "no GNOME extensions in bundle"
    return 0
  fi
  old_enabled="$(gsettings get org.gnome.shell enabled-extensions)"
  old_disabled="$(gsettings get org.gnome.shell disabled-extensions)"
  mapfile -t enabled < <(gvariant_items "$old_enabled")
  mapfile -t disabled < <(gvariant_items "$old_disabled")
  while read -r uuid; do
    IFS='|' read -r new rest <<<"$(extension_row "$uuid")"
    [[ "$new" == - ]] && continue
    if ! extension_installed "$new"; then
      missing+=("$new")
      continue
    fi
    if ! contains "$new" "${enabled[@]}"; then
      enabled+=("$new")
      count=$((count + 1))
    fi
    local -a keep=()
    local d
    for d in "${disabled[@]}"; do
      [[ "$d" == "$new" ]] || keep+=("$d")
    done
    disabled=("${keep[@]}")
  done < <(read_list "$EXTENSIONS_LIST")

  local new_enabled new_disabled
  new_enabled="$(gvariant_array "${enabled[@]}")"
  new_disabled="$(gvariant_array "${disabled[@]}")"
  if [[ "$new_enabled" != "$old_enabled" ]]; then
    save_old_value org.gnome.shell enabled-extensions "$old_enabled"
    gsettings set org.gnome.shell enabled-extensions "$new_enabled"
  fi
  if [[ "$new_disabled" != "$old_disabled" && "$(gvariant_items "$new_disabled")" != "$(gvariant_items "$old_disabled")" ]]; then
    save_old_value org.gnome.shell disabled-extensions "$old_disabled"
    gsettings set org.gnome.shell disabled-extensions "$new_disabled"
  fi
  if [[ "$(gsettings get org.gnome.shell disable-user-extensions)" == true ]]; then
    save_old_value org.gnome.shell disable-user-extensions true
    gsettings set org.gnome.shell disable-user-extensions false
  fi
  ok "GNOME extensions enabled: $count (active after the next login)"
  if ((${#missing[@]})); then
    warn "extensions not installed (step gnome-extensions; AUR ones need --aur): ${missing[*]}"
  fi
}

load_dconf_dirs() {
  local dir="$UMT_CONFIG_DIR/gnome-dconf" file path count=0
  if [[ ! -f "$dir/paths.txt" ]]; then
    skip "no dconf directories in bundle"
    return 0
  fi
  has_cmd dconf || { warn "dconf not found"; return 0; }
  mkdir -p "$UMT_BACKUP_DIR/gnome-dconf"
  while read -r file path; do
    [[ -s "$dir/$file" ]] || continue
    dconf dump "$path" >"$UMT_BACKUP_DIR/gnome-dconf/$file" 2>/dev/null || true
    if dconf load "$path" <"$dir/$file"; then
      ok "dconf $path"
      count=$((count + 1))
    else
      warn "dconf load $path failed"
    fi
  done < <(read_list "$dir/paths.txt")
  if ((count)); then
    info "old values: $UMT_BACKUP_DIR/gnome-dconf/"
  fi
}

restore_templates() {
  local src="$UMT_CONFIG_DIR/gnome-templates" dest
  if [[ ! -d "$src" || -z "$(ls -A "$src")" ]]; then
    skip "no file templates in bundle"
    return 0
  fi
  dest="$(xdg-user-dir TEMPLATES 2>/dev/null || true)"
  if [[ -z "$dest" || "$dest" == "$HOME" ]]; then
    dest="$HOME/Templates"
    has_cmd xdg-user-dirs-update && xdg-user-dirs-update --set TEMPLATES "$dest" || true
  fi
  mkdir -p "$dest"
  # Existing files are kept.
  rsync -a --ignore-existing -- "$src"/ "$dest"/
  ok "file templates in $dest (file manager: right click > New Document)"
}

apply_settings() {
  if [[ -z "$(read_list "$SETTINGS_LIST")" && ! -f "$EXTENSIONS_LIST" ]]; then
    skip "no GNOME settings in bundle"
    return 0
  fi
  if ! in_gnome_session; then
    skip "not a GNOME session; after logging in to GNOME run: ./restore.sh --only gnome-settings"
    return 0
  fi
  restore_settings
  enable_extensions
  load_dconf_dirs
  restore_templates
}

main() {
  if (($# == 0)); then
    echo "Usage: $(basename "$0") packages|locale|settings ..." >&2
    exit 2
  fi
  local cmd
  for cmd in "$@"; do
    case "$cmd" in
      packages) install_packages ;;
      locale)   setup_locale ;;
      settings) apply_settings ;;
      *) die "unknown command: $cmd" ;;
    esac
  done
  umt_exit
}

main "$@"
