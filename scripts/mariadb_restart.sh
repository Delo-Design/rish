#!/usr/bin/env bash

function mariadb_restart() {
  local RISH_HOME RISH_LANG=ru
  local GREEN=$'\033[0;32m'
  local RED=$'\033[0;31m'
  local WHITE=$'\033[0m'
  local choice restart_rc

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
    source "${RISH_HOME}/rish_config.sh" || return 1
  fi
  source "${RISH_HOME}/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages mariadb || return 1
  source "${RISH_HOME}/windows.sh" || return 1

  local -a options=(
    "${MSG[mariadb.menu.restart]}"
    "${MSG[mariadb.menu.status]}"
    "${MSG[common.exit]}")
  clear
  vertical_menu "center" "center" 0 30 "${options[@]}"
  choice=$?
  clear
  case "$choice" in
  0)
    printf '%s\n' "${MSG[mariadb.restart.starting]}"
    systemctl restart mariadb
    restart_rc=$?
    sleep 2
    if systemctl is-active --quiet mariadb && ((restart_rc == 0)); then
      printf -- "${MSG[mariadb.restart.success]}\n" "${GREEN}MariaDB${WHITE}"
    else
      printf '%s: %s\n' "${RED}${MSG[common.error]}${WHITE}" "${MSG[mariadb.restart.failed]}"
      systemctl status mariadb
    fi
    ;;
  1)
    systemctl --no-pager status mariadb
    ;;
  *)
    return 0
    ;;
  esac
  vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
  # Esc на паузе завершает просмотр, как и Enter.
  return 0
}
# Если идет прямой вызов - выполняем функцию. Если идет подключение через source - то ничего не делаем
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  mariadb_restart
fi
