#!/usr/bin/env bash

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

php_fpm_status_dot() {
  local active_state="$1"

  case "$active_state" in
    active)
      echo -en "${GREEN}●${WHITE}"
      ;;
    failed)
      echo -en "${RED}●${WHITE}"
      ;;
    *)
      echo -en "${YELLOW}●${WHITE}"
      ;;
  esac
}

show_all_php_fpm_statuses() {
  local -n status_versions="$1"
  local version
  local active_state
  local sub_state
  local enabled_state
  local main_pid
  local restart_policy
  local restarts

  for version in "${status_versions[@]}"; do
    active_state="$(systemctl is-active "${version}-php-fpm" 2>/dev/null || true)"
    enabled_state="$(systemctl is-enabled "${version}-php-fpm" 2>/dev/null || true)"
    sub_state="$(systemctl show "${version}-php-fpm" -p SubState --value 2>/dev/null)"
    main_pid="$(systemctl show "${version}-php-fpm" -p MainPID --value 2>/dev/null)"
    restart_policy="$(systemctl show "${version}-php-fpm" -p Restart --value 2>/dev/null)"
    restarts="$(systemctl show "${version}-php-fpm" -p NRestarts --value 2>/dev/null)"

    [[ -z "$sub_state" ]] && sub_state="unknown"
    [[ -z "$main_pid" ]] && main_pid="0"
    [[ -z "$restart_policy" ]] && restart_policy="no"
    [[ -z "$restarts" ]] && restarts="0"

    php_fpm_status_dot "$active_state"
    printf ' %-14s %-8s (%-8s) %-8s pid=%-7s restart=%-10s restarts=%s\n' \
      "${version}-php-fpm" "$active_state" "$sub_state" "$enabled_state" "$main_pid" "$restart_policy" "$restarts"
  done
}

php_fpm_restart_version() {
  local version="$1"
  local service="${version}-php-fpm"

  if ! "/opt/remi/${version}/root/usr/sbin/php-fpm" -t; then
    printf -- "\n${MSG[php.fpm.config_error]}\n" "${RED}${version}${WHITE}"
    printf '%s\n\n' "${MSG[php.fpm.not_restarted]}"
    systemctl status "$service"
  elif systemctl restart "$service"; then
    printf -- "${MSG[php.fpm.restart_success]}\n\n" "${GREEN}${version}${WHITE}"
  else
    printf -- "\n${MSG[php.fpm.restart_error]}\n\n" "${RED}${service}${WHITE}"
  fi
}

php_restart() {
  local RISH_HOME RISH_LANG=ru
  local versions
  local version label
  local menu_items=()
  local choice
  local length

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
    source "${RISH_HOME}/rish_config.sh" || return 1
  fi
  source "${RISH_HOME}/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages php_fpm || return 1
  source "${RISH_HOME}/windows.sh" || return 1
  source "${RISH_HOME}/php_helpers.sh" || return 1

  while true; do
    clear
    mapfile -t versions < <(get_installed_php_versions)

    menu_items=("${MSG[php.fpm.status_all]}" "${MSG[php.fpm.restart_all]}")

    for version in "${versions[@]}"; do
      printf -v label -- "${MSG[php.fpm.restart_one]}" "${version}-php-fpm"
      menu_items+=("$label")
    done

    for version in "${versions[@]}"; do
      printf -v label -- "${MSG[php.fpm.status_one]}" "${version}-php-fpm"
      menu_items+=("$label")
    done

    menu_items+=("${MSG[common.exit]}")

    vertical_menu "center" "center" 0 10 "${menu_items[@]}"
    choice=$?
    if ((choice == 255)); then
      return
    fi
    clear
    if ((choice == 0)); then
      show_all_php_fpm_statuses versions
      vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
      continue
    fi
    if ((choice == 1)); then
      # Перезапуск всех версий
      for version in "${versions[@]}"; do
        php_fpm_restart_version "$version"
      done
      vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
      continue
    fi
    length=${#versions[@]}
    if ((choice == length * 2 + 2)); then
      return
    fi
    if ((choice < length + 2)); then
      # Пункты меню для перезапуска
      version=${versions[${choice} - 2]}
      php_fpm_restart_version "$version"
    else
      version=${versions[${choice} - $length - 2]}
      systemctl status "${version}-php-fpm"
    fi
    vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
  done
}

# Если идет прямой вызов - выполняем функцию. Если идет подключение через source - то ничего не делаем
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    php_restart
fi
