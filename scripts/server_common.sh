#!/usr/bin/env bash

# Shared server, package installation and split-screen UI helpers. Sourcing only defines functions.
# shellcheck disable=SC2154
# Форматы printf берём из каталогов MSG с проверяемыми подстановками %s.
# shellcheck disable=SC2059

rish_refresh_mc_menu_server_ip() {
  # U+2007 (figure space) occupies the shortcut column without a visible mark.
  local menu_file="$1" server_ip menu_row line_number current_value replacement

  server_ip=$(ip route get 1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }') || server_ip=""
  [[ "$server_ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || server_ip="${MSG[mc.ip_unknown]}"
  printf '%s\n' "$server_ip"

  # The entry title precedes its command and ends with two spaces and the value.
  menu_row=$(awk -v shortcut="   " '
    /^[[:blank:]]+bash -c .* && rish_show_mc_menu_server_ip "\$1"\047 -- %m[[:blank:]]*$/ {
      commands++
      if (index(previous, shortcut) == 1) {
        value = substr(previous, length(shortcut) + 1)
        if (sub(/^.+  /, "", value) && value != "") line_number = NR - 1
      }
    }
    { previous = $0 }
    END {
      if (commands != 1 || !line_number) exit 1
      printf "%d\t%s\n", line_number, value
    }
  ' < "$menu_file") || return 1
  IFS=$'\t' read -r line_number current_value <<< "$menu_row"
  [[ "$current_value" != "$server_ip" ]] || return 0
  replacement=${server_ip//\\/\\\\}
  replacement=${replacement//&/\\&}
  replacement=${replacement//|/\\|}
  sed -i -- "${line_number}s|^\(.*  \).*|\1$replacement|" "$menu_file"
}

rish_show_mc_menu_server_ip() {
  local RISH_HOME RISH_LANG server_ip refresh_failed=0
  RISH_LANG=ru
  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || return 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages mc_menu || return 1

  server_ip=$(rish_refresh_mc_menu_server_ip "$1") || refresh_failed=1
  clear
  printf '%s: \033[0;33m%s\033[0m\n' "${MSG[mc.ip]}" "$server_ip"
  if ((refresh_failed)); then
    printf '%s\n' "${MSG[mc.ip_error]}"
  fi
  printf '\n%s\n' "${MSG[common.press_enter]}"
  read -r _
}

rish_initialize_split_screen() {
  local size
  local size_error="${1:-Не удалось определить размер терминала.}"

  if ! size="$(stty size)"; then
    printf '%s\n' "$size_error" >&2
    return 1
  fi
  lines=${size% *}
  columns=${size#* }
  if [[ ! "$lines" =~ ^[0-9]+$ || ! "$columns" =~ ^[0-9]+$ ]] ||
    ((lines < 6 || columns < 1)); then
    printf '%s\n' "$size_error" >&2
    return 1
  fi
  upperY=1
  downY=$((lines / 2))
  rim=$((downY - 2))
  whereCursorIs="down"
}

Up() {
  if [[ ${whereCursorIs} == "down" ]]
  then
    downY=$( get_cursor_row )
    whereCursorIs="up"
    # ограничить скрол верхней части экрана
    echo -e "${ESC}[1;${rim}r"
    cursor_to "$upperY" 1
  fi
}

Down() {
  if [[ ${whereCursorIs} == "up" ]]
  then
    upperY=$( get_cursor_row )
    echo -e "${ESC}[$((rim + 2));${lines}r"
    # Ограничить скрол нижней частью экрана
    cursor_to "$downY" 1
    whereCursorIs="down"
  fi
}

RemoveRim() {
  echo -e "${ESC}[;r"
  cursor_to $((rim + 1)) 1
  echo -en "${ESC}[0J"
}

rish_draw_split_screen() {
  clear
  cursor_to $((rim + 1)) 1
  repl "─" "$columns"
  cursor_to $((rim + 2)) 1
  Up
}

configure_httpd_tmpfiles_override() {
  local vendor_conf="/usr/lib/tmpfiles.d/httpd.conf"
  local override_conf="/etc/tmpfiles.d/httpd.conf"
  local tmp_conf="${override_conf}.rish-tmp.$$"
  local manages_www="" status=0

  if [[ -f "$vendor_conf" ]]; then
    manages_www=$(awk '$1 == "d" && $2 == "/var/www" { print 1; exit }' "$vendor_conf") || return 1
  fi
  if [[ -z "$manages_www" ]]; then
    if [[ -f "$override_conf" ]]; then
      printf -- "${MSG[common.tmpfiles.remove]}\n" "${YELLOW}/var/www${WHITE}"
      rm -f "$override_conf" || return 1
    fi
    return 0
  fi

  install -d -m 755 /etc/tmpfiles.d || return 1
  if ! awk '$1 == "d" && $2 == "/var/www" { $3="751"; $4="root"; $5="root" } { print }' "$vendor_conf" > "$tmp_conf"; then
    rm -f "$tmp_conf"
    return 1
  fi
  if [[ "${1:-}" == update && -f "$override_conf" ]] && cmp -s "$tmp_conf" "$override_conf"; then
    rm -f "$tmp_conf"
    return 0
  fi

  printf -- "${MSG[common.tmpfiles.apply]}\n" "${YELLOW}/var/www${WHITE}"
  # Сохраняем правило только после применения, чтобы при ошибке его можно было повторить.
  systemd-tmpfiles --create "$tmp_conf" && install -m 644 "$tmp_conf" "$override_conf" || status=1
  rm -f "$tmp_conf"
  return "$status"
}

Install() {
    local ensure_latest=0
    local optional=0

    while [[ "${1:-}" == "--ensure-latest" || "${1:-}" == "--optional" ]]; do
        case "$1" in
            --ensure-latest) ensure_latest=1 ;;
            --optional) optional=1 ;;
        esac
        shift
    done

    if ((ensure_latest == 1)) || ! rpm -q "$@" >/dev/null 2>&1; then
        Up
        if ((ensure_latest == 1)); then
            printf -- "${MSG[common.package.update]}\n" "${GREEN}${*}${WHITE}"
        else
            printf -- "${MSG[common.package.install]}\n" "${GREEN}${*}${WHITE}"
        fi
        Down
        if yum -y install "$@"; then
            (( upperY -- ))
            Up
            printf -- "${MSG[common.package.installed]}\n" "${GREEN}${*}${WHITE}"
        else
            Up
            printf -- "${MSG[common.package.retry]}\n" "${RED}${*}${WHITE}"
            Down
            yum clean all
            yum makecache
            if yum -y install "$@"; then
                Up
                printf -- "${MSG[common.package.recovered]}\n" "${GREEN}${*}${WHITE}"
            else
                Up
                printf -- "${MSG[common.package.failed]}\n" "${RED}${*}${WHITE}"
                if ((optional)); then
                    Down
                    return 1
                fi
                RemoveRim
                exit 1
            fi
        fi
        echo
    else
        Up
        printf -- "${MSG[common.package.present]}\n" "${GREEN}${*}${WHITE}"
    fi
    Down
}

_rish_system_logrotate_debug() {
  local check_output

  if ! check_output="$(LC_ALL=C logrotate --debug /etc/logrotate.conf 2>&1)"; then
    printf '%s\n' "${MSG[common.logrotate.config_failed]}" "$check_output" >&2
    return 1
  fi
  printf '%s\n' "$check_output"
}

_rish_system_logrotate_missing_logs() {
  local check_output="$1"
  local log_path

  # Проверяем разобранные правила, а не наличие строки в файле или имени RPM.
  # considering log выводится и для отсутствующего пока журнала с missingok.
  for log_path in /var/log/secure /var/log/messages /var/log/cron /var/log/maillog /var/log/spooler; do
    if ! grep -Eq "^[[:space:]]*considering log ${log_path}$" <<<"$check_output"; then
      printf '%s\n' "$log_path"
    fi
  done
  return 0
}

rish_ensure_system_logrotate() {
  local os_major
  local check_output
  local missing_logs

  if ! os_major="$(awk -F= '$1 == "VERSION_ID" { gsub(/["\047]/, "", $2); split($2, version, "."); print version[1]; exit }' /etc/os-release)" ||
    [[ ! "$os_major" =~ ^(8|9|10)$ ]]; then
    printf '%s\n' "${MSG[common.logrotate.os_failed]}" >&2
    return 1
  fi

  Install logrotate || return 1
  check_output="$(_rish_system_logrotate_debug)" || return 1

  # В EL8/10 правило входит в rsyslog. В EL9 оно может поставляться отдельно.
  # Полные пользовательские правила сохраняем; при частичных не добавляем
  # пакетное правило, которое могло бы создать повторяющиеся записи.
  if ! grep -Eq '^[[:space:]]*considering log /var/log/(secure|messages|cron|maillog|spooler)$' <<<"$check_output"; then
    Install rsyslog || return 1
    check_output="$(_rish_system_logrotate_debug)" || return 1
    if [[ "$os_major" == "9" ]] &&
      ! grep -Eq '^[[:space:]]*considering log /var/log/(secure|messages|cron|maillog|spooler)$' <<<"$check_output"; then
      Install rsyslog-logrotate || return 1
      check_output="$(_rish_system_logrotate_debug)" || return 1
    fi
  fi

  missing_logs="$(_rish_system_logrotate_missing_logs "$check_output")"
  if [[ -n "$missing_logs" ]]; then
    printf '%s\n' "${MSG[common.logrotate.missing_rules]}" "$missing_logs" >&2
    printf -- "${MSG[common.logrotate.check_rules]}\n" /etc/logrotate.conf >&2
    return 1
  fi

  if systemctl cat logrotate.timer >/dev/null 2>&1; then
    if ! systemctl enable --now logrotate.timer; then
      printf -- "${MSG[common.logrotate.enable_failed]}\n" logrotate.timer >&2
      return 1
    fi
    if ! systemctl is-enabled --quiet logrotate.timer || ! systemctl is-active --quiet logrotate.timer; then
      printf -- "${MSG[common.logrotate.state_failed]}\n" logrotate.timer >&2
      return 1
    fi
    printf -- "${MSG[common.logrotate.timer]}\n" logrotate.timer
  elif [[ -x /etc/cron.daily/logrotate ]]; then
    Install cronie || return 1
    if ! systemctl enable --now crond.service; then
      printf -- "${MSG[common.logrotate.enable_failed]}\n" crond.service >&2
      return 1
    fi
    if ! systemctl is-enabled --quiet crond.service || ! systemctl is-active --quiet crond.service; then
      printf -- "${MSG[common.logrotate.state_failed]}\n" crond.service >&2
      return 1
    fi
    if ! command -v run-parts >/dev/null 2>&1 ||
      ! run-parts --test /etc/cron.daily 2>/dev/null | grep -Fxq /etc/cron.daily/logrotate; then
      printf -- "${MSG[common.logrotate.daily_missing]}\n" /etc/cron.daily/logrotate >&2
      return 1
    fi
    printf -- "${MSG[common.logrotate.daily]}\n" crond.service /etc/cron.daily/logrotate
  else
    printf -- "${MSG[common.logrotate.no_scheduler]}\n" logrotate.timer /etc/cron.daily/logrotate >&2
    return 1
  fi
  return 0
}
