#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - install-vscode.sh
#
#   install      install VS Code from the official Microsoft APT/DNF repository
#                (Arch: repositories or, with --aur, the AUR; fallback: snap). Skipped if `code` already exists
#                or VS Code was not used on the old machine.
#   extensions   install extensions from config/vscode-extensions.txt
#                (and config/codium-extensions.txt etc. for other flavours)
#
# VS Code settings are restored by scripts/restore-config.sh vscode.
# Usage: scripts/install-vscode.sh <command> [<command> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root
umt_init_tmp

MS_KEYRING="/usr/share/keyrings/microsoft.gpg"
VSCODE_SOURCES="/etc/apt/sources.list.d/vscode.sources"
VSCODE_YUM_REPO="/etc/yum.repos.d/vscode.repo"

vscode_wanted() {
  [[ "$(meta_get HAS_VSCODE)" == yes ]] ||
    [[ -n "$(read_list "$UMT_CONFIG_DIR/vscode-extensions.txt")" ]] ||
    [[ -d "$UMT_HOME_DIR/.config/Code/User" ]]
}

add_microsoft_apt_repo() {
  if grep -rqsE 'packages\.microsoft\.com/repos/(code|vscode)' /etc/apt/sources.list /etc/apt/sources.list.d/; then
    debug "Microsoft VS Code repository already configured"
    return 0
  fi
  # Called from an `if` (errexit is off there): check every command explicitly.
  pkg_ensure wget gpg ca-certificates || return 1
  local key="$UMT_TMP_DIR/microsoft.gpg"
  wget -qO- https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor --yes -o "$key" || return 1
  [[ -s "$key" ]] || return 1
  as_root install -D -o root -g root -m 644 "$key" "$MS_KEYRING" || return 1
  as_root tee "$VSCODE_SOURCES" >/dev/null <<EOF || return 1
Types: deb
URIs: https://packages.microsoft.com/repos/code
Suites: stable
Components: main
Architectures: amd64,arm64,armhf
Signed-By: $MS_KEYRING
EOF
  pkg_invalidate_update
  ok "Microsoft VS Code repository added"
}

add_microsoft_dnf_repo() {
  if grep -rqsE 'packages\.microsoft\.com/yumrepos/(code|vscode)' /etc/yum.repos.d/; then
    debug "Microsoft VS Code repository already configured"
    return 0
  fi
  # Called from an `if` (errexit is off there): check every command explicitly.
  as_root rpm --import https://packages.microsoft.com/keys/microsoft.asc || return 1
  as_root tee "$VSCODE_YUM_REPO" >/dev/null <<EOF || return 1
[code]
name=Visual Studio Code
baseurl=https://packages.microsoft.com/yumrepos/vscode
enabled=1
autorefresh=1
type=rpm-md
gpgcheck=1
gpgkey=https://packages.microsoft.com/keys/microsoft.asc
EOF
  pkg_invalidate_update
  ok "Microsoft VS Code repository added"
}

# The "code" package of Arch is Code - OSS: another marketplace and another
# settings directory. The Microsoft build is visual-studio-code-bin.
install_vscode_arch() {
  local pkg=visual-studio-code-bin
  pkg_supported || return 1
  if [[ -n "$(pkg_filter_available "$pkg")" ]]; then
    pkg_ensure "$pkg"
  else
    aur_install "$pkg"
  fi
}

install_vscode_package() {
  pkg_supported || return 1
  case "$PKG_FAMILY" in
    debian) add_microsoft_apt_repo && pkg_ensure code ;;
    fedora) add_microsoft_dnf_repo && pkg_ensure code ;;
    arch)   install_vscode_arch ;;
    *)      return 1 ;;
  esac
}

install_vscode() {
  if has_cmd code; then
    ok "VS Code already installed ($(code --version 2>/dev/null | head -n1))"
    return 0
  fi
  if ! vscode_wanted && [[ "${UMT_FORCE_VSCODE:-0}" != 1 ]]; then
    skip "VS Code was not used on the old machine"
    return 0
  fi
  if install_vscode_package; then
    ok "VS Code installed"
  elif has_cmd snap && as_root snap install code --classic; then
    ok "VS Code installed from snap"
  elif [[ "$PKG_FAMILY" == arch && "${UMT_USE_AUR:-0}" != 1 ]]; then
    warn "VS Code is only in the AUR: install visual-studio-code-bin yourself or run ./restore.sh --only vscode,vscode-extensions --aur"
  else
    warn "VS Code installation failed"
  fi
}

install_extensions_for() { # CLI LIST_FILE
  local cli=$1 list=$2 ext failed=() count=0
  if [[ -z "$(read_list "$list")" ]]; then
    return 0
  fi
  if ! has_cmd "$cli"; then
    warn "$cli is not installed, skipping extensions from $(basename "$list")"
    return 0
  fi
  local -A have=()
  while IFS= read -r ext; do
    have["${ext,,}"]=1
  done < <("$cli" --list-extensions 2>/dev/null || true)

  while IFS= read -r ext; do
    if [[ -n "${have[${ext,,}]:-}" ]]; then
      continue
    fi
    info "$cli --install-extension $ext"
    if "$cli" --install-extension "$ext" --force >/dev/null 2>&1; then
      count=$((count + 1))
    else
      failed+=("$ext")
    fi
  done < <(read_list "$list")
  ok "$cli: $count extensions installed, ${#have[@]} were already present"
  if ((${#failed[@]})); then
    warn "$cli: extensions failed (may be unavailable on the marketplace): ${failed[*]}"
  fi
}

install_extensions() {
  local i cli list any=0
  for i in "${!VSCODE_CLIS[@]}"; do
    cli="${VSCODE_CLIS[$i]}"
    if [[ "$cli" == code ]]; then
      list="$UMT_CONFIG_DIR/vscode-extensions.txt"
    else
      list="$UMT_CONFIG_DIR/$cli-extensions.txt"
    fi
    if [[ -f "$list" ]]; then
      any=1
      install_extensions_for "$cli" "$list"
    fi
  done
  if ((any == 0)); then
    skip "no extension lists in config/"
  fi
}

main() {
  if (($# == 0)); then
    echo "Usage: $(basename "$0") install|extensions ..." >&2
    exit 2
  fi
  local cmd
  for cmd in "$@"; do
    case "$cmd" in
      install)    install_vscode ;;
      extensions) install_extensions ;;
      *) die "unknown command: $cmd" ;;
    esac
  done
  umt_exit
}

main "$@"
