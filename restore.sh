#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - restore.sh
#
# Run on the NEW machine (Debian, Fedora or Arch based) as your normal user (not root):
#     chmod +x restore.sh && ./restore.sh
#
# Reinstalls software from the manifests in config/ and restores configuration
# from home/. Every step is independent: a failing optional step is reported
# and the run continues. Safe to re-run (idempotent).
# =============================================================================
set -Eeuo pipefail

UMT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
export UMT_ROOT

# id|description - executed in this order
STEPS=(
  "prereqs|Install base tools (curl, git, rsync, gnupg, ...)"
  "ppa|Re-add Launchpad PPAs (Ubuntu only)"
  "packages|Install system packages (apt/dnf/pacman)"
  "snap|Install Snap packages (or their replacements)"
  "flatpak|Install Flatpak applications"
  "locale|Set language and keyboard layout of the old machine"
  "gnome-extensions|Install GNOME extensions, themes and fonts of the old machine"
  "zsh|Install Zsh"
  "ohmyzsh|Install Oh My Zsh (fresh)"
  "shell-config|Restore .zshrc/.p10k.zsh/dotfiles, custom plugins & themes"
  "git|Install Git"
  "git-config|Restore Git configuration"
  "ssh|Restore SSH config / known_hosts / public keys"
  "gpg|Import public GPG keys"
  "miniforge|Install Miniforge (fresh)"
  "conda-envs|Create Conda environments from YAML"
  "pip|Install pip packages"
  "vscode|Install VS Code"
  "vscode-extensions|Install VS Code extensions"
  "vscode-config|Restore VS Code configuration"
  "xdg-config|Restore whitelisted ~/.config entries"
  "fonts|Restore user fonts"
  "local-bin|Restore ~/.local/bin"
  "systemd|Restore user systemd units"
  "gnome-settings|Restore GNOME settings, extensions, terminal profile, templates"
  "secrets|Restore encrypted secrets (--with-secrets)"
  "ssh-permissions|Fix ~/.ssh permissions"
  "font-cache|Refresh font cache"
)

# Steps that need sudo (password is requested once up-front).
ROOT_STEPS="prereqs,ppa,packages,snap,flatpak,locale,gnome-extensions,zsh,shell-config,git,vscode"

usage() {
  cat <<EOF
Usage: ./restore.sh [options]

Options:
  -y, --yes                 Do not ask for confirmation
      --only LIST           Run only these steps (comma separated ids)
      --skip LIST           Skip these steps (comma separated ids)
      --list-steps          Show step ids and exit
      --bundle DIR          Bundle directory (default: this project dir)
      --with-secrets [FILE] Decrypt & restore secrets/*.tar.gz.gpg (asks for passphrase)
      --pip-target T        auto|conda|venv|user|skip (default: auto)
      --update-conda-envs   Update Conda envs that already exist
      --no-chsh             Do not change the login shell to zsh
      --force-chsh          Change login shell to zsh even if it was not zsh before
      --aur                 Arch: also install AUR packages (needs paru or yay;
                            AUR build scripts are not reviewed by Arch)
      --no-ppa              Do not re-add PPAs
      --force               Continue on unsupported distributions
  -v, --verbose             Verbose output
  -h, --help                Show this help
EOF
}

list_steps() {
  local s
  for s in "${STEPS[@]}"; do
    printf '  %-18s %s\n' "${s%%|*}" "${s#*|}"
  done
}

ASSUME_YES=0
WITH_SECRETS=0
SECRETS_FILE=""
FORCE=0
ONLY=""
SKIP=""
BUNDLE_DIR="$UMT_ROOT"

while (($#)); do
  case "$1" in
    -y|--yes)            ASSUME_YES=1 ;;
    --only)              ONLY="${2:?--only requires a list}"; shift ;;
    --skip)              SKIP="${SKIP:+$SKIP,}${2:?--skip requires a list}"; shift ;;
    --list-steps)        list_steps; exit 0 ;;
    --bundle)            BUNDLE_DIR="${2:?--bundle requires a directory}"; shift ;;
    --with-secrets)
      WITH_SECRETS=1
      if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then SECRETS_FILE="$2"; shift; fi ;;
    --pip-target)        export UMT_PIP_TARGET="${2:?--pip-target requires a value}"; shift ;;
    --update-conda-envs) export UMT_CONDA_UPDATE_EXISTING=1 ;;
    --no-chsh)           export UMT_NO_CHSH=1 ;;
    --force-chsh)        export UMT_FORCE_CHSH=1 ;;
    --aur)               export UMT_USE_AUR=1 ;;
    --no-ppa)            SKIP="${SKIP:+$SKIP,}ppa" ;;
    --force)             FORCE=1 ;;
    -v|--verbose)        export UMT_VERBOSE=1 ;;
    -h|--help)           usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

UMT_DATA_DIR="$(cd "$BUNDLE_DIR" && pwd -P)"
export UMT_DATA_DIR UMT_STEP=restore
if [[ -t 1 ]]; then export UMT_FORCE_COLOR=1; fi

# shellcheck source=scripts/lib/common.sh
source "$UMT_ROOT/scripts/lib/common.sh"
umt_enable_err_trap
require_not_root

SCRIPTS="$UMT_ROOT/scripts"
mkdir -p "$UMT_LOG_DIR"
LOG_FILE="$UMT_LOG_DIR/restore-$UMT_RUN_ID.log"
UMT_REPORT_FILE="$UMT_LOG_DIR/restore-$UMT_RUN_ID.report"
export UMT_REPORT_FILE
: >"$UMT_REPORT_FILE"

declare -a RESULT_IDS=() RESULT_STATUS=() RESULT_TIME=()
SUDO_KEEPALIVE_PID=""

cleanup() {
  if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  fi
  rm -rf -- "$UMT_STATE_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'echo; error "interrupted"; exit 130' INT TERM

# -----------------------------------------------------------------------------
in_list() { # ITEM COMMA_LIST
  [[ ",$2," == *",$1,"* ]]
}

step_enabled() {
  local id=$1
  if [[ "$id" == secrets && "$WITH_SECRETS" != 1 ]]; then
    return 1
  fi
  if [[ -n "$ONLY" ]] && ! in_list "$id" "$ONLY"; then
    return 1
  fi
  if [[ -n "$SKIP" ]] && in_list "$id" "$SKIP"; then
    return 1
  fi
  return 0
}

validate_step_ids() {
  local list id s known
  # "apt" is the old name of the "packages" step.
  ONLY="$(sed -E 's/(^|,)apt(,|$)/\1packages\2/g' <<<"$ONLY")"
  SKIP="$(sed -E 's/(^|,)apt(,|$)/\1packages\2/g' <<<"$SKIP")"
  for list in "$ONLY" "$SKIP"; do
    [[ -n "$list" ]] || continue
    IFS=',' read -ra ids <<<"$list"
    for id in "${ids[@]}"; do
      known=0
      for s in "${STEPS[@]}"; do
        [[ "${s%%|*}" == "$id" ]] && known=1
      done
      ((known)) || die "unknown step id '$id' (see --list-steps)"
    done
  done
}

# Step implementations: each runs sub-scripts in child processes.
step_prereqs()           { "$SCRIPTS/install-packages.sh" prereqs; }
step_ppa()               { "$SCRIPTS/install-packages.sh" ppa; }
step_packages()          { "$SCRIPTS/install-packages.sh" packages; }
step_snap()              { "$SCRIPTS/install-packages.sh" snap; }
step_flatpak()           { "$SCRIPTS/install-packages.sh" flatpak; }
step_locale()            { "$SCRIPTS/setup-gnome.sh" locale; }
step_gnome_extensions()  { "$SCRIPTS/setup-gnome.sh" packages; }
step_zsh()               { "$SCRIPTS/install-zsh.sh" zsh; }
step_ohmyzsh()           { "$SCRIPTS/install-zsh.sh" ohmyzsh; }
step_shell_config()      { run_all "$SCRIPTS/restore-config.sh shell omz-custom" "$SCRIPTS/install-zsh.sh plugins chsh"; }
step_git()               { "$SCRIPTS/install-packages.sh" ensure git; }
step_git_config()        { "$SCRIPTS/restore-config.sh" git; }
step_ssh()               { "$SCRIPTS/restore-config.sh" ssh; }
step_gpg()               { "$SCRIPTS/restore-config.sh" gpg-public; }
step_miniforge()         { "$SCRIPTS/install-miniforge.sh" install; }
step_conda_envs()        { "$SCRIPTS/install-miniforge.sh" envs; }
step_pip()               { "$SCRIPTS/install-miniforge.sh" pip; }
step_vscode()            { "$SCRIPTS/install-vscode.sh" install; }
step_vscode_extensions() { "$SCRIPTS/install-vscode.sh" extensions; }
step_vscode_config()     { "$SCRIPTS/restore-config.sh" vscode; }
step_xdg_config()        { "$SCRIPTS/restore-config.sh" xdg-config; }
step_fonts()             { "$SCRIPTS/restore-config.sh" fonts; }
step_local_bin()         { "$SCRIPTS/restore-config.sh" bin; }
step_systemd()           { "$SCRIPTS/restore-config.sh" systemd; }
step_gnome_settings()    { "$SCRIPTS/setup-gnome.sh" settings; }
step_secrets()           { "$SCRIPTS/secrets.sh" unpack ${SECRETS_FILE:+"$SECRETS_FILE"}; }
step_ssh_permissions()   { "$SCRIPTS/restore-config.sh" ssh-perms; }
step_font_cache()        { "$SCRIPTS/restore-config.sh" fontcache; }

# Run several commands; worst exit code wins (fail > warn > ok > skipped).
run_all() {
  local cmd rc worst=$UMT_RC_SKIPPED
  for cmd in "$@"; do
    # shellcheck disable=SC2086 # intentional word splitting of "script args"
    set +e; $cmd; rc=$?; set -e
    case "$rc" in
      0) [[ "$worst" == "$UMT_RC_SKIPPED" ]] && worst=0 ;;
      "$UMT_RC_SKIPPED") ;;
      "$UMT_RC_WARN") [[ "$worst" == 0 || "$worst" == "$UMT_RC_SKIPPED" ]] && worst=$UMT_RC_WARN ;;
      *) worst=$rc ;;
    esac
  done
  return "$worst"
}

run_step() { # ID DESCRIPTION
  local id=$1 desc=$2 fn rc start
  fn="step_${id//-/_}"
  section "[$id] $desc"
  start=$SECONDS
  trap - ERR
  set +e
  (
    export UMT_STEP="$id"
    set -e
    "$fn"
  )
  rc=$?
  set -e
  umt_enable_err_trap
  local status
  case "$rc" in
    0) status="OK" ;;
    "$UMT_RC_SKIPPED") status="SKIPPED" ;;
    "$UMT_RC_WARN") status="WARN" ;;
    130) status="INTERRUPTED" ;;
    *) status="FAILED($rc)" ;;
  esac
  RESULT_IDS+=("$id"); RESULT_STATUS+=("$status"); RESULT_TIME+=("$((SECONDS - start))s")
  if [[ "$status" == FAILED* ]]; then
    error "step '$id' failed (exit $rc) - continuing with the next step"
  fi
  if ((rc == 130)); then
    exit 130
  fi
}

# -----------------------------------------------------------------------------
preflight() {
  section "Preflight checks"
  [[ -f "$UMT_CONFIG_DIR/meta.env" ]] ||
    die "No bundle found in $UMT_DATA_DIR (config/meta.env missing). Run ./collect.sh on the old machine first."

  local id ver name old_id old_ver old_family old_arch arch
  id="$(os_release_get ID)"
  ver="$(os_release_get VERSION_ID)"
  name="$(os_release_get PRETTY_NAME)"
  if [[ -n "$PKG_FAMILY" ]]; then
    ok "OS: ${name:-$id} ($PKG_FAMILY family, $PKG_MANAGER)"
  elif ((FORCE)); then
    warn "OS: ${name:-unknown} is not supported - continuing because of --force (system packages will not be installed)"
  else
    die "Unsupported distribution: ${name:-unknown} (need a Debian, Fedora or Arch based system). Use --force to restore the rest anyway."
  fi
  if is_immutable_os; then
    warn "image-based system: system packages will not be installed, the other steps still run"
  fi

  old_id="$(meta_get OS_ID)"
  old_ver="$(meta_get OS_VERSION_ID)"
  old_family="$(bundle_pkg_family)"
  if [[ "$old_family" != "$PKG_FAMILY" ]]; then
    warn "different distribution family ($old_family -> ${PKG_FAMILY:-unknown}): package names are translated with PKG_MAP (migration.conf), not every package has an equivalent"
  elif [[ "$old_id" != "$id" ]]; then
    info "distribution changes ($old_id -> $id): missing packages will be reported as unavailable"
  elif [[ -z "$old_ver" || -z "$ver" || "$old_ver" == "$ver" ]]; then
    ok "same distribution as the source: $id${ver:+ $ver}"
  elif [[ "$(printf '%s\n%s\n' "$old_ver" "$ver" | sort -V | head -n1)" == "$ver" ]]; then
    warn "new $id $ver is OLDER than the source $old_ver - some packages may be unavailable"
  else
    info "$id upgrade $old_ver -> $ver: renamed packages will be reported as unavailable"
  fi

  old_arch="$(normalize_arch "$(meta_get ARCH)")"
  arch="$(normalize_arch "$(dpkg --print-architecture 2>/dev/null || uname -m)")"
  if [[ -n "$old_arch" && "$old_arch" != "$arch" ]]; then
    warn "architecture differs: source $old_arch, this machine $arch - some packages/extensions may not exist"
  else
    ok "architecture: $arch"
  fi

  ok "user: $USER (uid $(id -u)), home: $HOME"
  local old_home
  old_home="$(meta_get OLD_HOME)"
  if [[ -n "$old_home" && "$old_home" != "$HOME" ]]; then
    info "home path differs ($old_home -> $HOME): paths in config files will be rewritten"
  fi

  if ! has_cmd sudo; then
    die "sudo is required"
  fi
  if curl -fsS --max-time 10 -o /dev/null https://github.com 2>/dev/null ||
     wget -q --timeout=10 -O /dev/null https://github.com 2>/dev/null ||
     timeout 10 bash -c 'exec 3<>/dev/tcp/github.com/443' 2>/dev/null; then
    ok "internet connection"
  else
    warn "no internet connection detected - package installation will fail"
  fi

  local free_gb
  free_gb="$(df -Pk "$HOME" | awk 'NR==2 {printf "%d", $4/1024/1024}')"
  if ((free_gb < 10)); then
    warn "only ${free_gb} GB free in $HOME"
  else
    ok "free space in \$HOME: ${free_gb} GB"
  fi
  info "bundle collected on $(meta_get OLD_HOST) at $(meta_get COLLECTED_AT)"
}

start_sudo_keepalive() {
  info "sudo password is needed for package installation"
  sudo -v || die "sudo authentication failed"
  (
    trap - ERR
    while kill -0 "$$" 2>/dev/null; do
      sudo -n true 2>/dev/null || true
      sleep 50
    done
  ) &
  SUDO_KEEPALIVE_PID=$!
}

confirm() {
  ((ASSUME_YES)) && return 0
  echo
  echo "The following steps will run:"
  local s
  for s in "${STEPS[@]}"; do
    if step_enabled "${s%%|*}"; then
      printf '  - %-18s %s\n' "${s%%|*}" "${s#*|}"
    fi
  done
  echo
  if [[ "$PKG_MANAGER" == pacman ]]; then
    echo "Arch does not support partial upgrades: if packages have to be installed,"
    echo "the whole system is upgraded first (pacman -Syu)."
    echo
  fi
  echo "Existing files are never deleted; replaced files are backed up to:"
  echo "  $UMT_BACKUP_DIR"
  echo
  local answer
  read -r -p "Continue? [y/N] " answer || answer=""
  [[ "$answer" =~ ^[YyДд] ]] || { echo "Aborted."; exit 0; }
}

gpu_driver_hint() {
  if is_ubuntu_based; then
    echo "sudo ubuntu-drivers install"
    return 0
  fi
  case "$PKG_FAMILY" in
    debian) echo "see https://wiki.debian.org/NvidiaGraphicsDrivers" ;;
    fedora) echo "see https://rpmfusion.org/Howto/NVIDIA" ;;
    arch)   echo "see https://wiki.archlinux.org/title/NVIDIA" ;;
    *)      echo "see the documentation of your distribution" ;;
  esac
}

print_report() {
  section "Migration report"
  local i st color
  for i in "${!RESULT_IDS[@]}"; do
    st="${RESULT_STATUS[$i]}"
    case "$st" in
      OK) color="$C_GREEN" ;;
      SKIPPED) color="$C_DIM" ;;
      WARN) color="$C_YELLOW" ;;
      *) color="$C_RED" ;;
    esac
    printf '  %-18s %s%-12s%s %6s\n' "${RESULT_IDS[$i]}" "$color" "$st" "$C_RESET" "${RESULT_TIME[$i]}"
  done

  if grep -qE '^(WARN|ERROR)\|' "$UMT_REPORT_FILE" 2>/dev/null; then
    echo
    echo "${C_BOLD}Warnings / errors:${C_RESET}"
    grep -E '^(WARN|ERROR)\|' "$UMT_REPORT_FILE" | awk -F'|' '{ m = $3; for (i = 4; i <= NF; i++) m = m "|" $i; printf "  [%s] %-17s %s\n", $1, $2, m }'
  fi

  echo
  echo "${C_BOLD}Next steps:${C_RESET}"
  echo "  1. Log out and log in again (login shell, fonts, PATH, flatpak menu entries)."
  if [[ -f "$UMT_DATA_DIR/MANUAL-TRANSFER-REQUIRED.txt" ]]; then
    echo "  2. Transfer items listed in MANUAL-TRANSFER-REQUIRED.txt (SSH private keys, GPG keys, tokens)."
  fi
  echo "  3. GPU drivers for THIS hardware (then reboot):  $(gpu_driver_hint)"
  echo "  4. Re-login to services:  gh auth login, docker login, VS Code Settings Sync, ..."
  echo "  5. Copy personal data (Documents, Projects, datasets) separately - see PROJECT_GUIDE.md."
  echo
  echo "  Log:     $LOG_FILE"
  echo "  Backups: $UMT_BACKUP_DIR $( [[ -d "$UMT_BACKUP_DIR" ]] || echo '(nothing was replaced)')"
  local detail
  for detail in "$UMT_LOG_DIR"/*-"$UMT_RUN_ID".txt; do
    if [[ -f "$detail" ]]; then
      echo "  Detail:  $detail"
    fi
  done
}

main() {
  validate_step_ids
  exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE")) 2>&1
  section "Linux Migration Toolkit - restore ($USER@$(uname -n))"
  chmod +x "$SCRIPTS"/*.sh 2>/dev/null || true
  preflight
  confirm

  local s id
  for s in "${STEPS[@]}"; do
    id="${s%%|*}"
    if step_enabled "$id" && in_list "$id" "$ROOT_STEPS"; then
      start_sudo_keepalive
      break
    fi
  done

  for s in "${STEPS[@]}"; do
    id="${s%%|*}"
    if step_enabled "$id"; then
      run_step "$id" "${s#*|}"
    fi
  done

  print_report
  local st
  for st in "${RESULT_STATUS[@]}"; do
    if [[ "$st" == FAILED* ]]; then
      exit 1
    fi
  done
}

main "$@"
