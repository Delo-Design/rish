#!/usr/bin/env bash

RISH_HOME="/root/rish"
RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  source "$RISH_HOME/rish_config.sh" || exit 1
fi
source "$RISH_HOME/windows.sh" || exit 1
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages phpmyadmin || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

SITE_ENTRY="${1:-}"
SITE_PARENT="${2:-}"
SITE_DOCUMENT_ROOT="${3:-}"
PMA_LANGUAGE="all-languages"
PMA_LATEST_VERSION_INFO_URL="https://www.phpmyadmin.net/home_page/version.php"
PMA_DOWNLOAD_BASE_URL="https://files.phpmyadmin.net/phpMyAdmin"
DEBUG="${DEBUG:-0}"

silent()
{
  if [[ "$DEBUG" -eq 1 ]]; then
    "$@"
  else
    "$@" &>/dev/null
  fi
}

pause_exit()
{
  local code="${1:-0}"
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  exit "$code"
}

fail()
{
  printf -- "$1\n\n" "${@:2}" >&2
  pause_exit 1
}

cancel_install()
{
  printf '%s\n' "${MSG[common.action_cancelled]}"
  pause_exit 0
}

real_path()
{
  if command -v realpath >/dev/null 2>&1; then
    realpath "$1"
  else
    readlink -f "$1"
  fi
}

dir_is_empty()
{
  local target="$1"
  local first_entry

  first_entry="$(find "$target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" || return 1
  [[ -z "$first_entry" ]]
}

pma_version()
{
  sed -n '/^Version /{s/^Version //;p;q;}' "$1/README"
}

confirm_same_version_reinstall()
{
  local version="$1" label

  if [[ "$PMA_CURRENT_VERSION" != "$version" || "$PMA_REINSTALL_CONFIRMED_VERSION" == "$version" ]]; then
    return 0
  fi

  printf -- "${MSG[phpmyadmin.same_version]}\n" "$GREEN$version$WHITE"
  printf -v label -- "${MSG[phpmyadmin.reinstall]}" "$version"
  if ! vertical_menu current 2 0 30 default=1 "$label" "${MSG[common.exit]}"; then
    printf '%s\n' "${MSG[common.no_changes]}"
    exit 0
  fi
  PMA_REINSTALL_CONFIRMED_VERSION="$version"
}

clear_dir_contents()
{
  local target="$1"

  find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

archive_version()
{
  local archive_name
  archive_name="$(basename "$1")"
  archive_name="${archive_name#phpMyAdmin-}"
  archive_name="${archive_name%-${PMA_LANGUAGE}.tar.gz}"
  echo "$archive_name"
}

latest_local_archive()
{
  local archives=()
  local archive

  for archive in "${RISH_HOME}/templates"/phpMyAdmin-*-"${PMA_LANGUAGE}".tar.gz; do
    [[ -f "$archive" ]] && archives+=("$archive")
  done

  if [[ "${#archives[@]}" -eq 0 ]]; then
    return 1
  fi

  printf '%s\n' "${archives[@]}" | sort -V | tail -n 1
}

download_text()
{
  local url="$1"
  local output="$2"

  wget --timeout=15 --tries=1 --connect-timeout=10 -q -O "$output" "$url"
}

download_archive()
{
  local version="$1"
  local output="$2"
  local url="${PMA_DOWNLOAD_BASE_URL}/${version}/phpMyAdmin-${version}-${PMA_LANGUAGE}.tar.gz"

  wget --timeout=30 --tries=1 --connect-timeout=10 -O "$output" "$url"
}

extract_archive()
{
  local archive="$1" destination="$2" version="$3"

  printf '%s ' "${MSG[phpmyadmin.unpack]}"
  if mkdir -p -- "$destination" &&
    silent tar -xzf "$archive" -C "$destination" --strip-components=1 &&
    [[ -s "$destination/README" && -s "$destination/index.php" &&
      -s "$destination/config.sample.inc.php" && -s "$destination/vendor/autoload.php" &&
      "$(pma_version "$destination")" == "$version" ]]; then
    printf '%s\n' "$GREEN${MSG[common.done]}$WHITE"
    return 0
  fi
  printf '%s\n' "$RED${MSG[common.error]}$WHITE"
  return 1
}

# Один и тот же готовый пакет all-languages для любого языка панели.
prepare_package()
{
  local version_file="$TMP_ROOT/version.txt" archive="$TMP_ROOT/phpMyAdmin-online.tar.gz"

  printf '%s ' "${MSG[phpmyadmin.check]}"
  if download_text "$PMA_LATEST_VERSION_INFO_URL" "$version_file"; then
    PMA_VERSION="$(sed -n '1p' "$version_file")"
    if [[ "$PMA_VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
      printf '%s\n' "$GREEN$PMA_VERSION$WHITE"
    else
      PMA_VERSION=""
      printf '%s\n' "$YELLOW${MSG[phpmyadmin.invalid_response]}$WHITE"
    fi
  else
    printf '%s\n' "$YELLOW${MSG[phpmyadmin.unavailable]}$WHITE"
  fi

  if [[ -n "$PMA_VERSION" ]]; then
    confirm_same_version_reinstall "$PMA_VERSION"
    printf -- "${MSG[phpmyadmin.download]}\n" "$GREEN$PMA_VERSION$WHITE"
    EXTRACT_DIR="$TMP_ROOT/online"
    if silent download_archive "$PMA_VERSION" "$archive" && [[ -s "$archive" ]] &&
      extract_archive "$archive" "$EXTRACT_DIR" "$PMA_VERSION"; then
      return 0
    fi
    printf '%s\n' "${MSG[phpmyadmin.download_failed]}"
  fi

  archive="$(latest_local_archive)" || fail "${MSG[phpmyadmin.no_archive]}" "$YELLOW$RISH_HOME/templates$WHITE"
  PMA_VERSION="$(archive_version "$archive")"
  printf -- "${MSG[phpmyadmin.local_archive]}\n" "$YELLOW${archive##*/}$WHITE"
  confirm_same_version_reinstall "$PMA_VERSION"
  EXTRACT_DIR="$TMP_ROOT/local"
  extract_archive "$archive" "$EXTRACT_DIR" "$PMA_VERSION" || fail "${MSG[phpmyadmin.invalid_archive]}"
}

# Настраиваем распакованный пакет до замены, не затрагивая другие файлы сайта.
configure_pma()
{
  local config="$EXTRACT_DIR/config.inc.php" secret

  rm -rf -- "$EXTRACT_DIR/setup" || return 1
  mkdir -p -- "$EXTRACT_DIR/tmp" || return 1
  if ((!PMA_CLEAR)) && [[ -f "$PMA_PATH/config.inc.php" ]]; then
    [[ ! -L "$PMA_PATH/config.inc.php" ]] || return 1
    cp -p -- "$PMA_PATH/config.inc.php" "$config" || return 1
    PMA_CONFIG_KEPT=1
  else
    secret="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)"
    ((${#secret} == 32)) || return 1
    sed "s|\\\$cfg\\['blowfish_secret'\\].*;|\$cfg['blowfish_secret'] = '$secret';|" \
      "$EXTRACT_DIR/config.sample.inc.php" > "$config" || return 1
    grep -Fq "\$cfg['blowfish_secret'] = '$secret';" "$config" || return 1
  fi
  chown -R "$SITE_OWNER:$SITE_OWNER" "$EXTRACT_DIR"
}

backup_pma()
{
  local timestamp archive

  # Архив содержит config.inc.php. Оставляем его рядом с DocumentRoot, вне публичной папки.
  timestamp="$(date +%Y-%m-%d-%H-%M-%S)" || return 1
  archive="${PMA_WEB_ROOT}-pma-${PMA_NAME:-root}-$timestamp.tar.gz"
  silent tar -zcf "$TMP_ROOT/backup.tar.gz" -C "${PMA_PATH%/*}" -- "${PMA_PATH##*/}" &&
    chmod 600 "$TMP_ROOT/backup.tar.gz" &&
    mv -- "$TMP_ROOT/backup.tar.gz" "$archive" || return 1
  printf -- "${MSG[common.backup_file]}\n" "$YELLOW$archive$WHITE"
  printf '%s\n' "${MSG[phpmyadmin.backup_hint]}"
}

clear

if [[ -z "$SITE_ENTRY" || -z "$SITE_PARENT" ]]; then
  fail "${MSG[phpmyadmin.arguments]}"
fi
if [[ "$SITE_ENTRY" == "." || "$SITE_ENTRY" == ".." || "$SITE_ENTRY" == */* ]]; then
  fail "${MSG[phpmyadmin.select_site]}"
fi

SITE_PARENT_PATH="$(real_path "$SITE_PARENT")" || fail "${MSG[phpmyadmin.parent_failed]}"
if [[ ! "$SITE_PARENT_PATH" =~ ^/var/www/([a-zA-Z0-9_][a-zA-Z0-9_-]*)/www(/.*)?$ ]]; then
  fail "${MSG[phpmyadmin.select_site]}"
fi
SITE_OWNER="${BASH_REMATCH[1]}"
if ! SITE_PATH="$(real_path "$SITE_PARENT_PATH/$SITE_ENTRY")" || [[ ! -d "$SITE_PATH" ]]; then
  fail "${MSG[phpmyadmin.site_failed]}" "$YELLOW$SITE_PARENT_PATH/$SITE_ENTRY$WHITE"
fi
if [[ "$SITE_PATH" != "$SITE_PARENT_PATH/"* ]]; then
  fail "${MSG[phpmyadmin.invalid_site]}" "$YELLOW$SITE_PARENT_PATH$WHITE"
fi
PMA_WEB_ROOT="$SITE_PATH"
if [[ -n "$SITE_DOCUMENT_ROOT" ]]; then
  if [[ "$SITE_DOCUMENT_ROOT" != /* ]] ||
    ! PMA_WEB_ROOT="$(real_path "$SITE_DOCUMENT_ROOT")" || [[ ! -d "$PMA_WEB_ROOT" ]] ||
    [[ "$PMA_WEB_ROOT" != "$SITE_PATH" && "$PMA_WEB_ROOT" != "$SITE_PATH/"* ]]; then
    fail "${MSG[phpmyadmin.invalid_root]}"
  fi
fi

printf '%s\n' "${MSG[phpmyadmin.recommendation]}" "${MSG[phpmyadmin.tunnel]}" "${MSG[phpmyadmin.interface]}"
printf -- "${MSG[phpmyadmin.download_link]}\n\n" "https://dbeaver.io/"
printf -- "${MSG[phpmyadmin.destination]}\n" "$GREEN$SITE_ENTRY$WHITE"
if [[ "$PMA_WEB_ROOT" != "$SITE_PATH" ]]; then
  printf -- "${MSG[phpmyadmin.web_root]}\n" "$GREEN$PMA_WEB_ROOT$WHITE"
fi
echo
printf '%s\n' "${MSG[phpmyadmin.separate_site]}" "${MSG[phpmyadmin.separate_folder]}"
echo
PMA_DEFAULT_FOLDER=pppma
printf -- "${MSG[phpmyadmin.default_folder]}\n" "$GREEN$PMA_DEFAULT_FOLDER$WHITE"
printf '%s\n' "${MSG[phpmyadmin.other_folder]}" "${MSG[phpmyadmin.root_hint]}"
printf -- "${MSG[phpmyadmin.cancel_hint]}\n\n" "q"
IFS= read -r -e -i "$PMA_DEFAULT_FOLDER" -p "${MSG[phpmyadmin.folder_prompt]} " PMA_NAME || exit 0

case "${PMA_NAME,,}" in
  q|й|quit|exit) cancel_install ;;
  .|..|*/*|*[[:cntrl:]]*) fail "${MSG[phpmyadmin.invalid_folder]}" ;;
  pma|phpmyadmin)
    printf -- "${MSG[phpmyadmin.predictable]}\n\n" "$YELLOW$PMA_NAME$WHITE"
    ;;
esac

PMA_PATH="${PMA_WEB_ROOT}${PMA_NAME:+/$PMA_NAME}"
if [[ -L "$PMA_PATH" ]]; then
  fail "${MSG[phpmyadmin.link]}"
elif [[ -e "$PMA_PATH" && ! -d "$PMA_PATH" ]]; then
  fail "${MSG[phpmyadmin.not_directory]}" "$YELLOW$PMA_PATH$WHITE"
fi

PMA_INSTALLED=0
PMA_CONFIG_KEPT=0
PMA_CLEAR=0
PMA_CURRENT_VERSION=""
if [[ -f "$PMA_PATH/README" && -f "$PMA_PATH/config.sample.inc.php" ]]; then
  PMA_CURRENT_VERSION="$(pma_version "$PMA_PATH")"
fi
if [[ -n "$PMA_CURRENT_VERSION" ]]; then
  PMA_INSTALLED=1
  printf -- "${MSG[phpmyadmin.current_version]}\n" "$GREEN$PMA_CURRENT_VERSION$WHITE"
else
  printf -- "${MSG[phpmyadmin.current_version]}\n" "${MSG[phpmyadmin.not_installed]}"
  if [[ -d "$PMA_PATH" ]] && ! dir_is_empty "$PMA_PATH"; then
    printf -- "${MSG[phpmyadmin.not_empty]}\n" "$YELLOW$PMA_PATH$WHITE"
    printf '%s\n' "${MSG[phpmyadmin.not_pma]}" "${MSG[phpmyadmin.overwrite]}" "${MSG[phpmyadmin.clear_warning]}"
    choice=0
    vertical_menu current 2 0 30 "${MSG[phpmyadmin.clear]}" "${MSG[phpmyadmin.keep]}" "${MSG[common.stop_install]}" || choice=$?
    case "$choice" in
      0) PMA_CLEAR=1 ;;
      1) ;;
      *) cancel_install ;;
    esac
  fi
fi

TMP_ROOT="$(mktemp -d /tmp/rish-pma.XXXXXX)" || fail "${MSG[common.temp_dir_failed]}"
trap 'rm -rf -- "$TMP_ROOT"' EXIT
PMA_VERSION=""
PMA_REINSTALL_CONFIRMED_VERSION=""
if ((PMA_INSTALLED)); then
  printf -- "${MSG[phpmyadmin.backup_notice]}\n" "$YELLOW$PMA_PATH$WHITE"
fi
prepare_package
printf -- "${MSG[phpmyadmin.available_version]}\n" "$GREEN$PMA_VERSION$WHITE"

PMA_ADDRESS="${SITE_ENTRY}${PMA_NAME:+/$PMA_NAME}"
if [[ "$PMA_REINSTALL_CONFIRMED_VERSION" == "$PMA_VERSION" ]]; then
  printf -- "${MSG[phpmyadmin.reinstalling]}\n" "$GREEN$PMA_ADDRESS$WHITE"
else
  if ((PMA_CLEAR)); then
    printf -- "${MSG[phpmyadmin.clear_confirm]}\n" "$YELLOW$PMA_PATH$WHITE"
  fi
  printf -- "${MSG[phpmyadmin.confirm]}\n" "$GREEN$PMA_ADDRESS$WHITE"
  vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}" || cancel_install
fi

printf '%s ' "${MSG[phpmyadmin.configure]}"
configure_pma || fail "${MSG[phpmyadmin.config_failed]}"
printf '%s\n' "$GREEN${MSG[common.done]}$WHITE"
if ((PMA_INSTALLED)); then
  printf '%s\n' "${MSG[phpmyadmin.backup]}"
  backup_pma || fail "${MSG[phpmyadmin.backup_failed]}"
fi

# До подтверждения и успешной подготовки пакета ничего в папке сайта не меняем.
if ((PMA_CLEAR || PMA_INSTALLED)); then
  clear_dir_contents "$PMA_PATH" || fail "${MSG[phpmyadmin.clear_failed]}" "$RED$PMA_PATH$WHITE"
fi
printf -- "${MSG[phpmyadmin.installing]}\n" "$GREEN$PMA_PATH$WHITE"
cp -a -- "$EXTRACT_DIR/." "$PMA_PATH/" || fail "${MSG[phpmyadmin.install_failed]}" "$RED$PMA_PATH$WHITE"
if ((PMA_CONFIG_KEPT)); then
  printf -- "${MSG[phpmyadmin.config_kept]}\n" "$GREEN$PMA_PATH/config.inc.php$WHITE"
fi
printf '%s\n' "${MSG[phpmyadmin.complete]}"
pause_exit 0
