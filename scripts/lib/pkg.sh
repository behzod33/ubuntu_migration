# shellcheck shell=bash
# =============================================================================
# Linux Migration Toolkit - distribution detection and package managers.
# Sourced by common.sh; it is not meant to be executed.
#
# Supported families (and everything based on them):
#   debian  apt     Debian, Ubuntu, Mint, Pop!_OS, ...
#   fedora  dnf     Fedora, RHEL, Rocky, AlmaLinux, Nobara, ...
#   arch    pacman  Arch, Manjaro, EndeavourOS, CachyOS, ...
# =============================================================================

UMT_STATE_DIR="${UMT_STATE_DIR:-${TMPDIR:-/tmp}/umt-state-$(id -u)}"
export UMT_STATE_DIR

# --- Detection ---------------------------------------------------------------
os_release_get() { # KEY
  [[ -r /etc/os-release ]] || return 0
  # shellcheck disable=SC1091
  (. /etc/os-release && key="$1" && printf '%s' "${!key:-}")
}

# os-release decides, not the available commands: e.g. Debian and Ubuntu also
# package dnf and pacman.
_detect_pkg_family() {
  local word
  for word in $(os_release_get ID) $(os_release_get ID_LIKE); do
    case "$word" in
      debian|ubuntu)      echo debian; return 0 ;;
      fedora|rhel|centos) echo fedora; return 0 ;;
      arch|archlinux)     echo arch; return 0 ;;
    esac
  done
}

pkg_manager_of() { # FAMILY
  case "$1" in
    debian) echo apt ;;
    fedora) echo dnf ;;
    arch)   echo pacman ;;
  esac
}

PKG_FAMILY="$(_detect_pkg_family)"
PKG_MANAGER="$(pkg_manager_of "$PKG_FAMILY")"

is_ubuntu_based() {
  [[ " $(os_release_get ID) $(os_release_get ID_LIKE) " == *" ubuntu "* ]]
}

# Image-based systems (Silverblue, Kinoite, Bazzite, SteamOS, ...): the base
# system must not be changed with dnf/pacman.
is_immutable_os() {
  [[ -e /run/ostree-booted || "$(os_release_get ID)" == steamos ]]
}

# One spelling per architecture: dpkg says amd64, the others say x86_64.
normalize_arch() {
  case "$1" in
    amd64) echo x86_64 ;;
    arm64) echo aarch64 ;;
    *)     echo "$1" ;;
  esac
}

# Family of the machine the bundle was collected on. Bundles created before
# multi-distro support have no PKG_FAMILY and always come from apt systems.
bundle_pkg_family() {
  local family
  family="$(meta_get PKG_FAMILY)"
  echo "${family:-debian}"
}

# Can packages be installed here? Prints the reason if not.
pkg_supported() {
  if [[ -z "$PKG_MANAGER" ]]; then
    warn "unsupported distribution: no known package manager"
    return 1
  fi
  if is_immutable_os; then
    warn "image-based system: $PKG_MANAGER packages are not installed (use flatpak, rpm-ostree, distrobox, ...)"
    return 1
  fi
  if [[ "$PKG_MANAGER" == apt ]]; then
    has_cmd apt-get && return 0
  else
    has_cmd "$PKG_MANAGER" && return 0
  fi
  warn "package manager '$PKG_MANAGER' not found"
  return 1
}

pkg_install_hint() { # PKG...
  case "$PKG_MANAGER" in
    apt)    echo "sudo apt install $*" ;;
    dnf)    echo "sudo dnf install $*" ;;
    pacman) echo "sudo pacman -Syu $*" ;;
    *)      echo "install with your package manager: $*" ;;
  esac
}

# --- Package operations ------------------------------------------------------
# Refresh package metadata, at most once per 30 minutes of toolkit activity.
pkg_update_once() {
  mkdir -p "$UMT_STATE_DIR"
  local stamp="$UMT_STATE_DIR/pkg-updated"
  if [[ -f "$stamp" ]] && [[ -n "$(find "$stamp" -mmin -30 2>/dev/null)" ]]; then
    return 0
  fi
  case "$PKG_MANAGER" in
    apt)
      info "Running apt-get update"
      if ! as_root apt-get update; then
        warn "apt-get update reported errors (some repositories may be broken)"
        return 0
      fi ;;
    dnf)
      info "Running dnf makecache"
      if ! as_root dnf -q makecache; then
        warn "dnf makecache reported errors (some repositories may be broken)"
        return 0
      fi ;;
    pacman)
      # Partial upgrades (-Sy without -u) are unsupported and can break Arch,
      # so nothing may be installed when the full upgrade fails.
      info "Running pacman -Syu (full system upgrade)"
      if ! as_root pacman -Syu --noconfirm; then
        error "pacman -Syu failed - run it manually, then start restore again"
        return 1
      fi ;;
  esac
  touch "$stamp"
}

pkg_invalidate_update() { rm -f "$UMT_STATE_DIR/pkg-updated"; }

pkg_installed() { # PKG
  case "$PKG_MANAGER" in
    apt)    dpkg-query -W -f='${db:Status-Status}\n' "$1" 2>/dev/null | grep -qx installed ;;
    # Provides are accepted too (e.g. wget2-wget provides wget on Fedora).
    dnf)    rpm -q --whatprovides "$1" >/dev/null 2>&1 ;;
    pacman) pacman -T "$1" >/dev/null 2>&1 ;;
    *)      return 1 ;;
  esac
}

# Never removes installed packages: apt gets --no-remove; dnf (without
# --allowerasing) and pacman (--noconfirm answers "no") refuse on conflicts.
pkg_install_raw() { # PKG...
  case "$PKG_MANAGER" in
    apt)    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "$@" ;;
    dnf)    as_root dnf install -y "$@" ;;
    pacman) as_root pacman -S --needed --noconfirm "$@" ;;
    *)      return 1 ;;
  esac
}

# Print those of the given packages that the configured repositories offer.
# Call pkg_update_once first.
pkg_filter_available() { # PKG...
  (($#)) || return 0
  case "$PKG_MANAGER" in
    apt)
      local native p pkg cand
      local -A candidate=()
      native="$(dpkg --print-architecture)"
      # LC_ALL=C: "Candidate:" is translated in other locales.
      while IFS=$'\t' read -r pkg cand; do
        candidate[$pkg]="$cand"
      done < <(printf '%s\n' "$@" | LC_ALL=C xargs -r -n 200 apt-cache policy 2>/dev/null |
               awk '/^[^ ]/ {pkg = $0; sub(/:$/, "", pkg)} /^  Candidate:/ {print pkg "\t" $2}')
      for p in "$@"; do
        cand="${candidate[$p]:-${candidate[${p%:"$native"}]:-}}"
        if [[ -n "$cand" && "$cand" != "(none)" ]]; then
          printf '%s\n' "$p"
        fi
      done ;;
    dnf)
      local names
      names="$(as_root dnf -q repoquery --available --qf '%{name}\n')" || return 1
      awk 'NR == FNR { have[$0] = 1; next } $0 in have' \
        <(printf '%s\n' "$names") <(printf '%s\n' "$@") ;;
    pacman)
      local names
      names="$(pacman -Slq)" || return 1
      awk 'NR == FNR { have[$0] = 1; next } $0 in have' \
        <(printf '%s\n' "$names") <(printf '%s\n' "$@") ;;
    *) return 1 ;;
  esac
}

# The toolkit itself uses Debian package names; translate the few that differ.
# (Packages from the manifest are translated with PKG_MAP in migration.conf.)
_pkg_native_name() {
  case "$PKG_FAMILY:$1" in
    fedora:gnupg|fedora:gpg) echo gnupg2 ;;
    arch:gpg)                echo gnupg ;;
    fedora:python3-venv)     echo python3 ;;
    arch:python3-venv)       echo python ;;
    arch:python3-pip)        echo python-pip ;;
    *)                       echo "$1" ;;
  esac
}

# Install packages (Debian names) that are not installed yet.
# Returns non-zero on failure.
pkg_ensure() { # PKG...
  local missing=() p
  for p in "$@"; do
    p="$(_pkg_native_name "$p")"
    pkg_installed "$p" || missing+=("$p")
  done
  if ((${#missing[@]} == 0)); then
    return 0
  fi
  pkg_supported || return 1
  pkg_update_once || return 1
  info "$PKG_MANAGER install: ${missing[*]}"
  pkg_install_raw "${missing[@]}"
}

# --- AUR (Arch only) ---------------------------------------------------------
# AUR build scripts are unreviewed user content, so they are only used when
# requested explicitly (restore.sh --aur) and an AUR helper is installed.
aur_install() { # PKG...
  [[ "$PKG_FAMILY" == arch && "${UMT_USE_AUR:-0}" == 1 ]] || return 1
  pkg_supported || return 1
  local helper
  for helper in paru yay; do
    if has_cmd "$helper"; then
      pkg_update_once || return 1
      "$helper" -S --needed --noconfirm "$@"
      return
    fi
  done
  warn "no AUR helper found (install paru or yay first)"
  return 1
}
