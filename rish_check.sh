#!/usr/bin/env bash

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'
CYAN=$'\033[0;36m'

MODE="check"
ASSUME_YES=0
SILENT=0
SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
source "${SCRIPT_DIR}/windows.sh"
source "${SCRIPT_DIR}/php_helpers.sh"
source "${SCRIPT_DIR}/scripts/ssh_authentication.sh"
source "${SCRIPT_DIR}/scripts/cron_access.sh"
TEMPLATE_DIR="${SCRIPT_DIR}/templates"
NOINDEX_TEMPLATE="${TEMPLATE_DIR}/apache-noindex.html"
DEFAULT_NOINDEX_TEMPLATE="${TEMPLATE_DIR}/default-apache-noindex.html"
WWW_TEMPLATE="${TEMPLATE_DIR}/php-fpm-www.conf.template"
DEFAULT_VHOST_TEMPLATE="${TEMPLATE_DIR}/000-default.conf"
DEFAULT_SSL_VHOST_TEMPLATE="${TEMPLATE_DIR}/000-default-ssl.conf"
HTTPD_TMPFILES_VENDOR="/usr/lib/tmpfiles.d/httpd.conf"
HTTPD_TMPFILES_OVERRIDE="/etc/tmpfiles.d/httpd.conf"
RISH_SELECTEL_CERT_SYNC_SERVICE="rish-selectel-certificates-sync.service"
RISH_SELECTEL_CERT_SYNC_TIMER="rish-selectel-certificates-sync.timer"
CERTBOT_RENEW_SERVICE="certbot-renew.service"
CERTBOT_RENEW_TIMER="certbot-renew.timer"

declare -a ISSUE_MESSAGES=()
declare -a ISSUE_FIXES=()
declare -a ISSUE_ARGS=()
declare -a ERRORS=()
declare -A REFERENCED_POOLS=()
declare -A REFERENCED_POOL_FILES=()
declare -A PHP_FPM_RESTART_REQUIRED=()
APACHE_RESTART_REQUIRED=0

usage() {
  printf '%s\n' "${MSG[common.usage]}"
  printf '  %s %-10s %s\n' \
    "$SCRIPT_NAME" ''          "${MSG[check.usage.report]}" \
    "$SCRIPT_NAME" silent      "${MSG[check.usage.silent]}" \
    "$SCRIPT_NAME" fix         "${MSG[check.usage.fix]}" \
    "$SCRIPT_NAME" 'fix --yes' "${MSG[check.usage.yes]}"
}

log() {
  [[ "$SILENT" -eq 1 ]] && return
  printf '%s\n' "$*"
}

log_msg() {
  [[ "$SILENT" -eq 1 ]] && return
  printf -- "${MSG[$1]}\n" "${@:2}"
}

highlight_path_file() {
  local path="$1"
  local dir="${path%/*}"
  local file="${path##*/}"

  if [[ "$dir" == "$path" ]]; then
    echo "${YELLOW}${file}${WHITE}"
  else
    echo "${dir}/${YELLOW}${file}${WHITE}"
  fi
}

highlight_path_list_files() {
  local list="$1"
  local item
  local out=""
  local -a items

  IFS=',' read -ra items <<< "$list"
  for item in "${items[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    if [[ -n "$out" ]]; then
      out+=", "
    fi
    out+="$(highlight_path_file "$item")"
  done
  echo "$out"
}

add_issue() {
  # Translation arguments follow the action and its original, untranslated input.
  local message
  printf -v message -- "${MSG[$1]}" "${@:4}"
  ISSUE_MESSAGES+=("$message")
  ISSUE_FIXES+=("${2:-}")
  ISSUE_ARGS+=("${3:-}")
}

add_error() {
  local message
  printf -v message -- "${MSG[$1]}" "${@:2}"
  ERRORS+=("$message")
}

mark_apache_restart_required() {
  local fix_action="$1"
  local fix_arg="$2"
  local target_file

  case "$fix_action" in
    fix_template_file)
      target_file="${fix_arg#*|}"
      [[ "$target_file" == /etc/httpd/conf.d/* ]] && APACHE_RESTART_REQUIRED=1
      ;;
    fix_remove_file|fix_disable_file|fix_ssl_protocols)
      [[ "$fix_arg" == /etc/httpd/conf.d/* ]] && APACHE_RESTART_REQUIRED=1
      ;;
  esac
}

mark_php_fpm_restart_required() {
  local fix_action="$1"
  local fix_arg="$2"
  local target_file
  local php_version

  case "$fix_action" in
    fix_pool_upload_tmp)
      target_file="${fix_arg%%|*}"
      ;;
    fix_www_template)
      php_version="${fix_arg%%|*}"
      ;;
    fix_disable_file)
      target_file="$fix_arg"
      ;;
    fix_php_fpm_systemd_conf)
      php_version="$fix_arg"
      ;;
  esac

  if [[ -z "${php_version:-}" && -n "${target_file:-}" ]]; then
    php_version="$(echo "$target_file" | sed -n 's|^/etc/opt/remi/\(php[0-9][0-9]\)/php-fpm\.d/.*|\1|p')"
  fi

  if [[ "${php_version:-}" =~ ^php[0-9][0-9]$ ]]; then
    PHP_FPM_RESTART_REQUIRED["$php_version"]=1
  fi
}

rollback_php_fpm_check_change() {
  local php_version="$1"
  local restart_service="$2"

  if ! rollback_php_fpm_systemd_conf "$php_version"; then
    log_msg common.fpm.rollback_failed "${RED}${php_version}-php-fpm${WHITE}"
    return 1
  fi
  if ! systemctl daemon-reload; then
    log_msg common.fpm.rollback_reload_failed "${RED}${php_version}-php-fpm${WHITE}"
    return 1
  fi

  if [[ "$restart_service" -eq 1 ]]; then
    if ! systemctl restart "${php_version}-php-fpm"; then
      log_msg common.fpm.rollback_start_failed "${RED}${php_version}-php-fpm${WHITE}"
      return 1
    fi
    log_msg common.fpm.rollback_started "${YELLOW}${php_version}-php-fpm${WHITE}"
  else
    log_msg common.fpm.rollback_done "${YELLOW}${php_version}-php-fpm${WHITE}"
  fi
}

rollback_pending_php_fpm_systemd_changes() {
  local php_version
  local status=0

  for php_version in "${!PHP_FPM_SYSTEMD_ROLLBACK_PREPARED[@]}"; do
    rollback_php_fpm_check_change "$php_version" 0 || status=1
  done
  return "$status"
}

restart_required_php_fpm() {
  local php_version
  local fpm_binary
  local output
  local status=0

  [[ "${#PHP_FPM_RESTART_REQUIRED[@]}" -gt 0 ]] || return 0
  [[ "$SILENT" -eq 1 ]] && return 0

  log
  log_msg check.web.fpm_restart "${YELLOW}PHP-FPM${WHITE}"

  while IFS= read -r php_version; do
    [[ -n "$php_version" ]] || continue
    fpm_binary="/opt/remi/${php_version}/root/usr/sbin/php-fpm"

    if [[ ! -x "$fpm_binary" ]]; then
      log_msg check.web.fpm_binary_missing "${RED}${php_version}-php-fpm${WHITE}" "$fpm_binary"
      if php_fpm_systemd_rollback_is_prepared "$php_version"; then
        rollback_php_fpm_check_change "$php_version" 0 || status=1
      fi
      status=1
      continue
    fi

    output="$("$fpm_binary" -t 2>&1)"
    if [[ "$?" -ne 0 ]]; then
      log_msg common.fpm.invalid "${RED}${php_version}-php-fpm${WHITE}"
      printf '%s\n' "$output"
      if php_fpm_systemd_rollback_is_prepared "$php_version"; then
        rollback_php_fpm_check_change "$php_version" 0 || status=1
      fi
      status=1
      continue
    fi

    if systemctl restart "${php_version}-php-fpm"; then
      if commit_php_fpm_systemd_conf "$php_version"; then
        log_msg common.fpm.restarted "${GREEN}${php_version}-php-fpm${WHITE}"
      else
        log_msg common.fpm.cleanup_failed "${YELLOW}${php_version}-php-fpm${WHITE}"
        status=1
      fi
    else
      log_msg common.fpm.restart_failed "${RED}${php_version}-php-fpm${WHITE}"
      if php_fpm_systemd_rollback_is_prepared "$php_version"; then
        log_msg common.fpm.rollback "${YELLOW}${php_version}-php-fpm${WHITE}"
        rollback_php_fpm_check_change "$php_version" 1 || status=1
      fi
      status=1
    fi
  done < <(printf '%s\n' "${!PHP_FPM_RESTART_REQUIRED[@]}" | sort -r)

  return "$status"
}

reload_required_apache() {
  local choice

  [[ "$APACHE_RESTART_REQUIRED" -eq 1 ]] || return 0
  [[ "$SILENT" -eq 1 ]] && return 0

  log
  if [[ "$ASSUME_YES" -eq 1 ]]; then
    log_msg check.web.apache_apply "${YELLOW}Apache${WHITE}"
  else
    echo
    log_msg check.web.apache_changed "${YELLOW}Apache${WHITE}"
    log_msg check.web.apache_reload
    log_msg check.web.apache_now
    vertical_menu "current" 2 0 13 "${MSG[common.yes]}" "${MSG[common.no]}"
    choice=$?
    if [[ "$choice" -ne 0 ]]; then
      log_msg check.web.apache_pending "${YELLOW}Apache${WHITE}"
      log_msg check.web.apache_later "${CYAN}MC${WHITE}" "${MSG[server.menu.apache]}"
      return 0
    fi
  fi

  if systemctl reload httpd; then
    log_msg check.web.apache_reloaded "${GREEN}Apache${WHITE}"
    return 0
  fi

  log_msg check.web.apache_failed "${RED}Apache${WHITE}"
  log_msg check.web.apache_status "${CYAN}MC${WHITE}" "${MSG[server.menu.apache]}"
  return 1
}

reset_state() {
  ISSUE_MESSAGES=()
  ISSUE_FIXES=()
  ISSUE_ARGS=()
  ERRORS=()
  REFERENCED_POOLS=()
  REFERENCED_POOL_FILES=()
}

check_prerequisites() {
  if [[ ! -f "$NOINDEX_TEMPLATE" ]]; then
    if [[ ! -f "$DEFAULT_NOINDEX_TEMPLATE" ]]; then
      add_error check.web.template_reinstall "$DEFAULT_NOINDEX_TEMPLATE"
    elif ! install -m 644 "$DEFAULT_NOINDEX_TEMPLATE" "$NOINDEX_TEMPLATE"; then
      add_error check.web.template_failed "$NOINDEX_TEMPLATE"
    fi
  fi

  [[ -f "$WWW_TEMPLATE" ]] || add_error check.web.template_missing "$WWW_TEMPLATE"
  [[ -f "$DEFAULT_VHOST_TEMPLATE" ]] || add_error check.web.template_missing "$DEFAULT_VHOST_TEMPLATE"
  [[ -f "$DEFAULT_SSL_VHOST_TEMPLATE" ]] || add_error check.web.template_missing "$DEFAULT_SSL_VHOST_TEMPLATE"

}

render_www_template() {
  local php_version="$1"
  sed "s/{{PHP_VERSION}}/${php_version}/g" "$WWW_TEMPLATE"
}

www_conf_matches_template() {
  local php_version="$1"
  local conf_file="$2"

  [[ -f "$conf_file" ]] || return 1
  render_www_template "$php_version" | cmp -s - "$conf_file"
}

write_www_conf() {
  local php_version="$1"
  local conf_file="$2"
  local tmp_file="${conf_file}.rish-tmp.$$"

  render_www_template "$php_version" > "$tmp_file" || return 1

  if [[ -f "$conf_file" ]]; then
    mv -f "$conf_file" "${conf_file}.old" || return 1
    log_msg check.web.saved "${YELLOW}${conf_file}${WHITE}" "${YELLOW}${conf_file}.old${WHITE}"
  fi

  mv "$tmp_file" "$conf_file"
}

write_template_file() {
  local template_file="$1"
  local target_file="$2"
  local tmp_file="${target_file}.rish-tmp.$$"

  install -m 644 "$template_file" "$tmp_file" || return 1

  if [[ -f "$target_file" ]]; then
    mv -f "$target_file" "${target_file}.old" || return 1
    log_msg check.web.saved "${YELLOW}${target_file}${WHITE}" "${YELLOW}${target_file}.old${WHITE}"
  fi

  mv "$tmp_file" "$target_file"
}

httpd_vendor_manages_var_www() {
  [[ -f "$HTTPD_TMPFILES_VENDOR" ]] || return 1
  awk '$1 == "d" && $2 == "/var/www" { found=1 } END { exit !found }' "$HTTPD_TMPFILES_VENDOR"
}

render_httpd_tmpfiles_override() {
  awk '$1 == "d" && $2 == "/var/www" { $3="751"; $4="root"; $5="root" } { print }' "$HTTPD_TMPFILES_VENDOR"
}

httpd_tmpfiles_override_matches() {
  [[ -f "$HTTPD_TMPFILES_OVERRIDE" ]] || return 1
  render_httpd_tmpfiles_override | cmp -s - "$HTTPD_TMPFILES_OVERRIDE"
}

write_httpd_tmpfiles_override() {
  local tmp_file="${HTTPD_TMPFILES_OVERRIDE}.rish-tmp.$$"

  if ! httpd_vendor_manages_var_www; then
    rm -f "$HTTPD_TMPFILES_OVERRIDE"
    return 0
  fi

  install -d -m 755 /etc/tmpfiles.d || return 1
  render_httpd_tmpfiles_override > "$tmp_file" || return 1
  install -m 644 "$tmp_file" "$HTTPD_TMPFILES_OVERRIDE" || return 1
  rm -f "$tmp_file"
  systemd-tmpfiles --create "$HTTPD_TMPFILES_OVERRIDE"
}

collect_referenced_pools() {
  local conf_file
  local socket_path
  local socket_rest
  local php_version
  local user_name

  shopt -s nullglob
  for conf_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$conf_file" ]] || continue
    [[ "${conf_file##*/}" =~ ^php[0-9][0-9]-php\.conf$ ]] && continue
    while IFS= read -r socket_path; do
      socket_rest="${socket_path#*/remi/}"
      php_version="${socket_rest%%/*}"
      user_name="${socket_path##*/}"
      user_name="${user_name%.sock}"
      [[ "$php_version" =~ ^php[0-9][0-9]$ && -n "$user_name" ]] || continue
      REFERENCED_POOLS["${php_version}:${user_name}"]=1
      if [[ -z "${REFERENCED_POOL_FILES["${php_version}:${user_name}"]:-}" ]]; then
        REFERENCED_POOL_FILES["${php_version}:${user_name}"]="$conf_file"
      else
        REFERENCED_POOL_FILES["${php_version}:${user_name}"]+=", ${conf_file}"
      fi
    done < <(grep -hoE '/var/opt/remi/php[0-9][0-9]/run/php-fpm/[^"|[:space:]]+\.sock' "$conf_file" 2>/dev/null || true)
  done
  shopt -u nullglob
}

check_var_www() {
  local owner
  local perm
  local user_dir
  local user_name
  local expected_owner

  if [[ ! -d /var/www ]]; then
    add_issue common.folder_missing "fix_var_www_root" "" /var/www
    return
  fi

  owner="$(stat -c '%U:%G' /var/www 2>/dev/null)" || add_error check.web.owner_failed /var/www
  perm="$(stat -c '%a' /var/www 2>/dev/null)" || add_error check.web.permissions_failed /var/www

  [[ "$owner" == "root:root" ]] || add_issue check.web.owner "fix_chown" "/var/www|root:root" /var/www "$owner" root:root
  [[ "$perm" == "751" ]] || add_issue check.web.permissions "fix_chmod" "/var/www|751" /var/www "$perm" 751

  shopt -s nullglob
  for user_dir in /var/www/*; do
    [[ -d "$user_dir" ]] || continue
    user_name="$(basename "$user_dir")"
    case "$user_name" in
      html|cgi-bin)
        continue
        ;;
    esac

    if ! id "$user_name" >/dev/null 2>&1; then
      add_issue check.web.user_missing "" "" "$user_dir" "$user_name"
    fi

    if ! getent group "$user_name" >/dev/null 2>&1; then
      add_issue check.web.group_missing "" "" "$user_dir" "$user_name"
    fi

    expected_owner="root:${user_name}"
    owner="$(stat -c '%U:%G' "$user_dir" 2>/dev/null)" || add_error check.web.owner_failed "$user_dir"
    perm="$(stat -c '%a' "$user_dir" 2>/dev/null)" || add_error check.web.permissions_failed "$user_dir"

    [[ "$owner" == "$expected_owner" ]] || add_issue check.web.owner "fix_chown" "${user_dir}|${expected_owner}" "$user_dir" "$owner" "$expected_owner"
    [[ "$perm" == "750" ]] || add_issue check.web.permissions "fix_chmod" "${user_dir}|750" "$user_dir" "$perm" 750

    check_user_tmp_dir "$user_name"
  done
  shopt -u nullglob
}

check_httpd_tmpfiles_override() {
  if httpd_vendor_manages_var_www; then
    if ! httpd_tmpfiles_override_matches; then
      add_issue check.web.tmpfiles "fix_httpd_tmpfiles_override" "" "$(highlight_path_file "$HTTPD_TMPFILES_OVERRIDE")"
    fi
  elif [[ -f "$HTTPD_TMPFILES_OVERRIDE" ]]; then
    add_issue check.web.tmpfiles_obsolete "fix_httpd_tmpfiles_override" "" "$(highlight_path_file "$HTTPD_TMPFILES_OVERRIDE")"
  fi
}

check_cron_allow() {
  if ! cron_allow_is_secure; then
    add_issue check.web.cron_allow "fix_cron_allow" "" "$(highlight_path_file "$RISH_CRON_ALLOW_FILE")" "${YELLOW}root${WHITE}" "${YELLOW}root:root${WHITE}" 644
  fi
}

check_legacy_backup_cron() {
  if legacy_backup_cron_is_active; then
    add_issue check.web.cron_legacy "" "" "${YELLOW}root${WHITE}" "$(highlight_path_file /root/rish/backup.sh)" "$(highlight_path_file /root/rish/backup2.sh) auto"
  fi
}

check_backup_identity_exports() {
  local identity_file
  local first_line
  local last_line
  local key_summary

  shopt -s nullglob
  for identity_file in /root/*.age; do
    [[ -f "$identity_file" && ! -L "$identity_file" ]] || continue
    IFS= read -r first_line < "$identity_file" || continue
    [[ "$first_line" == "-----BEGIN AGE ENCRYPTED FILE-----" ]] || continue
    last_line="$(tail -n 1 -- "$identity_file" 2>/dev/null)" || continue
    [[ "$last_line" == "-----END AGE ENCRYPTED FILE-----" ]] || continue
    add_issue check.web.backup_key "" "" "$(highlight_path_file "$identity_file")"
  done
  for identity_file in /root/*; do
    [[ -f "$identity_file" && ! -L "$identity_file" ]] || continue
    IFS= read -r first_line < "$identity_file" || continue
    case "$first_line" in
      "-----BEGIN OPENSSH PRIVATE KEY-----"|"-----BEGIN RSA PRIVATE KEY-----"|"-----BEGIN PRIVATE KEY-----"|"-----BEGIN ENCRYPTED PRIVATE KEY-----")
        key_summary="$(LC_ALL=C ssh-keygen -lf "$identity_file" 2>/dev/null)" || continue
        if [[ "$key_summary" == *" (ED25519)" || "$key_summary" == *" (RSA)" ]]; then
          add_issue check.web.private_key "" "" "$(highlight_path_file "$identity_file")"
        fi
        ;;
    esac
  done
  shopt -u nullglob
}

check_user_tmp_dir() {
  local user_name="$1"
  local tmp_dir="/var/www/${user_name}/tmp"
  local owner
  local perm

  if [[ ! -d "$tmp_dir" ]]; then
    add_issue common.folder_missing "fix_user_tmp" "$user_name" "$tmp_dir"
    return
  fi

  owner="$(stat -c '%U:%G' "$tmp_dir" 2>/dev/null)" || add_error check.web.owner_failed "$tmp_dir"
  perm="$(stat -c '%a' "$tmp_dir" 2>/dev/null)" || add_error check.web.permissions_failed "$tmp_dir"

  [[ "$owner" == "${user_name}:${user_name}" ]] || add_issue check.web.owner "fix_chown" "${tmp_dir}|${user_name}:${user_name}" "$tmp_dir" "$owner" "${user_name}:${user_name}"
  [[ "$perm" == "755" ]] || add_issue check.web.permissions "fix_chmod" "${tmp_dir}|755" "$tmp_dir" "$perm" 755
}

check_noindex() {
  local target="/usr/share/httpd/noindex/index.html"

  if [[ ! -f "$target" ]]; then
    add_issue common.file_missing "fix_noindex" "" "$(highlight_path_file "$target")"
    return
  fi

  if ! cmp -s "$NOINDEX_TEMPLATE" "$target"; then
    add_issue check.web.template_diff "fix_noindex" "" "$(highlight_path_file "$target")"
  fi
}

check_apache_conf_files() {
  local conf_file
  local default_vhost="/etc/httpd/conf.d/000-default.conf"
  local default_ssl_vhost="/etc/httpd/conf.d/000-default-ssl.conf"

  if [[ -f /etc/httpd/conf.d/autoindex.conf ]]; then
    add_issue check.web.icons "fix_remove_file" "/etc/httpd/conf.d/autoindex.conf" /icons/ /etc/httpd/conf.d/autoindex.conf
  fi

  if [[ ! -f "$default_vhost" ]]; then
    add_issue common.file_missing "fix_template_file" "${DEFAULT_VHOST_TEMPLATE}|${default_vhost}" "$(highlight_path_file "$default_vhost")"
  elif ! cmp -s "$DEFAULT_VHOST_TEMPLATE" "$default_vhost"; then
    add_issue check.web.template_diff "fix_template_file" "${DEFAULT_VHOST_TEMPLATE}|${default_vhost}" "$(highlight_path_file "$default_vhost")"
  fi

  if [[ ! -f "$default_ssl_vhost" ]]; then
    add_issue common.file_missing "fix_template_file" "${DEFAULT_SSL_VHOST_TEMPLATE}|${default_ssl_vhost}" "$(highlight_path_file "$default_ssl_vhost")"
  elif ! cmp -s "$DEFAULT_SSL_VHOST_TEMPLATE" "$default_ssl_vhost"; then
    add_issue check.web.template_diff "fix_template_file" "${DEFAULT_SSL_VHOST_TEMPLATE}|${default_ssl_vhost}" "$(highlight_path_file "$default_ssl_vhost")"
  fi

  shopt -s nullglob
  for conf_file in /etc/httpd/conf.d/php[0-9][0-9]-php.conf; do
    if grep -qE 'SetHandler "proxy:unix:/var/opt/remi/php[0-9][0-9]/run/php-fpm/www\.sock\|fcgi://localhost"' "$conf_file"; then
      add_issue check.web.remi_socket "fix_disable_file" "$conf_file" "$(highlight_path_file "$conf_file")"
    else
      add_issue check.web.remi_conf "fix_disable_file" "$conf_file" "$(highlight_path_file "$conf_file")"
    fi
  done
  shopt -u nullglob
}

check_apache_ssl_conf() {
  local ssl_conf="/etc/httpd/conf.d/ssl.conf"

  [[ -f "$ssl_conf" ]] || return

  if ! grep -qE '^[[:space:]]*Protocols[[:space:]]+h2[[:space:]]+http/1\.1[[:space:]]*$' "$ssl_conf"; then
    add_issue check.web.ssl_protocols "fix_ssl_protocols" "$ssl_conf" "$ssl_conf" 'Protocols h2 http/1.1'
  fi
}

check_vhost_handlers() {
  local key
  local php_version
  local user_name
  local pool_file
  local source_files

  for key in "${!REFERENCED_POOLS[@]}"; do
    php_version="${key%%:*}"
    user_name="${key#*:}"
    pool_file="/etc/opt/remi/${php_version}/php-fpm.d/${user_name}.conf"
    source_files="${REFERENCED_POOL_FILES[$key]:-${MSG[check.web.unknown_conf]}}"
    if [[ ! -x "/opt/remi/${php_version}/root/usr/sbin/php-fpm" ]]; then
      add_issue check.web.pool_unavailable "" "" "$(highlight_path_list_files "$source_files")" \
        "$(highlight_path_file "$pool_file")" "${YELLOW}${php_version}-php-fpm${WHITE}"
    fi
    if [[ ! -f "$pool_file" ]]; then
      add_issue check.web.pool_missing "" "" "$(highlight_path_list_files "$source_files")" "$(highlight_path_file "$pool_file")"
    fi
  done
}

count_user_pools() {
  local php_fpm_dir="$1"
  local pool_file
  local count=0

  shopt -s nullglob
  for pool_file in "${php_fpm_dir}"/*.conf; do
    [[ "$(basename "$pool_file")" == "www.conf" ]] && continue
    count=$((count + 1))
  done
  shopt -u nullglob

  echo "$count"
}

check_php_fpm() {
  local php_dir
  local php_version
  local php_fpm_dir
  local pool_file
  local pool_base
  local user_name
  local expected_listen
  local user_pool_count
  local www_conf
  local key

  shopt -s nullglob
  for php_dir in /etc/opt/remi/php[0-9][0-9]; do
    [[ -d "$php_dir" ]] || continue
    php_version="$(basename "$php_dir")"
    php_fpm_dir="${php_dir}/php-fpm.d"
    [[ -d "$php_fpm_dir" ]] || continue

    # После удаления пакетов Remi могут остаться созданные RISH пулы.
    # Ссылки сайтов на эту версию уже показаны в check_vhost_handlers.
    if [[ ! -x "/opt/remi/${php_version}/root/usr/sbin/php-fpm" ]]; then
      for pool_file in "$php_fpm_dir"/*.conf; do
        pool_base="${pool_file##*/}"
        [[ -f "$pool_file" && "$pool_base" != www.conf ]] || continue
        key="${php_version}:${pool_base%.conf}"
        [[ -z "${REFERENCED_POOLS[$key]:-}" ]] || continue
        if [[ -e "$pool_file.bak" || -L "$pool_file.bak" ]]; then
          add_issue check.web.pool_backup_exists "" "" "$(highlight_path_file "$pool_file")" "$(highlight_path_file "$pool_file.bak")"
        else
          add_issue check.web.pool_orphan "fix_disable_orphan_pool" "$pool_file" \
            "${YELLOW}${php_version}-php-fpm${WHITE}" "$(highlight_path_file "$pool_file")"
        fi
      done
      continue
    fi

    user_pool_count="$(count_user_pools "$php_fpm_dir")"
    www_conf="${php_fpm_dir}/www.conf"

    if [[ "$user_pool_count" -gt 0 ]]; then
      if [[ -f "$www_conf" ]]; then
        add_issue check.web.default_active "fix_disable_file" "$www_conf" "$(highlight_path_file "$www_conf")"
      fi
    else
      if [[ ! -f "$www_conf" ]]; then
        add_issue check.web.default_missing "fix_www_template" "${php_version}|${www_conf}" "$php_version" "$(highlight_path_file "$www_conf")"
      elif ! www_conf_matches_template "$php_version" "$www_conf"; then
        add_issue check.web.default_diff "fix_www_template" "${php_version}|${www_conf}" "$(highlight_path_file "$www_conf")"
      fi
    fi

    for pool_file in "${php_fpm_dir}"/*.conf; do
      pool_base="$(basename "$pool_file")"
      [[ "$pool_base" == "www.conf" ]] && continue
      user_name="${pool_base%.conf}"
      key="${php_version}:${user_name}"
      expected_listen="/var/opt/remi/${php_version}/run/php-fpm/${user_name}.sock"

      if [[ -z "${REFERENCED_POOLS[$key]:-}" ]]; then
        add_issue check.web.pool_unused "fix_disable_file" "$pool_file" "$(highlight_path_file "$pool_file")"
        continue
      fi

      if ! id "$user_name" >/dev/null 2>&1; then
        add_issue check.web.pool_user_missing "" "" "$(highlight_path_file "$pool_file")" "$user_name"
      fi

      if [[ ! -d "/var/www/${user_name}" ]]; then
        add_issue check.web.pool_dir_missing "" "" "$(highlight_path_file "$pool_file")" "/var/www/${user_name}"
      fi

      if ! grep -qE '^[[:space:]]*php_value\[upload_tmp_dir\][[:space:]]*=[[:space:]]*/var/www/'"${user_name}"'/tmp[[:space:]]*$' "$pool_file"; then
        add_issue check.web.pool_tmp_missing "fix_pool_upload_tmp" "${pool_file}|${user_name}" "$(highlight_path_file "$pool_file")" "php_value[upload_tmp_dir] = /var/www/${user_name}/tmp"
      fi

      if ! grep -qE '^[[:space:]]*listen[[:space:]]*=[[:space:]]*'"${expected_listen}"'[[:space:]]*$' "$pool_file"; then
        add_issue check.web.pool_listen "" "" "$(highlight_path_file "$pool_file")" "$expected_listen"
      fi
    done
  done
  shopt -u nullglob
}

check_php_fpm_systemd_policy() {
  local installed_versions
  local php_version
  local conf_file
  local orphan_dir
  local found

  installed_versions="$(get_installed_php_versions)"

  while IFS= read -r php_version; do
    [[ -n "$php_version" ]] || continue
    conf_file="$(php_fpm_systemd_conf_path "$php_version")" || continue

    if [[ ! -f "$conf_file" ]]; then
      add_issue check.web.systemd_missing "fix_php_fpm_systemd_conf" "$php_version" "${YELLOW}${php_version}-php-fpm${WHITE}" "$(highlight_path_file "$conf_file")"
    elif ! php_fpm_systemd_conf_matches "$php_version"; then
      add_issue check.web.systemd_diff "fix_php_fpm_systemd_conf" "$php_version" "$(highlight_path_file "$conf_file")"
    elif ! php_fpm_systemd_security_is_effective "$php_version"; then
      add_issue check.web.systemd_inactive "fix_php_fpm_systemd_conf" "$php_version" "${YELLOW}${php_version}-php-fpm${WHITE}"
    fi
  done <<< "$installed_versions"

  shopt -s nullglob
  for orphan_dir in /etc/systemd/system/php[0-9][0-9]-php-fpm.service.d; do
    [[ -d "$orphan_dir" ]] || continue
    php_version="$(basename "$orphan_dir" | grep -oE '^php[0-9]{2}')"
    found=0
    if grep -qxF "$php_version" <<< "$installed_versions"; then
      found=1
    fi
    if [[ "$found" -eq 0 ]]; then
      add_issue check.web.systemd_orphan "fix_remove_php_fpm_restart_dir" "$orphan_dir" "$orphan_dir"
    fi
  done
  shopt -u nullglob
}

check_hotlist() {
  local expected_hotlist comparison
  local hotlist_file="${HOME}/.config/mc/hotlist"

  if [[ ! -f "$hotlist_file" ]]; then
    add_issue check.hotlist.missing "fix_hotlist" "" "$hotlist_file"
    return
  fi

  expected_hotlist="$(mktemp)" || {
    add_error check.hotlist.temp_failed
    return
  }

  source "${SCRIPT_DIR}/create_hotlist.sh" || {
    rm -f "$expected_hotlist"
    add_error check.hotlist.load_failed
    return
  }

  if ! create_hotlist "$expected_hotlist"; then
    rm -f "$expected_hotlist"
    add_error check.hotlist.generate_failed
    return
  fi

  # Убираем подписи только из корректных строк GROUP и ENTRY.
  if ! comparison="$(awk '
    /^[[:space:]]*GROUP[[:space:]]+"([^"\\]|\\.)*"[[:space:]]*$/ ||
    /^[[:space:]]*ENTRY[[:space:]]+"([^"\\]|\\.)*"[[:space:]]+URL[[:space:]]+"([^"\\]|\\.)*"[[:space:]]*$/ {
      sub(/"([^"\\]|\\.)*"/, "\"\"")
    }
    FILENAME == ARGV[1] {
      expected[FNR] = $0
      expected_count++
      next
    }
    {
      if (expected[FNR] != $0) different = 1
      actual_count++
    }
    END {
      print (different || expected_count != actual_count) ? "different" : "same"
    }
  ' "$expected_hotlist" "$hotlist_file")"; then
    add_error check.hotlist.compare_failed "$hotlist_file"
  elif [[ "$comparison" == different ]]; then
    add_issue check.hotlist.outdated "fix_hotlist" ""
  fi

  rm -f "$expected_hotlist"
}

check_apache_configtest() {
  local output
  local status

  if command -v apachectl >/dev/null 2>&1; then
    output="$(apachectl configtest 2>&1)"
    status=$?
    if grep -q 'AH01882' <<< "$output"; then
      log_msg check.web.configtest Apache "${RED}${MSG[check.web.ssl_incompatible]}${WHITE}"
      log
      printf '%s\n' "$output"
      log
      return 1
    elif [[ "$status" -eq 0 ]]; then
      log_msg check.web.configtest Apache "${GREEN}${MSG[check.web.config_ok]}${WHITE}"
    else
      log_msg check.web.configtest Apache "${RED}${MSG[common.error]}${WHITE}"
      log
      printf '%s\n' "$output"
      log
      return 1
    fi
  fi
}

check_php_fpm_configtests() {
  local php_dir
  local php_version
  local fpm_binary
  local output
  local status=0

  shopt -s nullglob
  for php_dir in /etc/opt/remi/php[0-9][0-9]; do
    [[ -d "$php_dir" ]] || continue
    php_version="$(basename "$php_dir")"
    fpm_binary="/opt/remi/${php_version}/root/usr/sbin/php-fpm"
    [[ -x "$fpm_binary" ]] || continue
    output="$("$fpm_binary" -t 2>&1)"
    if [[ "$?" -eq 0 ]]; then
      log_msg check.web.configtest "${php_version}-php-fpm" "${GREEN}${MSG[check.web.config_ok]}${WHITE}"
    else
      log_msg check.web.configtest "${php_version}-php-fpm" "${RED}${MSG[common.error]}${WHITE}"
      log
      printf '%s\n' "$output"
      log
      status=1
    fi
  done
  shopt -u nullglob
  return "$status"
}

hostname_site_names() {
  local file
  local -a files=()
  for file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$file" ]] && files+=("$file")
  done
  ((${#files[@]})) || return 0
  awk '
    { sub(/#.*/, "") }
    tolower($0) ~ /^[[:space:]]*<virtualhost[[:space:]]/ { inside = 1; next }
    tolower($0) ~ /^[[:space:]]*<\/virtualhost>/ { inside = 0 }
    inside && (tolower($1) == "servername" || tolower($1) == "serveralias") {
      for (i = 2; i <= NF; i++) {
        name = tolower($i)
        gsub(/^"|"$/, "", name)
        sub(/^https?:\/\//, "", name)
        sub(/:[0-9]+$/, "", name)
        sub(/\.$/, "", name)
        # A catch-all virtual host does not identify specific DNS names.
        if (name == "*") continue
        print FILENAME "\t" name
      }
    }
  ' "${files[@]}"
}

hostname_site_conflicts() {
  local name="${1,,}" file pattern names
  names="$(hostname_site_names)" || return 1
  while IFS=$'\t' read -r file pattern; do
    [[ -n "$pattern" ]] || continue
    # shellcheck disable=SC2053 # Apache ServerAlias may contain wildcards.
    if [[ "${name%.}" == $pattern ]]; then
      printf '%s (%s)\n' "$pattern" "$file"
    fi
  done <<< "$names"
  return 0
}

hostname_hosts_site_names() {
  local names candidates name file pattern
  names="$(hostname_site_names)" || return 1
  [[ -n "$names" ]] || return 0
  candidates="$(awk '
    { sub(/#.*/, "") }
    NF > 1 {
      for (i = 2; i <= NF; i++) {
        name = tolower($i)
        sub(/\.$/, "", name)
        if (name ~ /^localhost(\.localdomain|4\.localdomain4|6\.localdomain6)$/) continue
        if (index(name, ".") && !seen[name]++) print name
      }
    }
  ' "${1:-/etc/hosts}")" || return 1
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    while IFS=$'\t' read -r file pattern; do
      [[ -n "$pattern" ]] || continue
      # shellcheck disable=SC2053 # Apache ServerAlias may contain wildcards.
      if [[ "$name" == $pattern ]]; then
        printf '%s\n' "$name"
        break
      fi
    done <<< "$names"
  done <<< "$candidates"
  return 0
}

check_hostname_hosts() {
  local names
  [[ -r /etc/hosts ]] || return 0
  names="$(hostname_hosts_site_names)" || {
    add_error check.host.sites_failed
    return 1
  }
  [[ -n "$names" ]] || return 0
  add_issue check.host.sites_issue fix_hostname_hosts '' "$YELLOW${names//$'\n'/, }$WHITE"
}

hostname_hosts_has_name() {
  awk -v name="$1" '
    { sub(/#.*/, "") }
    NF > 1 { for (i = 2; i <= NF; i++) if (tolower($i) == tolower(name)) found = 1 }
    END { exit !found }
  ' "${2:-/etc/hosts}"
}

hostname_hosts_canonical() {
  awk -v ip="$1" '
    { sub(/#.*/, "") }
    $1 == ip && NF > 1 { name = $2; count++ }
    END { if (count > 1) exit 1; if (count == 1) print name }
  ' "${2:-/etc/hosts}"
}

hostname_primary_ipv4() {
  local route interface server_ip addresses
  route="$(timeout 3 ip -4 route get 1.1.1.1 2>/dev/null)" || return 1
  read -r interface server_ip < <(awk '
    NR == 1 {
      for (i = 1; i < NF; i++) {
        if ($i == "dev") dev = $(i + 1)
        if ($i == "src") src = $(i + 1)
      }
      if (dev != "" && src != "") print dev, src
    }
  ' <<< "$route")
  [[ -n "$interface" && -n "$server_ip" ]] || return 1
  addresses="$(timeout 3 ip -o -4 address show dev "$interface" scope global 2>/dev/null)" || return 1
  awk -v ip="$server_ip" '
    $3 == "inet" {
      split($4, address, "/")
      if (address[1] != ip) next
      count++
      for (i = 5; i <= NF; i++) {
        if ($i == "dynamic") unstable = 1
        if (($i == "valid_lft" || $i == "preferred_lft") && $(i + 1) != "forever") unstable = 1
      }
    }
    END { if (count == 1 && !unstable) print ip; else exit 1 }
  ' <<< "$addresses"
}

hostname_valid_name() {
  LC_ALL=C awk -v name="$1" 'BEGIN {
    if (length(name) > 64 || name ~ /^[0-9.]+$/) exit 1
    count = split(name, labels, ".")
    if (tolower(labels[1]) == "localhost") exit 1
    for (i = 1; i <= count; i++)
      if (length(labels[i]) > 63 || labels[i] !~ /^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$/) exit 1
    exit !(count > 0)
  }'
}

hostname_hosts_plan() {
  local site_names="${5:-}"
  # Only remove site names from the primary IP and loopback entries.
  awk -v ip="$2" -v name="$3" -v old="$4" -v sites="${site_names//$'\n'/ }" '
    BEGIN {
      short = name; sub(/\..*/, "", short)
      old_normalized = tolower(old); sub(/\.$/, "", old_normalized)
      count = split(sites, site_names, " ")
      for (i = 1; i <= count; i++) if (site_names[i] != "") remove[site_names[i]] = 1
    }
    {
      lines[NR] = $0; keep[NR] = 1
      body = $0; sub(/#.*/, "", body)
      sub(/^[[:space:]]+/, "", body)
      count = split(body, fields, /[[:space:]]+/)
      if (count < 2) next
      address = fields[1]; entry = address; changed = 0
      if (address == ip) {
        matches++
        entry = ip " " name (short != name ? " " short : "")
        changed = 1
      }
      for (i = 2; i <= count; i++) {
        if (fields[i] == "") continue
        alias = tolower(fields[i])
        sub(/\.$/, "", alias)
        # Preserve standard loopback names, including a former hostname.
        if (alias !~ /^localhost([46])?$/ &&
            alias !~ /^localhost(\.localdomain|4\.localdomain4|6\.localdomain6)$/ &&
            ((old != "" && alias == old_normalized) || alias in remove)) {
          if (address != ip && address !~ /^127\./ && address != "::1") conflict = 1
          changed = 1
          continue
        }
        if (alias == tolower(name) || alias == tolower(short)) {
          if (address == ip) continue
          if (old != "" || sites == "" || (address !~ /^127\./ && address != "::1")) conflict = 1
        }
        entry = entry " " fields[i]
      }
      if (changed) {
        comment = index($0, "#") ? substr($0, index($0, "#")) : ""
        if (entry == address) {
          lines[NR] = comment
          if (comment == "") keep[NR] = 0
        } else lines[NR] = entry (comment != "" ? " " comment : "")
      }
    }
    END {
      if (conflict || matches > 1 || (!matches && old == "" && sites == "")) exit 2
      for (i = 1; i <= NR; i++) if (keep[i]) print lines[i]
      if (!matches && old != "") print ip " " name (short != name ? " " short : "")
    }
  ' "$1"
}

hostname_fix_error() {
  add_error "$@"
  log_msg "$@"
  return 1
}

hostname_discard_preview() {
  rm -f -- "$1/hosts" "$1/hostname" "$1/hosts.new"
  rmdir -- "$1"
}

fix_hostname_configuration() {
  local old_name="$1" new_name="$2" old_alias=""
  local server_ip canonical backup checksum conflicts status=0 rollback_failed=0
  local site_names current_site_names
  local hosts_file="/etc/hosts" hostname_file="/etc/hostname"

  if [[ ! -f "$hosts_file" || -L "$hosts_file" || ! -w "$hosts_file" ]] ||
    ! server_ip="$(hostname_primary_ipv4)"; then
    log_msg check.host.hosts_required
    return 0
  fi
  if [[ "$new_name" != "$old_name" ]]; then
    old_alias="$old_name"
    if [[ ! -f "$hostname_file" || -L "$hostname_file" ]] ||
      [[ "$(hostnamectl --static 2>/dev/null)" != "$old_name" ]]; then
      log_msg check.host.rename_skipped
      return 0
    fi
  fi
  backup="$(mktemp -d /etc/.rish-hostname.XXXXXXXX)" || {
    hostname_fix_error check.host.backup_dir_failed
    return 1
  }
  if ! cp --preserve=all -- "$hosts_file" "$backup/hosts" ||
    ! cp --preserve=all -- "$hosts_file" "$backup/hosts.new" ||
    { [[ -n "$old_alias" ]] && ! cp --preserve=all -- "$hostname_file" "$backup/hostname"; }; then
    hostname_fix_error check.host.backup_failed "$YELLOW$backup$WHITE"
    return 1
  fi
  site_names="$(hostname_hosts_site_names "$backup/hosts")" || {
    hostname_discard_preview "$backup"
    hostname_fix_error check.host.sites_failed
    return 1
  }
  hostname_hosts_plan "$backup/hosts" "$server_ip" "$new_name" "$old_alias" "$site_names" > "$backup/hosts.new" || status=$?
  if [[ "$status" -ne 0 ]]; then
    hostname_discard_preview "$backup"
    if [[ "$status" -eq 2 ]]; then
      log_msg check.host.entry_conflict "$YELLOW$server_ip$WHITE"
      return 0
    fi
    hostname_fix_error check.host.plan_failed
    return 1
  fi

  if [[ -n "$old_alias" ]]; then
    log_msg check.host.rename "$YELLOW$old_name$WHITE" "$GREEN$new_name$WHITE"
  else
    if [[ -n "$(hostname_hosts_canonical "$server_ip" "$backup/hosts")" ]]; then
      log_msg check.host.keep_aliases
    fi
    log_msg check.host.unchanged
  fi
  if [[ -n "$site_names" ]]; then
    log_msg check.host.remove_sites "$YELLOW${site_names//$'\n'/, }$WHITE"
  fi
  log_msg check.host.backup_ready
  log_msg check.host.preview
  diff -u -- "$backup/hosts" "$backup/hosts.new" || true
  if [[ -n "$old_alias" ]]; then
    confirm_fix "${MSG[check.host.confirm_rename]}"
  else
    confirm_fix "${MSG[check.host.confirm_entry]}"
  fi
  status=$?
  if [[ "$status" -ne 0 ]]; then
    hostname_discard_preview "$backup"
    [[ "$status" -eq 2 ]] && return 2
    return 0
  fi

  # The preview must still describe the files and hostname being changed.
  if ! conflicts="$(hostname_site_conflicts "$new_name")" ||
    ! current_site_names="$(hostname_hosts_site_names "$hosts_file")" ||
    [[ -n "$conflicts" || "$current_site_names" != "$site_names" || -L "$hosts_file" ||
      "$(uname -n)" != "$old_name" || "$(hostname_primary_ipv4)" != "$server_ip" ]] ||
    ! cmp -s "$hosts_file" "$backup/hosts" ||
    { [[ -n "$old_alias" ]] && { [[ -L "$hostname_file" ]] || ! cmp -s "$hostname_file" "$backup/hostname"; }; }; then
    hostname_discard_preview "$backup"
    log_msg check.host.preview_changed
    return 0
  fi
  checksum="$(sha256sum "$backup/hosts.new")" || {
    hostname_fix_error check.host.verify_failed "$YELLOW$backup$WHITE"
    return 1
  }
  checksum="${checksum%% *}"
  log_msg check.host.backup_dir "$YELLOW$backup$WHITE"
  if ! mv -f -- "$backup/hosts.new" "$hosts_file"; then
    hostname_fix_error check.host.replace_failed "$YELLOW$backup$WHITE"
    return 1
  fi
  status=0
  if [[ -n "$old_alias" ]]; then
    hostnamectl --static --transient set-hostname "$new_name" || status=1
    [[ "$(hostnamectl --static 2>/dev/null)" == "$new_name" ]] || status=1
  fi
  [[ "$(uname -n)" == "$new_name" ]] || status=1
  canonical="$(hostname_hosts_canonical "$server_ip")" || status=1
  if [[ -n "$canonical" || -n "$old_alias" || -z "$site_names" ]]; then
    [[ "${canonical,,}" == "${new_name,,}" ]] || status=1
    hostname_hosts_has_name "${new_name%%.*}" || status=1
  fi
  current_site_names="$(hostname_hosts_site_names "$hosts_file")" || status=1
  [[ -z "$current_site_names" ]] || status=1
  if [[ "$status" -eq 0 ]]; then
    [[ -n "$old_alias" ]] && APACHE_RESTART_REQUIRED=1
    log_msg check.host.fixed "$GREEN$new_name$WHITE"
    return 0
  fi

  # Preserve a concurrent edit instead of overwriting it during rollback.
  if [[ "$(sha256sum "$hosts_file" | awk '{print $1}')" == "$checksum" ]] &&
    cp --preserve=all -- "$backup/hosts" "$backup/hosts.new" &&
    mv -f -- "$backup/hosts.new" "$hosts_file"; then
    :
  else
    rollback_failed=1
  fi
  if [[ -n "$old_alias" ]]; then
    if [[ "$(uname -n)" == "$new_name" || "$(uname -n)" == "$old_name" ]]; then
      hostnamectl --static --transient set-hostname "$old_name" || rollback_failed=1
      cp --preserve=all -- "$backup/hostname" "$hostname_file" || rollback_failed=1
    else
      rollback_failed=1
    fi
  fi
  if [[ "$rollback_failed" -eq 0 ]]; then
    hostname_fix_error check.host.restored "$YELLOW$backup$WHITE"
  else
    hostname_fix_error check.host.rollback_failed "$YELLOW$backup$WHITE"
  fi
  return 1
}

print_hostname_configuration_warning() {
  local server_name new_name conflicts server_ip canonical site_names

  [[ "$SILENT" -eq 1 ]] && return 0
  server_name="$(uname -n 2>/dev/null)"
  [[ -n "$server_name" ]] || return 0
  conflicts="$(hostname_site_conflicts "$server_name")" || {
    log_msg check.host.apache_failed
    return 0
  }
  if [[ -z "$conflicts" ]]; then
    [[ -r /etc/hosts ]] || return 0
    site_names="$(hostname_hosts_site_names)" || {
      log_msg check.host.sites_failed
      return 0
    }
    server_ip="$(hostname_primary_ipv4)" || server_ip=""
    canonical=""
    if [[ -n "$server_ip" ]]; then
      canonical="$(hostname_hosts_canonical "$server_ip")" || canonical=""
    fi
    [[ -n "$site_names" || ( -n "$canonical" && "${canonical,,}" != "${server_name,,}" ) ]] || return 0

    log_msg check.host.current "$YELLOW$server_name$WHITE"
    if [[ -n "$canonical" && "${canonical,,}" != "${server_name,,}" ]]; then
      log_msg check.host.different_name "$YELLOW$server_ip$WHITE" "$YELLOW$canonical$WHITE"
    fi
    if [[ -n "$site_names" ]]; then
      log_msg check.host.sites_issue "$YELLOW${site_names//$'\n'/, }$WHITE"
      log_msg check.host.dns_warning
    fi
    [[ "${1:-}" == "fix" && "$MODE" == "fix" ]] || return 0
    hostname_valid_name "$server_name" || { log_msg check.host.invalid; return 0; }
    fix_hostname_configuration "$server_name" "$server_name"
    return $?
  fi

  log_msg check.host.conflict "$YELLOW$server_name$WHITE"
  printf '%s\n' "$conflicts"
  log_msg check.host.apache_warning
  [[ "${1:-}" == "fix" && "$MODE" == "fix" ]] || return 0

  [[ -t 0 ]] || { log_msg check.host.terminal "rish_check.sh fix"; return 0; }
  read -r -e -p "${MSG[check.host.new_name]} " new_name || return 0
  [[ -n "$new_name" ]] || return 0
  new_name="${new_name,,}"
  conflicts="$(hostname_site_conflicts "$new_name")" || return 0
  [[ -z "$conflicts" ]] || { log_msg check.host.new_conflict; return 0; }
  hostname_valid_name "$new_name" || { log_msg check.host.invalid; return 0; }
  fix_hostname_configuration "$server_name" "$new_name"
}

print_ssh_password_auth_warning() {
  local sshd_config
  local option
  local value
  local password_authentication="no"
  local kbd_interactive_authentication="no"

  [[ "$SILENT" -eq 1 ]] && return

  if ! sshd_config="$(sshd -T 2>/dev/null)"; then
    return
  fi

  while read -r option value _; do
    case "$option" in
      passwordauthentication)
        password_authentication="$value"
        ;;
      kbdinteractiveauthentication)
        kbd_interactive_authentication="$value"
        ;;
    esac
  done <<< "$sshd_config"

  if [[ "$password_authentication" == "yes" || "$kbd_interactive_authentication" == "yes" ]]; then
    log
    log_msg ssh.check.password "$YELLOW" "$WHITE"
    log_msg ssh.password_risk
    log_msg ssh.check.use_keys
  fi
}

selectel_certificate_sites() {
  local site_name
  local vhost_file
  declare -A seen_sites=()

  for vhost_file in /etc/httpd/conf.d/*-selectel-ssl.conf; do
    [[ -f "$vhost_file" ]] || continue
    if grep -Fqx '# Managed by RISH Selectel certificate integration.' "$vhost_file" &&
      grep -Eq '^[[:space:]]*SSLCertificateFile[[:space:]]+/etc/pki/tls/rish/selectel/' "$vhost_file" &&
      grep -Eq '^[[:space:]]*SSLCertificateKeyFile[[:space:]]+/etc/pki/tls/rish/selectel/' "$vhost_file"; then
      site_name="$(awk 'tolower($1)=="servername" && NF>1 {print $2; exit}' "$vhost_file")"
      [[ -n "$site_name" ]] || site_name="${vhost_file##*/}"
      site_name="${site_name%-selectel-ssl.conf}"
      if [[ -z "${seen_sites[${site_name,,}]:-}" ]]; then
        printf '%s\n' "$site_name"
        seen_sites["${site_name,,}"]=1
      fi
    fi
  done
}

format_certificate_sites() {
  local limit=5
  local index
  local result=""
  local -a sites=("$@")

  for ((index = 0; index < ${#sites[@]} && index < limit; index++)); do
    [[ -z "$result" ]] || result+=", "
    result+="${sites[$index]}"
  done
  printf '%s' "$result"
  if ((${#sites[@]} > limit)); then
    # shellcheck disable=SC2059
    printf ", ${MSG[certs.more]}" "$((${#sites[@]} - limit))"
  fi
}

print_selectel_certificate_sync_warning() {
  local sites_text
  local -a selectel_sites=() followup=()

  [[ "$SILENT" -eq 1 ]] && return
  mapfile -t selectel_sites < <(selectel_certificate_sites)
  ((${#selectel_sites[@]} > 0)) || return

  if command -v systemctl >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$RISH_SELECTEL_CERT_SYNC_TIMER" 2>/dev/null &&
    systemctl is-active --quiet "$RISH_SELECTEL_CERT_SYNC_TIMER" 2>/dev/null &&
    ! systemctl is-failed --quiet "$RISH_SELECTEL_CERT_SYNC_SERVICE" 2>/dev/null; then
    return
  fi

  log
  if command -v systemctl >/dev/null 2>&1 &&
    systemctl is-failed --quiet "$RISH_SELECTEL_CERT_SYNC_SERVICE" 2>/dev/null; then
    log_msg certs.sync_failed
    followup=(common.details "journalctl -u $RISH_SELECTEL_CERT_SYNC_SERVICE")
  elif command -v systemctl >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$RISH_SELECTEL_CERT_SYNC_TIMER" 2>/dev/null; then
    log_msg certs.sync_inactive
  else
    log_msg certs.sync_off
    followup=(certs.sync_hint)
  fi
  sites_text="$(format_certificate_sites "${selectel_sites[@]}")"
  log_msg certs.sync_sites "$YELLOW$sites_text$WHITE"
  log_msg check.cert.no_download
  ((${#followup[@]} == 0)) || log_msg "${followup[@]}"
}

certbot_certificate_sites() {
  local site_name
  local vhost_file
  local fullchain_file
  local private_key_file
  local lineage_dir
  declare -A seen_sites=()

  for vhost_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$vhost_file" ]] || continue
    fullchain_file="$(awk 'tolower($1)=="sslcertificatefile" && NF>1 {print $2; exit}' "$vhost_file")"
    private_key_file="$(awk 'tolower($1)=="sslcertificatekeyfile" && NF>1 {print $2; exit}' "$vhost_file")"
    [[ "$fullchain_file" == /etc/letsencrypt/live/*/fullchain.pem ]] || continue
    lineage_dir="${fullchain_file%/fullchain.pem}"
    [[ "$private_key_file" == "${lineage_dir}/privkey.pem" ]] || continue

    site_name="$(awk 'tolower($1)=="servername" && NF>1 {print $2; exit}' "$vhost_file")"
    [[ -n "$site_name" ]] || site_name="${vhost_file##*/}"
    site_name="${site_name%.conf}"
    if [[ -z "${seen_sites[${site_name,,}]:-}" ]]; then
      printf '%s\n' "$site_name"
      seen_sites["${site_name,,}"]=1
    fi
  done
}

print_certbot_certificate_renewal_warning() {
  local sites_text
  local -a certbot_sites=() followup=()

  [[ "$SILENT" -eq 1 ]] && return
  mapfile -t certbot_sites < <(certbot_certificate_sites)
  ((${#certbot_sites[@]} > 0)) || return

  if command -v certbot >/dev/null 2>&1 &&
    command -v systemctl >/dev/null 2>&1 &&
    systemctl cat "$CERTBOT_RENEW_TIMER" >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$CERTBOT_RENEW_TIMER" 2>/dev/null &&
    systemctl is-active --quiet "$CERTBOT_RENEW_TIMER" 2>/dev/null &&
    ! systemctl is-failed --quiet "$CERTBOT_RENEW_SERVICE" 2>/dev/null; then
    return
  fi

  log
  if ! command -v certbot >/dev/null 2>&1; then
    log_msg certs.renew_missing "${YELLOW}certbot$WHITE"
  elif ! command -v systemctl >/dev/null 2>&1; then
    log_msg certs.renew_check "${YELLOW}systemctl$WHITE"
  elif ! systemctl cat "$CERTBOT_RENEW_TIMER" >/dev/null 2>&1; then
    log_msg certs.renew_timer "$YELLOW$CERTBOT_RENEW_TIMER$WHITE"
  elif systemctl is-failed --quiet "$CERTBOT_RENEW_SERVICE" 2>/dev/null; then
    log_msg certs.renew_failed
    followup=(common.details "journalctl -u $CERTBOT_RENEW_SERVICE")
  elif systemctl is-enabled --quiet "$CERTBOT_RENEW_TIMER" 2>/dev/null; then
    log_msg certs.renew_inactive
  else
    log_msg certs.renew_off
    followup=(certs.renew_hint "systemctl enable --now $CERTBOT_RENEW_TIMER")
  fi
  sites_text="$(format_certificate_sites "${certbot_sites[@]}")"
  log_msg certs.renew_sites "$YELLOW$sites_text$WHITE"
  log_msg certs.renew_attention
  ((${#followup[@]} == 0)) || log_msg "${followup[@]}"
}

check_sftp_security() {
  local effective_settings
  local password_authentication
  local user
  local issue_found=0

  effective_settings="$(get_effective_ssh_authentication)" || effective_settings=""
  read -r password_authentication _ <<<"$effective_settings"
  if [[ "$password_authentication" != "yes" && "$password_authentication" != "no" ]]; then
    add_issue ssh.check.read_failed "" "" "sshd -T"
    return
  fi

  rish_ssh_config_matches "$password_authentication" || issue_found=1
  sftp_authorized_keys_are_secure || issue_found=1
  legacy_rish_sftp_match_is_at_end && issue_found=1

  while IFS= read -r user; do
    [[ -n "$user" ]] || continue
    if ! sftp_security_is_effective "$user"; then
      issue_found=1
      break
    fi
  done < <(get_sftp_users)

  if [[ "$issue_found" -eq 1 ]]; then
    add_issue ssh.check.mismatch fix_sftp_security "$password_authentication" "$(highlight_path_file "$RISH_SFTP_AUTHORIZED_KEYS_DIR")"
  fi
}

print_kernel_default_fix_hint() {
  log
  log_msg check.kernel.set_default
  log "  ${YELLOW}grubby --set-default $1${WHITE}"
}

print_kernel_saved_entry_fix_hint() {
  log
  log_msg check.kernel.set_saved
  log "  ${YELLOW}grub2-set-default '$1'${WHITE}"
}

confirm_kernel_change() {
  log
  log_msg "$1" "$YELLOW$2$WHITE"
  log_msg common.command_to_run
  log "  $YELLOW$3$WHITE"
  log
  vertical_menu current 2 0 13 "${MSG[common.yes]}" "${MSG[common.no]}"
}

ensure_kernel_saved_entry() {
  local latest_kernel="$1"
  local latest_kernel_path="$2"
  local latest_kernel_id saved_entry next_entry grub_default grub_environment kernel_info

  grub_default="$(awk -F= '$1 ~ /^[[:space:]]*GRUB_DEFAULT[[:space:]]*$/ {
    sub(/[[:space:]]+#.*/, "", $2)
    gsub(/^[[:space:]"\047]+|[[:space:]"\047]+$/, "", $2)
    value = $2
  } END { print value }' /etc/default/grub 2>/dev/null)" || return 1
  grub_environment="$(grub2-editenv - list 2>/dev/null)" || return 1
  next_entry="$(sed -n 's/^next_entry=//p' <<< "$grub_environment")"
  if [[ "$grub_default" != saved && -z "$next_entry" ]]; then return 0; fi

  kernel_info="$(grubby --info="$latest_kernel_path" 2>/dev/null)" || return 1
  latest_kernel_id="$(awk -F= '$1 == "id" {gsub(/^"|"$/, "", $2); print $2; exit}' <<< "$kernel_info")"
  [[ -n "$latest_kernel_id" ]] || return 1
  # Разовая запись имеет приоритет над сохранённым выбором GRUB.
  if [[ -n "$next_entry" && "$next_entry" != "$latest_kernel_id" ]]; then
    log "  next_entry=$YELLOW$next_entry$WHITE"
    return 1
  fi
  [[ "$grub_default" == saved ]] || return 0
  saved_entry="$(sed -n 's/^saved_entry=//p' <<< "$grub_environment")"
  if [[ "$saved_entry" == "$latest_kernel_id" ]]; then return 0; fi

  if [[ "$MODE" != "fix" ]] || ! command -v grub2-set-default >/dev/null 2>&1; then
    log
    log_msg check.kernel.saved_mismatch "${YELLOW}grubby$WHITE" "${YELLOW}saved_entry$WHITE"
    print_kernel_saved_entry_fix_hint "$latest_kernel_id"
    return 1
  fi

  if [[ "$ASSUME_YES" -ne 1 ]] && ! confirm_kernel_change check.kernel.confirm_saved "$latest_kernel" "grub2-set-default '$latest_kernel_id'"; then
    log_msg check.kernel.skip_saved "${YELLOW}saved_entry$WHITE"
    print_kernel_saved_entry_fix_hint "$latest_kernel_id"
    return 1
  fi

  if grub2-set-default "$latest_kernel_id" &&
    grub_environment="$(grub2-editenv - list 2>/dev/null)" &&
    grep -Fxq "saved_entry=$latest_kernel_id" <<< "$grub_environment"; then
    log_msg check.kernel.saved "${GREEN}saved_entry$WHITE"
    return 0
  fi

  log_msg check.kernel.save_failed "${RED}saved_entry$WHITE"
  print_kernel_saved_entry_fix_hint "$latest_kernel_id"
  return 1
}

fix_kernel_default() {
  local latest_kernel="$1"
  local latest_kernel_path="$2"
  local current_default_kernel

  if [[ ! -f "$latest_kernel_path" ]]; then
    log
    log_msg check.kernel.missing "$YELLOW$latest_kernel_path$WHITE"
    log_msg check.kernel.inspect
    log "  rpm -q kernel-core"
    log "  ls -1 /boot/vmlinuz-*"
    return 1
  fi

  if ! command -v grubby >/dev/null 2>&1; then
    log
    log_msg check.kernel.no_grubby "${YELLOW}grubby$WHITE"
    print_kernel_default_fix_hint "$latest_kernel_path"
    return 1
  fi

  current_default_kernel="$(grubby --default-kernel 2>/dev/null)" || return 1
  if [[ "$current_default_kernel" == "$latest_kernel_path" ]]; then
    ensure_kernel_saved_entry "$latest_kernel" "$latest_kernel_path"
    return $?
  fi

  if [[ "$MODE" != "fix" ]]; then
    print_kernel_default_fix_hint "$latest_kernel_path"
    return 1
  fi

  if [[ "$ASSUME_YES" -ne 1 ]] && ! confirm_kernel_change check.kernel.confirm_default "$latest_kernel" "grubby --set-default $latest_kernel_path"; then
    log_msg check.kernel.skip_default
    print_kernel_default_fix_hint "$latest_kernel_path"
    return 1
  fi

  if grubby --set-default "$latest_kernel_path" &&
    current_default_kernel="$(grubby --default-kernel 2>/dev/null)" &&
    [[ "$current_default_kernel" == "$latest_kernel_path" ]]; then
    ensure_kernel_saved_entry "$latest_kernel" "$latest_kernel_path"
    return $?
  fi

  log_msg check.kernel.default_failed
  print_kernel_default_fix_hint "$latest_kernel_path"
  return 1
}

latest_installed_kernel() {
  local installed
  installed="$(rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null)" || return 1
  [[ -n "$installed" ]] || return 1
  sort -V <<< "$installed" | tail -n 1
}

# 0 — перезагрузка не нужна, 1 — нужна, 2 — ответ DNF недостоверен.
check_dnf_reboot_status() (
  local diagnostics output status=0
  local yes='Reboot is required to fully utilize these updates.'
  local no='Reboot should not be necessary.'

  diagnostics="$(mktemp /tmp/rish-reboot-check.XXXXXX)" || return 2
  trap 'rm -f -- "$diagnostics"' EXIT
  output="$(LC_ALL=C LANGUAGE=C needs-restarting -r 2>"$diagnostics")" || status=$?
  [[ ! -s "$diagnostics" ]] || return 2
  # При ошибках DNF тоже возвращает 1. Проверяем код вместе с текстом ответа.
  if ((status == 0)) && grep -Fxq "$no" <<< "$output" && ! grep -Fxq "$yes" <<< "$output"; then
    return 0
  fi
  if ((status == 1)) && grep -Fxq "$yes" <<< "$output" && ! grep -Fxq "$no" <<< "$output"; then
    return 1
  fi
  return 2
)

check_reboot_required() {
  local current_kernel latest_kernel latest_kernel_path
  local result=unknown reboot_status=0

  printf '%s: ' "${MSG[check.kernel.running]}"
  if ! current_kernel="$(uname -r 2>/dev/null)" ||
    ! latest_kernel="$(latest_installed_kernel)" ||
    [[ -z "$current_kernel" || -z "$latest_kernel" ]]; then
    log "$YELLOW${MSG[common.undetermined]}$WHITE"
    return 0
  fi
  latest_kernel_path="/boot/vmlinuz-${latest_kernel}"

  if [[ "$current_kernel" != "$latest_kernel" ]]; then
    log_msg check.kernel.versions "$YELLOW$current_kernel$WHITE" "$YELLOW$latest_kernel$WHITE"
    if fix_kernel_default "$latest_kernel" "$latest_kernel_path"; then
      log_msg check.kernel.selected "$GREEN" "$WHITE"
      result=kernel
    fi
  else
    log_msg check.kernel.current "$GREEN" "$WHITE" "$YELLOW$current_kernel$WHITE"
    if command -v needs-restarting >/dev/null 2>&1; then
      check_dnf_reboot_status || reboot_status=$?
      case "$reboot_status" in
        0) result=no ;;
        1)
          # Обновление пакетов само по себе не должно менять настройки загрузчика.
          if MODE=check fix_kernel_default "$latest_kernel" "$latest_kernel_path"; then result=yes; fi
          ;;
        *) result=failed ;;
      esac
    else
      result=missing
    fi
  fi

  printf '%s: ' "${MSG[check.kernel.reboot_check]}"
  case "$result" in
    kernel)
      log_msg check.kernel.reboot_latest "$YELLOW" "$WHITE" "${YELLOW}reboot${WHITE}"
      log_msg check.kernel.verify
      log "  ${YELLOW}uname -r${WHITE}"
      ;;
    yes)
      log "$YELLOW${MSG[common.reboot_required]}$WHITE"
      log_msg common.reboot_manually "${YELLOW}reboot${WHITE}"
      ;;
    no) log_msg check.kernel.no_reboot "$GREEN" "$WHITE" ;;
    missing) log_msg check.kernel.test_missing "${YELLOW}needs-restarting$WHITE" ;;
    failed) log_msg check.kernel.test_failed "${YELLOW}needs-restarting -r$WHITE" ;;
    *) log "$YELLOW${MSG[common.undetermined]}$WHITE" ;;
  esac
}

collect_issues() {
  reset_state
  check_prerequisites
  [[ "${#ERRORS[@]}" -gt 0 ]] && return

  check_hostname_hosts
  collect_referenced_pools
  check_httpd_tmpfiles_override
  check_cron_allow
  check_legacy_backup_cron
  check_backup_identity_exports
  check_sftp_security
  check_var_www
  check_noindex
  check_apache_conf_files
  check_apache_ssl_conf
  check_vhost_handlers
  check_php_fpm
  check_php_fpm_systemd_policy
  check_hotlist
}

run_final_configtests() {
  local status=0

  [[ "$SILENT" -eq 1 ]] && return

  print_hostname_configuration_warning
  print_ssh_password_auth_warning
  print_selectel_certificate_sync_warning
  print_certbot_certificate_renewal_warning
  log
  check_apache_configtest || status=1
  check_php_fpm_configtests || status=1
  check_reboot_required
  return "$status"
}

print_issues() {
  local item

  if [[ "${#ISSUE_MESSAGES[@]}" -eq 0 ]]; then
    return
  fi

  log
  log "$YELLOW${MSG[check.issues]}$WHITE"
  for item in "${ISSUE_MESSAGES[@]}"; do
    log "  - ${item}"
  done
  log
}

print_final_report() {
  local item

  log
  log "$CYAN${MSG[check.report]}$WHITE"
  if [[ "${#ERRORS[@]}" -gt 0 ]]; then
    log_msg check.failed "$RED" "$WHITE"
    for item in "${ERRORS[@]}"; do
      log "  - ${item}"
    done
    log
    return
  fi

  if [[ "${#ISSUE_MESSAGES[@]}" -eq 0 ]]; then
    log_msg check.ok "$GREEN" "$WHITE"
    return
  fi

  print_issues
}

confirm_fix() {
  local message="$1"
  local choice

  [[ "$ASSUME_YES" -eq 1 ]] && return 0

  echo
  printf '%s\n%s\n' "$message" "$YELLOW${MSG[check.confirm]}$WHITE"
  vertical_menu current 2 0 13 "${MSG[common.yes]}" "${MSG[common.no]}" "${MSG[common.fix_all]}" "${MSG[common.exit]}"
  choice=$?
  case "$choice" in
    0)
      return 0
      ;;
    1)
      return 1
      ;;
    2)
      ASSUME_YES=1
      return 0
      ;;
    *)
      return 2
      ;;
  esac
}

apply_fix() {
  local fix_action="$1" fix_arg="$2" path value disabled_file

  case "$fix_action" in
    fix_var_www_root)
      install -d -m 751 -o root -g root /var/www || return 1
      ;;
    fix_chown)
      path="${fix_arg%%|*}"
      value="${fix_arg#*|}"
      chown "$value" "$path" || return 1
      ;;
    fix_chmod)
      path="${fix_arg%%|*}"
      value="${fix_arg#*|}"
      chmod "$value" "$path" || return 1
      ;;
    fix_httpd_tmpfiles_override)
      write_httpd_tmpfiles_override || return 1
      ;;
    fix_cron_allow)
      configure_cron_allow || return 1
      ;;
    fix_sftp_security)
      configure_ssh_password_authentication "$fix_arg" || return 1
      ;;
    fix_user_tmp)
      install -d -m 755 -o "$fix_arg" -g "$fix_arg" "/var/www/${fix_arg}/tmp" || return 1
      ;;
    fix_noindex)
      install -D -m 644 "$NOINDEX_TEMPLATE" /usr/share/httpd/noindex/index.html || return 1
      ;;
    fix_template_file)
      path="${fix_arg%%|*}"
      value="${fix_arg#*|}"
      write_template_file "$path" "$value" || return 1
      ;;
    fix_remove_file)
      rm -f "$fix_arg" || return 1
      ;;
    fix_ssl_protocols)
      sed -i '/^[[:space:]]*Protocols[[:space:]]/d' "$fix_arg" || return 1
      sed -i 's|^[[:space:]]*Listen[[:space:]]\+443[[:space:]]\+https.*$|Listen 443 https\nProtocols h2 http/1.1|' "$fix_arg" || return 1
      grep -qE '^[[:space:]]*Protocols[[:space:]]+h2[[:space:]]+http/1\.1[[:space:]]*$' "$fix_arg" || return 1
      ;;
    fix_disable_file|fix_disable_orphan_pool)
      if [[ -f "$fix_arg" ]]; then
        disabled_file="${fix_arg}.bak"
        if [[ "${fix_arg##*/}" == "www.conf" ]]; then
          disabled_file="${fix_arg}.old"
        fi
        mv -f "$fix_arg" "$disabled_file" || return 1
        log_msg check.disabled "$(highlight_path_file "$fix_arg")" "$(highlight_path_file "$disabled_file")"
      fi
      ;;
    fix_pool_upload_tmp)
      path="${fix_arg%%|*}"
      value="${fix_arg#*|}"
      if [[ -s "$path" ]] && [[ "$(tail -c 1 "$path" | od -An -t u1 | tr -d ' ')" != "10" ]]; then
        echo >> "$path" || return 1
      fi
      echo "php_value[upload_tmp_dir] = /var/www/${value}/tmp" >> "$path" || return 1
      ;;
    fix_www_template)
      path="${fix_arg%%|*}"
      value="${fix_arg#*|}"
      write_www_conf "$path" "$value" || return 1
      ;;
    fix_hotlist)
      source "${SCRIPT_DIR}/create_hotlist.sh" || return 1
      create_hotlist || return 1
      ;;
    fix_php_fpm_systemd_conf)
      write_php_fpm_systemd_conf "$fix_arg" "${MSG[php.install.config.custom]}" \
        "${MSG[common.backup_file]}" "${MSG[php.install.config.review_backup]}" || return 1
      if ! systemctl daemon-reload; then
        rollback_php_fpm_systemd_conf "$fix_arg" || true
        systemctl daemon-reload || true
        return 1
      fi
      ;;
    fix_remove_php_fpm_restart_dir)
      rm -rf "$fix_arg" || return 1
      systemctl daemon-reload || return 1
      ;;
    *)
      add_error check.unknown_fix "$fix_action"
      return 1
      ;;
  esac
}

apply_issues() {
  local i
  local fix_action
  local fix_arg
  local message
  local changed=0
  local confirm_status

  for i in "${!ISSUE_MESSAGES[@]}"; do
    message="${ISSUE_MESSAGES[$i]}"
    fix_action="${ISSUE_FIXES[$i]}"
    fix_arg="${ISSUE_ARGS[$i]}"

    if [[ -z "$fix_action" ]]; then
      continue
    fi

    if [[ "$fix_action" == "fix_hostname_hosts" ]]; then
      # The hostname repair shows its own diff and confirmation menu.
      print_hostname_configuration_warning fix
      confirm_status=$?
      if [[ "$confirm_status" -eq 2 ]]; then
        log_msg check.stopped
        return 1
      fi
      if [[ "$confirm_status" -ne 0 ]]; then
        [[ "${#ERRORS[@]}" -gt 0 ]] || add_error check.repair_hosts
        return 1
      fi
      fix_arg="$(hostname_hosts_site_names)" || {
        add_error check.verify_hosts
        return 1
      }
      if [[ -z "$fix_arg" ]]; then
        log "$GREEN${MSG[check.fixed]}$WHITE — $message"
        changed=1
      else
        log "$YELLOW${MSG[check.skipped]}$WHITE — $message"
      fi
      continue
    fi

    confirm_fix "$message"
    confirm_status=$?

    if [[ "$confirm_status" -eq 2 ]]; then
      log_msg check.stopped
      return 1
    fi

    if [[ "$confirm_status" -eq 0 ]]; then
      if apply_fix "$fix_action" "$fix_arg"; then
        mark_apache_restart_required "$fix_action" "$fix_arg"
        mark_php_fpm_restart_required "$fix_action" "$fix_arg"
        log "$GREEN${MSG[check.fixed]}$WHITE — $message"
        changed=1
      else
        ((${#ERRORS[@]})) || add_error check.repair_failed "$message"
        return 1
      fi
    else
      log "$YELLOW${MSG[check.skipped]}$WHITE — $message"
    fi
  done

  if [[ "$changed" -eq 0 ]]; then
    for i in "${!ISSUE_MESSAGES[@]}"; do
      message="${ISSUE_MESSAGES[$i]}"
      fix_action="${ISSUE_FIXES[$i]}"
      if [[ -z "$fix_action" ]]; then
        log "$YELLOW${MSG[check.manual]}$WHITE — $message"
      fi
    done
  fi

  [[ "$changed" -eq 1 ]]
}

run_fix() {
  local round=0
  local hostname_fix_status hostname_fix_pending fix_action

  while (( round < 3 )); do
    collect_issues
    if [[ "${#ERRORS[@]}" -gt 0 ]]; then
      print_final_report
      return 2
    fi

    hostname_fix_pending=0
    for fix_action in "${ISSUE_FIXES[@]}"; do
      [[ "$fix_action" == "fix_hostname_hosts" ]] && hostname_fix_pending=1
    done
    if [[ "$round" -eq 0 && "$hostname_fix_pending" -eq 0 ]]; then
      print_hostname_configuration_warning fix
      hostname_fix_status=$?
      [[ "$hostname_fix_status" -eq 2 ]] && return 1
      if [[ "$hostname_fix_status" -ne 0 ]]; then
        [[ "${#ERRORS[@]}" -gt 0 ]] || add_error check.repair_hostname
        print_final_report
        return 2
      fi
    fi

    if [[ "${#ISSUE_MESSAGES[@]}" -eq 0 ]]; then
      print_final_report
      return 0
    fi

    print_issues
    if ! apply_issues; then
      if [[ "${#ERRORS[@]}" -gt 0 ]]; then
        print_final_report
        return 2
      fi
      collect_issues
      print_final_report
      [[ "${#ERRORS[@]}" -gt 0 ]] && return 2
      [[ "${#ISSUE_MESSAGES[@]}" -eq 0 ]] && return 0
      return 1
    fi
    round=$((round + 1))
  done

  collect_issues
  print_final_report
  [[ "${#ERRORS[@]}" -gt 0 ]] && return 2
  [[ "${#ISSUE_MESSAGES[@]}" -eq 0 ]] && return 0
  return 1
}

RISH_LANG=ru
if [[ -f "${SCRIPT_DIR}/rish_config.sh" ]]; then
  # Не переносим остальные настройки сервера в окружение проверки.
  RISH_LANG="$(source "${SCRIPT_DIR}/rish_config.sh" >/dev/null && printf '%s' "$RISH_LANG")" || exit 2
fi
source "${SCRIPT_DIR}/scripts/i18n.sh" || exit 2
RISH_HOME="$SCRIPT_DIR" rish_load_messages ssh || exit 2
for section in common server_management php_install certs rish_check; do
  RISH_HOME="$SCRIPT_DIR" rish_load_messages "$section" || exit 2
done

case "${1:-}" in
  --check-boot)
    # Только проверка перед рекомендацией reboot в меню обновлений.
    [[ $# == 1 ]] || exit 2
    latest_kernel="$(latest_installed_kernel)" && [[ -n "$latest_kernel" ]] || exit 1
    fix_kernel_default "$latest_kernel" "/boot/vmlinuz-${latest_kernel}"
    exit $?
    ;;
  "")
    MODE="check"
    ;;
  silent)
    MODE="check"
    SILENT=1
    shift
    ;;
  fix)
    MODE="fix"
    shift
    if [[ "${1:-}" == "--yes" ]]; then
      ASSUME_YES=1
      shift
    fi
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    usage
    exit 2
    ;;
esac

if [[ "$#" -gt 0 ]]; then
  usage
  exit 2
fi

if [[ "$MODE" == "fix" ]]; then
  run_fix
  status=$?
  # A configuration or repair error (2) takes precedence over a failed service check (1).
  if run_final_configtests; then
    restart_required_php_fpm || ((status != 0)) || status=1
    reload_required_apache || ((status != 0)) || status=1
  else
    rollback_pending_php_fpm_systemd_changes
    ((status != 0)) || status=1
  fi
  exit $status
fi

collect_issues
print_final_report
configtest_status=0
run_final_configtests || configtest_status=1

if [[ "${#ERRORS[@]}" -gt 0 ]]; then
  exit 2
fi

if [[ "${#ISSUE_MESSAGES[@]}" -gt 0 ]]; then
  exit 1
fi

if [[ "$configtest_status" -ne 0 ]]; then
  exit 1
fi

exit 0
