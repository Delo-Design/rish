#!/usr/bin/env bash

RISH_HOME="/root/rish"

IsOwnedUpdateTmpDir() {
  [[ "$UPDATE_TMP_DIR" =~ ^/tmp/rish-update\.[[:alnum:]]{10}$ &&
    -d "$UPDATE_TMP_DIR" && ! -L "$UPDATE_TMP_DIR" && -O "$UPDATE_TMP_DIR" ]]
}

CleanupUpdateTmpDir() {
  if IsOwnedUpdateTmpDir; then
    rm -rf -- "$UPDATE_TMP_DIR"
  fi
}

if [[ "${RISH_UPDATE_HELPER:-0}" == "1" ]]; then
  UPDATE_TMP_DIR="${0%/update.sh}"
  if [[ "$0" != "${UPDATE_TMP_DIR}/update.sh" || -L "$0" ]] ||
    ! IsOwnedUpdateTmpDir || [[ $(stat -c '%a' -- "$UPDATE_TMP_DIR") != 700 ]]; then
    # Never pass an unverified directory to the cleanup trap.
    UPDATE_TMP_DIR=""
  fi
else
  UPDATE_TMP_DIR=$(mktemp -d /tmp/rish-update.XXXXXXXXXX) || exit 1
fi
readonly UPDATE_TMP_DIR
trap CleanupUpdateTmpDir EXIT

if [[ "${RISH_UPDATE_HELPER:-0}" != "1" ]]; then
  chmod 700 "$UPDATE_TMP_DIR" || exit 1
  UPDATE_HELPER="${UPDATE_TMP_DIR}/update.sh"
  cp -- "$0" "${UPDATE_HELPER}" || exit 1
  chmod 700 "${UPDATE_HELPER}" || exit 1

  RISH_UPDATE_HELPER=1 exec bash "${UPDATE_HELPER}" "$@"
  exit 1
fi

# The helper runs from /tmp. Read the language and catalogs from the installed RISH.
RISH_LANG=ru
if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
  RISH_LANG="$(source "${RISH_HOME}/rish_config.sh" >/dev/null && printf '%s' "$RISH_LANG")" || RISH_LANG=ru
fi
source "${RISH_HOME}/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages update || exit 1
if [[ -z "$UPDATE_TMP_DIR" ]]; then
  printf '%s\n' "${MSG[update.invalid_tmp]}" >&2
  exit 1
fi

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

source "${RISH_HOME}/windows.sh" || exit 1
cd /root || exit 1
if [[ -t 0 && -t 1 ]]; then
  clear -x
fi

version_gt() {
  test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"
}

PrintVersionLine() {
  local LC_ALL=C.UTF-8
  local label="$1" version="$2" missing_label="$3"
  local hint="${4:-}" hint_color="${5:-}"
  local color="$GREEN" padding=$((10 - ${#label}))

  if [[ -z "$version" ]]; then
    version="$missing_label"
    color="$YELLOW"
  fi
  ((padding >= 2)) || padding=2
  printf '  %s%*s%s%s%s' "$label" "$padding" '' "$color" "$version" "$WHITE"
  if [[ -n "$hint" ]]; then
    printf ' · %s%s%s' "$hint_color" "$hint" "$WHITE"
  fi
  printf '\n'
}

PrintInstalledVersions() {
  local packages package version
  local php_version_list="" apache_version="" mariadb_version=""
  local -a php_versions=()

  if ! packages=$(rpm -qa --qf '%{NAME} %{VERSION}\n' 2>/dev/null); then
    printf "  ${MSG[update.packages_failed]}\n" "$YELLOW" "$WHITE"
    return
  fi

  while read -r package version; do
    case "$package" in
      php[0-9][0-9]-php-fpm|php-fpm) php_versions+=("$version") ;;
      httpd) apache_version="$version" ;;
      MariaDB-server|mariadb-server) mariadb_version="$version" ;;
    esac
  done <<< "$packages"

  if ((${#php_versions[@]} > 0)); then
    php_version_list=$(printf '%s\n' "${php_versions[@]}" | sort -Vu)
    php_version_list=${php_version_list//$'\n'/, }
  fi

  PrintVersionLine 'PHP-FPM' "$php_version_list" "${MSG[common.not_installed]}"
  PrintVersionLine 'Apache' "$apache_version" "${MSG[common.not_installed]}"
  PrintVersionLine 'MariaDB' "$mariadb_version" "${MSG[update.mariadb_missing]}"
}

PrintSettingsWarning() {
  case "$1" in
    0) ;;
    1)
      printf "  ${MSG[update.settings_needed]}\n" "$YELLOW" "$WHITE"
      ;;
    *)
      printf "  ${MSG[update.settings_error]}\n" "$RED" "$WHITE"
      ;;
  esac
}

Update() {
  local archive_file="${1:-}" archive_source="${2:-}"
  local archive_version folder_version installed_version label package def choice action_status
  local version_hint="" version_hint_color="$YELLOW"
  local archive_warning menu_offset=1
  local settings_status="$rish_check_status" preserve_check_output=0
  local -a menu_items=()

  installed_version=$(cat "${RISH_HOME}/version" 2>/dev/null)
  folder_version="${installed_version:-0.0.0}"
  def=6
  if [[ -z "$archive_file" ]]; then
    archive_warning="${MSG[update.download_failed]}"
  elif archive_version=$(tar -xOzf "$archive_file" rish/version 2>/dev/null) && [[ -n "$archive_version" ]]; then
    # Only a readable archive version makes action 0 available.
    menu_offset=0
    printf -v label -- "${MSG[update.install]}" "$archive_version"
    if version_gt "${archive_version}" "${folder_version}"; then
      def=0
      printf -v version_hint -- "${MSG[update.available]}" "$archive_version"
    elif [[ "$archive_version" == "$folder_version" ]]; then
      printf -v label -- "${MSG[update.reinstall]}" "$archive_version"
      version_hint="${MSG[update.up_to_date]}"
      version_hint_color="$GREEN"
    else
      printf -v version_hint -- "${MSG[update.in_archive]}" "$archive_version"
    fi

    if [[ "$archive_source" == local ]]; then
      version_hint=""
    fi
    menu_items+=("$label")
  elif [[ "$archive_source" == local ]]; then
    archive_warning="${MSG[update.bad_local]}"
  else
    archive_warning="${MSG[update.bad_download]}"
  fi

  menu_items+=("${MSG[update.settings]}")
  for package in PHP Apache MariaDB; do
    printf -v label -- "${MSG[update.check_package]}" "$package"
    menu_items+=("$label")
  done
  menu_items+=("${MSG[update.critical]}" "${MSG[common.exit]}")
  if [[ "$settings_status" -eq 1 ]]; then
    def=1
  elif [[ "$settings_status" -ne 0 ]]; then
    preserve_check_output=1
  fi

  while true; do
    # Без терминала меню может принять конец ввода за Enter.
    [[ -t 0 && -t 1 ]] || exit 1
    if [[ "$preserve_check_output" -eq 0 ]]; then
      clear -x
    fi
    preserve_check_output=0

    PrintVersionLine 'RISH' "$installed_version" "${MSG[common.version_unknown]}" "$version_hint" "$version_hint_color"
    PrintVersionLine "${MSG[common.kernel]}" "$(uname -r 2>/dev/null)" "${MSG[common.undetermined]}"
    PrintInstalledVersions
    if ((menu_offset)); then
      printf '\n  %s\n' "$archive_warning"
    elif [[ "$archive_source" == local ]]; then
      printf "\n  ${MSG[update.local_notice]}\n" "$YELLOW$archive_file$WHITE"
      printf '  %s\n' "${MSG[update.local_cleanup]}"
    fi
    PrintSettingsWarning "$settings_status"
    echo

    vertical_menu "current" 2 0 50 "default=$((def - menu_offset))" "${menu_items[@]}"
    choice=$(( $? + menu_offset ))
    [[ -t 0 && -t 1 ]] || exit 1

    case "$choice" in
      0)
        if tar -tzf "$archive_file" > /dev/null 2>&1
        then
          echo "${folder_version}" > "${RISH_HOME}/version_previous"
          printf '%s\n' "${MSG[update.extracting]}"
          if tar --no-same-owner -xf "$archive_file"; then
            printf -- "${MSG[update.updated]}\n" "$GREEN" "$WHITE"
          else
            printf -- "${MSG[update.extract_failed]}\n" "$RED" "$WHITE"
            vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
            exit 1
          fi
          cd "$RISH_HOME" || exit 1
          chmod u+x ri.sh
          chmod u+x update.sh
          chmod u+x backup2.sh
          chmod u+x rish_check.sh
          echo
          if ! bash postupdate.sh; then
            echo
            printf -- "${MSG[update.post_failed]}\n" "$RED" "$WHITE"
            printf '%s\n' "${MSG[update.retry]}"
            exit 1
          fi
        else
          printf '%s\n' "${MSG[update.damaged]}"
          vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
          exit 1
        fi
        break
        ;;
      1)
        bash "${RISH_HOME}/rish_check.sh" fix
        ;;
      2)
        bash "${RISH_HOME}/scripts/package_updates.sh" php
        ;;
      3)
        bash "${RISH_HOME}/scripts/package_updates.sh" apache
        ;;
      4)
        bash "${RISH_HOME}/scripts/package_updates.sh" mariadb
        ;;
      5)
        bash "${RISH_HOME}/scripts/package_updates.sh" critical
        ;;
      *)
        if ((menu_offset == 0)); then
          printf '%s\n' "${MSG[update.skipped]}"
        fi
        break
        ;;
    esac
    action_status=$?
    case "$action_status" in
      129|130|143)
        exit "$action_status"
        ;;
    esac
    if [[ "$choice" -eq 1 ]]; then
      settings_status="$action_status"
    fi
    def=$choice
    echo
    [[ -t 0 && -t 1 ]] || exit 1
    vertical_menu "current" 2 0 5 nomouse "${MSG[common.return_to_summary]}"
  done

  if [[ "$archive_source" == local && "$menu_offset" == 0 ]]; then
    rm -f -- "$archive_file" > /dev/null
  fi
}

printf '%s\n' "${MSG[update.check_settings]}"
bash "${RISH_HOME}/rish_check.sh" silent
rish_check_status=$?

if [[ "$rish_check_status" -ne 0 ]]; then
  echo
  PrintSettingsWarning "$rish_check_status"
  if [[ "$rish_check_status" -eq 2 ]]; then
    bash "${RISH_HOME}/rish_check.sh"
  fi
  echo
fi

printf '%s\n' "${MSG[update.check_update]}"
local_archive=/root/rish2.tar.gz
if [[ -f "$local_archive" ]]; then
  echo
  printf -- "${MSG[update.local_found]}\n" "$YELLOW$local_archive$WHITE"
  echo
  Update "$local_archive" local
else
  download_archive="${UPDATE_TMP_DIR}/rish2.tar.gz"
  printf -- "${MSG[update.downloading]}\n" 'rish.su'
  if curl -L --connect-timeout 15 --max-time 60 --fail --progress-bar -o "$download_archive" https://rish.su/rish2.tar.gz
  then
    printf '%s\n' "${MSG[update.downloaded]}"
    Update "$download_archive"
  else
    printf -- "${MSG[update.try_github]}\n" 'rish.su'
    release_url="$(curl -fsSL --connect-timeout 15 --max-time 30 https://api.github.com/repos/Delo-Design/rish/releases/latest | awk -F \" -v RS="," '/browser_download_url/ {print $(NF-1)}' | head -n 1)"
    if [[ -n "$release_url" ]] && curl -L --connect-timeout 15 --max-time 60 --fail --progress-bar -o "$download_archive" "$release_url"
    then
      printf '%s\n' "${MSG[update.github_downloaded]}"
      Update "$download_archive"
    else
      Update
    fi
  fi
fi
vertical_menu "current" 2 0 5 nomouse "${MSG[common.press_enter]}"
