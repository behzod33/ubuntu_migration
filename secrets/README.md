# secrets/

Only **GPG-encrypted** archives (`secrets-<host>-<date>.tar.gz.gpg`) are stored here.

- Create on the old PC:  `./collect.sh --with-secrets`  or  `scripts/secrets.sh pack`
- Restore on the new PC: `./restore.sh --with-secrets`  or  `scripts/secrets.sh unpack [FILE]`

The normal bundle archive (`ubuntu-migration-*.tar.gz`) never contains this directory's
archives: transfer the `.gpg` file separately. Never put unencrypted keys here.
