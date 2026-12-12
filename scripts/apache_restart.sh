#!/usr/bin/env bash

function apache_restart() {
  local RISH_HOME RISH_LANG=ru
  local GREEN=$'\033[0;32m'
  local RED=$'\033[0;31m'
  local WHITE=$'\033[0m'
  local YELLOW=$'\033[0;33m'
  local choice stop_rc active_rc
  local status_output status_key status_value active_state sub_state
  local status_label status_color

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
    source "${RISH_HOME}/rish_config.sh" || return 1
  fi
  source "${RISH_HOME}/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages apache || return 1
  if ! declare -F vertical_menu >/dev/null; then
    source "${RISH_HOME}/windows.sh" || return 1
  fi

  local error="${RED}${MSG[common.error]}${WHITE}"
  local -a options=(
    "${MSG[apache.menu.reload]}"
    "${MSG[apache.menu.restart]}"
    "${MSG[apache.menu.status]}"
    "${MSG[apache.menu.stop]}"
    "${MSG[common.exit]}")

  while true; do
    active_state="" sub_state=""
    status_label="${MSG[apache.state.unavailable]}" status_color="$YELLOW"
    clear
    if status_output=$(systemctl show httpd --property=ActiveState --property=SubState 2>/dev/null); then
      while IFS='=' read -r status_key status_value; do
        case "$status_key" in
          ActiveState) active_state="$status_value" ;;
          SubState) sub_state="$status_value" ;;
        esac
      done <<<"$status_output"
      case "$active_state" in
        active) status_label="${MSG[apache.state.active]}"; status_color="$GREEN" ;;
        inactive) status_label="${MSG[apache.state.inactive]}" ;;
        failed) status_label="${MSG[apache.state.failed]}"; status_color="$RED" ;;
        activating) status_label="${MSG[apache.state.activating]}" ;;
        deactivating) status_label="${MSG[apache.state.deactivating]}" ;;
        reloading) status_label="${MSG[apache.state.reloading]}" ;;
        "") ;;
        *) status_label="${MSG[apache.state.unknown]}" ;;
      esac
    fi
    printf 'Apache (httpd): %s%s%s' "$status_color" "$status_label" "$WHITE"
    if [[ -n "$active_state" ]]; then
      printf ' — %s/%s' "$active_state" "${sub_state:-unknown}"
    fi
    printf '\n\n'
    vertical_menu "current" 2 0 30 "${options[@]}"
    choice=$?
    clear
    case "$choice" in
    0)
      if apachectl configtest; then
        if systemctl reload httpd; then
          printf -- "${MSG[apache.reload.success]}\n" "${GREEN}Apache${WHITE}"
        else
          printf '%s: %s\n' "$error" "${MSG[apache.reload.failed]}"
        fi
      else
        printf '%s: %s\n' "$error" "${MSG[apache.reload.config_error]}"
      fi
      ;;
    1)
      if apachectl configtest; then
        printf '%s\n' "${MSG[apache.restart.starting]}"
        if systemctl restart httpd; then
          printf -- "${MSG[apache.restart.success]}\n" "${GREEN}Apache${WHITE}"
        else
          printf '%s: %s\n' "$error" "${MSG[apache.restart.failed]}"
        fi
      else
        printf '%s: %s\n' "$error" "${MSG[apache.restart.config_error]}"
      fi
      ;;
    2)
      systemctl --no-pager status httpd
      ;;
    3)
      printf '%s\n' "${MSG[apache.stop.warning]}"
      if vertical_menu "current" 2 0 30 default=1 "${MSG[apache.stop.confirm]}" "${MSG[common.cancel]}"; then
        systemctl stop httpd
        stop_rc=$?
        systemctl is-active --quiet httpd
        active_rc=$?
        if [[ "$stop_rc" == 0 && "$active_rc" == 3 ]]; then
          printf -- "${MSG[apache.stop.success]}\n" "${GREEN}Apache${WHITE}"
        elif [[ "$active_rc" == 0 ]]; then
          printf '%s: %s\n' "$error" "${MSG[apache.stop.still_running]}"
        else
          printf '%s: %s\n' "$error" "${MSG[apache.stop.unconfirmed]}"
        fi
      else
        printf '%s\n' "${MSG[apache.stop.cancelled]}"
      fi
      ;;
    *)
      return 0
      ;;
    esac
    vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
    [[ "$choice" == 2 ]] || break
  done
}
# Если идет прямой вызов - выполняем функцию. Если идет подключение через source - то ничего не делаем
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  apache_restart
fi
