#!/usr/bin/env bash
# =============================================================================
# Ubuntu Migration Toolkit - install-apt.sh
#
# Package installation from the manifests in config/:
#   prereqs           base tools needed by the toolkit (curl, git, rsync, ...)
#   ppa               re-add Launchpad PPAs found in config/apt-sources.txt
#   apt               install config/apt-packages.txt (only missing + available)
#   snap              install config/snap-packages.txt
#   flatpak           install config/flatpak-packages.txt
#   ensure PKG...     install the given apt packages if missing
#
# Usage: scripts/install-apt.sh <command> [<command> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
umt_enable_err_trap
require_not_root

PREREQ_PACKAGES=(ca-certificates curl wget git rsync gnupg unzip fontconfig software-properties-common apt-transport-https)

install_prereqs() {
  if apt_ensure "${PREREQ_PACKAGES[@]}"; then
    ok "prerequisites present: ${PREREQ_PACKAGES[*]}"
  else
    warn "some prerequisites failed to install"
  fi
}

ensure_packages() {
  local p failed=()
  for p in "$@"; do
    if dpkg_installed "$p"; then
      ok "$p already installed"
    elif apt_ensure "$p"; then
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
  apt_ensure software-properties-common || { warn "software-properties-common missing; cannot add PPAs"; return 0; }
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
    apt_invalidate_update
  fi
  local other
  other="$(grep -vE '^(#|$)' "$src" | grep -vE 'ppa\.launchpad|(archive|security|ports)\.ubuntu\.com|packages\.microsoft\.com/repos/(code|vscode)' || true)"
  if [[ -n "$other" ]]; then
    warn "third-party APT repositories are not re-added automatically (add them manually if needed):"
    printf '    %s\n' "$other" >&2
  fi
}

# --- APT ---------------------------------------------------------------------
install_apt_packages() {
  local list="$UMT_CONFIG_DIR/apt-packages.txt"
  if [[ ! -s "$list" ]]; then
    skip "no config/apt-packages.txt"
    return 0
  fi
  local native p base
  native="$(dpkg --print-architecture)"
  mapfile -t wanted < <(read_list "$list")
  info "${#wanted[@]} packages in manifest"

  local -A installed=()
  while IFS= read -r p; do
    installed[$p]=1
    if [[ "$p" == *":$native" ]]; then installed[${p%:*}]=1; else installed[$p:$native]=1; fi
  done < <(dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\n' 2>/dev/null | awk -F'\t' '$2 == "installed" {print $1}')

  local -a missing=()
  for p in "${wanted[@]}"; do
    [[ -n "${installed[$p]:-}" ]] || missing+=("$p")
  done
  if ((${#missing[@]} == 0)); then
    ok "all ${#wanted[@]} APT packages are already installed"
    return 0
  fi
  info "${#missing[@]} packages are not installed yet; checking availability"
  apt_update_once

  # Candidate versions for all missing packages (batched).
  local -A candidate=()
  local pkg cand
  while IFS=$'\t' read -r pkg cand; do
    candidate[$pkg]="$cand"
  done < <(printf '%s\n' "${missing[@]}" | xargs -r -n 200 apt-cache policy 2>/dev/null |
           awk '/^[^ ]/ {pkg = $0; sub(/:$/, "", pkg)} /^  Candidate:/ {print pkg "\t" $2}')

  local -a available=() unavailable=()
  for p in "${missing[@]}"; do
    base="${p%:"$native"}"
    cand="${candidate[$p]:-${candidate[$base]:-}}"
    if [[ -n "$cand" && "$cand" != "(none)" ]]; then
      available+=("$p")
    else
      unavailable+=("$p")
    fi
  done

  local -a failed=()
  if ((${#available[@]})); then
    info "installing ${#available[@]} packages"
    if as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "${available[@]}"; then
      ok "installed ${#available[@]} APT packages"
    else
      warn "bulk install failed; retrying one package at a time"
      for p in "${available[@]}"; do
        if dpkg_installed "$p"; then continue; fi
        if as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "$p" >/dev/null 2>&1; then
          ok "$p"
        else
          failed+=("$p")
        fi
      done
    fi
  fi

  mkdir -p "$UMT_LOG_DIR"
  if ((${#unavailable[@]})); then
    printf '%s\n' "${unavailable[@]}" >"$UMT_LOG_DIR/apt-unavailable-$UMT_RUN_ID.txt"
    warn "${#unavailable[@]} APT packages are not available in the configured repositories (renamed in this release or from third-party repos): see logs/apt-unavailable-$UMT_RUN_ID.txt"
  fi
  if ((${#failed[@]})); then
    printf '%s\n' "${failed[@]}" >"$UMT_LOG_DIR/apt-failed-$UMT_RUN_ID.txt"
    warn "${#failed[@]} APT packages failed to install: ${failed[*]}"
  fi
}

# --- Snap --------------------------------------------------------------------
install_snaps() {
  local list="$UMT_CONFIG_DIR/snap-packages.txt"
  if [[ ! -s "$list" ]] || [[ -z "$(read_list "$list")" ]]; then
    skip "no snap packages in manifest"
    return 0
  fi
  if ! has_cmd snap; then
    apt_ensure snapd || { warn "snapd is not available, skipping snaps"; return 0; }
  fi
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
  done < <(read_list "$list")
  if ((${#failed[@]})); then
    warn "snaps failed to install: ${failed[*]}"
  fi
}

# --- Flatpak -----------------------------------------------------------------
install_flatpaks() {
  local list="$UMT_CONFIG_DIR/flatpak-packages.txt" remotes="$UMT_CONFIG_DIR/flatpak-remotes.txt"
  if [[ ! -s "$list" ]] || [[ -z "$(read_list "$list")" ]]; then
    skip "no flatpak applications in manifest"
    return 0
  fi
  apt_ensure flatpak || { warn "flatpak could not be installed, skipping"; return 0; }

  # Remotes: flathub (and flathub-beta) are re-added automatically.
  local -A remote_url=(
    [flathub]="https://dl.flathub.org/repo/flathub.flatpakrepo"
    [flathub-beta]="https://flathub.org/beta-repo/flathub-beta.flatpakrepo"
  )
  local inst origin app branch failed=()
  local -A needed=()
  while IFS=$'\t' read -r inst origin app branch; do
    [[ -n "$app" ]] && needed["$inst|$origin"]=1
  done < <(read_list "$list")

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
  done < <(read_list "$list")
  if ((${#failed[@]})); then
    warn "flatpak apps failed to install: ${failed[*]}"
  fi
  info "if flatpak was just installed, apps appear in the menu after the next login"
}

main() {
  if (($# == 0)); then
    echo "Usage: $(basename "$0") prereqs|ppa|apt|snap|flatpak|ensure PKG..." >&2
    exit 2
  fi
  while (($#)); do
    case "$1" in
      prereqs) install_prereqs ;;
      ppa)     restore_ppas ;;
      apt)     install_apt_packages ;;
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
