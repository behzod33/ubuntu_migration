# Linux Migration Toolkit — техническое руководство

Краткое описание проекта — в [README.md](README.md).

Переносит **программное окружение и настройки** Linux со старого компьютера на новый.
Сама система при этом не клонируется.

| Семейство | Менеджер пакетов | Примеры |
|---|---|---|
| Debian | apt | Debian, Ubuntu, Linux Mint, Pop!_OS |
| Fedora | dnf | Fedora, RHEL, Rocky Linux, AlmaLinux, Nobara |
| Arch | pacman | Arch Linux, Manjaro, EndeavourOS, CachyOS |

Семейство определяется по `ID` и `ID_LIKE` из `/etc/os-release`. Переносить можно и между семействами, например с Ubuntu на Arch
(см. «Перенос между семействами»).

> Главная идея: не клонировать старую систему, а **декларативно описать** её
> software/configuration state (manifests + whitelisted config) и **воспроизвести**
> это состояние на чистой системе.

- ❌ Не делает disk image, ISO или полный backup.
- ❌ Не копирует `/usr`, `/bin`, `/sbin`, `/lib`, `/boot`, `/opt`, `/var`, `/etc/fstab`, `/etc/crypttab`, `/etc/netplan` и `/etc/udev`.
- ❌ Не копирует драйверы NVIDIA, CUDA, образы и контейнеры Docker, установки Conda/Python, virtualenv, кэши и весь `/home`.
- ✅ Сохраняет **списки** программ (apt/dnf/pacman, snap, flatpak, pip, conda, VS Code) и **whitelist** пользовательских конфигов.
- ✅ На новом ПК `./restore.sh` заново устанавливает программы из официальных источников и восстанавливает настройки.
- 🔒 Режим по умолчанию безопасен. Приватные SSH- и GPG-ключи и токены в bundle не попадают. Для их переноса есть отдельный механизм с шифрованием GPG.

---

## Структура

```
ubuntu_migration/              # git-репозиторий
├── README.md                  # краткое описание
├── PROJECT_GUIDE.md           # это руководство
├── .gitignore                 # не пускает в git собранные данные, логи, секреты, архивы
├── .shellcheckrc              # настройки линтера shellcheck
├── collect.sh                 # запускать на СТАРОМ ПК
├── restore.sh                 # запускать на НОВОМ ПК
├── migration.conf             # whitelist и исключения (легко расширять)
├── config/                    # создаётся collect.sh (в git только .gitkeep)
│   ├── <apt|dnf|pacman>-packages.txt  # пакеты, установленные вручную (без ядер/драйверов/CUDA)
│   ├── <...>-packages-all.txt / <...>-packages-excluded.txt / <...>-sources.txt
│   ├── aur-packages.txt       # только Arch: пакеты не из репозиториев (обычно AUR)
│   ├── snap-packages.txt      # name channel [classic]
│   ├── flatpak-packages.txt / flatpak-remotes.txt
│   ├── pip-packages.txt       # только пакеты, установленные именно pip
│   ├── pip-freeze-full.txt    # полный pip freeze (для справки)
│   ├── vscode-extensions.txt
│   ├── omz-custom-repos.txt   # git-URL плагинов/тем Oh My Zsh (powerlevel10k...)
│   ├── systemd-user-enabled.txt
│   ├── gnome-settings.txt     # настройки GNOME из списка GNOME_SETTINGS (действующие значения)
│   ├── gnome-extensions.txt   # включённые расширения GNOME Shell
│   ├── gnome-dconf/           # целые разделы dconf (профили Ptyxis, tiling-assistant)
│   ├── gnome-templates/       # шаблоны файлов («Создать документ» в меню правой кнопки)
│   ├── git-global-config.txt  # git config --global --list --show-origin
│   ├── gpg-public-keys.asc    # только ПУБЛИЧНЫЕ ключи
│   ├── system-info.txt        # информация о старом ПК (для справки)
│   ├── meta.env               # метаданные: old home, семейство, версия, arch, язык, раскладка
│   └── conda/
│       ├── base.yml           # conda env export --from-history (+ pip-секция)
│       ├── <environment>.yml
│       └── full/<env>.yml     # точные версии (fallback, если portable-spec не решится)
├── home/                      # whitelisted файлы из $HOME (в git только .gitkeep)
│   ├── .gitconfig  .gitignore_global  .zshrc  .zprofile  .zshenv  .p10k.zsh ...
│   ├── .ssh/                  # config, known_hosts, *.pub  (без приватных ключей!)
│   ├── .oh-my-zsh/custom/     # только ваши кастомизации (не git-репозитории)
│   ├── .config/               # только whitelist (Code/User, jupyter, gh, tmux, systemd/user, ...)
│   └── .local/                # share/fonts, bin
├── secrets/                   # ТОЛЬКО зашифрованные *.tar.gz.gpg (опционально)
├── logs/                      # логи collect/restore (не в git)
├── skip-apps.txt              # какие программы не переносить (необязательно, не в git)
├── MANIFEST.txt               # список собранных файлов
├── MANUAL-TRANSFER-REQUIRED.txt  # что НЕ перенесено и требует ручного переноса
└── scripts/
    ├── lib/common.sh          # общие функции (логирование, backup, rsync...)
    ├── lib/pkg.sh             # определение дистрибутива, работа с apt/dnf/pacman
    ├── install-packages.sh    # prereqs | ppa | packages | snap | flatpak | ensure PKG...
    ├── install-zsh.sh         # zsh | ohmyzsh | plugins | chsh
    ├── install-miniforge.sh   # install | envs | pip
    ├── install-vscode.sh      # install | extensions
    ├── restore-config.sh      # shell | omz-custom | git | ssh | vscode | xdg-config | fonts | bin | systemd | ...
    ├── setup-gnome.sh         # packages | locale | settings  (GNOME как на старом ПК)
    └── secrets.sh             # pack | unpack  (GPG)
```

---

## 1. Сбор данных на старом ПК

```bash
cd ~/ubuntu_migration            # где лежит проект
chmod +x collect.sh restore.sh scripts/*.sh
./collect.sh
```

Скрипт запускается **от обычного пользователя**, не через `sudo`, и ничего в системе не меняет.
Повторный запуск пересоздаёт `config/` и `home/` с актуальными данными. Файлы `.gitkeep` при этом сохраняются, и рабочее дерево git остаётся чистым.

После завершения:

1. Посмотрите итоговую сводку и **`MANUAL-TRANSFER-REQUIRED.txt`**. В нём перечислено, что не попало в bundle: приватные SSH-ключи, GPG secret keys, файлы с токенами, большие файлы из `~/.local/bin`, а также файлы, в которых сканер нашёл похожие на секреты строки.
2. На уровень выше проекта (в `~/`) появится архив `ubuntu-migration-<host>-<дата>.tar.gz`. Внутри него лежит папка проекта `ubuntu_migration/` вместе с собранными `config/` и `home/`, без `.git`, `logs/` и `secrets/`.

Опции:

| Опция | Описание |
|---|---|
| `--with-secrets` | дополнительно создать **зашифрованный** `secrets/secrets-*.tar.gz.gpg` (см. ниже) |
| `--no-archive` | не создавать `.tar.gz` |
| `--skip-conda`, `--skip-pip` | пропустить экспорт Conda / pip |
| `-o DIR` | писать bundle в другую директорию |
| `-v` | подробный вывод |

> Совет: запускайте `collect.sh` в терминале **без активированного virtualenv**.
> Если активна conda base, пакеты pip будут записаны как пакеты conda-base, и это тоже корректно.

## 2. Перенос на новый ПК

Переносите **архив**, а не папку. На FAT/exFAT-флешках теряются права и символические ссылки, а tar их сохраняет.

```bash
# вариант A: флешка
cp ~/ubuntu-migration-*.tar.gz /media/$USER/USB/

# вариант B: напрямую по сети (на новом ПК должен быть установлен openssh-server)
scp ~/ubuntu-migration-*.tar.gz user@new-pc.local:~
```

На новом ПК:

```bash
tar -xzf ubuntu-migration-*.tar.gz -C ~      # → ~/ubuntu_migration
cd ~/ubuntu_migration
```

Вариант C — через git: сам toolkit берётся из репозитория, а собранные данные по-прежнему переносятся архивом, потому что в git их нет (см. раздел «Git»):

```bash
git clone git@github.com:<you>/ubuntu-migration.git ~/ubuntu_migration
tar -xzf ubuntu-migration-*.tar.gz -C ~      # добавит config/ и home/ в ту же папку
```

Если вы делали `--with-secrets`, перенесите **отдельно** файл `secrets/secrets-*.tar.gz.gpg` в `~/ubuntu_migration/secrets/`. В основной архив он намеренно не включается.

## 3. Восстановление на новом ПК

```bash
cd ~/ubuntu_migration
chmod +x restore.sh
./restore.sh
```

Скрипт покажет список шагов, спросит подтверждение и один раз запросит пароль `sudo`. Шаги выполняются по порядку:

| # | id шага | Что делает |
|---|---|---|
| 1 | *(preflight)* | проверяет дистрибутив, версию, архитектуру, интернет, свободное место и наличие bundle |
| 2 | `prereqs` | ставит curl, git, rsync, gnupg, fontconfig и другие базовые инструменты |
| 3 | `ppa` | только Ubuntu и производные: заново добавляет Launchpad PPA (если для нового релиза нет сборки, PPA удаляется обратно) |
| 4 | `packages` | через apt, dnf или pacman ставит **только отсутствующие и доступные** пакеты, остальные попадают в отчёт |
| 5 | `snap` | ставит snap-пакеты с тем же каналом и флагом `--classic`. При переносе из другого семейства на Fedora или Arch сначала ставит замены из `SNAP_MAP` |
| 6 | `flatpak` | добавляет flathub и ставит приложения |
| 6a | `locale` | язык системы и пользователя, раскладки клавиатуры для экрана входа (`localectl`); при необходимости генерирует локаль |
| 6b | `gnome-extensions` | только Fedora и Arch с GNOME: ставит расширения (док, значки на рабочем столе, индикаторы), темы и шрифты старого ПК по `GNOME_EXTENSION_MAP` и `GNOME_LOOK_MAP`. Пакеты только из AUR — с `--aur` |
| 7 | `zsh` | ставит Zsh |
| 8 | `ohmyzsh` | **заново** устанавливает Oh My Zsh через `git clone` |
| 9 | `shell-config` | восстанавливает `.zshrc`, `.p10k.zsh`, `.zprofile` и другие dotfiles и `custom/`, заново клонирует плагины и темы (powerlevel10k, zsh-autosuggestions, ...), выполняет `chsh` |
| 10 | `git` / `git-config` | ставит Git и восстанавливает `.gitconfig` и `.gitignore_global` |
| 11 | `ssh` | восстанавливает `~/.ssh/config`, публичные ключи и `known_hosts` (объединяет со списком на новом ПК) |
| 12 | `gpg` | импортирует публичные GPG-ключи |
| 13 | `miniforge` | **заново** ставит Miniforge в `~/miniforge3` и выполняет `conda init` |
| 14 | `conda-envs` | создаёт окружения из YAML. Если portable-spec не решается, использует `full/<env>.yml` |
| 15 | `pip` | ставит pip-пакеты (подробнее в разделе про pip ниже) |
| 16 | `vscode` | ставит VS Code из официального репозитория Microsoft (apt или dnf; на Arch — из репозиториев или AUR с `--aur`; запасной вариант: snap) |
| 17 | `vscode-extensions` | ставит расширения, которых ещё нет |
| 18 | `vscode-config` | восстанавливает `settings.json`, `keybindings.json`, `snippets/` и профили |
| 19 | `xdg-config` | восстанавливает остальные записи whitelist из `~/.config` |
| 20 | `fonts` / `local-bin` | восстанавливает `~/.local/share/fonts` и `~/.local/bin` (флаг `+x` возвращается) |
| 21 | `systemd` | восстанавливает `~/.config/systemd/user` и выполняет `systemctl --user enable` для units, включённых на старом ПК |
| 22 | `gnome-settings` | восстанавливает настройки GNOME, включает расширения, загружает профиль терминала Ptyxis и шаблоны файлов. Вне сеанса GNOME шаг пропускается |
| 23 | `secrets` | только при `--with-secrets`: расшифровывает и восстанавливает секреты |
| 24 | `ssh-permissions` | выставляет права: `~/.ssh` 700, ключи и config 600, `*.pub` 644 |
| 25 | `font-cache` | выполняет `fc-cache -f` |
| 26 | *(отчёт)* | показывает статус каждого шага (OK, WARN, SKIPPED, FAILED), предупреждения и следующие шаги |

После завершения **выйдите из сессии и войдите снова**, чтобы применились login shell, PATH, шрифты и меню flatpak.

### Гарантии restore.sh

- **Ничего не удаляет.** Каждый заменяемый файл сначала сохраняется в `~/.migration-backups/<дата>/`.
- **Идемпотентен.** Повторный запуск пропускает уже установленное и не трогает неизменённые файлы.
- **Не падает из-за одного шага.** Например, `WARNING: VS Code is not installed, skipping extensions`, и скрипт продолжает работу. Упавший шаг помечается в отчёте как `FAILED`.
- **Не зависит от имени пользователя.** Скрипты используют `$HOME`, `$USER` и `id -u`. Если на новом ПК другое имя пользователя, пути вида `/home/<старый>/...` в конфигах (`.zshrc`, блок conda init, VS Code settings, systemd units, symlinks) автоматически переписываются на новый `$HOME`.
- Запуск от root запрещён: при `sudo ./restore.sh` переменная `$HOME` указывала бы на `/root`.

### Опции restore.sh

```bash
./restore.sh --list-steps                     # список id шагов
./restore.sh -y                               # без подтверждения
./restore.sh --only packages,snap                # только выбранные шаги
./restore.sh --skip flatpak,ppa               # пропустить шаги
./restore.sh --with-secrets                   # + расшифровать secrets/*.tar.gz.gpg
./restore.sh --pip-target venv                # auto|conda|venv|user|skip
./restore.sh --update-conda-envs              # обновлять уже существующие conda env
./restore.sh --aur                            # Arch: ставить и пакеты из AUR (нужен paru или yay)
./restore.sh --no-chsh                        # не менять login shell
./restore.sh --bundle /path/to/bundle         # bundle в другой папке
```

Отдельные части можно запускать напрямую:

```bash
scripts/install-vscode.sh extensions
scripts/restore-config.sh vscode fonts fontcache
scripts/install-miniforge.sh envs
```

---

## 4. Перенос личных данных (`/home`) отдельно

Toolkit намеренно **не трогает** личные данные. Переносите их отдельно, без кэшей и окружений:

```bash
# со старого ПК на новый по сети (на новом ПК нужен запущенный SSH-сервер)
rsync -aHAX --info=progress2 \
  --exclude='.cache/' --exclude='node_modules/' --exclude='.venv/' --exclude='venv/' \
  --exclude='__pycache__/' --exclude='.ipynb_checkpoints/' \
  ~/Documents ~/Projects ~/Pictures ~/Music ~/Videos ~/Desktop ~/datasets \
  user@new-pc.local:~/
```

Через внешний диск с ext4 (на exFAT/NTFS права теряются, поэтому лучше tar):

```bash
tar -C ~ -cf /media/$USER/DISK/home-data.tar Documents Projects datasets
# на новом ПК:
tar -C ~ -xf /media/$USER/DISK/home-data.tar
```

Что **не** стоит переносить: `~/.cache`, `~/miniforge3`, `~/.local/lib/python*`, `~/.vscode/extensions` (переустанавливаются), `~/snap` (данные snap-приложений, по желанию), `~/.local/share/Trash`, `~/.local/share/docker`.

Браузеры лучше синхронизировать через аккаунт (Firefox Sync или Chrome Sync).

---

## Git

Проект — git-репозиторий. По умолчанию в git попадает **только сам toolkit**: скрипты, `migration.conf` и документация.
Всё, что собрано с конкретной машины, игнорируется через `.gitignore`. Поэтому репозиторий можно безопасно хранить даже в публичном GitHub.

| В git | Не в git (`.gitignore`) |
|---|---|
| `collect.sh`, `restore.sh`, `scripts/`, `migration.conf` | `config/*`, `home/*` (ваши данные) |
| `README.md`, `PROJECT_GUIDE.md`, `.gitignore`, `.shellcheckrc` | `MANIFEST.txt`, `MANUAL-TRANSFER-REQUIRED.txt` |
| `config/.gitkeep`, `home/.gitkeep`, `logs/.gitkeep` | `logs/*` |
| `secrets/README.md` | `secrets/*` (даже зашифрованные `.gpg`) |
| | `*.tar.gz`, `*.zip` (архивы bundle) |

Публикация на GitHub:

```bash
cd ~/ubuntu_migration
git remote add origin git@github.com:<you>/ubuntu-migration.git
git push -u origin master
```

Изменили `migration.conf` или скрипты? Закоммитьте изменения: `git add -A && git commit -m "..."`.

**Хранить собранный bundle в git** тоже можно, но **только в приватном репозитории**. Для этого удалите из `.gitignore` блок «Collected data». Учтите, что в bundle попадают `known_hosts`, `.gitconfig`, конфиги и списки программ.
Секреты (`secrets/`) коммитить не рекомендуется даже в зашифрованном виде.

---

## Безопасность и секреты

**По умолчанию** в bundle не попадают:

- приватные SSH-ключи (определяются по содержимому `-----BEGIN ... PRIVATE KEY-----`);
- приватные GPG-ключи;
- `~/.config/gh/hosts.yml` (OAuth-токен gh), `.git-credentials`, `.netrc`, `.npmrc`, `.pypirc`, `.docker/config.json`, `~/.aws`, `~/.kube/config`, `*.pem`, `*.key`, `token*`, `credentials*` (полный список в `SECRET_EXCLUDES` и `SECRET_PATHS` в `migration.conf`);
- базы VS Code `*.vscdb`, `globalStorage/`, `workspaceStorage/`: в них хранятся токены авторизации.

Дополнительно `collect.sh` ищет в собранных файлах строки, похожие на секреты (`ghp_…`, `sk-…`, `AKIA…`, `API_KEY=…`), и предупреждает о найденном.
Например, `export OPENAI_API_KEY=...` в `.zshrc` попадёт в предупреждение, и такую строку лучше вынести в отдельный файл.

### Опциональный перенос секретов (GPG)

```bash
# старый ПК: спросит пароль шифрования (AES256)
./collect.sh --with-secrets
#   или только секреты:  scripts/secrets.sh pack
#   или шифрование на публичный ключ:  GPG_RECIPIENT=you@example.com scripts/secrets.sh pack

# новый ПК: положите файл в secrets/ и запустите
./restore.sh --with-secrets            # или: scripts/secrets.sh unpack [файл]
```

Пароль спрашивается прямо в терминале, без отдельного окна. При создании архива его нужно ввести дважды, длина — не меньше 8 символов. gpg-agent пароль не запоминает, и в лог он не попадает.
Если у ключа GPG есть свой пароль, gpg спросит его тоже в терминале.

Архив содержит приватные SSH-ключи, `gpg --export-secret-keys` вместе с ownertrust и файлы из `SECRET_PATHS`.
Открытый текст существует только во временной папке с правами 0700 (в `/dev/shm`, если есть) и удаляется через `shred` после использования.
Файлы `secrets/` исключены из основного `.tar.gz` и из git (см. раздел «Git»).

Ручной вариант без toolkit:

```bash
scp ~/.ssh/id_ed25519 user@new-pc.local:~/.ssh/ && ssh user@new-pc.local 'chmod 600 ~/.ssh/id_ed25519'
```

---

## Как расширять (`migration.conf`)

Все списки находятся в `migration.conf`, поэтому код менять не нужно:

```bash
CONFIG_WHITELIST=(
  jupyter
  gh
  tmux
  nvim           # ← добавьте директорию или файл из ~/.config
  ...
)
SHELL_DOTFILES=(...)   OTHER_DOTFILES=(...)   GIT_DOTFILES=(...)
LOCAL_WHITELIST=(.local/share/fonts .local/bin)   # можно добавить .local/share/applications
COMMON_EXCLUDES=(...)  SECRET_EXCLUDES=(...)  SECRET_PATHS=(...)
APT_EXCLUDE_REGEX='...'   # какие пакеты НЕ переносить (ядра, драйверы, CUDA, grub)
DNF_EXCLUDE_REGEX='...'   PACMAN_EXCLUDE_REGEX='...'
CROSS_EXCLUDE_REGEX='...' # что НЕ переносить в другое семейство (основа системы)
PKG_MAP=("debian|fedora|arch")   # соответствие имён пакетов
SNAP_MAP=("snap|fedora|arch")    # замены для snap-приложений
KDE_EXCLUDE_REGEX='...'          # KDE Plasma и её стандартные приложения
GNOME_SETTINGS=("schema key")    # какие настройки GNOME переносить
GNOME_EXTENSION_MAP=("old uuid|new uuid|fedora|arch")  # расширения и их пакеты
GNOME_LOOK_MAP=("name|fedora|arch")                    # пакеты тем и шрифтов
GNOME_DCONF_DIRS=("/org/gnome/Ptyxis/")                # разделы dconf целиком
FAVORITE_APP_ALIASES=("old.desktop|new.desktop ...")   # другие имена избранных приложений
SNAP_EXCLUDE_REGEX='...'
OMZ_KNOWN_REPOS=(...)     # известные плагины zsh и их git URL
```

Если шрифты слишком тяжёлые (например, полный набор Nerd Fonts), уберите `.local/share/fonts` из `LOCAL_WHITELIST` и установите шрифты заново.

---

## Как выбрать программы

Чтобы не переносить программу, добавьте её имя в файл `skip-apps.txt` в корне проекта, по одному на строку:

```
# можно писать комментарии
virtualbox
postman
com.google.Chrome
```

- файл действует на системные пакеты, Snap, Flatpak и AUR. Имена можно взять из `config/*-packages.txt`;
- подходит и старое имя, и имя замены. Если программа есть и в пакетах, и в Snap под разными именами, укажите оба;
- если программа нужна другому пакету, менеджер пакетов всё равно может её установить. Поэтому вместе с программой указывайте её языковые пакеты;
- `collect.sh` не меняет этот файл и добавляет его в архив. При сборе с `-o DIR` положите файл в `DIR`. Его можно изменить и на новом ПК до запуска `restore.sh`;
- файл не удаляет уже установленные программы. VS Code, Zsh и Miniforge ставятся отдельными шагами, их отключает `--skip`.

KDE Plasma и её стандартные приложения (Dolphin, Konsole, Kate, Okular и другие) не устанавливаются никогда, список задаёт `KDE_EXCLUDE_REGEX`.
Kdenlive, Krita и KDE Connect в него не входят.

---

## Важные детали

**Перенос между семействами.** Например, Ubuntu → Arch или Fedora → Debian:

- имена переводятся по таблице `PKG_MAP` в `migration.conf`: `build-essential` → `base-devel` на Arch и `gcc gcc-c++ make` на Fedora;
- запись `flatpak:<id>` в таблице означает установку приложения из Flathub: на Arch так ставится Chrome;
- snap-приложения на Fedora и Arch заменяются по таблице `SNAP_MAP`. Если замены нет, используется `snapd`, а без него приложение попадает в отчёт;
- если строки в таблице нет, пакет ищется под тем же именем. Совпадение имени не гарантирует, что это та же программа;
- основа старой системы (ядро, загрузчик, systemd, SELinux/AppArmor, экранные менеджеры) не переносится (`CROSS_EXCLUDE_REGEX`);
- ненайденные пакеты записываются в `logs/packages-unavailable-*.txt`. Подходящую строку можно добавить в `PKG_MAP` и повторить `./restore.sh --only packages`;
- dotfiles копируются как есть. Пути к программам и алиасы вроде `apt` в `.bashrc` и `.zshrc` нужно проверить вручную.

Архивы, собранные до поддержки разных дистрибутивов, считаются собранными на системе с apt. Старое имя шага `apt` в `--only` и `--skip` тоже работает.

**Arch.** Частичные обновления в Arch не поддерживаются. Если нужно поставить пакеты, сначала выполняется `pacman -Syu`, то есть обновляется вся система.
Если обновление не удалось, пакеты не ставятся. После обновления ядра нужна перезагрузка.
Сборочные скрипты AUR никто не проверяет, поэтому пакеты оттуда ставятся только с `--aur` и при установленном `paru` или `yay`. Перед этим просмотрите `config/aur-packages.txt`.
Пакет `code` в Arch — это Code - OSS. Версия от Microsoft называется `visual-studio-code-bin`.

**Fedora и RHEL.** RPM Fusion, COPR, EPEL и другие сторонние репозитории нужно добавить вручную. Список включённых репозиториев находится в `config/dnf-sources.txt`.

**Snap и Flatpak.** На Fedora скрипт включает `snapd.socket` и создаёт `/snap`. На Arch `snapd` обычно есть только в AUR, поэтому нужен `--aur`.
Приложения из flatpak-репозитория `fedora` на других системах ставятся из Flathub.

**GNOME.** Цель — чтобы GNOME на новом ПК выглядел и работал как на старом, в том числе как GNOME в Ubuntu:

- **Настройки** из списка `GNOME_SETTINGS` переносятся с действующими значениями, включая значения Ubuntu по умолчанию: кнопки «свернуть» и «развернуть», тёмная тема, раскладки и их переключение, рабочие столы, настройки дока.
- **Расширения.** Док Ubuntu заменяется на Dash to Dock с теми же настройками (слева, во всю высоту). Также ставятся Desktop Icons NG (значки и меню правой кнопки на рабочем столе), AppIndicator и Tiling Assistant. Включаются после повторного входа.
- **Тема Yaru и шрифты Ubuntu.** Шрифты есть в репозитории Arch, Yaru и Tiling Assistant — только в AUR (нужен `--aur`). Не установленная тема или шрифт не применяется: остаются текущие.
- **Избранные приложения в доке** переводятся на имена нового ПК (snap → обычные пакеты). Отсутствующие приложения пропускаются.
- **Язык и раскладка.** Шаг `locale` ставит язык системы и пользователя (например, `ru_RU.UTF-8`) и раскладки `us,ru` с переключением как на старом ПК.
- **Терминал и шаблоны.** Профиль Ptyxis переносится через dconf, шаблоны файлов — в папку «Шаблоны» (`xdg-user-dir TEMPLATES`).

Обои, масштаб и питание не переносятся: они зависят от оборудования.
Настройки применяются только в сеансе GNOME: `./restore.sh --only gnome-settings`. Прежние значения сохраняются в `~/.migration-backups/<дата>/`.
Для GNOME на CachyOS или Arch: `./restore.sh --aur --only locale,gnome-extensions,gnome-settings`, затем выйдите и войдите снова.

**Неизменяемые системы.** На Silverblue, Kinoite, Bazzite и SteamOS системные пакеты не ставятся. Остальные шаги выполняются.

**APT.** В список попадает `apt-mark showmanual`, из которого убраны ядра, `grub`/`shim`, драйверы NVIDIA, CUDA, `code` и `docker-ce*`.
Пакеты из сторонних репозиториев (Chrome, DBeaver, ClickHouse, Docker CE, …) не ставятся, пока вы сами не добавите их репозиторий. Список таких репозиториев находится в `config/apt-sources.txt`, а недоступные пакеты перечислены в `logs/packages-unavailable-*.txt`.
После добавления репозиториев просто запустите `./restore.sh --only packages` ещё раз.

**pip.** Во многих современных дистрибутивах установка через pip в системный Python запрещена (PEP 668), поэтому при `--pip-target auto`:

- если `pip-packages.txt` собран из conda base, пакеты ставятся в conda base нового Miniforge;
- иначе пакеты ставятся в отдельный venv `~/.venvs/migrated`. Активация: `source ~/.venvs/migrated/bin/activate`.

`--pip-target user` ставит пакеты в `~/.local` с флагом `--break-system-packages`. Используйте этот режим, только если понимаете последствия.
Пакеты, которые ставились через системный менеджер пакетов или conda, в pip-список не попадают.
Если закреплённая версия недоступна, ставится актуальная, и это отражается в отчёте.

**Conda.** Основной YAML собирается через `conda env export --from-history`: в нём только то, что вы явно ставили, поэтому его легко переносить между машинами. Из полного экспорта к нему добавляется секция `pip:`.
Если solver не справляется, используется `config/conda/full/<env>.yml` с точными версиями.
Из `base.yml` при восстановлении убираются `python`, `conda` и `mamba`, чтобы не понизить версии в свежем Miniforge.

**GPU и драйверы.** Драйвер подбирается под **новое** железо. На Ubuntu: `sudo ubuntu-drivers install`, для других систем ссылка на инструкцию есть в отчёте `restore.sh`. CUDA и Docker устанавливаются заново по официальной документации.

**Разные версии дистрибутива.** Если имя пакета изменилось (например, `libssl3` и `libssl3t64`), пакет попадёт в отчёт как недоступный. Обычно его аналог уже установлен.

**Логи и отчёты.** Логи находятся в `logs/collect-*.log` и `logs/restore-*.log`. Сводка предупреждений лежит в `logs/*.report`.

---

## Требования

- Старый ПК: система на основе Debian, Fedora или Arch с `bash` 4.4+ и `rsync`. `conda`, `code`, `snap` и `flatpak` необязательны: если их нет, соответствующие шаги пропускаются.
- Новый ПК: система на основе Debian, Fedora или Arch, интернет и пользователь с правом `sudo`. В Debian `sudo` может быть не настроен: его нужно установить и добавить себя в группу `sudo`.
- Полный перенос тестировался на Ubuntu 24.04 и 26.04. Для dnf и pacman логика проверена на заглушках, а имена в `PKG_MAP` сверены со списками пакетов Fedora 44 и Arch (2026-12-01). Установка замен для snap и приложений из Flathub тоже проверена на заглушках, а восстановление настроек GNOME — во временном хранилище на Ubuntu 26.04. Полная установка на Debian, Fedora и Arch не проверялась.
