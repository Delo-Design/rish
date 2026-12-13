#!/usr/bin/env bash

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
RISH_LANG=ru
backupall2=""
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  source "$RISH_HOME/rish_config.sh" || exit 1
fi
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages apache || exit 1
rish_load_messages cron || exit 1
rish_load_messages server_management || exit 1
rish_load_messages mariadb_grants || exit 1
rish_load_messages delete_site || exit 1
source "$RISH_HOME/windows.sh" || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
WHITE=$'\033[0m'

fail() {
  printf -- "$1\n" "${@:2}" >&2
  printf '%s\n' "${MSG[delete_site.aborted]}" >&2
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  exit 1
}

source "$RISH_HOME/scripts/site_helpers.sh" ||
  fail "${MSG[common.load_failed]}" "${RED}$RISH_HOME/scripts/site_helpers.sh${WHITE}"
source "$RISH_HOME/scripts/mariadb_grants.sh" ||
  fail "${MSG[common.load_failed]}" "${RED}$RISH_HOME/scripts/mariadb_grants.sh${WHITE}"
source "$RISH_HOME/scripts/backup_source.sh" ||
  fail "${MSG[common.load_failed]}" "${RED}$RISH_HOME/scripts/backup_source.sh${WHITE}"

site_display_name() {
  local name="$1"
  local decoded_name

  if [[ "$name" =~ (xn\-\-) ]]; then
    decoded_name="$(idn2 -d "$name" 2>/dev/null)"
    if [[ -n "$decoded_name" && "$decoded_name" != "$name" ]]; then
      printf '%s (%s)' "$name" "$decoded_name"
      return 0
    fi
  else
    printf '%s' "$name"
    return 0
  fi

  printf '%s' "$name"
}

apache_vhost_directive_value() {
  local vhost_file="$1"
  local directive="$2"

  awk -v directive="$directive" '
    tolower($1)==tolower(directive) {gsub(/^["\047]|["\047]$/, "", $2); print $2; exit}
  ' "$vhost_file"
}

find_other_vhost_certificate_reference() {
  local certificate_file="$1" private_key_file="$2" vhost_file found

  for vhost_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$vhost_file" ]] || continue
    found="$(awk -v certificate_file="$certificate_file" -v private_key_file="$private_key_file" '
      {gsub(/^["\047]|["\047]$/, "", $2)}
      tolower($1)=="sslcertificatefile" && $2==certificate_file {print "yes"; exit}
      tolower($1)=="sslcertificatekeyfile" && $2==private_key_file {print "yes"; exit}
    ' "$vhost_file")" || return 1
    if [[ -n "$found" ]]; then
      printf '%s' "$vhost_file"
      return 0
    fi
  done
  return 0
}

remove_site_from_backup_list() {
  local list_file="$1"
  local list_dir list_name temp_file removed_count

  [[ -e "$list_file" || -L "$list_file" ]] || return 0
  if [[ ! -f "$list_file" || ! -r "$list_file" || -L "$list_file" ]]; then
    return 1
  fi

  removed_count="$(awk -F';' -v user="${user_name//\\/\\\\}" -v site="$site_name" '
    ($1 "") == (user "") && ($2 "") == (site "") { count++ }
    END { print count + 0 }
  ' < "$list_file")" || return 1
  [[ "$removed_count" =~ ^[0-9]+$ ]] || return 1
  ((removed_count > 0)) || return 0

  list_dir="$(dirname -- "$list_file")"
  list_name="${list_file##*/}"
  temp_file="$(mktemp -- "${list_dir}/.${list_name}.rish-tmp.XXXXXX")" || return 1
  if ! awk -F';' -v user="${user_name//\\/\\\\}" -v site="$site_name" '
    ($1 "") != (user "") || ($2 "") != (site "") { print }
  ' < "$list_file" > "$temp_file"; then
    rm -f -- "$temp_file"
    return 1
  fi
  if ! chmod --reference="$list_file" "$temp_file" ||
    ! chown --reference="$list_file" "$temp_file" ||
    ! mv -fT -- "$temp_file" "$list_file"; then
    rm -f -- "$temp_file"
    return 1
  fi

  printf -- "${MSG[delete_site.list_removed]}\n" "${GREEN}$site_label${WHITE}" "${YELLOW}$list_file${WHITE}"
}

remove_site_from_backup_lists() {
  local main_list="${backupall2:-$RISH_HOME/backup_list_all}" list_file status=0
  local -a backup_lists

  collect_backup_lists "$RISH_HOME" "$main_list" backup_lists
  if [[ ( -e "$main_list" || -L "$main_list" ) && ( ! -f "$main_list" || ! -r "$main_list" ) ]]; then
    backup_lists=("$main_list" "${backup_lists[@]}")
  fi

  for list_file in "${backup_lists[@]}"; do
    if ! remove_site_from_backup_list "$list_file"; then
      printf -- "${MSG[delete_site.list_failed]}\n" "${RED}$site_label${WHITE}" "${YELLOW}$list_file${WHITE}"
      status=1
    fi
  done
  return "$status"
}

check_site_for_deletion() {
  local parent_real site_real roots root root_real file
  if [[ ! -d "$site_path" ]]; then
    fail "${MSG[delete_site.missing]}" "${RED}$site_path${WHITE}"
  fi
  if ! parent_real="$(realpath -e -- "$directory")" || [[ "$parent_real" != "/var/www/$user_name/"* ]] ||
     ! site_real="$(realpath -e -- "$site_path")" || [[ "$site_real" != "$parent_real/"* ]]; then
    fail "${MSG[delete_site.unsafe]}" "${RED}$site_path${WHITE}"
  fi

  if [[ ! -f "${vhost_files[0]}" ]]; then
    fail "${MSG[delete_site.no_vhost]}" "${YELLOW}$site_path${WHITE}" "${YELLOW}${vhost_files[0]}${WHITE}"
  fi

  for file in "${vhost_files[@]}"; do
    if [[ -L "$file" ]]; then
      fail "${MSG[delete_site.link]}" "${YELLOW}$file${WHITE}"
    fi
    [[ -f "$file" ]] || continue
    if ! roots="$(rish_read_vhost_document_roots "$site_name" --inherit "$file")" || [[ -z "$roots" ]]; then
      fail "${MSG[delete_site.root_unknown]}" "${RED}$file${WHITE}"
    fi
    # Парсер DocumentRoot пропускает чужие vhost, а при удалении перемещается весь файл.
    if ! awk -v site="$site_name" '
      tolower($1) == "<virtualhost" { blocks++ }
      tolower($1) == "servername" {
        name = tolower($2)
        gsub(/^["\047]|["\047]$/, "", name)
        sub(/:[0-9]+$/, "", name)
        sub(/\.$/, "", name)
        if (name == site || name == "www." site) matching++
      }
      END { exit (blocks > 1 && matching != blocks) }
    ' "$file"; then
      fail "${MSG[delete_site.shared]}" "${YELLOW}$file${WHITE}" "${YELLOW}$site_name${WHITE}"
    fi
    # Как в меню F2, разрешаем удаление сайта с отсутствующим вложенным DocumentRoot.
    while IFS= read -r root; do
      if [[ "$root" != /* ]] || ! root_real="$(realpath -m -- "$root")" ||
         [[ "$root_real" != "$site_real" && "$root_real" != "$site_real/"* ]]; then
        fail "${MSG[delete_site.root_mismatch]}" "${RED}$root${WHITE}" "${YELLOW}$site_path${WHITE}"
      fi
    done <<< "$roots"
  done
}

directory="${1:-}"
directory="${directory%/}"
site_name="${2:-}"
site_path="$directory/$site_name"
delete_site_status=0

clear
if [[ ! "$directory" =~ ^/var/www/([a-zA-Z_][a-zA-Z0-9_-]*)/www$ ]]; then
  fail "${MSG[delete_site.directory]}" "${YELLOW}/var/www/<user>/www${WHITE}"
fi
user_name="${BASH_REMATCH[1]}"

if [[ "$site_name" =~ [[:cntrl:]] ]] || ! validate_site_name "$site_name"; then
  if [[ "$site_name" =~ (^|\.)xn-- ]] && ! idn2 -d "$site_name" >/dev/null 2>&1; then
    fail "${MSG[delete_site.punycode]}" "${YELLOW}$site_name${WHITE}"
  fi
  fail "${MSG[delete_site.invalid]}" "${YELLOW}$site_name${WHITE}"
fi
site_label="$(site_display_name "$site_name")"

vhost_files=(
  "/etc/httpd/conf.d/${site_name}.conf"
  "/etc/httpd/conf.d/${site_name}-ssl.conf"
  "/etc/httpd/conf.d/${site_name}-le-ssl.conf"
)
selectel_vhost_file="/etc/httpd/conf.d/${site_name}-selectel-ssl.conf"
selectel_certificate_script="$RISH_HOME/scripts/certificates/selectel.sh"
selectel_lock_fd=""
selectel_cleanup_failed=0

check_site_for_deletion
printf -- "${MSG[delete_site.question]}\n" "${RED}$site_label${WHITE}"
choice=0
vertical_menu current 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}" || choice=$?
((choice == 1)) || exit 0

if [[ -f "$selectel_vhost_file" ]] &&
  grep -Fqx '# Managed by RISH Selectel certificate integration.' "$selectel_vhost_file"; then
  command -v flock >/dev/null 2>&1 || fail "${MSG[common.command_missing]}" "${RED}flock${WHITE}"
  exec {selectel_lock_fd}> /run/lock/rish-selectel-certificates.lock || fail "${MSG[delete_site.lock_open]}"
  flock -n "$selectel_lock_fd" || fail "${MSG[delete_site.lock_busy]}"
  vhost_files+=("$selectel_vhost_file")
fi
check_site_for_deletion

vhost_backup_dir="$(mktemp -d)" || fail "${MSG[delete_site.temp_failed]}"
apache_reloaded=0

restore_vhosts() {
  local file status=0
  trap - EXIT
  for file in "$vhost_backup_dir"/*.conf; do
    [[ -f "$file" || -L "$file" ]] || continue
    if [[ -e "/etc/httpd/conf.d/${file##*/}" || -L "/etc/httpd/conf.d/${file##*/}" ]] ||
       ! mv "$file" /etc/httpd/conf.d/; then
      printf -- "${MSG[common.restore_failed]}\n" "${RED}$file${WHITE}" >&2
      status=1
    fi
  done
  if ((status)) || ! rmdir "$vhost_backup_dir"; then
    printf -- "${MSG[delete_site.restore_failed]}\n" "${YELLOW}$vhost_backup_dir${WHITE}" >&2
    return 1
  fi
  printf -- "${MSG[delete_site.restored]}\n" "${YELLOW}$site_label${WHITE}"
  if ((apache_reloaded)) && ! { apachectl configtest && systemctl reload httpd; }; then
    printf '%s\n' "${MSG[apache.reload.failed]}" >&2
    return 1
  fi
}

trap restore_vhosts EXIT
for vhost_file in "${vhost_files[@]}"; do
  [[ -f "$vhost_file" ]] || continue
  if ! mv "$vhost_file" "$vhost_backup_dir/"; then
    restore_vhosts
    fail "${MSG[delete_site.move_failed]}" "${YELLOW}$vhost_file${WHITE}"
  fi
done
if [[ ! -f "$vhost_backup_dir/$site_name.conf" ]]; then
  restore_vhosts
  fail "${MSG[delete_site.move_failed]}" "${YELLOW}${vhost_files[0]}${WHITE}"
fi
printf -- "${MSG[delete_site.disabled]}\n" "${YELLOW}$site_label${WHITE}"

if ! apachectl configtest; then
  restore_vhosts
  fail "${MSG[apache.reload.config_error]}"
fi
if ! systemctl reload httpd; then
  restore_vhosts
  fail "${MSG[apache.reload.failed]}"
fi
apache_reloaded=1
printf -- "${MSG[apache.reload.success]}\n" "${GREEN}Apache${WHITE}"

backup_job_dir="/var/www/${user_name}/backups/${site_name}"
if [[ -e "$backup_job_dir" || -L "$backup_job_dir" ]]; then
  if ! bash "$RISH_HOME/scripts/joomla_backup.sh" disable "$user_name" "$site_name"; then
    restore_vhosts
    fail "${MSG[delete_site.backup_disable]}"
  fi
fi

if ! rm -R -- "$site_path"; then
  restore_vhosts
  fail "${MSG[delete_site.folder_failed]}" "${RED}$site_path${WHITE}"
fi
trap - EXIT
printf -- "${MSG[delete_site.folder_removed]}\n" "${GREEN}$site_label${WHITE}"

if ! remove_site_from_backup_lists; then
  delete_site_status=1
fi

certbot_vhost_backup="${vhost_backup_dir}/${site_name}-le-ssl.conf"
certbot_fullchain_file=""
certbot_private_key_file=""
certbot_certificate_file=""
certbot_lineage_dir=""
certbot_lineage_name=""
if [[ -f "$certbot_vhost_backup" ]]; then
  certbot_fullchain_file="$(apache_vhost_directive_value "$certbot_vhost_backup" SSLCertificateFile)"
  certbot_private_key_file="$(apache_vhost_directive_value "$certbot_vhost_backup" SSLCertificateKeyFile)"
  if [[ "$certbot_fullchain_file" == /etc/letsencrypt/live/*/fullchain.pem ]]; then
    certbot_lineage_dir="${certbot_fullchain_file%/fullchain.pem}"
    certbot_lineage_name="${certbot_lineage_dir#/etc/letsencrypt/live/}"
  fi
  if [[ -z "$certbot_lineage_name" ||
    "$certbot_lineage_name" == */* || "$certbot_lineage_name" == . || "$certbot_lineage_name" == .. ||
    "$certbot_private_key_file" != "${certbot_lineage_dir}/privkey.pem" ]]; then
    printf -- "${MSG[delete_site.certbot_unknown]}\n" "${YELLOW}$certbot_vhost_backup${WHITE}"
    delete_site_status=1
    certbot_lineage_dir=""
  else
    certbot_certificate_file="${certbot_lineage_dir}/cert.pem"
  fi
fi

selectel_vhost_backup="${vhost_backup_dir}/${site_name}-selectel-ssl.conf"
if [[ -f "$selectel_vhost_backup" ]]; then
  if [[ -f "$selectel_certificate_script" ]]; then
    if ! RISH_SELECTEL_CERT_LOCK_HELD=1 \
      bash "$selectel_certificate_script" cleanup-local-files "$selectel_vhost_backup"; then
      printf -- "${MSG[delete_site.selectel_failed]}\n" "${RED}$site_label${WHITE}"
      selectel_cleanup_failed=1
      delete_site_status=1
    fi
  else
    printf -- "${MSG[delete_site.selectel_missing]}\n" "${YELLOW}$site_label${WHITE}"
    selectel_cleanup_failed=1
    delete_site_status=1
  fi
fi

dns_domain_dir="$RISH_HOME/dns/domains/$site_name"
if [[ -e "$dns_domain_dir" || -L "$dns_domain_dir" ]]; then
  if [[ ! -f "$selectel_certificate_script" ]]; then
    printf -- "${MSG[delete_site.dns_unknown]}\n" "${YELLOW}$dns_domain_dir${WHITE}"
    delete_site_status=1
  elif dns_cleanup_result="$(
    if [[ -n "$selectel_lock_fd" ]]; then
      export RISH_SELECTEL_CERT_LOCK_HELD=1
    fi
    bash "$selectel_certificate_script" cleanup-dns-if-unused "$dns_domain_dir"
  )"; then
    if [[ "$dns_cleanup_result" == "in-use" ]]; then
      printf -- "${MSG[delete_site.dns_shared]}\n" "${GREEN}$site_label${WHITE}"
    else
      printf -- "${MSG[delete_site.dns_removed]}\n" "${GREEN}$site_label${WHITE}"
    fi
  else
    printf -- "${MSG[delete_site.dns_failed]}\n" "${RED}$site_label${WHITE}"
    delete_site_status=1
  fi
fi
if [[ -n "$selectel_lock_fd" ]]; then
  flock -u "$selectel_lock_fd"
  exec {selectel_lock_fd}>&-
fi

# Отзыв и удаление допустимы только после проверки остальных конфигураций Apache.
certificate_can_be_removed() {
  local other_vhost
  if ! other_vhost="$(find_other_vhost_certificate_reference "$1" "$2")"; then
    printf -- "${MSG[delete_site.cert_check_failed]}\n" "${YELLOW}$3${WHITE}"
    delete_site_status=1
    return 1
  fi
  if [[ -n "$other_vhost" ]]; then
    printf -- "${MSG[delete_site.cert_shared]}\n" "${YELLOW}$3${WHITE}" "${YELLOW}$other_vhost${WHITE}"
    return 1
  fi
}

if [[ -n "$certbot_certificate_file" ]] &&
  certificate_can_be_removed "$certbot_fullchain_file" "$certbot_private_key_file" "$certbot_lineage_name"; then
  if ! command -v certbot >/dev/null 2>&1; then
    printf -- "${MSG[common.command_missing]}\n" "${RED}certbot${WHITE}"
    printf -- "${MSG[delete_site.certbot_kept]}\n" "${YELLOW}$certbot_lineage_name${WHITE}"
    delete_site_status=1
  elif [[ ! -f "$certbot_certificate_file" ]]; then
    printf -- "${MSG[delete_site.certbot_missing]}\n" "${YELLOW}$certbot_certificate_file${WHITE}"
    delete_site_status=1
  else
    printf -- "${MSG[delete_site.certbot_revoke]}\n" "${GREEN}$certbot_lineage_name${WHITE}"
    if ! certbot revoke \
      --cert-path "$certbot_certificate_file" \
      --delete-after-revoke \
      --non-interactive; then
      printf '%s\n' "${MSG[delete_site.certbot_failed]}"
      if [[ -f "$certbot_certificate_file" ]]; then
        printf -- "${MSG[delete_site.certbot_retry]}\n" "${YELLOW}$certbot_lineage_dir${WHITE}"
      else
        printf '%s\n' "${MSG[delete_site.certbot_logs]}"
      fi
      delete_site_status=1
    fi
  fi
fi

vhosts_removed=0
if ((selectel_cleanup_failed == 1)); then
  for vhost_file in "$vhost_backup_dir"/*; do
    [[ -f "$vhost_file" && "$vhost_file" != "$selectel_vhost_backup" ]] || continue
    rm -f -- "$vhost_file"
  done
  printf -- "${MSG[delete_site.retry_data]}\n" "${YELLOW}$selectel_vhost_backup${WHITE}"
  if [[ -f "$selectel_certificate_script" ]]; then
    printf -v retry_command 'bash %q cleanup-local-files %q' "$selectel_certificate_script" "$selectel_vhost_backup"
    printf -- "${MSG[delete_site.retry_command]}\n" "$retry_command"
  fi
elif ! rm -rf -- "$vhost_backup_dir"; then
  printf -- "${MSG[common.remove_directory]}\n" "${RED}$vhost_backup_dir${WHITE}"
  delete_site_status=1
else
  vhosts_removed=1
fi

if rm -f -- \
  /var/www/"${user_name}"/logs/"${site_name}"-access-log* \
  /var/www/"${user_name}"/logs/"${site_name}"-error-log* &>/dev/null; then
  printf '%s\n' "${MSG[delete_site.logs_removed]}"
else
  printf '%s\n' "${MSG[delete_site.logs_failed]}"
  delete_site_status=1
fi

database_status=0
rish_database_exists "$site_name" -u root || database_status=$?
if ((database_status == 0)); then
  printf '%s\n' "${MSG[delete_site.database_found]}"
  if mariadb-admin -f -u root drop "$site_name"; then
    printf -- "${MSG[delete_site.database_removed]}\n" "${GREEN}$site_label${WHITE}"
    if ! rish_database_cleanup_dropped_grants "$site_name" -u root; then
      delete_site_status=1
    fi
  else
    printf -- "${MSG[delete_site.database_failed]}\n" "${RED}$site_label${WHITE}"
    delete_site_status=1
  fi
elif ((database_status != 1)); then
  printf -- "${MSG[delete_site.database_unknown]}\n" "${YELLOW}$site_label${WHITE}"
  delete_site_status=1
fi

remove_site_ssl_file() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  if rm -f -- "$file"; then
    printf -- "$2\n" "${YELLOW}$file${WHITE}"
  else
    printf -- "${MSG[common.remove_file]}\n" "${RED}$file${WHITE}"
    delete_site_status=1
  fi
}

local_ssl_key="/etc/pki/tls/private/${site_name}.key"
local_ssl_cert="/etc/pki/tls/certs/${site_name}.crt"
if [[ -f "$local_ssl_key" || -f "$local_ssl_cert" ]] &&
  certificate_can_be_removed "$local_ssl_cert" "$local_ssl_key" "$local_ssl_cert"; then
  remove_site_ssl_file "$local_ssl_key" "${MSG[delete_site.key_removed]}"
  remove_site_ssl_file "$local_ssl_cert" "${MSG[delete_site.cert_removed]}"
fi

if ! source "$RISH_HOME/create_hotlist.sh"; then
  printf -- "${MSG[common.load_failed]}\n" "${RED}$RISH_HOME/create_hotlist.sh${WHITE}"
  delete_site_status=1
elif ! create_hotlist; then
  printf -- "${MSG[common.update_failed]}\n" "${RED}Midnight Commander hotlist${WHITE}"
  delete_site_status=1
fi

show_site_cron() {
  local owner="$1" content rc=0
  content="$(LC_ALL=C crontab -l -u "$owner" 2>&1)" || rc=$?
  if ((rc != 0)) && [[ "$rc" != 1 || "$content" != "no crontab for $owner" ]]; then
    printf -- "\n${MSG[cron.read_error]}\n" "${YELLOW}$owner${WHITE}" >&2
    printf '%s\n' "$content" >&2
    delete_site_status=1
    return
  fi
  printf -- "\n${MSG[delete_site.cron_user]}\n" "${YELLOW}$owner${WHITE}"
  if ((rc == 1)) || [[ -z "$content" ]]; then
    printf '%s\n' "${MSG[delete_site.cron_empty]}"
  else
    printf '%s\n' "$content"
  fi
}

printf '%s\n' "${MSG[delete_site.cron_check]}"
printf -- "${MSG[delete_site.cron_help]}\n" "${MSG[server.menu.cron]}"
show_site_cron root
show_site_cron "$user_name"
if ((vhosts_removed)); then
  printf -- "\n${MSG[delete_site.configs_removed]}\n" "${GREEN}$site_label${WHITE}"
fi
vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
exit "$delete_site_status"
