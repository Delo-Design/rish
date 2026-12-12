#!/usr/bin/env bash

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || { return 1 2>/dev/null || exit 1; }
RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  # shellcheck source=/dev/null
  source "$RISH_HOME/rish_config.sh" || { return 1 2>/dev/null || exit 1; }
fi
# shellcheck source=windows.sh
source "$RISH_HOME/windows.sh" || { return 1 2>/dev/null || exit 1; }
# shellcheck source=php_helpers.sh
source "$RISH_HOME/php_helpers.sh" || { return 1 2>/dev/null || exit 1; }
# shellcheck source=scripts/i18n.sh
source "$RISH_HOME/scripts/i18n.sh" || { return 1 2>/dev/null || exit 1; }
rish_load_messages common && rish_load_messages php_fpm &&
  rish_load_messages apache && rish_load_messages site_php || { return 1 2>/dev/null || exit 1; }

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

function format_site_name_label() {
  local name="$1"
  local decoded_name

  if [[ "$name" =~ (^|\.)xn-- ]]; then
    decoded_name="$(idn2 -d "$name" 2>/dev/null)"
    if [[ -n "$decoded_name" && "$decoded_name" != "$name" ]]; then
      printf '%s (%s)' "$name" "$decoded_name"
      return 0
    fi
  fi

  printf '%s' "$name"
}

site_php_user() {
  if [[ ! "$1" =~ ^/var/www/([a-zA-Z_][a-zA-Z0-9_-]*)/www/?$ ]]; then
    printf "${MSG[site_php.path_error]}\n" "${RED}$1${WHITE}" "${YELLOW}/var/www/<user>/www${WHITE}"
    return 1
  fi
  if [[ "${BASH_REMATCH[1]}" == www ]]; then
    printf "${MSG[site_php.reserved_pool]}\n" "${RED}www${WHITE}"
    return 1
  fi
  printf -v "$2" '%s' "${BASH_REMATCH[1]}"
}

# 1 — нет версий, 2 — пользователь отменил выбор.
select_site_php_version() {
  local preferred="${2:-}" version choice=0
  local -a installed_versions=()
  mapfile -t installed_versions < <(get_installed_php_versions)
  if ((${#installed_versions[@]} == 0)); then
    printf '%s\n' "${MSG[site_php.empty]}"
    return 1
  fi
  if [[ -n "$preferred" ]]; then
    for version in "${installed_versions[@]}"; do
      if [[ "$version" == "$preferred" ]]; then
        printf "${MSG[site_php.source_version]}\n" "${GREEN}$preferred${WHITE}"
        printf -v "$1" '%s' "$preferred"
        return 0
      fi
    done
    printf "${MSG[site_php.source_missing]}\n" "${YELLOW}$preferred${WHITE}"
  fi

  printf '\n%s\n' "${MSG[site_php.choose]}"
  vertical_menu current 1 0 10 "${installed_versions[@]}" || choice=$?
  ((choice < ${#installed_versions[@]})) || return 2
  printf -v "$1" '%s' "${installed_versions[choice]}"
  printf "${MSG[site_php.selected]}\n" "${GREEN}${installed_versions[choice]}${WHITE}"
}

select_site_php_mode() {
  local choice=0
  printf "\n${MSG[site_php.mode]}\n" "${GREEN}$1${WHITE}"
  vertical_menu current 2 0 5 "${MSG[site_php.ondemand]}" "${MSG[site_php.dynamic]}" || choice=$?
  case "$choice" in
    0) printf -v "$2" '%s' ondemand ;;
    1) printf -v "$2" '%s' dynamic ;;
    *) printf '%s\n' "${MSG[common.action_cancelled]}"; return 1 ;;
  esac
}

site_php_confirm_restart() {
  printf "${MSG[site_php.restart_question]}\n" "${GREEN}$1-php-fpm${WHITE}"
  vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
}

site_php_confirm_reload() {
  printf "\n${MSG[site_php.reload_question]}\n" "${GREEN}$(format_site_name_label "$1")${WHITE}"
  vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
}

site_php_check_fpm() {
  printf "${MSG[site_php.check]}\n" "${GREEN}$1${WHITE}"
  if ! "/opt/remi/$1/root/usr/sbin/php-fpm" -t; then
    printf "${MSG[php.fpm.config_error]}\n" "${RED}$1${WHITE}"
    printf '%s\n' "${MSG[php.fpm.not_restarted]}"
    return 1
  fi
}

site_php_restart_fpm() {
  printf "${MSG[site_php.restart]}\n" "${GREEN}$1-php-fpm${WHITE}"
  if ! systemctl restart "$1-php-fpm"; then
    printf "${MSG[php.fpm.restart_error]}\n" "${RED}$1-php-fpm${WHITE}"
    return 1
  fi
  printf "${MSG[php.fpm.restart_success]}\n" "${GREEN}$1${WHITE}"
}

site_php_check_apache() {
  printf "${MSG[site_php.apache_check]}\n" "${GREEN}apachectl configtest${WHITE}"
  if ! apachectl configtest; then
    printf '%s\n' "${MSG[apache.reload.config_error]}"
    return 1
  fi
}

site_php_reload_apache() {
  printf '%s\n' "${MSG[site_php.apache_reload]}"
  if ! systemctl reload httpd; then
    printf '%s\n' "${MSG[apache.reload.failed]}"
    return 1
  fi
  printf "${MSG[apache.reload.success]}\n" "${GREEN}Apache${WHITE}"
}

disable_site_php_default() {
  local default_conf="$1/www.conf" backup="$1/www.conf.old"
  [[ -f "$default_conf" ]] || return 0
  if [[ -e "$backup" ]]; then
    backup="$backup.$BASHPID"
  fi
  if ! mv "$default_conf" "$backup"; then
    printf "${MSG[site_php.disable_failed]}\n" "${RED}$default_conf${WHITE}"
    return 1
  fi
  if [[ -n "${2:-}" ]]; then
    printf -v "$2" '%s' "$backup"
  fi
}

function create_php_fpm_pool() {
  local selected_php="$1" username="$2" php_mode="$3"
  local dir="/etc/opt/remi/${selected_php}/php-fpm.d"
  local fpm_conf="$dir/$username.conf" tmp_dir="/var/www/$username/tmp"
  local temp

  [[ ! -f "$fpm_conf" ]] || return 0
  printf "${MSG[site_php.pool_create]}\n" "${GREEN}$username${WHITE}" "${YELLOW}$selected_php${WHITE}" "${YELLOW}$php_mode${WHITE}"
  if [[ ! -d "$tmp_dir" ]]; then
    printf "${MSG[site_php.tmp_create]}\n" "${YELLOW}$tmp_dir${WHITE}"
    if ! mkdir -p "$tmp_dir"; then
      printf "${MSG[site_php.tmp_failed]}\n" "${RED}$tmp_dir${WHITE}"
      return 1
    fi
  fi

  if [[ -e "$fpm_conf" || -L "$fpm_conf" ]] || ! temp="$(mktemp "$fpm_conf.XXXXXXXX")"; then
    printf "${MSG[site_php.pool_failed]}\n" "${RED}$fpm_conf${WHITE}"
    return 1
  fi
  if ! printf '%s\n' \
      "[${username}]" \
      "listen = /var/opt/remi/${selected_php}/run/php-fpm/${username}.sock" \
      "user = ${username}" \
      "group = ${username}" \
      "listen.owner = ${username}" \
      "listen.group = ${username}" \
      "listen.allowed_clients = 127.0.0.1" \
      "pm = ${php_mode}" \
      "pm.max_children = 20" \
      "pm.start_servers = 3" \
      "pm.min_spare_servers = 3" \
      "pm.max_spare_servers = 5" \
      "pm.process_idle_timeout = 10s" \
      ";slowlog = /var/www/${username}/logs/php-slow-log" \
      ";request_slowlog_timeout = 15s" \
      ";php_admin_value[error_log] = /var/www/${username}/logs/php-error-log" \
      ";php_admin_flag[log_errors] = on" \
      "php_value[session.save_handler] = files" \
      "php_value[session.save_path] = /var/www/${username}/session" \
      "php_value[soap.wsdl_cache_dir] = /var/www/${username}/wsdlcache" \
      "php_value[upload_tmp_dir] = /var/www/${username}/tmp" >"$temp" || ! mv "$temp" "$fpm_conf"; then
    rm -f "$temp"
    printf "${MSG[site_php.pool_failed]}\n" "${RED}$fpm_conf${WHITE}"
    return 1
  fi

  if ! disable_site_php_default "$dir" "${4:-}"; then
    rollback_site_php_pool "$fpm_conf" ""
    return 1
  fi
  printf '%s\n' "${MSG[site_php.pool_done]}"
}

rollback_site_php_pool() {
  local pool="$1" backup="$2" default_conf="${2%/*}/www.conf"
  if [[ -n "$backup" ]]; then
    if [[ -e "$default_conf" ]] || ! mv "$backup" "$default_conf"; then
      printf "${MSG[common.restore_failed]}\n" "${RED}$default_conf${WHITE}"
      return 1
    fi
    printf "${MSG[site_php.pool_restored]}\n" "${YELLOW}$default_conf${WHITE}"
  fi
  if [[ -n "$pool" && -f "$pool" ]]; then
    if ! rm -f "$pool"; then
      printf "${MSG[common.remove_file]}\n" "${RED}$pool${WHITE}"
      return 1
    fi
    printf "${MSG[site_php.pool_removed]}\n" "${YELLOW}$pool${WHITE}"
  fi
}

function update_site_php_conf() {
  local conf_file="$1" selected_php="$2" backup_file="$1.bak"
  local -n updated="$3"
  local sockets rc=0

  [[ -f "$conf_file" ]] || return 0
  sockets="$(grep -oE '/var/opt/remi/php[0-9]{2}/run/php-fpm/' "$conf_file")" || rc=$?
  ((rc < 2)) || return 1
  if [[ ! "${sockets//$selected_php/}" =~ php[0-9]{2} ]]; then
    printf "${MSG[site_php.unchanged]}\n" "${YELLOW}$conf_file${WHITE}"
    return 0
  fi

  cp "$conf_file" "$backup_file" || return 1
  updated+=("$conf_file")
  sed -i -r "s|/var/opt/remi/php[0-9][0-9]/run/php-fpm/|/var/opt/remi/${selected_php}/run/php-fpm/|g" "$conf_file" || return 1
  printf "${MSG[site_php.changed]}\n" "$conf_file" "${GREEN}$selected_php${WHITE}"
  printf "${MSG[common.backup_file]}\n" "${backup_file%/*}/${YELLOW}${backup_file##*/}${WHITE}"
}

rollback_site_php_configs() {
  local file
  for file in "$@"; do
    if cp "$file.bak" "$file"; then
      printf "${MSG[site_php.restored]}\n" "${YELLOW}$file${WHITE}"
    else
      printf "${MSG[common.restore_failed]}\n" "${RED}$file${WHITE}"
    fi
  done
}

php_cron_matches_site_path() {
  local command_text="$1" site_root="$2" before after left right
  local left_boundary="[[:space:]\"'=;&|<>()]"
  local right_boundary="[[:space:]\"'/;&|<>()]"

  while [[ "$command_text" == *"$site_root"* ]]; do
    before="${command_text%%"$site_root"*}"
    after="${command_text#*"$site_root"}"
    left="${before: -1}"
    right="${after:0:1}"
    if [[ ( -z "$before" || "$left" =~ $left_boundary ) &&
          ( -z "$after" || "$right" =~ $right_boundary ) ]]; then
      return 0
    fi
    # Сохраняем левую границу для следующего совпадения пути.
    command_text="${site_root: -1}${after}"
  done
  return 1
}

php_cron_other_versions() {
  local command_text="$1" selected_php="$2" match token version versions=""
  local php_pattern="(^|[[:space:];|&()'\"=])((/(usr/)?bin/)?php[0-9]{2}|/opt/remi/php[0-9]{2}/root/usr/bin/php)([[:space:];|&()'\"<>]|$)"

  while [[ "$command_text" =~ $php_pattern ]]; do
    match="${BASH_REMATCH[0]}"
    token="${BASH_REMATCH[2]}"
    command_text="${command_text#*"$match"}"
    [[ "$token" =~ php[0-9]{2} ]] || continue
    version="${BASH_REMATCH[0]}"
    if [[ "$version" != "$selected_php" && " $versions " != *" $version "* ]]; then
      versions="${versions:+$versions }${version}"
    fi
  done
  printf '%s' "$versions"
}

check_site_php_cron() {
  local site_name="$1" site_parent="$2" username="$3" selected_php="$4"
  local site_root owner cron_content cron_status line line_number command_text versions
  local owner_has_matches cli_bin choice read_errors=0
  local job_pattern='^[[:space:]]*[^[:space:]]+([[:space:]]+[^[:space:]]+){4}[[:space:]]+(.+)$'
  local macro_pattern='^[[:space:]]*@[[:alpha:]]+[[:space:]]+(.+)$'
  local -a owners=("$username") affected_owners=() menu_items=()

  [[ "$selected_php" =~ ^php[0-9]{2}$ && -n "$username" ]] || return 1
  [[ "$username" == root ]] || owners+=(root)
  site_root="$(realpath -ms -- "${site_parent}/${site_name}")" || return 1
  echo
  printf "${MSG[site_php.cron_check]}\n" "${GREEN}$site_root${WHITE}" "${YELLOW}$selected_php${WHITE}"

  for owner in "${owners[@]}"; do
    cron_status=0
    cron_content="$(LC_ALL=C crontab -l -u "$owner" 2>&1)" || cron_status=$?
    if ((cron_status != 0)); then
      if [[ "$cron_status" -eq 1 && "$cron_content" == "no crontab for ${owner}" ]]; then
        continue
      fi
      read_errors=1
      printf "${MSG[site_php.cron_read_failed]}\n" "${YELLOW}$owner${WHITE}"
      printf '  %s\n' "$cron_content"
      continue
    fi
    owner_has_matches=0
    line_number=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      line_number=$((line_number + 1))
      [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
      [[ "$line" =~ ^[[:space:]]*[[:alpha:]_][[:alnum:]_]*[[:space:]]*= ]] && continue
      if [[ "$line" =~ $macro_pattern ]]; then
        command_text="${BASH_REMATCH[1]}"
      elif [[ "$line" =~ $job_pattern ]]; then
        command_text="${BASH_REMATCH[2]}"
      else
        continue
      fi
      [[ "$command_text" =~ ^[[:space:]]*# ]] && continue
      php_cron_matches_site_path "$command_text" "$site_root" || continue
      versions="$(php_cron_other_versions "$command_text" "$selected_php")"
      [[ -n "$versions" ]] || continue
      if ((owner_has_matches == 0)); then
        echo
        printf "${MSG[site_php.cron_matches]}\n" "${YELLOW}$owner${WHITE}"
        affected_owners+=("$owner")
        owner_has_matches=1
      fi
      printf "  ${MSG[site_php.cron_line]}\n    %s\n" "$line_number" "$versions" "$line"
    done <<< "$cron_content"
  done

  if ((${#affected_owners[@]} == 0)); then
    if ((read_errors == 0)); then
      printf '%s\n' "${MSG[site_php.cron_none]}"
    fi
    return 0
  fi
  echo
  if cli_bin="$(get_site_php_bin "$site_name")"; then
    printf "${MSG[site_php.cron_cli]}\n" "${GREEN}$cli_bin${WHITE}"
  else
    printf "${MSG[site_php.cron_no_cli]}\n" "${YELLOW}$selected_php${WHITE}"
  fi
  printf '%s\n' "${MSG[site_php.cron_review]}"
  for owner in "${affected_owners[@]}"; do
    menu_items+=("$(printf "${MSG[site_php.cron_open]}" "$owner")")
  done
  menu_items+=("${MSG[common.continue]}")
  while true; do
    choice=0
    vertical_menu current 2 0 60 "default=${#affected_owners[@]}" "${menu_items[@]}" || choice=$?
    ((choice < ${#affected_owners[@]})) || return 0
    owner="${affected_owners[$choice]}"
    if ! crontab -e -u "$owner"; then
      printf "${MSG[site_php.cron_edit_failed]}\n" "${YELLOW}$owner${WHITE}"
    fi
  done
}

function change_php_version() {
  local site_name="$1" path="$2" username php_version selected_php php_mode
  local pool_file pending_pool="" disabled_www="" suffix conf_file rc=0
  local -a changed_files=()

  site_php_user "$path" username || return 1
  if [[ -z "$site_name" || "$site_name" == */* || ! -f "/etc/httpd/conf.d/$site_name.conf" ]]; then
    printf "${MSG[site_php.missing]}\n" "${RED}$site_name${WHITE}"
    printf '%s\n' "${MSG[common.no_changes]}"
    return 1
  fi
  if ! php_version="$(get_site_php_version "$site_name")"; then
    printf "${MSG[site_php.unavailable]}\n" "${YELLOW}$site_name${WHITE}"
    printf '%s\n' "${MSG[common.no_changes]}"
    return 1
  fi

  printf "\n${MSG[site_php.current]}\n" "${GREEN}$site_name${WHITE}" "${GREEN}$php_version${WHITE}"
  select_site_php_version selected_php || rc=$?
  if ((rc != 0)); then
    printf '%s\n' "${MSG[common.no_changes]}"
    ((rc == 2)) && return 0
    return 1
  fi

  pool_file="/etc/opt/remi/${selected_php}/php-fpm.d/${username}.conf"
  if [[ ! -f "$pool_file" ]]; then
    select_site_php_mode "$username" php_mode || return 0
    create_php_fpm_pool "$selected_php" "$username" "$php_mode" disabled_www || return 1
    if site_php_confirm_restart "$selected_php"; then
      if ! site_php_check_fpm "$selected_php" || ! site_php_restart_fpm "$selected_php"; then
        rollback_site_php_pool "$pool_file" "$disabled_www"
        return 1
      fi
      disabled_www=""
    else
      pending_pool="$pool_file"
      printf "${MSG[site_php.restart_later]}\n" "${YELLOW}$selected_php-php-fpm${WHITE}"
    fi
  else
    disable_site_php_default "${pool_file%/*}" disabled_www || return 1
  fi

  for suffix in '' -ssl -le-ssl -selectel-ssl; do
    conf_file="/etc/httpd/conf.d/${site_name}${suffix}.conf"
    if ! update_site_php_conf "$conf_file" "$selected_php" changed_files; then
      printf "${MSG[site_php.update_failed]}\n" "${RED}$conf_file${WHITE}"
      rollback_site_php_configs "${changed_files[@]}"
      rollback_site_php_pool "$pending_pool" "$disabled_www"
      return 1
    fi
  done

  if site_php_confirm_reload "$site_name"; then
    if ! site_php_check_apache || ! site_php_reload_apache; then
      rollback_site_php_configs "${changed_files[@]}"
      rollback_site_php_pool "$pending_pool" "$disabled_www"
      return 1
    fi
  else
    printf '%s\n' "${MSG[site_php.reload_later]}"
  fi
  if [[ "$selected_php" != "$php_version" ]]; then
    check_site_php_cron "$site_name" "$path" "$username" "$selected_php" || return 1
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  status=0
  change_php_version "${1:-}" "${2:-}" || status=$?
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  exit "$status"
fi
