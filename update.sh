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

# Read only the update preferences from the installed RISH, even in the /tmp helper.
config_file="$RISH_HOME/rish_config.sh"
RISH_LANG=ru
RISH_UPDATE_CHANNEL=stable
if [[ -f "$config_file" ]]; then
  read -r RISH_LANG RISH_UPDATE_CHANNEL < <(
    source "$RISH_HOME/rish_config.sh" >/dev/null && printf '%s %s\n' "${RISH_LANG:-ru}" "${RISH_UPDATE_CHANNEL:-stable}"
  )
fi
[[ "$RISH_UPDATE_CHANNEL" == rc ]] || RISH_UPDATE_CHANNEL=stable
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
  # For the same base version the final release follows all its RCs.
  if [[ "${1%%-rc.*}" == "${2%%-rc.*}" ]]; then
    [[ "$2" == *-rc.* ]] || return 1
    [[ "$1" == *-rc.* ]] || return 0
  fi
  test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"
}

ReadRelease() {
  local channel="$1" host version path="" pattern='^[0-9]+\.[0-9]+\.[0-9]+'
  if [[ "$channel" == rc ]]; then
    path=rc/
    pattern+='-rc\.[1-9][0-9]*'
  fi
  pattern+='$'
  for host in rish.su getrish.sovmart.com; do
    version=$(curl -fsSL --max-time 3 --max-filesize 64 "https://$host/${path}version.txt" 2>/dev/null) || continue
    version=${version%$'\r'}
    [[ "$version" =~ $pattern ]] || continue
    printf '%s %s\n' "$version" "$host"
    return 0
  done
  return 1
}

DownloadRelease() {
  local version="$1" host="$2" file="$3" actual
  local filename="rish-$version.tar.gz"
  local -a options=(-L --connect-timeout 15 --max-time 60 --fail --progress-bar -o "$file")

  if [[ "$host" == rish.su ]]; then
    printf -- "${MSG[update.downloading]}\n" "$host"
    if curl "${options[@]}" "https://rish.su/releases/$filename"; then
      printf '%s\n' "${MSG[update.downloaded]}"
    else
      printf -- "${MSG[update.try_github]}\n" "$host"
      host=getrish.sovmart.com
    fi
  fi
  if [[ "$host" == getrish.sovmart.com ]]; then
    printf -- "${MSG[update.downloading]}\n" GitHub
    if ! curl "${options[@]}" "https://github.com/Delo-Design/rish/releases/download/v$version/$filename"; then
      printf '%s\n' "${MSG[update.download_failed]}"
      return 1
    fi
    printf '%s\n' "${MSG[update.github_downloaded]}"
  fi

  if ! actual=$(tar -xOzf "$file" rish/version 2>/dev/null) || [[ -z "$actual" ]]; then
    printf '%s\n' "${MSG[update.bad_download]}"
    return 1
  fi
  if [[ "$actual" != "$version" ]]; then
    printf -- "${MSG[update.mismatch]}\n" "$version" "$actual"
    return 1
  fi
}

SaveChannel() {
  [[ -f "$config_file" ]] || return 1
  if grep -q '^RISH_UPDATE_CHANNEL=' "$config_file"; then
    sed -i "s/^RISH_UPDATE_CHANNEL=.*/RISH_UPDATE_CHANNEL=$1/" "$config_file"
  else
    printf '\nRISH_UPDATE_CHANNEL=%s\n' "$1" >> "$config_file"
  fi
}

SelectChannel() {
  local selected=0 channel
  [[ "$RISH_UPDATE_CHANNEL" == rc ]] && selected=1
  vertical_menu current 2 0 32 "default=$selected" "${MSG[update.stable_option]}" "${MSG[update.rc_option]}"
  case $? in
    0) channel=stable ;;
    1) channel=rc ;;
    *) return 1 ;;
  esac
  [[ "$channel" != "$RISH_UPDATE_CHANNEL" ]] || return 1
  if [[ "$channel" == rc ]]; then
    printf '\n  %s\n  %s\n' "${MSG[update.rc_warning]}" "${MSG[update.rc_confirm]}"
    vertical_menu current 2 0 10 default=0 "${MSG[common.no]}" "${MSG[common.yes]}"
    [[ $? == 1 ]] || return 1
  fi
  if ! SaveChannel "$channel"; then
    printf -- "${MSG[common.write_failed]}\n" "$YELLOW$config_file$WHITE"
    vertical_menu current 2 0 5 nomouse "${MSG[common.return_to_summary]}"
    return 1
  fi
  RISH_UPDATE_CHANNEL="$channel"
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
  local archive_file="$1" archive_source="$2" checked_channel="" channel_name
  local archive_version rc_version rc_source folder_version installed_version
  local label package def choice action_status version_hint version_hint_color
  local archive_warning menu_offset
  local settings_status="$rish_check_status" preserve_check_output=0
  local -a menu_items=()

  installed_version=$(cat "${RISH_HOME}/version" 2>/dev/null)
  folder_version="${installed_version:-0.0.0}"
  if [[ "$settings_status" -gt 1 ]]; then
    preserve_check_output=1
  fi

  while true; do
    # Без терминала меню может принять конец ввода за Enter.
    [[ -t 0 && -t 1 ]] || exit 1
    if [[ "$checked_channel" != "$RISH_UPDATE_CHANNEL" ]]; then
      checked_channel="$RISH_UPDATE_CHANNEL"
      channel_name="${MSG[update.stable]}"
      [[ "$checked_channel" == rc ]] && channel_name=RC
      archive_warning=""
      if [[ "$archive_source" == local ]]; then
        if ! archive_version=$(tar -xOzf "$archive_file" rish/version 2>/dev/null) || [[ -z "$archive_version" ]]; then
          archive_version=""
          archive_warning="${MSG[update.bad_local]}"
        fi
      else
        printf '%s\n' "${MSG[update.check_update]}"
        read -r archive_version archive_source < <(ReadRelease stable)
        if [[ "$checked_channel" == rc ]]; then
          if read -r rc_version rc_source < <(ReadRelease rc); then
            if [[ -z "$archive_version" ]] || version_gt "$rc_version" "$archive_version"; then
              archive_version="$rc_version"
              archive_source="$rc_source"
            fi
          else
            archive_warning="${MSG[update.rc_unavailable]}"
          fi
        fi
        [[ -n "$archive_version" ]] || archive_warning="${MSG[update.version_failed]}"
      fi

      menu_items=()
      menu_offset=1
      def=7
      version_hint=""
      version_hint_color="$YELLOW"
      if [[ -n "$archive_version" ]]; then
        menu_offset=0
        printf -v label -- "${MSG[update.install]}" "$archive_version"
        if version_gt "$archive_version" "$folder_version"; then
          def=0
          printf -v version_hint -- "${MSG[update.available]}" "$archive_version"
        elif [[ "$archive_version" == "$folder_version" ]]; then
          printf -v label -- "${MSG[update.reinstall]}" "$archive_version"
          version_hint="${MSG[update.up_to_date]}"
          version_hint_color="$GREEN"
        else
          printf -v version_hint -- "${MSG[update.older]}" "$archive_version"
        fi
        [[ "$archive_source" == local ]] && version_hint=""
        menu_items+=("$label")
      fi

      menu_items+=("${MSG[update.settings]}")
      for package in PHP Apache MariaDB; do
        printf -v label -- "${MSG[update.check_package]}" "$package"
        menu_items+=("$label")
      done
      printf -v label -- "${MSG[update.channel]}" "$channel_name"
      menu_items+=("${MSG[update.critical]}" "$label" "${MSG[common.exit]}")
      [[ "$settings_status" -eq 1 ]] && def=1
    fi
    if [[ "$preserve_check_output" -eq 0 ]]; then
      clear -x
    fi
    preserve_check_output=0

    PrintVersionLine 'RISH' "$installed_version" "${MSG[common.version_unknown]}" "$version_hint" "$version_hint_color"
    PrintVersionLine "${MSG[common.kernel]}" "$(uname -r 2>/dev/null)" "${MSG[common.undetermined]}"
    PrintInstalledVersions
    if [[ -n "$archive_warning" ]]; then
      printf '\n  %s\n' "$archive_warning"
    elif [[ "$archive_source" == local && "$menu_offset" == 0 ]]; then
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
        if [[ "$archive_source" != local ]] && ! DownloadRelease "$archive_version" "$archive_source" "$archive_file"; then
          vertical_menu current 2 0 5 nomouse "${MSG[common.return_to_summary]}"
          def=7
          continue
        fi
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
        bash "${RISH_HOME}/scripts/package_updates.sh" php --from-summary
        ;;
      3)
        bash "${RISH_HOME}/scripts/package_updates.sh" apache --from-summary
        ;;
      4)
        bash "${RISH_HOME}/scripts/package_updates.sh" mariadb --from-summary
        ;;
      5)
        bash "${RISH_HOME}/scripts/package_updates.sh" critical
        ;;
      6)
        def=6
        SelectChannel
        continue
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
    # При коде 10 возврат в сводку уже выбран в меню проверки пакетов.
    if ((choice >= 2 && choice <= 4 && action_status == 10)); then
      continue
    fi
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

local_archive=/root/rish2.tar.gz
if [[ -f "$local_archive" ]]; then
  printf "\n${MSG[update.local_found]}\n\n" "$YELLOW$local_archive$WHITE"
  Update "$local_archive" local
else
  Update "$UPDATE_TMP_DIR/rish2.tar.gz" online
fi
vertical_menu "current" 2 0 5 nomouse "${MSG[common.press_enter]}"
