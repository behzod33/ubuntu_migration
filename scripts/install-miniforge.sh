#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - install-miniforge.sh
#
#   install   fresh Miniforge install into $MINIFORGE_DIR (default ~/miniforge3)
#             + `conda init` for bash/zsh if the rc files lack it
#   envs      create Conda environments from config/conda/*.yml
#             (existing envs are kept; UMT_CONDA_UPDATE_EXISTING=1 updates them)
#   pip       install config/pip-packages.txt
#             target via UMT_PIP_TARGET=auto|conda|venv|user|skip (default auto)
#
# Usage: scripts/install-miniforge.sh <command> [<command> ...]
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root
umt_init_tmp

MIGRATION_VENV="${UMT_PIP_VENV:-$HOME/.venvs/migrated}"

install_miniforge() {
  local conda_bin
  if conda_bin="$(find_conda)"; then
    ok "conda already installed: $conda_bin ($("$conda_bin" --version 2>/dev/null))"
  else
    has_cmd curl || pkg_ensure curl
    local os arch url installer
    os="$(uname -s)"; arch="$(uname -m)"
    url="https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-${os}-${arch}.sh"
    installer="$UMT_TMP_DIR/Miniforge3.sh"
    info "downloading $url"
    curl -fL --retry 3 --connect-timeout 20 -o "$installer" "$url"
    if [[ -e "$MINIFORGE_DIR" ]]; then
      die "$MINIFORGE_DIR exists but contains no conda - move it away and retry"
    fi
    info "installing Miniforge into $MINIFORGE_DIR"
    bash "$installer" -b -p "$MINIFORGE_DIR"
    conda_bin="$MINIFORGE_DIR/bin/conda"
    ok "Miniforge installed ($("$conda_bin" --version))"
  fi

  fix_old_conda_paths "$conda_bin"

  local sh rc
  for sh in bash zsh; do
    rc="$HOME/.${sh}rc"
    [[ "$sh" == zsh ]] && ! has_cmd zsh && continue
    if [[ -f "$rc" ]] && grep -q '>>> conda initialize >>>' "$rc"; then
      ok "conda init already present in ~/.${sh}rc"
    else
      if "$conda_bin" init "$sh" >/dev/null; then
        ok "conda init $sh"
      else
        warn "conda init $sh failed"
      fi
    fi
  done

  # Keep base active by default only if it was so on the old machine (.condarc restored).
  if [[ ! -f "$HOME/.condarc" ]]; then
    info "tip: disable auto-activation of base with: conda config --set auto_activate_base false"
  fi
}

# .bashrc/.zshrc from the old machine may reference another conda install path
# (e.g. ~/anaconda3). Point them to the new installation.
fix_old_conda_paths() {
  local conda_bin=$1 old_base new_base old_home rc
  old_base="$(meta_get CONDA_BASE)"
  old_home="$(meta_get OLD_HOME)"
  [[ -n "$old_base" ]] || return 0
  if [[ -n "$old_home" && "$old_base" == "$old_home/"* ]]; then
    old_base="$HOME/${old_base#"$old_home"/}"
  fi
  new_base="$("$conda_bin" info --base 2>/dev/null || true)"
  if [[ -z "$new_base" || "$old_base" == "$new_base" ]]; then
    return 0
  fi
  for rc in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile" "$HOME/.zprofile"; do
    if [[ -f "$rc" ]] && grep -qF "$old_base" "$rc"; then
      mkdir -p "$UMT_BACKUP_DIR"
      cp -a "$rc" "$UMT_BACKUP_DIR/$(basename "$rc").before-conda-path"
      sed -i "s|$(_sed_re_escape "$old_base")|$(_sed_repl_escape "$new_base")|g" "$rc"
      ok "conda path in ~/$(basename "$rc"): $old_base -> $new_base"
    fi
  done
}

# Drop specs that must not be forced onto a fresh base (python/conda versions).
sanitize_base_yaml() { # IN OUT
  grep -vE '^  - (conda-forge::)?(python|conda|mamba|libmamba|libmambapy|conda-libmamba-solver|pip)([=<>! [].*)?$' "$1" >"$2"
}

create_envs() {
  local conda_bin
  if ! conda_bin="$(find_conda)"; then
    warn "conda is not installed, skipping environments"
    return 0
  fi
  shopt -s nullglob
  local files=("$UMT_CONFIG_DIR"/conda/*.yml)
  shopt -u nullglob
  if ((${#files[@]} == 0)); then
    skip "no Conda environment YAMLs in config/conda/"
    return 0
  fi
  local base yml name full tmp failed=()
  base="$("$conda_bin" info --base)"
  for yml in "${files[@]}"; do
    name="$(basename "$yml" .yml)"
    full="$UMT_CONFIG_DIR/conda/full/$name.yml"
    if [[ "$name" == base ]]; then
      tmp="$UMT_TMP_DIR/base.yml"
      sanitize_base_yaml "$yml" "$tmp"
      if ! grep -qE '^  - ' "$tmp"; then
        ok "base: nothing extra to install"
        continue
      fi
      info "updating base environment from base.yml"
      if "$conda_bin" env update -n base -f "$tmp"; then
        ok "env base updated"
      else
        failed+=(base)
      fi
      continue
    fi

    if [[ -d "$base/envs/$name" ]]; then
      if [[ "${UMT_CONDA_UPDATE_EXISTING:-0}" == 1 ]]; then
        info "updating existing env $name"
        "$conda_bin" env update -n "$name" -f "$yml" && ok "env $name updated" || failed+=("$name")
      else
        ok "env $name already exists (set UMT_CONDA_UPDATE_EXISTING=1 to update)"
      fi
      continue
    fi

    info "creating env $name (this can take a while)"
    if "$conda_bin" env create -n "$name" -f "$yml"; then
      ok "env $name created"
    elif [[ -x "$base/envs/$name/bin/python" ]] && grep -q '^  - pip:' "$yml"; then
      # Conda part succeeded, a pip requirement failed: install pip deps one by one.
      warn "env $name: conda packages installed, pip section failed - retrying pip packages individually"
      env_pip_fallback "$base/envs/$name/bin/python" "$yml"
    elif [[ -f "$full" ]]; then
      warn "env $name: portable spec failed, trying exact versions from conda/full/$name.yml"
      "$conda_bin" env remove -n "$name" -y >/dev/null 2>&1 || true
      if "$conda_bin" env create -n "$name" -f "$full"; then
        ok "env $name created from exact spec"
      else
        failed+=("$name")
      fi
    else
      failed+=("$name")
    fi
  done
  if ((${#failed[@]})); then
    warn "Conda environments failed: ${failed[*]} (see log)"
  fi
}

env_pip_fallback() { # PYTHON YML
  local req="$UMT_TMP_DIR/env-pip-req.txt"
  awk '/^  - pip:[[:space:]]*$/ {f = 1; next} f && /^    - / {sub(/^    - /, ""); print; next} {f = 0}' "$2" >"$req"
  pip_install_list "$1" "$req"
}

# Prints filtered requirement lines (no comments, no local file references).
pip_requirements() {
  read_list "$1" | grep -vE '(^-e |@ file:|^git\+file:)' || true
}

pip_install_list() { # PYTHON FILE [extra pip args...]
  local py=$1 file=$2
  shift 2
  local req="$UMT_TMP_DIR/pip-req.txt" line name failed=() unpinned=()
  pip_requirements "$file" >"$req"
  if [[ ! -s "$req" ]]; then
    skip "pip-packages.txt is empty"
    return 0
  fi
  info "pip install -r ($(wc -l <"$req") packages) with $py $*"
  if "$py" -m pip install --disable-pip-version-check "$@" -r "$req"; then
    ok "pip packages installed"
    return 0
  fi
  warn "bulk pip install failed; retrying package by package (pinned, then unpinned)"
  while IFS= read -r line; do
    name="${line%%[=<>~!; @]*}"
    if "$py" -m pip install --disable-pip-version-check -q "$@" "$line" >/dev/null 2>&1; then
      continue
    elif "$py" -m pip install --disable-pip-version-check -q "$@" "$name" >/dev/null 2>&1; then
      unpinned+=("$name")
    else
      failed+=("$line")
    fi
  done <"$req"
  ((${#unpinned[@]})) && warn "installed with a newer version (old pin unavailable): ${unpinned[*]}"
  if ((${#failed[@]})); then
    printf '%s\n' "${failed[@]}" >"$UMT_LOG_DIR/pip-failed-$UMT_RUN_ID.txt"
    warn "${#failed[@]} pip packages failed: see logs/pip-failed-$UMT_RUN_ID.txt"
  fi
  return 0
}

install_pip_packages() {
  local list="$UMT_CONFIG_DIR/pip-packages.txt"
  if [[ ! -s "$list" ]] || [[ -z "$(pip_requirements "$list")" ]]; then
    skip "no pip packages in manifest"
    return 0
  fi
  mkdir -p "$UMT_LOG_DIR"
  local target="${UMT_PIP_TARGET:-auto}" source conda_bin py
  source="$(sed -n 's/^# source: //p' "$list" | head -n1)"
  if [[ "$target" == auto ]]; then
    if [[ "$source" == conda ]] && conda_bin="$(find_conda)"; then
      target=conda
    else
      target=venv
    fi
  fi
  case "$target" in
    skip)
      skip "pip packages skipped (--pip-target skip)"
      return 0 ;;
    conda)
      if ! conda_bin="$(find_conda)"; then
        warn "conda not found; falling back to venv for pip packages"
        target=venv
      else
        py="$("$conda_bin" info --base)/bin/python"
        info "pip target: conda base ($py)"
        pip_install_list "$py" "$list"
        return 0
      fi ;;
  esac
  case "$target" in
    venv)
      # Most current distributions forbid pip into the system Python (PEP 668): use a venv.
      if [[ ! -x "$MIGRATION_VENV/bin/python" ]]; then
        pkg_ensure python3-venv python3-pip || true
        python3 -m venv "$MIGRATION_VENV"
        "$MIGRATION_VENV/bin/python" -m pip install -q --upgrade pip || true
        ok "created venv $MIGRATION_VENV"
      fi
      info "pip target: venv $MIGRATION_VENV  (activate: source $MIGRATION_VENV/bin/activate)"
      pip_install_list "$MIGRATION_VENV/bin/python" "$list"
      ;;
    user)
      pkg_ensure python3-pip || true
      local -a extra=(--user)
      if [[ -e "$(/usr/bin/python3 -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')/EXTERNALLY-MANAGED" ]]; then
        extra+=(--break-system-packages)
        warn "installing into ~/.local with --break-system-packages (you chose --pip-target user)"
      fi
      pip_install_list /usr/bin/python3 "$list" "${extra[@]}"
      ;;
    *) die "invalid pip target: $target (auto|conda|venv|user|skip)" ;;
  esac
}

main() {
  if (($# == 0)); then
    echo "Usage: $(basename "$0") install|envs|pip ..." >&2
    exit 2
  fi
  local cmd
  for cmd in "$@"; do
    case "$cmd" in
      install) install_miniforge ;;
      envs)    create_envs ;;
      pip)     install_pip_packages ;;
      *) die "unknown command: $cmd" ;;
    esac
  done
  umt_exit
}

main "$@"
