#!/usr/bin/env bash
# =============================================================================
# Ubuntu Migration Toolkit - install-vscode.sh
#
#   install      install VS Code from the official Microsoft APT repository
#                (fallback: snap --classic). Skipped if `code` already exists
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

vscode_wanted() {
  [[ "$(meta_get HAS_VSCODE)" == yes ]] ||
    [[ -n "$(read_list "$UMT_CONFIG_DIR/vscode-extensions.txt")" ]] ||
    [[ -d "$UMT_HOME_DIR/.config/Code/User" ]]
}

add_microsoft_repo() {
  if grep -rqsE 'packages\.microsoft\.com/repos/(code|vscode)' /etc/apt/sources.list /etc/apt/sources.list.d/; then
    debug "Microsoft VS Code repository already configured"
    return 0
  fi
  # Called from an `if` (errexit is off there): check every command explicitly.
  apt_ensure wget gpg ca-certificates || return 1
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
  apt_invalidate_update
  ok "Microsoft VS Code repository added"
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
  if add_microsoft_repo && apt_ensure code; then
    ok "VS Code installed from packages.microsoft.com"
  elif has_cmd snap && as_root snap install code --classic; then
    ok "VS Code installed from snap"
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
