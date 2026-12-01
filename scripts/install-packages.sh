#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - install-packages.sh
#
# Package installation from the manifests in config/:
#   prereqs           base tools needed by the toolkit (curl, git, rsync, ...)
#   ppa               re-add Launchpad PPAs from config/apt-sources.txt (Ubuntu only)
#   packages          install config/<apt|dnf|pacman>-packages.txt (only missing +
#                     available; names from another family are translated)
#   snap              install config/snap-packages.txt (from another family:
#                     replacements from SNAP_MAP first)
#   flatpak           install config/flatpak-packages.txt
#   ensure PKG...     install the given system packages if missing
#
# Usage: scripts/install-packages.sh <command> [<command> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root

PREREQ_PACKAGES=(ca-certificates curl wget git rsync gnupg unzip fontconfig diffutils)
if is_ubuntu_based; then
  PREREQ_PACKAGES+=(software-properties-common apt-transport-https)
fi

# Remove applications that must not be installed: names from skip-apps.txt
# (old or new name) and KDE (KDE_EXCLUDE_REGEX). Reads lines from stdin, the
# name is in column FIELD. What was removed is printed to stderr.
filter_skipped() { # [FIELD]
  awk -v field="${1:-1}" -v kde="$KDE_EXCLUDE_REGEX" \
      -v list=<(read_list "$UMT_DATA_DIR/skip-apps.txt") '
    BEGIN { while ((getline line < list) > 0) skip[line] = 1 }
    {
      name = $field
      sub(/^flatpak:/, "", name)
      if (name in skip || name ~ kde) { removed = removed " " name; next }
      print
    }
    END { if (removed != "") print "[INFO] not installed (skip-apps.txt or KDE):" removed > "/dev/stderr" }'
}

install_prereqs() {
  if pkg_ensure "${PREREQ_PACKAGES[@]}"; then
    ok "prerequisites present: ${PREREQ_PACKAGES[*]}"
  else
    warn "some prerequisites failed to install"
  fi
}

ensure_packages() {
  local p failed=()
  for p in "$@"; do
    if pkg_installed "$(_pkg_native_name "$p")"; then
      ok "$p already installed"
    elif pkg_ensure "$p"; then
      ok "$p installed"
    else
      failed+=("$p")
    fi
  done
  if ((${#failed[@]})); then
    warn "failed to install: ${failed[*]}"
  fi
}

# --- PPAs --------------------------------------------------------------------
restore_ppas() {
  local src="$UMT_CONFIG_DIR/apt-sources.txt" ppa owner name added=0
  if [[ ! -s "$src" ]]; then
    skip "no config/apt-sources.txt"
    return 0
  fi
  mapfile -t ppas < <(grep -oE 'ppa\.launchpad(content)?\.net/[^/ ]+/[^/ ]+' "$src" |
                        awk -F/ '{print $2 "/" $3}' | sort -u)
  if ((${#ppas[@]} == 0)); then
    skip "no PPAs used on the old machine"
    return 0
  fi
  if ! is_ubuntu_based; then
    skip "PPAs only work on Ubuntu based systems: ${ppas[*]}"
    return 0
  fi
  pkg_ensure software-properties-common || { warn "software-properties-common missing; cannot add PPAs"; return 0; }
  for ppa in "${ppas[@]}"; do
    owner="${ppa%%/*}"; name="${ppa#*/}"
    if grep -rqsE "ppa\.launchpad(content)?\.net/$owner/$name/" /etc/apt/sources.list /etc/apt/sources.list.d/; then
      ok "PPA already configured: ppa:$ppa"
      continue
    fi
    info "adding ppa:$ppa"
    if ! as_root add-apt-repository -y -n "ppa:$ppa"; then
      warn "could not add ppa:$ppa"
      continue
    fi
    # A PPA without a build for this Ubuntu release breaks `apt update`.
    local update_out
    update_out="$(as_root apt-get update 2>&1 || true)"
    if grep -E '^(E|Err|W):' <<<"$update_out" | grep -q "/$owner/$name/"; then
      warn "ppa:$ppa has no packages for this Ubuntu release - removed again"
      as_root add-apt-repository -y -n --remove "ppa:$ppa" || true
    else
      ok "ppa:$ppa added"
      added=1
    fi
  done
  if ((added)); then
    pkg_invalidate_update
  fi
  local other
  other="$(grep -vE '^(#|$)' "$src" | grep -vE 'ppa\.launchpad|(archive|security|ports)\.ubuntu\.com|(deb|security|ftp[^/]*)\.debian\.org|packages\.microsoft\.com/repos/(code|vscode)' || true)"
  if [[ -n "$other" ]]; then
    warn "third-party APT repositories are not re-added automatically (add them manually if needed):"
    printf '    %s\n' "$other" >&2
  fi
}

# --- System packages ---------------------------------------------------------
# Print the packages that replace PKG of family FROM on this system (one per
# line). Nothing is printed if PKG_MAP says that it is not needed ("-").
translate_package() { # PKG FROM
  local row debian fedora arch source target
  for row in "${PKG_MAP[@]}"; do
    IFS='|' read -r debian fedora arch <<<"$row"
    case "$2" in
      debian) source=$debian ;;
      fedora) source=$fedora ;;
      arch)   source=$arch ;;
      *)      source="" ;;
    esac
    [[ "$source" == "$1" ]] || continue
    case "$PKG_FAMILY" in
      debian) target=$debian ;;
      fedora) target=$fedora ;;
      arch)   target=$arch ;;
      *)      target="-" ;;
    esac
    if [[ "$target" != "-" ]]; then
      tr ' ' '\n' <<<"$target"
    fi
    return 0
  done
  printf '%s\n' "$1"
}

# Translate a manifest from another family; prints unique package names.
translate_manifest() { # LIST FROM
  local p
  while IFS= read -r p; do
    # "name:i386" is apt multiarch syntax and has no general equivalent.
    if [[ "$p" == *:* || "$p" =~ $CROSS_EXCLUDE_REGEX ]]; then
      continue
    fi
    translate_package "$p" "$2"
  done < <(read_list "$1" | filter_skipped) | sort -u
}

install_system_packages() {
  local from list
  from="$(bundle_pkg_family)"
  list="$UMT_CONFIG_DIR/$(pkg_manager_of "$from")-packages.txt"
  if [[ ! -s "$list" ]]; then
    skip "no config/$(basename "$list")"
    install_aur_packages "$from"
    return 0
  fi
  pkg_supported || return 0

  local -a wanted=()
  if [[ "$from" == "$PKG_FAMILY" ]]; then
    mapfile -t wanted < <(read_list "$list" | filter_skipped)
    info "${#wanted[@]} packages to check"
  else
    mapfile -t wanted < <(translate_manifest "$list" "$from")
    info "$(read_list "$list" | wc -l) packages in the $from manifest, ${#wanted[@]} after translation for $PKG_FAMILY"
  fi

  install_wanted "${wanted[@]}"
  install_aur_packages "$from"
}

# Install the given packages (native names) and "flatpak:<app-id>" entries.
install_wanted() { # NAME...
  local p
  local -a native=() apps=() missing=() available=() unavailable=() failed=()
  while IFS= read -r p; do
    if [[ "$p" == flatpak:* ]]; then
      apps+=("${p#flatpak:}")
    elif [[ -n "$p" ]]; then
      native+=("$p")
    fi
  done < <(printf '%s\n' "$@" | filter_skipped)
  if ((${#apps[@]})); then
    install_flathub_apps "${apps[@]}"
  fi
  if ((${#native[@]} == 0)); then
    return 0
  fi

  for p in "${native[@]}"; do
    pkg_installed "$p" || missing+=("$p")
  done
  if ((${#missing[@]} == 0)); then
    ok "all ${#native[@]} packages are already installed"
    return 0
  fi
  info "${#missing[@]} packages are not installed yet; checking availability"
  pkg_update_once || die "package databases could not be updated"

  local available_out
  available_out="$(pkg_filter_available "${missing[@]}")" || die "could not read the list of available packages"
  local -A is_available=()
  while IFS= read -r p; do
    [[ -n "$p" ]] && is_available[$p]=1
  done <<<"$available_out"
  for p in "${missing[@]}"; do
    if [[ -n "${is_available[$p]:-}" ]]; then
      available+=("$p")
    else
      unavailable+=("$p")
    fi
  done

  if ((${#available[@]})); then
    info "installing ${#available[@]} packages"
    if pkg_install_raw "${available[@]}"; then
      ok "installed ${#available[@]} packages"
    else
      warn "bulk install failed; retrying one package at a time"
      for p in "${available[@]}"; do
        if pkg_installed "$p"; then continue; fi
        if pkg_install_raw "$p" >/dev/null 2>&1; then
          ok "$p"
        else
          failed+=("$p")
        fi
      done
    fi
  fi

  mkdir -p "$UMT_LOG_DIR"
  if ((${#unavailable[@]})); then
    printf '%s\n' "${unavailable[@]}" >>"$UMT_LOG_DIR/packages-unavailable-$UMT_RUN_ID.txt"
    warn "${#unavailable[@]} packages are not available in the configured repositories (other name in this distribution/release, or from third-party repos): see logs/packages-unavailable-$UMT_RUN_ID.txt"
  fi
  if ((${#failed[@]})); then
    printf '%s\n' "${failed[@]}" >>"$UMT_LOG_DIR/packages-failed-$UMT_RUN_ID.txt"
    warn "${#failed[@]} packages failed to install: ${failed[*]}"
  fi
}

install_aur_packages() { # FROM
  local p
  local -a missing=()
  while IFS= read -r p; do
    if [[ "$PKG_FAMILY" != arch ]] || ! pkg_installed "$p"; then
      missing+=("$p")
    fi
  done < <(read_list "$UMT_CONFIG_DIR/aur-packages.txt" | filter_skipped)
  if [[ "$1" != arch ]] || ((${#missing[@]} == 0)); then
    return 0
  fi
  if [[ "$PKG_FAMILY" != arch ]]; then
    warn "${#missing[@]} AUR packages have no automatic replacement here: see config/aur-packages.txt"
  elif [[ "${UMT_USE_AUR:-0}" != 1 ]]; then
    warn "${#missing[@]} AUR packages were not installed (review them, then run: ./restore.sh --only packages --aur): ${missing[*]}"
  elif aur_install "${missing[@]}"; then
    ok "installed ${#missing[@]} AUR packages"
  else
    warn "some AUR packages failed to install: ${missing[*]}"
  fi
}

# --- Snap --------------------------------------------------------------------
ensure_snapd() {
  if ! has_cmd snap; then
    if [[ "$PKG_FAMILY" == arch ]]; then
      # snapd is only in the AUR on Arch (some derivatives package it).
      if pkg_supported && [[ -n "$(pkg_filter_available snapd)" ]]; then
        pkg_ensure snapd || return 1
      else
        aur_install snapd || return 1
      fi
    else
      pkg_ensure snapd || return 1
    fi
  fi
  if [[ "$PKG_FAMILY" != debian ]]; then
    # Not done by the packages on Fedora and Arch; /snap is needed by classic snaps.
    as_root systemctl enable --now snapd.socket || return 1
    if [[ ! -e /snap && ! -L /snap ]]; then
      as_root ln -s /var/lib/snapd/snap /snap || return 1
    fi
    as_root snap wait system seed.loaded || return 1
  fi
}

# Moving to another family: install replacements from SNAP_MAP instead of snaps.
# Sets SNAPS_LEFT to the manifest lines without a replacement.
replace_snaps() { # MANIFEST_LINE...
  local line name row snap fedora arch target
  local -a wanted=() names=()
  SNAPS_LEFT=()
  for line in "$@"; do
    name="${line%% *}"
    target=""
    for row in "${SNAP_MAP[@]}"; do
      IFS='|' read -r snap fedora arch <<<"$row"
      if [[ "$snap" == "$name" ]]; then
        target="$fedora"
        if [[ "$PKG_FAMILY" == arch ]]; then target="$arch"; fi
        break
      fi
    done
    case "$target" in
      "") SNAPS_LEFT+=("$line") ;;
      -)  debug "snap $name is not needed here" ;;
      *)  info "snap $name -> $target"
          read -ra names <<<"$target"
          wanted+=("${names[@]}") ;;
    esac
  done
  if ((${#wanted[@]})) && pkg_supported; then
    install_wanted "${wanted[@]}"
  fi
}

install_snaps() {
  local list="$UMT_CONFIG_DIR/snap-packages.txt"
  if [[ ! -s "$list" ]] || [[ -z "$(read_list "$list")" ]]; then
    skip "no snap packages in manifest"
    return 0
  fi
  local -a SNAPS_LEFT=()
  mapfile -t SNAPS_LEFT < <(read_list "$list" | filter_skipped)
  if ((${#SNAPS_LEFT[@]} == 0)); then
    skip "all snaps are skipped"
    return 0
  fi
  if [[ "$(bundle_pkg_family)" != "$PKG_FAMILY" && "$PKG_FAMILY" =~ ^(fedora|arch)$ ]]; then
    replace_snaps "${SNAPS_LEFT[@]}"
  fi
  if ((${#SNAPS_LEFT[@]} == 0)); then
    return 0
  fi
  ensure_snapd || { warn "snapd is not available, skipping snaps: ${SNAPS_LEFT[*]%% *}"; return 0; }
  local name channel flag failed=()
  while read -r name channel flag; do
    [[ -n "$name" ]] || continue
    if snap list "$name" >/dev/null 2>&1; then
      ok "snap $name already installed"
      continue
    fi
    local -a args=(install "$name")
    [[ -n "$channel" ]] && args+=("--channel=$channel")
    [[ "$flag" == classic ]] && args+=(--classic)
    info "snap ${args[*]}"
    local -a retry=(install "$name")
    [[ "$flag" == classic ]] && retry+=(--classic)
    if as_root snap "${args[@]}" || as_root snap "${retry[@]}"; then
      ok "snap $name"
    else
      failed+=("$name")
    fi
  done < <(printf '%s\n' "${SNAPS_LEFT[@]}")
  if ((${#failed[@]})); then
    warn "snaps failed to install: ${failed[*]}"
  fi
}

# --- Flatpak -----------------------------------------------------------------
# The "fedora" remote only exists on Fedora systems: use flathub elsewhere.
flatpak_origin() { # ORIGIN
  if [[ "$1" == fedora ]] && ! flatpak remotes --columns=name 2>/dev/null | grep -qx fedora; then
    echo flathub
  else
    echo "$1"
  fi
}

FLATHUB_URL="https://dl.flathub.org/repo/flathub.flatpakrepo"

# Replacements for packages and snaps (system-wide installation).
install_flathub_apps() { # APP_ID...
  local app
  local -a failed=()
  if ! pkg_ensure flatpak; then
    warn "flatpak could not be installed, skipping: $*"
    return 0
  fi
  if ! as_root flatpak remote-add --system --if-not-exists flathub "$FLATHUB_URL"; then
    warn "could not add flathub, skipping: $*"
    return 0
  fi
  for app in "$@"; do
    if flatpak info "$app" >/dev/null 2>&1; then
      ok "flatpak $app already installed"
    elif as_root flatpak install --system -y --noninteractive flathub "$app"; then
      ok "flatpak $app"
    else
      failed+=("$app")
    fi
  done
  if ((${#failed[@]})); then
    warn "flatpak apps failed to install: ${failed[*]}"
  fi
}

install_flatpaks() {
  local list="$UMT_CONFIG_DIR/flatpak-packages.txt" remotes="$UMT_CONFIG_DIR/flatpak-remotes.txt"
  if [[ ! -s "$list" ]] || [[ -z "$(read_list "$list")" ]]; then
    skip "no flatpak applications in manifest"
    return 0
  fi
  local -a lines=()
  mapfile -t lines < <(read_list "$list" | filter_skipped 3)
  if ((${#lines[@]} == 0)); then
    skip "all flatpak applications are skipped"
    return 0
  fi
  pkg_ensure flatpak || { warn "flatpak could not be installed, skipping"; return 0; }

  # Remotes: flathub (and flathub-beta) are re-added automatically.
  local -A remote_url=(
    [flathub]="$FLATHUB_URL"
    [flathub-beta]="https://flathub.org/beta-repo/flathub-beta.flatpakrepo"
  )
  local inst origin app branch failed=()
  local -A needed=()
  while IFS=$'\t' read -r inst origin app branch; do
    origin="$(flatpak_origin "$origin")"
    [[ -n "$app" ]] && needed["$inst|$origin"]=1
  done < <(printf '%s\n' "${lines[@]}")

  local key scope
  for key in "${!needed[@]}"; do
    inst="${key%%|*}"; origin="${key#*|}"
    scope="--system"; [[ "$inst" == user ]] && scope="--user"
    if flatpak remotes "$scope" --columns=name 2>/dev/null | grep -qx "$origin"; then
      continue
    fi
    if [[ -n "${remote_url[$origin]:-}" ]]; then
      if [[ "$scope" == --user ]]; then
        flatpak remote-add --user --if-not-exists "$origin" "${remote_url[$origin]}"
      else
        as_root flatpak remote-add --system --if-not-exists "$origin" "${remote_url[$origin]}"
      fi
      ok "flatpak remote $origin ($inst)"
    else
      warn "flatpak remote '$origin' is unknown - add it manually (see config/flatpak-remotes.txt)"
      grep -E "^${origin}[[:space:]]" "$remotes" 2>/dev/null >&2 || true
    fi
  done

  while IFS=$'\t' read -r inst origin app branch; do
    [[ -n "$app" ]] || continue
    # Branch names differ between the Fedora remote (f42) and flathub (stable).
    if [[ "$(flatpak_origin "$origin")" != "$origin" ]]; then
      origin=flathub; branch=stable
    fi
    if flatpak info "$app" >/dev/null 2>&1; then
      ok "flatpak $app already installed"
      continue
    fi
    info "flatpak install $app ($origin, $inst)"
    if [[ "$inst" == user ]]; then
      flatpak install --user -y --noninteractive "$origin" "$app//${branch:-stable}" || flatpak install --user -y --noninteractive "$origin" "$app" || failed+=("$app")
    else
      as_root flatpak install --system -y --noninteractive "$origin" "$app//${branch:-stable}" || as_root flatpak install --system -y --noninteractive "$origin" "$app" || failed+=("$app")
    fi
  done < <(printf '%s\n' "${lines[@]}")
  if ((${#failed[@]})); then
    warn "flatpak apps failed to install: ${failed[*]}"
  fi
  info "if flatpak was just installed, apps appear in the menu after the next login"
}

main() {
  if (($# == 0)); then
    echo "Usage: $(basename "$0") prereqs|ppa|packages|snap|flatpak|ensure PKG..." >&2
    exit 2
  fi
  while (($#)); do
    case "$1" in
      prereqs) install_prereqs ;;
      ppa)     restore_ppas ;;
      packages|apt) install_system_packages ;;
      snap)    install_snaps ;;
      flatpak) install_flatpaks ;;
      ensure)  shift; ensure_packages "$@"; break ;;
      *) die "unknown command: $1" ;;
    esac
    shift
  done
  umt_exit
}

main "$@"
