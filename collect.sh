#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - collect.sh
#
# Run on the OLD machine (Debian, Fedora or Arch based) as your normal user. Collects ONLY:
#   * manifests of installed software (apt/dnf/pacman, snap, flatpak, pip,
#     conda, VS Code)
#   * user configuration (whitelisted dotfiles and ~/.config entries)
# It never copies applications, binaries, system directories, caches,
# Conda/Python installations or private keys (unless --with-secrets, which
# produces a GPG-encrypted archive).
# =============================================================================
set -Eeuo pipefail

UMT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
export UMT_ROOT

usage() {
  cat <<EOF
Usage: ./collect.sh [options]

Options:
  -o, --output DIR    Write the bundle into DIR (default: this project dir)
      --with-secrets  Also create an encrypted secrets archive (GPG) with SSH
                      private keys, GPG secret keys and tokens (see migration.conf)
      --no-archive    Do not create the .tar.gz bundle next to the project
      --skip-conda    Do not export Conda environments
      --skip-pip      Do not collect pip packages
  -v, --verbose       Verbose output
  -h, --help          Show this help
EOF
}

WITH_SECRETS=0
MAKE_ARCHIVE=1
SKIP_CONDA=0
SKIP_PIP=0
OUTPUT_DIR="$UMT_ROOT"

while (($#)); do
  case "$1" in
    -o|--output)    OUTPUT_DIR="${2:?--output requires a directory}"; shift ;;
    --with-secrets) WITH_SECRETS=1 ;;
    --no-archive)   MAKE_ARCHIVE=0 ;;
    --skip-conda)   SKIP_CONDA=1 ;;
    --skip-pip)     SKIP_PIP=1 ;;
    -v|--verbose)   export UMT_VERBOSE=1 ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

mkdir -p -- "$OUTPUT_DIR"
UMT_DATA_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"
export UMT_DATA_DIR UMT_STEP=collect

if [[ -t 1 ]]; then export UMT_FORCE_COLOR=1; fi

# shellcheck source=scripts/lib/common.sh
source "$UMT_ROOT/scripts/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root

case "$UMT_DATA_DIR" in
  /|"$HOME"|/home|/root|/usr|/etc) die "Refusing to use '$UMT_DATA_DIR' as output directory" ;;
esac

mkdir -p "$UMT_LOG_DIR"
LOG_FILE="$UMT_LOG_DIR/collect-$UMT_RUN_ID.log"
UMT_REPORT_FILE="$UMT_LOG_DIR/collect-$UMT_RUN_ID.report"
export UMT_REPORT_FILE
: >"$UMT_REPORT_FILE"
exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE")) 2>&1

MANUAL_FILE="$UMT_DATA_DIR/MANUAL-TRANSFER-REQUIRED.txt"
declare -a STEP_RESULTS=()

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
rsync_excludes() {
  local p
  for p in "${COMMON_EXCLUDES[@]}" "${SECRET_EXCLUDES[@]}"; do
    printf -- '--exclude=%s\n' "$p"
  done
}

# Copy ~/REL into home/REL (whitelisted). Missing paths are skipped silently.
collect_path() { # REL [extra rsync args...]
  local rel=$1
  shift
  local src="$HOME/$rel" dest="$UMT_HOME_DIR/$rel"
  local -a excludes
  if [[ ! -e "$src" ]]; then
    debug "not present: ~/$rel"
    return 0
  fi
  if [[ -d "$src" ]]; then
    mapfile -t excludes < <(rsync_excludes)
    mkdir -p -- "$dest"
    rsync -a --delete --copy-unsafe-links "${excludes[@]}" "$@" -- "$src"/ "$dest"/
  else
    mkdir -p -- "$(dirname -- "$dest")"
    # -L: dotfiles managed by stow/symlinks are copied as real files.
    cp -L --preserve=mode,timestamps -- "$src" "$dest"
  fi
  ok "~/$rel"
}

append_manual() { printf '%s\n' "$@" >>"$MANUAL_FILE"; }

write_header() { # FILE TITLE
  {
    printf '# %s\n' "$2"
    printf '# collected: %s from host %s (user %s)\n' "$(date -Is)" "$(uname -n)" "$USER"
  } >"$1"
}

run_step() { # NAME FUNCTION
  local name=$1 fn=$2 rc
  section "$name"
  trap - ERR
  set +e
  (
    umt_enable_err_trap
    set -e
    UMT_STEP="$fn"
    "$fn"
  )
  rc=$?
  set -e
  umt_enable_err_trap
  if ((rc == 0)); then
    STEP_RESULTS+=("OK   | $name")
  else
    STEP_RESULTS+=("FAIL | $name (exit $rc)")
    error "step '$name' failed (exit $rc) - continuing"
  fi
}

# -----------------------------------------------------------------------------
# Collectors
# -----------------------------------------------------------------------------
prepare_output() {
  info "Bundle directory: $UMT_DATA_DIR"
  # Remove results of a previous run so the bundle reflects the current state
  # (.gitkeep placeholders stay, so the git working tree remains clean).
  rm -rf -- "$MANUAL_FILE" "$UMT_DATA_DIR/MANIFEST.txt"
  mkdir -p -- "$UMT_CONFIG_DIR" "$UMT_HOME_DIR"
  find "$UMT_CONFIG_DIR" "$UMT_HOME_DIR" -mindepth 1 -maxdepth 1 ! -name .gitkeep -exec rm -rf -- {} +
  mkdir -p -- "$UMT_CONFIG_DIR/conda" "$UMT_SECRETS_DIR"
  {
    echo "MANUAL TRANSFER REQUIRED"
    echo "========================"
    echo "Generated: $(date -Is) on $(uname -n)"
    echo
    echo "These items were intentionally NOT copied into the migration bundle."
    echo "Transfer them manually over a secure channel (USB stick you control,"
    echo "scp between your machines), or use: ./collect.sh --with-secrets"
    echo
  } >"$MANUAL_FILE"
}

localectl_value() { # FIELD
  has_cmd localectl || return 0
  localectl status 2>/dev/null | sed -n "s/^ *$1: *//p" | head -n1 | sed 's/ *(unset)$//'
}

collect_system_info() {
  local f="$UMT_CONFIG_DIR/system-info.txt" meta="$UMT_CONFIG_DIR/meta.env"
  local os_id="" os_ver="" os_name="" arch login_shell conda_base=""
  os_id="$(os_release_get ID)"
  os_ver="$(os_release_get VERSION_ID)"
  os_name="$(os_release_get PRETTY_NAME)"
  arch="$(normalize_arch "$(dpkg --print-architecture 2>/dev/null || uname -m)")"
  login_shell="$(getent passwd "$USER" | cut -d: -f7)"
  local conda_bin
  if conda_bin="$(find_conda)"; then
    conda_base="$("$conda_bin" info --base 2>/dev/null || true)"
  fi

  {
    echo "COLLECTED_AT=$(date -Is)"
    echo "OLD_HOST=$(uname -n)"
    echo "OLD_USER=$USER"
    echo "OLD_UID=$(id -u)"
    echo "OLD_HOME=$HOME"
    echo "OS_ID=$os_id"
    echo "OS_VERSION_ID=$os_ver"
    echo "PKG_FAMILY=$PKG_FAMILY"
    echo "ARCH=$arch"
    echo "LOGIN_SHELL=$login_shell"
    # Language and keyboard layout (localectl: system and login screen).
    echo "USER_LANG=${LANG:-}"
    echo "SYS_LANG=$(localectl_value 'System Locale' | sed -n 's/^LANG=//p')"
    echo "X11_LAYOUT=$(localectl_value 'X11 Layout')"
    echo "X11_MODEL=$(localectl_value 'X11 Model')"
    echo "X11_VARIANT=$(localectl_value 'X11 Variant')"
    echo "X11_OPTIONS=$(localectl_value 'X11 Options')"
    echo "CONDA_BASE=$conda_base"
    echo "HAS_VSCODE=$(has_cmd code && echo yes || echo no)"
  } >"$meta"

  {
    echo "# System information of the OLD machine (informational only)"
    echo "Collected:   $(date -Is)"
    echo "Host:        $(uname -n)"
    echo "User:        $USER (uid $(id -u))"
    echo "Home:        $HOME"
    echo "OS:          $os_name"
    echo "Kernel:      $(uname -r)"
    echo "Arch:        $arch ($(uname -m))"
    echo "Login shell: $login_shell"
    echo "Desktop:     ${XDG_CURRENT_DESKTOP:-unknown} (${XDG_SESSION_TYPE:-unknown})"
    echo "CPU:         $(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -n1)"
    echo "Memory:      $(free -h 2>/dev/null | awk '/^Mem:/{print $2}')"
    echo
    echo "## GPU"
    (lspci 2>/dev/null | grep -Ei 'vga|3d|display') || echo "n/a"
    if has_cmd nvidia-smi; then
      nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null || true
    fi
    echo
    echo "## Tool versions"
    local t
    for t in git zsh python3 pip3 conda code codium docker node npm gcc nvcc snap flatpak; do
      if has_cmd "$t"; then
        printf '%-8s %s\n' "$t" "$("$t" --version 2>/dev/null | head -n1 || true)"
      fi
    done
    [[ -n "$conda_base" ]] && echo "conda base: $conda_base"
    echo
    echo "## Disks (informational)"
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS 2>/dev/null || lsblk 2>/dev/null || true
  } >"$f" 2>&1
  ok "config/system-info.txt, config/meta.env"
}

collect_packages() {
  case "$PKG_MANAGER" in
    apt)    collect_apt ;;
    dnf)    collect_dnf ;;
    pacman) collect_pacman ;;
    *)      warn "unsupported distribution: system packages were not collected" ;;
  esac
}

# Split config/<manager>-packages-all.txt into the manifest and the list of
# excluded (hardware-specific) packages.
write_package_manifest() { # MANAGER EXCLUDE_REGEX TITLE
  local base="$UMT_CONFIG_DIR/$1-packages" regex=$2
  write_header "$base.txt" "$3"
  echo "# hardware-specific packages (kernels, drivers, bootloader) removed; see $1-packages-excluded.txt" >>"$base.txt"
  grep -Ev "$regex" "$base-all.txt" >>"$base.txt" || true
  grep -E "$regex" "$base-all.txt" >"$base-excluded.txt" || true
  ok "config/$1-packages.txt: $(read_list "$base.txt" | wc -l) packages ($(wc -l <"$base-excluded.txt") excluded)"
}

collect_dnf() {
  local all="$UMT_CONFIG_DIR/dnf-packages-all.txt" src="$UMT_CONFIG_DIR/dnf-sources.txt"
  # dnf4 ends every record with a newline itself, dnf5 does not: drop blanks.
  dnf -q repoquery --userinstalled --qf '%{name}\n' | sed '/^[[:space:]]*$/d' | sort -u >"$all"
  write_package_manifest dnf "$DNF_EXCLUDE_REGEX" "DNF packages installed by the user (dnf repoquery --userinstalled)"
  write_header "$src" "Enabled DNF repositories (third-party, RPM Fusion and COPR repos must be re-added manually)"
  dnf -q repolist --enabled 2>/dev/null | sed 1d >>"$src" || true
  ok "config/dnf-sources.txt"
}

collect_pacman() {
  local all="$UMT_CONFIG_DIR/pacman-packages-all.txt" aur="$UMT_CONFIG_DIR/aur-packages.txt"
  local src="$UMT_CONFIG_DIR/pacman-sources.txt"
  # pacman -Q exits with 1 when nothing matches.
  { pacman -Qqen || true; } | sort -u >"$all"
  write_package_manifest pacman "$PACMAN_EXCLUDE_REGEX" "Explicitly installed packages from the repositories (pacman -Qqen)"
  write_header "$aur" "Explicitly installed foreign packages, usually from the AUR (pacman -Qqem)"
  { pacman -Qqem || true; } | { grep -Ev "$PACMAN_EXCLUDE_REGEX" || true; } | sort -u >>"$aur"
  ok "config/aur-packages.txt: $(read_list "$aur" | wc -l) packages"
  write_header "$src" "Enabled pacman repositories (third-party repos must be re-added manually)"
  pacman-conf --repo-list >>"$src" || true
  ok "config/pacman-sources.txt"
}

collect_apt() {
  apt-mark showmanual | sort -u >"$UMT_CONFIG_DIR/apt-packages-all.txt"
  write_package_manifest apt "$APT_EXCLUDE_REGEX" "APT packages marked as manually installed (apt-mark showmanual)"

  # Third-party repositories: informational + PPAs are re-added on restore.
  local src="$UMT_CONFIG_DIR/apt-sources.txt"
  write_header "$src" "Enabled APT sources (third-party repos must be re-added; PPAs are re-added automatically)"
  {
    grep -hE '^[[:space:]]*deb ' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null || true
    grep -hE '^[[:space:]]*URIs:' /etc/apt/sources.list.d/*.sources 2>/dev/null | sed 's/^[[:space:]]*URIs:[[:space:]]*/uri /' || true
  } | sort -u >>"$src"
  ok "config/apt-sources.txt"
}

collect_snap() {
  if ! has_cmd snap; then
    skip "snap not installed"
    return 0
  fi
  local out="$UMT_CONFIG_DIR/snap-packages.txt"
  write_header "$out" "Snap packages: <name> <channel> [classic]"
  snap list --color=never --unicode=never 2>/dev/null | awk -v ex="$SNAP_EXCLUDE_REGEX" '
    NR == 1 { next }
    {
      name = $1; tracking = $4; notes = $NF
      if (name ~ ex) next
      if (notes ~ /(^|,)(base|core|snapd|gadget|kernel)(,|$)/) next
      # Long channels are truncated by `snap list` ("1/stable/..."): keep track/risk.
      sub(/\/(\xe2\x80\xa6|\.\.\.)$/, "", tracking)
      if (tracking == "-" || tracking == "") tracking = "latest/stable"
      printf "%s %s%s\n", name, tracking, (notes ~ /classic/ ? " classic" : "")
    }' >>"$out"
  ok "config/snap-packages.txt: $(read_list "$out" | wc -l) snaps"
}

collect_flatpak() {
  if ! has_cmd flatpak; then
    skip "flatpak not installed"
    return 0
  fi
  local out="$UMT_CONFIG_DIR/flatpak-packages.txt" rem="$UMT_CONFIG_DIR/flatpak-remotes.txt"
  write_header "$out" "Flatpak apps: <installation> <remote> <app-id> <branch> (tab separated)"
  flatpak list --app --columns=installation,origin,application,branch 2>/dev/null |
    awk -F'\t' 'NF >= 4 && $3 ~ /\./ { print $1 "\t" $2 "\t" $3 "\t" $4 }' >>"$out" || true
  write_header "$rem" "Flatpak remotes: <name> <url> <options> (tab separated)"
  flatpak remotes --columns=name,url,options 2>/dev/null | awk -F'\t' 'NF >= 2 && $1 != "Name"' >>"$rem" || true
  ok "config/flatpak-packages.txt: $(read_list "$out" | wc -l) apps"
}

collect_git() {
  local rel excludes_file
  for rel in "${GIT_DOTFILES[@]}"; do
    collect_path "$rel"
  done
  if has_cmd git; then
    # Global excludes file may live elsewhere (core.excludesfile).
    excludes_file="$(git config --global --get core.excludesfile 2>/dev/null || true)"
    excludes_file="${excludes_file/#\~/$HOME}"
    if [[ -n "$excludes_file" && -f "$excludes_file" && "$excludes_file" == "$HOME/"* ]]; then
      collect_path "${excludes_file#"$HOME"/}"
    fi
    {
      echo "# git config --global --list --show-origin (informational)"
      git config --global --list --show-origin 2>/dev/null |
        sed -E 's/((token|password|secret)[^=]*=).*/\1<redacted>/I' || true
    } >"$UMT_CONFIG_DIR/git-global-config.txt"
    ok "config/git-global-config.txt"
    if git config --global --get credential.helper 2>/dev/null | grep -q store; then
      append_manual "[git] credential.helper=store is used: ~/.git-credentials is NOT copied (use --with-secrets or re-login)."
    fi
  else
    warn "git is not installed, skipping git config dump"
  fi
}

collect_ssh() {
  local ssh="$HOME/.ssh" f first priv=()
  if [[ ! -d "$ssh" ]]; then
    skip "~/.ssh does not exist"
    return 0
  fi
  mkdir -p "$UMT_HOME_DIR/.ssh"
  chmod 700 "$UMT_HOME_DIR/.ssh"
  for f in config known_hosts known_hosts.old; do
    [[ -f "$ssh/$f" ]] && collect_path ".ssh/$f"
  done
  [[ -d "$ssh/config.d" ]] && collect_path ".ssh/config.d" --exclude='id_*' --exclude='*.key'
  for f in "$ssh"/*.pub; do
    [[ -f "$f" ]] && collect_path ".ssh/$(basename "$f")"
  done

  # Detect private keys (never copied in normal mode).
  while IFS= read -r -d '' f; do
    first="$(head -c 64 -- "$f" 2>/dev/null | tr -d '\0' || true)"
    if [[ "$first" == *"PRIVATE KEY"* || "$first" == "PuTTY-User-Key-File"* ]]; then
      priv+=("$f")
    fi
  done < <(find "$ssh" -maxdepth 2 -type f ! -name '*.pub' ! -name 'known_hosts*' ! -name 'config' -print0)

  {
    echo "[ssh] Private SSH keys (NOT copied):"
    if ((${#priv[@]})); then
      for f in "${priv[@]}"; do echo "  ~/${f#"$HOME"/}"; done
      echo "  -> copy them to the same path on the new machine, then: chmod 600 <key>"
      echo "     or generate new keys:  ssh-keygen -t ed25519 -C \"$USER@newpc\""
    else
      echo "  (none found)"
    fi
    if [[ -f "$ssh/authorized_keys" ]]; then
      echo "  ~/.ssh/authorized_keys is not copied (decide manually who may log in to the new PC)."
    fi
    echo
  } >>"$MANUAL_FILE"
  if ((${#priv[@]})); then
    warn "${#priv[@]} SSH private key(s) NOT copied - see MANUAL-TRANSFER-REQUIRED.txt"
  fi
}

collect_shell() {
  local rel
  for rel in "${SHELL_DOTFILES[@]}" "${OTHER_DOTFILES[@]}"; do
    collect_path "$rel"
  done
}

collect_ohmyzsh() {
  local omz="${ZSH:-$HOME/.oh-my-zsh}" custom kind d name url branch
  if [[ "$omz" != "$HOME/"* || ! -d "$omz" ]]; then
    omz="$HOME/.oh-my-zsh"
  fi
  custom="${ZSH_CUSTOM:-$omz/custom}"
  if [[ ! -d "$custom" ]]; then
    skip "Oh My Zsh custom directory not found"
    return 0
  fi
  local repos="$UMT_CONFIG_DIR/omz-custom-repos.txt"
  write_header "$repos" "Oh My Zsh custom plugins/themes installed via git: <plugins|themes> <name> <url> [branch]"
  local -a git_excludes=()
  for kind in plugins themes; do
    [[ -d "$custom/$kind" ]] || continue
    for d in "$custom/$kind"/*/; do
      d="${d%/}"
      [[ -d "$d/.git" || -f "$d/.git" ]] || continue
      name="$(basename "$d")"
      url="$(git -C "$d" remote get-url origin 2>/dev/null || true)"
      branch="$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
      if [[ -n "$url" ]]; then
        printf '%s %s %s %s\n' "$kind" "$name" "$url" "$branch" >>"$repos"
        git_excludes+=("--exclude=/$kind/$name/")
        ok "git repo recorded (will be re-cloned): $kind/$name"
      fi
    done
  done
  local rel=".oh-my-zsh/custom"
  if [[ "$custom" == "$HOME/"* ]]; then
    rel="${custom#"$HOME"/}"
  fi
  # Collect non-git customizations (aliases, own plugins/themes) only.
  local src="$custom" dest="$UMT_HOME_DIR/.oh-my-zsh/custom"
  local -a excludes
  mapfile -t excludes < <(rsync_excludes)
  mkdir -p "$dest"
  rsync -a --delete --copy-unsafe-links "${excludes[@]}" "${git_excludes[@]}" --exclude='.git/' -- "$src"/ "$dest"/
  ok "~/$rel (custom plugins/themes/aliases, framework itself is NOT copied)"
}

collect_xdg_config() {
  local rel
  for rel in "${CONFIG_WHITELIST[@]}"; do
    collect_path ".config/$rel"
  done
}

collect_vscode() {
  local i flavour cli out
  for i in "${!VSCODE_FLAVOURS[@]}"; do
    flavour="${VSCODE_FLAVOURS[$i]}"
    cli="${VSCODE_CLIS[$i]}"
    if [[ -d "$HOME/.config/$flavour/User" ]]; then
      local u=".config/$flavour/User"
      collect_path "$u/settings.json"
      collect_path "$u/keybindings.json"
      collect_path "$u/tasks.json"
      collect_path "$u/mcp.json"
      collect_path "$u/snippets"
      collect_path "$u/profiles" --exclude='globalStorage/' --exclude='workspaceStorage/'
      collect_path "$u/prompts"
    fi
    if has_cmd "$cli"; then
      if [[ "$cli" == code ]]; then
        out="$UMT_CONFIG_DIR/vscode-extensions.txt"
      else
        out="$UMT_CONFIG_DIR/$cli-extensions.txt"
      fi
      write_header "$out" "$flavour extensions ($cli --list-extensions)"
      if "$cli" --list-extensions 2>/dev/null | sort -f >>"$out"; then
        ok "config/$(basename "$out"): $(read_list "$out" | wc -l) extensions"
      else
        warn "$cli --list-extensions failed"
      fi
    elif [[ "$cli" == code ]]; then
      warn "VS Code is not installed, skipping extensions"
    fi
  done
}

collect_local() {
  local rel
  for rel in "${LOCAL_WHITELIST[@]}"; do
    if [[ "$rel" == ".local/bin" ]]; then
      collect_path "$rel" --max-size="$LOCAL_BIN_MAX_SIZE"
      if [[ -d "$HOME/$rel" ]]; then
        local big
        big="$(find "$HOME/$rel" -type f -size +"$LOCAL_BIN_MAX_SIZE" -printf '  ~/.local/bin/%P (%s bytes)\n' 2>/dev/null || true)"
        if [[ -n "$big" ]]; then
          append_manual "[~/.local/bin] Files larger than $LOCAL_BIN_MAX_SIZE were skipped (reinstall them):" "$big" ""
          warn "large files in ~/.local/bin skipped (see MANUAL-TRANSFER-REQUIRED.txt)"
        fi
      fi
    else
      collect_path "$rel"
    fi
  done
}

collect_systemd_user() {
  local dir="$HOME/.config/systemd/user"
  if [[ ! -d "$dir" ]]; then
    skip "no user systemd units (~/.config/systemd/user)"
    return 0
  fi
  # *.wants/ contain absolute symlinks: re-created on restore via systemctl enable.
  collect_path ".config/systemd/user" --exclude='*.wants/' --exclude='*.requires/' --exclude='*.upholds/'
  local out="$UMT_CONFIG_DIR/systemd-user-enabled.txt"
  write_header "$out" "User systemd units enabled on the old machine (from ~/.config/systemd/user)"
  local link unit
  while IFS= read -r -d '' link; do
    unit="$(basename "$link")"
    if [[ -e "$dir/$unit" ]]; then
      printf '%s\n' "$unit"
    fi
  done < <(find "$dir" -path '*.wants/*' -type l -print0 2>/dev/null) | sort -u >>"$out"
  ok "config/systemd-user-enabled.txt: $(read_list "$out" | wc -l) units"
}

# Only whitelisted keys (GNOME_SETTINGS): values of other keys can contain
# private data or depend on the hardware. The values in effect are saved, so
# the defaults of the distribution (e.g. Ubuntu's) move too.
collect_gnome() {
  if ! has_cmd dconf && ! has_cmd gsettings; then
    skip "dconf and gsettings not found, GNOME settings were not collected"
    return 0
  fi
  local out="$UMT_CONFIG_DIR/gnome-settings.txt" entry schema key value
  write_header "$out" "GNOME settings in effect on the old machine: <schema> <key> <value>"
  for entry in "${GNOME_SETTINGS[@]}"; do
    read -r schema key <<<"$entry"
    if ! value="$(gsettings get "$schema" "$key" 2>/dev/null)"; then
      value="$(dconf read "/$(tr . / <<<"$schema")/$key" 2>/dev/null || true)"
    fi
    if [[ -n "$value" ]]; then
      printf '%s %s %s\n' "$schema" "$key" "$value" >>"$out"
    fi
  done
  ok "config/gnome-settings.txt: $(read_list "$out" | wc -l) settings"
  collect_gnome_extensions
  collect_gnome_dconf_dirs
  collect_templates
}

# Items of a GVariant string array: ['a', 'b'] -> a, b (one per line).
gvariant_items() { grep -o "'[^']*'" <<<"$1" | tr -d "'" || true; }

# Enabled extensions: the user's list plus those of the session (Ubuntu turns
# its dock, desktop icons, ... on in /usr/share/gnome-shell/modes/ubuntu.json).
collect_gnome_extensions() {
  has_cmd gsettings || return 0
  local out="$UMT_CONFIG_DIR/gnome-extensions.txt" mode uuid
  local -A disabled=()
  write_header "$out" "GNOME Shell extensions enabled on the old machine (uuid)"
  while read -r uuid; do
    [[ -n "$uuid" ]] && disabled[$uuid]=1
  done < <(gvariant_items "$(gsettings get org.gnome.shell disabled-extensions 2>/dev/null)")
  mode="$(gsettings get org.gnome.desktop.session session-name 2>/dev/null | tr -d "'")"
  {
    gvariant_items "$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null)"
    if [[ -n "$mode" && -f "/usr/share/gnome-shell/modes/$mode.json" ]]; then
      awk '/"enabledExtensions"/ {on = 1} on {print} on && /\]/ {exit}' "/usr/share/gnome-shell/modes/$mode.json" |
        grep -o '"[^"]*@[^"]*"' | tr -d '"' || true
    fi
  } | sort -u | while read -r uuid; do
    if [[ -n "$uuid" && -z "${disabled[$uuid]:-}" ]]; then
      printf '%s\n' "$uuid"
    fi
  done >>"$out"
  ok "config/gnome-extensions.txt: $(read_list "$out" | wc -l) extensions"
}

# Whole dconf directories (GNOME_DCONF_DIRS), e.g. terminal profiles.
collect_gnome_dconf_dirs() {
  has_cmd dconf || return 0
  local dir="$UMT_CONFIG_DIR/gnome-dconf" index path file count=0
  index="$dir/paths.txt"
  mkdir -p "$dir"
  write_header "$index" "dconf directories: <file> <path> (restored with dconf load)"
  for path in "${GNOME_DCONF_DIRS[@]}"; do
    file="$(tr -c 'A-Za-z0-9.\n-' _ <<<"${path#/}" | sed 's/_*$//').ini"
    if dconf dump "$path" >"$dir/$file" 2>/dev/null && [[ -s "$dir/$file" ]]; then
      printf '%s %s\n' "$file" "$path" >>"$index"
      count=$((count + 1))
    else
      rm -f -- "$dir/$file"
    fi
  done
  ok "config/gnome-dconf: $count directories"
}

# File templates ("New Document" in the file manager's right-click menu).
collect_templates() {
  local tdir
  tdir="$(xdg-user-dir TEMPLATES 2>/dev/null || true)"
  if [[ -z "$tdir" || "$tdir" == "$HOME" || ! -d "$tdir" ]]; then
    skip "no templates folder"
    return 0
  fi
  mkdir -p "$UMT_CONFIG_DIR/gnome-templates"
  rsync -a --delete -- "$tdir"/ "$UMT_CONFIG_DIR/gnome-templates"/
  ok "templates: $(find "$UMT_CONFIG_DIR/gnome-templates" -type f | wc -l) files from $tdir"
}

collect_pip() {
  local out="$UMT_CONFIG_DIR/pip-packages.txt" full="$UMT_CONFIG_DIR/pip-freeze-full.txt"
  if ! has_cmd python3; then
    skip "python3 not found"
    return 0
  fi
  if ! python3 -m pip --version >/dev/null 2>&1; then
    skip "pip is not available for python3"
    return 0
  fi
  local py prefix source="system" conda_bin conda_base=""
  py="$(command -v python3)"
  prefix="$(python3 -c 'import sys; print(sys.prefix)')"
  if conda_bin="$(find_conda)"; then conda_base="$("$conda_bin" info --base 2>/dev/null || true)"; fi
  if [[ -d "$prefix/conda-meta" ]]; then
    source="conda"
  elif [[ "$(python3 -c 'import sys; print(sys.prefix != sys.base_prefix)')" == True ]]; then
    source="venv"
    warn "python3 resolves to a virtualenv ($prefix). Deactivate it to collect global packages."
  fi
  python3 -m pip freeze --exclude-editable 2>/dev/null >"$full" || true

  {
    echo "# pip packages installed with pip (not by the system package manager or conda)"
    echo "# python: $py"
    echo "# prefix: $prefix"
    echo "# source: $source"
    echo "# version: $(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
  } >"$out"

  # Keep only distributions installed by pip itself; drop those managed by the
  # system package manager or conda and local file:// references that cannot be reinstalled.
  if ! python3 - >>"$out" 2>/dev/null <<'PY'
import json, re, subprocess, sys
data = json.loads(subprocess.check_output(
    [sys.executable, "-m", "pip", "list", "--format=json", "-v", "--exclude-editable"],
    stderr=subprocess.DEVNULL))
for d in sorted(data, key=lambda x: x["name"].lower()):
    installer = (d.get("installer") or "").strip().lower()
    loc = d.get("location") or ""
    if installer in ("conda", "debian", "dpkg", "rpm", "uv-conda"):
        continue
    if loc.startswith("/usr/lib/python3/dist-packages"):
        continue
    # Fedora/Arch: distro packages live here; `sudo pip` on Arch does too.
    if re.match(r"/usr/lib(64)?/python3\.\d+/site-packages", loc) and installer != "pip":
        continue
    print(f'{d["name"]}=={d["version"]}')
PY
  then
    warn "pip list -v failed; falling back to plain pip freeze"
    grep -vE '(^-e |@ file:|^#)' "$full" >>"$out" || true
  fi
  ok "config/pip-packages.txt: $(read_list "$out" | wc -l) packages (source: $source; full freeze in pip-freeze-full.txt)"
}

# Merge the "pip:" section of a full export into a --from-history export.
merge_conda_yaml() { # HISTORY_YML FULL_YML NAME OUT
  local hist=$1 full=$2 name=$3 out=$4
  awk -v name="$name" -v full="$full" '
    BEGIN {
      while ((getline line < full) > 0) {
        if (line ~ /^  - pip:[[:space:]]*$/) { inpip = 1; continue }
        if (inpip && line ~ /^    - /) {
          if (line !~ /@ file:/ && line !~ /^    - -e /) pips[++np] = line
          continue
        }
        inpip = 0
      }
    }
    /^name:/ || /^prefix:/ { next }
    /^dependencies:/ { section = "deps"; next }
    /^[^ ]/ { section = "other"; header[++nh] = $0; next }
    section == "deps" && /^  - / {
      deps[++nd] = $0
      if ($0 ~ /^  - (conda-forge::)?pip([=<> ].*)?$/) haspip = 1
      next
    }
    { header[++nh] = $0 }
    END {
      print "name: " name
      for (i = 1; i <= nh; i++) print header[i]
      print "dependencies:"
      for (i = 1; i <= nd; i++) print deps[i]
      if (np > 0) {
        if (!haspip) print "  - pip"
        print "  - pip:"
        for (i = 1; i <= np; i++) print pips[i]
      }
    }' "$hist" >"$out"
}

collect_conda() {
  local conda_bin base line path name file
  if ! conda_bin="$(find_conda)"; then
    skip "conda is not installed"
    return 0
  fi
  base="$("$conda_bin" info --base)"
  info "conda: $conda_bin (base: $base)"
  mkdir -p "$UMT_CONFIG_DIR/conda/full"
  local -A seen=()
  local tmp count=0
  tmp="$(mktemp -d)"
  while IFS= read -r line; do
    path="${line##* }"
    [[ -d "$path" ]] || continue
    if [[ "$path" == "$base" ]]; then
      name="base"
    else
      name="$(basename "$path")"
    fi
    name="${name//[^A-Za-z0-9._-]/_}"
    if [[ -n "${seen[$name]:-}" ]]; then
      name="${name}_$((++count))"
    fi
    seen[$name]=1
    file="$UMT_CONFIG_DIR/conda/$name.yml"

    if ! "$conda_bin" env export -p "$path" --no-builds >"$tmp/full.yml" 2>"$tmp/err"; then
      warn "conda env export failed for $path: $(tail -n1 "$tmp/err")"
      continue
    fi
    grep -v '^prefix:' "$tmp/full.yml" | sed "s/^name:.*/name: $name/" >"$UMT_CONFIG_DIR/conda/full/$name.yml"

    if "$conda_bin" env export -p "$path" --from-history >"$tmp/hist.yml" 2>"$tmp/err"; then
      merge_conda_yaml "$tmp/hist.yml" "$tmp/full.yml" "$name" "$file"
      ok "config/conda/$name.yml (from-history + pip)  [exact: conda/full/$name.yml]"
    else
      cp "$UMT_CONFIG_DIR/conda/full/$name.yml" "$file"
      warn "--from-history export failed for $name; using full export"
    fi
  done < <("$conda_bin" env list 2>/dev/null | grep -vE '^[[:space:]]*(#|$)')
  rm -rf -- "$tmp"
}

collect_gpg_public() {
  if ! has_cmd gpg; then
    skip "gpg not installed"
    return 0
  fi
  local secret
  secret="$(gpg --list-secret-keys --keyid-format=long 2>/dev/null || true)"
  if [[ -n "$secret" ]]; then
    gpg --armor --export >"$UMT_CONFIG_DIR/gpg-public-keys.asc" 2>/dev/null || true
    {
      echo "[gpg] GPG SECRET keys (NOT copied). Export on the old PC:"
      echo "      gpg --export-secret-keys --armor <KEYID> > private.asc"
      echo "      gpg --export-ownertrust > ownertrust.txt"
      echo "  then import on the new PC:  gpg --import private.asc && gpg --import-ownertrust ownertrust.txt"
      printf '%s\n' "$secret" | sed 's/^/      /'
      echo
    } >>"$MANUAL_FILE"
    warn "GPG secret keys exist and were NOT copied - see MANUAL-TRANSFER-REQUIRED.txt"
    ok "config/gpg-public-keys.asc (public keys only)"
  else
    skip "no GPG secret keys"
  fi
}

note_other_secrets() {
  local rel found=()
  for rel in "${SECRET_PATHS[@]}"; do
    [[ -e "$HOME/$rel" ]] && found+=("$rel")
  done
  if ((${#found[@]})); then
    {
      echo "[tokens] Files with credentials (NOT copied):"
      printf '  ~/%s\n' "${found[@]}"
      echo
    } >>"$MANUAL_FILE"
    info "credential files detected and excluded: ${found[*]}"
  fi
  {
    echo "[other] Not migrated by design: Docker images/containers/volumes, NVIDIA drivers,"
    echo "        CUDA, Conda/Python installations, virtualenvs, caches, browser profiles,"
    echo "        personal data (Documents, Projects, datasets...). See PROJECT_GUIDE.md."
  } >>"$MANUAL_FILE"
}

scan_for_secrets() {
  # Heuristic scan of the bundle for things that look like secrets.
  local hits
  hits="$(grep -rIlE \
    '(ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|(API_KEY|APIKEY|SECRET|TOKEN|PASSWORD|PASSWD)[A-Z_]*[[:space:]]*=[[:space:]]*["'"'"']?[A-Za-z0-9/+_.-]{12,})' \
    "$UMT_HOME_DIR" "$UMT_CONFIG_DIR" 2>/dev/null || true)"
  if [[ -n "$hits" ]]; then
    warn "Possible secrets found in collected files - review before sharing the bundle:"
    printf '%s\n' "$hits" | sed "s|^$UMT_DATA_DIR/|    |" >&2
    {
      echo
      echo "[review] These collected files look like they contain tokens/passwords:"
      printf '%s\n' "$hits" | sed "s|^$UMT_DATA_DIR/|  |"
    } >>"$MANUAL_FILE"
  else
    ok "no obvious secrets detected in the bundle"
  fi
}

pack_secrets() {
  "$UMT_ROOT/scripts/secrets.sh" pack
}

write_manifest() {
  local m="$UMT_DATA_DIR/MANIFEST.txt"
  {
    echo "# Ubuntu Migration bundle manifest - $(date -Is) - $(uname -n)"
    echo "# size: config=$(human_size "$UMT_CONFIG_DIR") home=$(human_size "$UMT_HOME_DIR")"
    (cd "$UMT_DATA_DIR" && find config home -type f ! -name .gitkeep | sort)
  } >"$m"
  ok "MANIFEST.txt ($(($(wc -l <"$m") - 2)) files)"
}

make_archive() {
  local name parent archive
  name="$(basename "$UMT_DATA_DIR")"
  parent="$(dirname "$UMT_DATA_DIR")"
  archive="$parent/ubuntu-migration-$(uname -n)-$UMT_RUN_ID.tar.gz"
  tar -C "$parent" -czf "$archive" \
    --exclude="$name/logs/*" --exclude="$name/.git" \
    --exclude="$name/secrets/*" --exclude="$name/*.tar.gz" \
    "$name"
  ok "bundle archive: $archive ($(human_size "$archive"))"
  if compgen -G "$UMT_SECRETS_DIR/*.gpg" >/dev/null; then
    info "encrypted secrets are NOT inside the archive; transfer separately: $UMT_SECRETS_DIR/*.gpg"
  fi
  printf '%s\n' "$archive" >"$UMT_LOG_DIR/last-archive"
}

# -----------------------------------------------------------------------------
main() {
  section "Linux Migration Toolkit - collect ($USER@$(uname -n))"
  if ! has_cmd rsync; then
    die "rsync is required: $(pkg_install_hint rsync)"
  fi
  prepare_output

  run_step "System information"          collect_system_info
  run_step "System packages"             collect_packages
  run_step "Snap packages"               collect_snap
  run_step "Flatpak applications"        collect_flatpak
  run_step "Git configuration"           collect_git
  run_step "SSH (public data only)"      collect_ssh
  run_step "Shell dotfiles (zsh/p10k)"   collect_shell
  run_step "Oh My Zsh customizations"    collect_ohmyzsh
  run_step "~/.config whitelist"         collect_xdg_config
  run_step "VS Code settings/extensions" collect_vscode
  run_step "Fonts and ~/.local/bin"      collect_local
  run_step "User systemd units"          collect_systemd_user
  run_step "GNOME settings"              collect_gnome
  if ((SKIP_PIP)); then STEP_RESULTS+=("SKIP | pip packages"); else run_step "pip packages" collect_pip; fi
  if ((SKIP_CONDA)); then STEP_RESULTS+=("SKIP | Conda environments"); else run_step "Conda environments" collect_conda; fi
  run_step "GPG public keys"             collect_gpg_public
  run_step "Credential files check"      note_other_secrets
  run_step "Secret scan of the bundle"   scan_for_secrets
  if ((WITH_SECRETS)); then run_step "Encrypted secrets archive" pack_secrets; fi
  run_step "Manifest"                    write_manifest
  if ((MAKE_ARCHIVE)); then run_step "Bundle archive" make_archive; fi

  section "Summary"
  printf '  %s\n' "${STEP_RESULTS[@]}"
  local warnings
  warnings="$(grep -c '^WARN|' "$UMT_REPORT_FILE" || true)"
  echo
  echo "  Bundle:   $UMT_DATA_DIR  (config: $(human_size "$UMT_CONFIG_DIR"), home: $(human_size "$UMT_HOME_DIR"))"
  echo "  Warnings: ${warnings:-0}   Log: $LOG_FILE"
  echo "  READ:     $MANUAL_FILE"
  echo
  echo "Next: copy the bundle to the new PC and run ./restore.sh there (see PROJECT_GUIDE.md)."
  if grep -q '^FAIL' <(printf '%s\n' "${STEP_RESULTS[@]}"); then
    exit 1
  fi
}

main "$@"
