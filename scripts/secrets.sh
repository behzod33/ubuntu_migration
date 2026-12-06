#!/usr/bin/env bash
# =============================================================================
# Linux Migration Toolkit - secrets.sh
#
# Optional, explicit transfer of secrets in a GPG-encrypted archive.
#   pack    (old PC)  ~/.ssh private keys, GPG secret keys + ownertrust and
#                     files from SECRET_PATHS (migration.conf) ->
#                     secrets/secrets-<host>-<date>.tar.gz.gpg
#   unpack  (new PC)  decrypt newest archive, restore files with backups,
#                     import GPG keys, fix permissions.
#
# Encryption: symmetric AES256 with a passphrase (default), or to a public key
# when GPG_RECIPIENT=<key-id/email> is set. Plaintext is only staged in a
# private (0700) temp directory, preferably in RAM (/dev/shm), and removed.
# Passphrases are asked in the terminal (not in a GUI window) and are not kept
# by gpg-agent.
# =============================================================================
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"
load_migration_conf
umt_enable_err_trap
require_not_root

usage() {
  echo "Usage: $(basename "$0") pack|unpack [ARCHIVE]"
}

secure_tmp() {
  local base="${TMPDIR:-/tmp}"
  [[ -d /dev/shm && -w /dev/shm ]] && base=/dev/shm
  SECRETS_TMP="$(mktemp -d "$base/umt-secrets.XXXXXX")"
  chmod 700 "$SECRETS_TMP"
  trap 'cleanup_secure_tmp' EXIT
}

# shellcheck disable=SC2329 # invoked via trap
cleanup_secure_tmp() {
  if [[ -n "${SECRETS_TMP:-}" && -d "$SECRETS_TMP" ]]; then
    if has_cmd shred; then
      find "$SECRETS_TMP" -type f -exec shred -u -- {} + 2>/dev/null || true
    fi
    rm -rf -- "$SECRETS_TMP"
  fi
}

# All gpg calls ask in the terminal instead of a GUI window (pinentry).
GPG_TERMINAL=(--pinentry-mode loopback)

# Read a passphrase from the terminal into PASSPHRASE.
# NEW: ask twice and require at least 8 characters.
read_passphrase() { # new|existing
  local again=""
  if ! { : </dev/tty; } 2>/dev/null; then
    die "a terminal is needed to enter the passphrase"
  fi
  while true; do
    read -rs -p "Passphrase for the secrets archive: " PASSPHRASE </dev/tty
    printf '\n' >/dev/tty
    if [[ "$1" != new ]]; then
      return 0
    fi
    if ((${#PASSPHRASE} < 8)); then
      printf 'At least 8 characters, please.\n' >/dev/tty
      continue
    fi
    read -rs -p "Repeat the passphrase: " again </dev/tty
    printf '\n' >/dev/tty
    if [[ "$again" == "$PASSPHRASE" ]]; then
      return 0
    fi
    printf 'The passphrases do not match, try again.\n' >/dev/tty
  done
}

# gpg reads the passphrase from file descriptor 3, so it never appears in the
# list of processes; --no-symkey-cache: gpg-agent does not keep it.
gpg_with_passphrase() { # GPG_ARGS...
  gpg --batch "${GPG_TERMINAL[@]}" --no-symkey-cache --passphrase-fd 3 "$@" \
    3< <(printf '%s\n' "$PASSPHRASE")
}

pack() {
  has_cmd gpg || die "gpg is required ($(pkg_install_hint "$(_pkg_native_name gnupg)"))"
  export GPG_TTY="${GPG_TTY:-$(tty 2>/dev/null || true)}"
  umask 077
  secure_tmp
  local stage="$SECRETS_TMP/stage" f first rel count=0
  mkdir -p "$stage/home" "$stage/gpg"

  # SSH private keys (detected by content).
  if [[ -d "$HOME/.ssh" ]]; then
    while IFS= read -r -d '' f; do
      first="$(head -c 64 -- "$f" 2>/dev/null | tr -d '\0' || true)"
      if [[ "$first" == *"PRIVATE KEY"* || "$first" == "PuTTY-User-Key-File"* ]]; then
        rel="${f#"$HOME"/}"
        mkdir -p "$stage/home/$(dirname "$rel")"
        cp -p -- "$f" "$stage/home/$rel"
        info "ssh key: ~/$rel"
        count=$((count + 1))
      fi
    done < <(find "$HOME/.ssh" -maxdepth 2 -type f ! -name '*.pub' -print0)
  fi

  # Other credential files.
  for rel in "${SECRET_PATHS[@]}"; do
    if [[ -e "$HOME/$rel" ]]; then
      mkdir -p "$stage/home/$(dirname "$rel")"
      cp -a -- "$HOME/$rel" "$stage/home/$rel"
      info "secret file: ~/$rel"
      count=$((count + 1))
    fi
  done

  # GPG secret keys.
  if [[ -n "$(gpg --list-secret-keys 2>/dev/null)" ]]; then
    info "exporting GPG secret keys (gpg may ask for each key's passphrase)"
    if gpg "${GPG_TERMINAL[@]}" --armor --export-secret-keys >"$stage/gpg/secret-keys.asc" &&
       gpg --armor --export >"$stage/gpg/public-keys.asc" &&
       gpg --export-ownertrust >"$stage/gpg/ownertrust.txt"; then
      count=$((count + 1))
    else
      warn "GPG secret key export failed; GPG keys are not included"
      rm -f "$stage/gpg/"*
    fi
  fi

  if ((count == 0)); then
    skip "no secrets found - nothing to pack"
    return 0
  fi

  mkdir -p "$UMT_SECRETS_DIR"
  local out
  out="$UMT_SECRETS_DIR/secrets-$(uname -n)-$UMT_RUN_ID.tar.gz.gpg"
  if [[ -n "${GPG_RECIPIENT:-}" ]]; then
    info "encrypting to public key $GPG_RECIPIENT"
    tar -C "$stage" -czf - . | gpg --batch --yes --output "$out" --encrypt --recipient "$GPG_RECIPIENT"
  else
    info "encrypting with a passphrase - enter it now (remember it!)"
    local PASSPHRASE=""
    read_passphrase new
    tar -C "$stage" -czf - . | gpg_with_passphrase --yes --output "$out" --symmetric --cipher-algo AES256
    PASSPHRASE=""
  fi
  chmod 600 "$out"
  ok "encrypted secrets archive: $out"
  info "transfer it separately from the bundle; restore with: ./restore.sh --with-secrets"
}

unpack() {
  local archive=${1:-}
  has_cmd gpg || pkg_ensure gnupg
  export GPG_TTY="${GPG_TTY:-$(tty 2>/dev/null || true)}"
  if [[ -z "$archive" ]]; then
    # The newest archive.
    local f
    for f in "$UMT_SECRETS_DIR"/*.tar.gz.gpg; do
      if [[ -f "$f" && ( -z "$archive" || "$f" -nt "$archive" ) ]]; then
        archive="$f"
      fi
    done
  fi
  if [[ -z "$archive" || ! -f "$archive" ]]; then
    skip "no encrypted secrets archive in $UMT_SECRETS_DIR"
    return 0
  fi
  umask 077
  secure_tmp
  local stage="$SECRETS_TMP/stage"
  mkdir -p "$stage"
  info "decrypting $(basename "$archive")"
  local PASSPHRASE=""
  if is_symmetric "$archive"; then
    read_passphrase existing
    if ! gpg_with_passphrase --decrypt -- "$archive" | tar -C "$stage" -xzf -; then
      die "decryption failed (wrong passphrase?) - run the step again"
    fi
    PASSPHRASE=""
  else
    gpg "${GPG_TERMINAL[@]}" --decrypt -- "$archive" | tar -C "$stage" -xzf -
  fi

  if [[ -d "$stage/home" ]]; then
    # File by file, so permissions of existing directories ($HOME, ~/.config) stay untouched.
    local f rel
    while IFS= read -r -d '' f; do
      rel="${f#"$stage/home/"}"
      sync_into "$f" "$HOME/$rel"
      info "restored ~/$rel"
    done < <(find "$stage/home" \( -type f -o -type l \) -print0)
    ok "secret files restored into \$HOME (replaced files backed up to $UMT_BACKUP_DIR)"
  fi
  if [[ -s "$stage/gpg/secret-keys.asc" ]]; then
    gpg --batch --import "$stage/gpg/public-keys.asc" 2>/dev/null || true
    if gpg "${GPG_TERMINAL[@]}" --import "$stage/gpg/secret-keys.asc"; then
      ok "GPG secret keys imported"
    else
      warn "GPG secret key import failed"
    fi
    if [[ -s "$stage/gpg/ownertrust.txt" ]]; then
      gpg --import-ownertrust "$stage/gpg/ownertrust.txt" && ok "GPG ownertrust imported"
    fi
  fi
  fix_permissions
}

# Was the archive encrypted with a passphrase (not to a public key)?
# Reads only the tag of the first OpenPGP packet (RFC 4880, 4.2): 3 = passphrase,
# 1 = public key. gpg --list-packets is not used: it asks for the passphrase.
is_symmetric() { # ARCHIVE
  local byte tag
  byte="$(od -An -tu1 -N1 -- "$1" | tr -d ' ')"
  [[ -n "$byte" ]] || return 1
  if ((byte & 64)); then
    tag=$((byte & 63))
  else
    tag=$(((byte >> 2) & 15))
  fi
  ((tag == 3))
}

fix_permissions() {
  if [[ -d "$HOME/.ssh" ]]; then
    chmod 700 "$HOME/.ssh"
    find "$HOME/.ssh" -type f ! -name '*.pub' -exec chmod 600 {} +
  fi
  [[ -d "$HOME/.gnupg" ]] && chmod 700 "$HOME/.gnupg"
  local rel
  for rel in .git-credentials .netrc .pypirc .npmrc .config/gh/hosts.yml .kube/config .docker/config.json; do
    if [[ -f "$HOME/$rel" ]]; then chmod 600 "$HOME/$rel"; fi
  done
  if [[ -d "$HOME/.aws" ]]; then chmod -R go-rwx "$HOME/.aws"; fi
}

main() {
  local cmd=${1:-}
  shift || true
  case "$cmd" in
    pack)   pack ;;
    unpack) unpack "${1:-}" ;;
    -h|--help|"") usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  umt_exit
}

main "$@"
