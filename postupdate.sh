#!/usr/bin/env bash

source /root/rish/windows.sh
GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'
version_gt() {
  test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"
}

source /root/rish/scripts/i18n.sh || exit 1
# Проверяем настройку в самом конфиге, даже если RISH_LANG задан в окружении.
unset RISH_LANG
if ! source /root/rish/rish_config.sh; then
  RISH_HOME=/root/rish rish_load_messages common || exit 1
  printf -- "${MSG[common.config_read_failed]}\n" /root/rish/rish_config.sh >&2
  exit 1
fi
RISH_HOME=/root/rish rish_load_messages common || exit 1
RISH_HOME=/root/rish rish_load_messages steps || exit 1
RISH_HOME=/root/rish rish_load_messages postupdate || exit 1
source /root/rish/scripts/steps.sh || exit 1
if [[ -f "$COMPLETED_STEPS_FILE" ]]; then
  rm -f -- "$LEGACY_COMPLETED_STEPS_FILE"
fi
if ! initialize_completed_steps; then
  exit 1
fi

if [[ ! -v RISH_LANG ]]; then
  RISH_LANG=ru
  if ! printf '\nRISH_LANG=%s\n' "$RISH_LANG" >> /root/rish/rish_config.sh; then
    printf -- "${MSG[common.write_failed]}\n" /root/rish/rish_config.sh >&2
    exit 1
  fi
fi

source /root/rish/php_helpers.sh
source /root/rish/scripts/ssh_authentication.sh
source /root/rish/scripts/cron_access.sh
source /root/rish/scripts/user_credentials.sh
source /root/rish/scripts/dns_management.sh
RISH_HOME=/root/rish rish_load_messages install_rclone || exit 1
RISH_HOME=/root/rish rish_load_messages epel || exit 1
source /root/rish/scripts/install_rclone.sh
source /root/rish/scripts/epel.sh
source /root/rish/scripts/server_common.sh

# Удаление устаревшего обработчика конфигурации Joomla
rm -f -- /root/rish/scripts/cms_database_config.php

# Удаление устаревших копий шаблонов из корня RISH
if [[ -f /root/rish/templates/mc.menu ]]; then
  rm -f /root/rish/mc.menu
fi
if [[ -f /root/rish/templates/mc.menu.local ]]; then
  rm -f /root/rish/mc.menu.local
fi
for legacy_script in phpmyadmin_install.sh create_swapfile.sh checkip.sh php_restart.sh \
  certs.sh mariadb_install.sh mariadb_repo_setup.sh apache_restart.sh cron_users.sh \
  mariadb_restart.sh local_router.sh clonesite.sh ydisk_oauth_device_login.sh; do
  [[ -f "/root/rish/$legacy_script" ]] || continue
  if [[ ! -f "/root/rish/scripts/$legacy_script" ]]; then
    printf '%s\n' "${MSG[postupdate.incomplete]}" >&2
    printf -- "${MSG[common.file_missing]}\n" "$RED/root/rish/scripts/$legacy_script$WHITE" >&2
    printf '%s\n' "${MSG[postupdate.reinstall]}" >&2
    exit 1
  fi
  rm -f -- "/root/rish/$legacy_script"
done
for archive in /root/rish/phpMyAdmin-*-all-languages.tar.gz; do
  if [[ -f "$archive" && -f "/root/rish/templates/$(basename "$archive")" ]]; then
    rm -f "$archive"
  fi
done

if ! check_step "$RISH_DNS_MANAGEMENT_MIGRATION_STEP"; then
  RISH_HOME=/root/rish rish_load_messages server_management || exit 1
  rish_dns_management_migrate_legacy_state
  dns_migration_status=$?
  case "$dns_migration_status" in
    0)
      mark_step_completed "$RISH_DNS_MANAGEMENT_MIGRATION_STEP"
      ;;
    2)
      printf -- "${MSG[server.dns_conflict]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}" \
        "${YELLOW}${RISH_DNS_LEGACY_DISABLED_DIR}${WHITE}"
      printf '%s\n' "${MSG[server.dns_choose]}"
      ;;
    *)
      printf '%s\n' "${MSG[server.dns_migration_error]}" >&2
      exit 1
      ;;
  esac
fi

update_joomla_backup_path() {
  local unit=rish-joomla-backup@.path watchers='rish-joomla-backup@*.path'
  local template="/root/rish/templates/systemd/$unit" installed="/etc/systemd/system/$unit"
  local checksum packaged temporary
  # Штатный шаблон 2.10.0–2.10.6 не отслеживает cloud-check.request.
  local old_hash=df8ba452338de9a0bc1902aaee4b09f335cc17af6655198e87a1e38dcd104742

  [[ -e "$installed" || -L "$installed" ]] || return 0
  if [[ -L "$installed" || ! -f "$installed" ]]; then
    printf -- "${MSG[postupdate.joomla.custom]}\n" "$YELLOW$installed$WHITE"
    return 0
  fi
  if ! checksum="$(sha256sum <"$installed")"; then
    printf -- "${MSG[common.file_read_failed]}\n" "$RED$installed$WHITE" >&2
    return 1
  fi
  if ! grep -Fxq 'PathExists=%f/inbox/cloud-check.request' "$template" ||
     ! packaged="$(sha256sum <"$template")"; then
    printf '%s\n' "${MSG[postupdate.incomplete]}" "${MSG[postupdate.reinstall]}" >&2
    return 1
  fi
  if [[ "${checksum%% *}" == "$old_hash" ]]; then
    if ! temporary="$(mktemp -- "$installed.XXXXXXXX")" ||
       ! install -o root -g root -m 0644 -- "$template" "$temporary" ||
       ! mv -fT -- "$temporary" "$installed"; then
      [[ -z "$temporary" ]] || rm -f -- "$temporary"
      printf -- "${MSG[common.update_failed]}\n" "$RED$installed$WHITE" >&2
      return 1
    fi
  elif [[ "$checksum" != "$packaged" ]]; then
    printf -- "${MSG[postupdate.joomla.custom]}\n" "$YELLOW$installed$WHITE"
    return 0
  fi

  # После сбоя systemctl шаблон уже мог обновиться. Повторяем только применение.
  if ! systemctl daemon-reload || ! systemctl try-restart "$watchers"; then
    printf -- "${MSG[postupdate.joomla.apply_failed]}\n" "$RED$unit$WHITE" >&2
    return 1
  fi
  # После неудачного перезапуска try-restart пропускает экземпляры в состоянии failed.
  if [[ "$checksum" == "$packaged" ]] && systemctl is-failed --quiet "$watchers"; then
    printf -- "${MSG[postupdate.joomla.watcher_failed]}\n" "$YELLOW$watchers$WHITE" >&2
    return 1
  fi
}

STEP=5700
if ! check_step "$STEP"; then
  update_joomla_backup_path || exit 1
  mark_step_completed "$STEP" || exit 1
fi

# Обновление меню Midnight Commander
bash /root/rish/scripts/mc_menu.sh || exit 1

Install() {
  if ! rpm -q "$@" >/dev/null 2>&1; then
    printf -- "${MSG[common.package.install]}\n" "${GREEN}${*}${WHITE}"
    if yum -y install "$@"; then
      printf -- "${MSG[common.package.installed]}\n" "${GREEN}${*}${WHITE}"
    else
      printf -- "${MSG[common.package.retry]}\n" "${RED}${*}${WHITE}"
      yum clean all
      yum makecache
      if yum -y install "$@"; then
        printf -- "${MSG[common.package.recovered]}\n" "${GREEN}${*}${WHITE}"
      else
        printf -- "${MSG[common.package.failed]}\n" "${RED}${*}${WHITE}"
        exit 1
      fi
    fi
    echo
  else
    printf -- "${MSG[common.package.present]}\n" "${GREEN}${*}${WHITE}"
  fi
}

InstallOptional() {
  local package="$1"

  if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
    printf -- "${MSG[common.package.present]}\n" "${GREEN}${package}${WHITE}"
    return 0
  fi

  printf -- "${MSG[common.package.optional]}\n" "${GREEN}${package}${WHITE}"
  if yum -y install "$package" && command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
    printf -- "${MSG[common.package.installed]}\n" "${GREEN}${package}${WHITE}"
    return 0
  fi

  printf -- "${MSG[common.package.age_unavailable]}\n" "${YELLOW}${package}${WHITE}"
  return 1
}

rollback_php_fpm_hardening_update() {
  local php_version="$1"
  local restart_service="$2"
  local service="${php_version}-php-fpm"

  if ! rollback_php_fpm_systemd_conf "$php_version"; then
    printf -- "${MSG[common.fpm.rollback_failed]}\n" "$RED$service$WHITE"
    return 1
  fi
  if ! systemctl daemon-reload; then
    printf -- "${MSG[common.fpm.rollback_reload_failed]}\n" "$RED$service$WHITE"
    return 1
  fi

  if [[ "$restart_service" -eq 1 ]]; then
    if ! systemctl restart "$service"; then
      printf -- "${MSG[common.fpm.rollback_start_failed]}\n" "$RED$service$WHITE"
      return 1
    fi
    printf -- "${MSG[common.fpm.rollback_started]}\n" "$YELLOW$service$WHITE"
  else
    printf -- "${MSG[common.fpm.rollback_done]}\n" "$YELLOW$service$WHITE"
  fi
}

if ! rish_recover_hoztnode_epel /etc/yum.repos.d "${RISH_HOME:-/root/rish}/backups/repositories"; then
  printf '%s\n' "${MSG[epel.hoztnode.retry]}"
fi

STEP=925
if ! check_step "$STEP"; then
  if ! rish_ensure_system_logrotate; then
    printf '%s\n' "${MSG[common.logrotate.failed]}" >&2
    RISH_HOME=/root/rish rish_load_messages update || exit 1
    printf '%s\n' "${MSG[update.retry]}" >&2
    exit 1
  fi
  mark_step_completed "$STEP" || exit 1
fi

if ! rish_run_openh264_steps; then
  printf '%s\n' "${MSG[epel.openh264.update_continues]}" "${MSG[epel.openh264.retry_update]}"
fi

STEP=200
if ! check_step "$STEP"; then
  Install dnf-utils
  mark_step_completed "$STEP"
fi

STEP=1000
if ! check_step "$STEP"; then
  if InstallOptional age; then
    mark_step_completed "$STEP"
  fi
fi

STEP=1100
if ! check_step "$STEP"; then
  Install pv
  mark_step_completed "$STEP"
fi

STEP=3400
if ! check_step "$STEP" || ! command -v jq >/dev/null 2>&1 ||
  ! command -v rclone >/dev/null 2>&1 || ! rclone version >/dev/null 2>&1; then
  Install jq
  if ! install_rclone; then
    printf -- "${MSG[common.package.verify_failed]}\n" "${RED}rclone${WHITE}" >&2
    exit 1
  fi
  printf -- "${MSG[common.package.installed]}\n" "${GREEN}$(rclone version | sed -n '1p')${WHITE}"
  if ! check_step "$STEP"; then
    mark_step_completed "$STEP"
  fi
fi

STEP=3600
if ! check_step "$STEP"; then
  Install bind-utils
  mark_step_completed "$STEP"
fi

STEP=5000
if ! check_step "$STEP"; then
  if ! legacy_user_credentials_exist; then
    mark_step_completed "$STEP"
  else
    RISH_HOME=/root/rish rish_load_messages user_credentials || exit 1
    printf '\n%s\n\n' "${MSG[credentials.migration.title]}"
    if migrate_all_legacy_user_credentials; then
      mark_step_completed "$STEP"
    else
      printf '%s\n' "${MSG[credentials.migration.retry]}"
    fi
  fi
fi

STEP=3000
if ! check_step "$STEP"; then
  mapfile -t php_fpm_hardening_versions < <(get_installed_php_versions)
  php_fpm_hardening_pending_versions=()

  for php_fpm_hardening_version in "${php_fpm_hardening_versions[@]}"; do
    if ! php_fpm_systemd_conf_matches "$php_fpm_hardening_version" || ! php_fpm_systemd_security_is_effective "$php_fpm_hardening_version"; then
      php_fpm_hardening_pending_versions+=("$php_fpm_hardening_version")
    fi
  done

  if [[ "${#php_fpm_hardening_pending_versions[@]}" -eq 0 ]]; then
    mark_step_completed "$STEP"
  else
    RISH_HOME=/root/rish rish_load_messages php_install || exit 1
    printf "\n${MSG[postupdate.fpm.title]}\n\n" "${GREEN}PHP-FPM${WHITE}"
    printf -- "${MSG[postupdate.fpm.access]}\n" '/home, /root, /run/user'
    printf -- "${MSG[postupdate.fpm.privileges]}\n" 'SUID/SGID'
    printf -- "${MSG[postupdate.fpm.sites]}\n\n" /var/www
    printf -- "${MSG[postupdate.fpm.restart]}\n" "${YELLOW}PHP-FPM${WHITE}"
    printf '%s\n' "${MSG[postupdate.fpm.confirm]}"

    if vertical_menu "current" 2 0 13 "${MSG[common.yes]}" "${MSG[common.no]}"; then
      php_fpm_hardening_failed=0
      printf '\n%s\n' "${MSG[postupdate.fpm.applying]}"

      for php_fpm_hardening_version in "${php_fpm_hardening_pending_versions[@]}"; do
        php_fpm_service="${php_fpm_hardening_version}-php-fpm"
        php_fpm_hardening_was_active=0
        if systemctl is-active --quiet "$php_fpm_service"; then
          php_fpm_hardening_was_active=1
        fi

        if ! write_php_fpm_systemd_conf "$php_fpm_hardening_version" "${MSG[php.install.config.custom]}" \
          "${MSG[common.backup_file]}" "${MSG[php.install.config.review_backup]}"; then
          printf "  ${MSG[php.install.fpm.write_failed]}\n" "$RED$php_fpm_service$WHITE"
          php_fpm_hardening_failed=1
          continue
        fi

        if ! systemctl daemon-reload; then
          printf "  ${MSG[php.install.fpm.reload_failed]}\n" "$RED$php_fpm_service$WHITE"
          rollback_php_fpm_hardening_update "$php_fpm_hardening_version" 0
          php_fpm_hardening_failed=1
          continue
        fi

        if ! php_fpm_systemd_security_is_effective "$php_fpm_hardening_version"; then
          printf "  ${MSG[php.install.fpm.security_failed]}\n" "$RED$php_fpm_service$WHITE"
          rollback_php_fpm_hardening_update "$php_fpm_hardening_version" 0
          php_fpm_hardening_failed=1
          continue
        fi

        php_fpm_hardening_binary="/opt/remi/${php_fpm_hardening_version}/root/usr/sbin/php-fpm"
        if php_fpm_hardening_test_output="$("$php_fpm_hardening_binary" -t 2>&1)"; then
          php_fpm_hardening_test_output="$(printf '%s\n' "$php_fpm_hardening_test_output" | sed '/NOTICE: configuration file .* test is successful$/d')"
          [[ -z "$php_fpm_hardening_test_output" ]] || printf '%s\n' "$php_fpm_hardening_test_output"
        else
          [[ -z "$php_fpm_hardening_test_output" ]] || printf '%s\n' "$php_fpm_hardening_test_output"
          printf -- "${MSG[common.fpm.invalid]}\n" "$RED$php_fpm_service$WHITE"
          rollback_php_fpm_hardening_update "$php_fpm_hardening_version" 0
          php_fpm_hardening_failed=1
          continue
        fi

        if [[ "$php_fpm_hardening_was_active" -eq 1 ]]; then
          if systemctl restart "$php_fpm_service"; then
            if ! commit_php_fpm_systemd_conf "$php_fpm_hardening_version"; then
              printf -- "${MSG[common.fpm.cleanup_failed]}\n" "$YELLOW$php_fpm_service$WHITE"
              php_fpm_hardening_failed=1
              continue
            fi
            printf -- "${MSG[common.fpm.restarted]}\n" "$GREEN$php_fpm_service$WHITE"
          else
            printf -- "${MSG[common.fpm.restart_failed]}\n" "$RED$php_fpm_service$WHITE"
            printf -- "${MSG[common.fpm.rollback]}\n" "$YELLOW$php_fpm_service$WHITE"
            rollback_php_fpm_hardening_update "$php_fpm_hardening_version" 1
            php_fpm_hardening_failed=1
          fi
        else
          if ! commit_php_fpm_systemd_conf "$php_fpm_hardening_version"; then
            printf -- "${MSG[postupdate.fpm.cleanup_pending]}\n" "$YELLOW$php_fpm_service$WHITE"
            php_fpm_hardening_failed=1
            continue
          fi
          printf -- "${MSG[postupdate.fpm.inactive]}\n" "$YELLOW$php_fpm_service$WHITE"
        fi
      done

      if [[ "$php_fpm_hardening_failed" -eq 0 ]]; then
        printf '\n%s\n' "${MSG[postupdate.fpm.done]}"
        mark_step_completed "$STEP"
      else
        printf '\n%s\n' "${MSG[postupdate.fpm.partial]}"
      fi
    else
      printf '\n%s\n' "${MSG[postupdate.fpm.skipped]}"
    fi
  fi
fi

STEP=1200
if ! check_step "$STEP"; then
  if cron_allow_is_secure; then
    mark_step_completed "$STEP"
  else
    printf "\n${MSG[postupdate.cron_access.title]}\n\n" "${GREEN}CRON${WHITE}"
    printf -- "${MSG[common.cron.restrict]}\n" "${YELLOW}root${WHITE}"
    if configure_cron_allow; then
      printf -- "${MSG[postupdate.cron_access.configured]}\n" "$GREEN$RISH_CRON_ALLOW_FILE$WHITE"
      mark_step_completed "$STEP"
    else
      printf -- "${MSG[common.cron.failed]}\n" "$YELLOW$RISH_CRON_ALLOW_FILE$WHITE"
      printf '%s\n' "${MSG[postupdate.cron_access.retry]}"
    fi
  fi
fi

RISH_HOME=/root/rish rish_load_messages ssh || exit 1

print_sftp_key_location() {
  echo
  printf '%s\n' "${MSG[ssh.update.location]}"
  printf "  ${MSG[ssh.update.directory]}\n" "${YELLOW}${RISH_SFTP_AUTHORIZED_KEYS_DIR}${WHITE}"
  printf "  ${MSG[ssh.update.edit]}\n" "${YELLOW}${RISH_SFTP_AUTHORIZED_KEYS_DIR}${WHITE}"
  printf "  ${MSG[ssh.update.hotlist]}\n" 'Ctrl+\' "$RISH_SFTP_AUTHORIZED_KEYS_DIR"
  if [[ "${SFTP_KEYS_MIGRATED:-0}" -eq 1 ]]; then
    echo
    printf '%s\n' "${MSG[ssh.update.review]}"
    printf -- "${MSG[ssh.update.no_comment]}\n" "$YELLOW" "$WHITE"
  fi
}

STEP=5200
if ! check_step "$STEP"; then
  if rish_sftp_configuration_is_secure; then
    mark_step_completed "$STEP"
    if ! check_step 4800; then
      mark_step_completed 4800
    fi
  else
    effective_settings="$(get_effective_ssh_authentication)" || effective_settings=""
    read -r password_authentication _ <<<"$effective_settings"

    if [[ "$password_authentication" == "yes" || "$password_authentication" == "no" ]]; then
      echo
      printf -- "${MSG[ssh.update.title]}\n" "${GREEN}SFTP${WHITE}"
      echo
      printf -- "${MSG[ssh.update.move]}\n" "$RISH_SSH_CONFIG_FILE"
      if configure_ssh_password_authentication "$password_authentication"; then
        echo
        printf '%s\n' "${MSG[ssh.update.effective]}"
        print_effective_ssh_authentication
        echo
        printf -- "${MSG[ssh.update.applied]}\n" "$GREEN" "$WHITE"
        if [[ "$password_authentication" == "yes" ]]; then
          echo
          printf -- "${MSG[ssh.enabled]}\n" "$YELLOW" "$WHITE"
          printf '%s\n' "${MSG[ssh.password_risk]}" "${MSG[ssh.update.recommend]}"
        fi
        print_sftp_key_location
        mark_step_completed "$STEP"
        if ! check_step 4800; then
          mark_step_completed 4800
        fi
      else
        printf '%s\n' "${MSG[ssh.update.retry]}"
      fi
    else
      printf -- "${MSG[ssh.update.auth_failed]}\n" "${YELLOW}PasswordAuthentication${WHITE}" "sshd -T"
      printf '%s\n' "${MSG[ssh.update.retry]}"
    fi
  fi
fi

STEP=4800
if ! check_step "$STEP"; then
  if rish_sftp_configuration_is_secure; then
    mark_step_completed "$STEP"
  else
    effective_settings="$(get_effective_ssh_authentication)" || effective_settings=""
    read -r password_authentication _ <<<"$effective_settings"

    if [[ "$password_authentication" == "yes" || "$password_authentication" == "no" ]]; then
      echo
      printf -- "${MSG[ssh.update.title]}\n" "${GREEN}SFTP${WHITE}"
      echo
      printf '%s\n' "${MSG[ssh.update.restrict]}"
      printf -- "${MSG[ssh.update.check_keys]}\n" "$RISH_SFTP_AUTHORIZED_KEYS_DIR"
      if configure_ssh_password_authentication "$password_authentication"; then
        echo
        printf -- "${MSG[ssh.update.applied]}\n" "$GREEN" "$WHITE"
        print_sftp_key_location
        mark_step_completed "$STEP"
      else
        printf -- "${MSG[ssh.install.sftp_failed]}\n" "${YELLOW}SFTP${WHITE}"
        printf '%s\n' "${MSG[ssh.update.retry]}"
      fi
    else
      printf -- "${MSG[ssh.update.auth_failed]}\n" "${YELLOW}PasswordAuthentication${WHITE}" "sshd -T"
      printf '%s\n' "${MSG[ssh.update.retry]}"
    fi
  fi
fi

STEP=3500
if ! check_step "$STEP"; then
  rclone_config_dump=""
  yandex_remotes_output=""
  yandex_total=0
  yandex_updated=0
  yandex_skipped=0
  yandex_failed=0
  printf -v yandex_title -- "${MSG[postupdate.yandex.check]}" hard_delete "${GREEN}rclone${WHITE}"

  if ! rclone_config_dump="$(rclone config dump 2>/dev/null)"; then
    yandex_failed=1
    printf '%s\n' "$yandex_title"
    printf -- "${MSG[postupdate.yandex.read_failed]}\n" 'rclone config dump'
  elif [ -z "$rclone_config_dump" ]; then
    yandex_failed=1
    printf '%s\n' "$yandex_title"
    printf -- "${MSG[postupdate.yandex.empty]}\n" 'rclone config dump'
  elif ! yandex_remotes_output="$(
    printf '%s' "$rclone_config_dump" \
      | jq -r 'to_entries[] | select((.value.type // "") == "yandex") | .key'
  )"; then
    yandex_failed=1
    printf '%s\n' "$yandex_title"
    printf -- "${MSG[postupdate.yandex.parse_failed]}\n" rclone jq
  else
    yandex_remotes=()
    if [ -n "$yandex_remotes_output" ]; then
      mapfile -t yandex_remotes <<<"$yandex_remotes_output"
    fi

    if [ "${#yandex_remotes[@]}" -gt 0 ]; then
      printf '%s\n' "$yandex_title"
      for remote_name in "${yandex_remotes[@]}"; do
        yandex_total=$((yandex_total + 1))
        if ! hard_delete_value="$(
          printf '%s' "$rclone_config_dump" \
            | jq -r --arg remote "$remote_name" '.[$remote].hard_delete // ""'
        )"; then
          yandex_failed=$((yandex_failed + 1))
          printf -- "${MSG[postupdate.yandex.value_failed]}\n" hard_delete "$YELLOW$remote_name$WHITE"
          continue
        fi
        hard_delete_value="$(printf '%s' "$hard_delete_value" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"

        case "$hard_delete_value" in
          true|1|yes|on)
            yandex_skipped=$((yandex_skipped + 1))
            printf -- "${MSG[postupdate.yandex.enabled]}\n" "$GREEN$remote_name$WHITE" hard_delete
            continue
            ;;
        esac

        if rclone config update "$remote_name" hard_delete true --non-interactive >/dev/null 2>&1; then
          yandex_updated=$((yandex_updated + 1))
          printf -- "${MSG[postupdate.yandex.updated]}\n" "$GREEN$remote_name$WHITE" "${GREEN}hard_delete=true$WHITE"
        else
          yandex_failed=$((yandex_failed + 1))
          printf -- "${MSG[postupdate.yandex.update_failed]}\n" "$YELLOW$remote_name$WHITE" hard_delete=true
        fi
      done
    fi

    if [ "$yandex_total" -gt 0 ]; then
      printf -- "${MSG[postupdate.yandex.summary]}\n" "$GREEN$yandex_total$WHITE" "$GREEN$yandex_skipped$WHITE" \
        "$GREEN$yandex_updated$WHITE" "$YELLOW$yandex_failed$WHITE"
    fi
  fi

  if [ "$yandex_failed" -eq 0 ]; then
    mark_step_completed "$STEP"
  else
    printf '%s\n' "${MSG[postupdate.yandex.retry]}"
  fi
fi

source /root/rish/create_hotlist.sh
create_hotlist

STEP=2400
if ! check_step "$STEP"; then
  if [[ ! -f /root/rish/templates/apache-noindex.html ]]; then
    if ! install -m 644 /root/rish/templates/default-apache-noindex.html /root/rish/templates/apache-noindex.html; then
      printf -- "${MSG[common.file_create_failed]}\n" "$RED/root/rish/templates/apache-noindex.html$WHITE" >&2
      exit 1
    fi
  fi
  mark_step_completed "$STEP"
fi
if [[ -f /root/rish/index.html ]]; then
  if [[ -f /root/rish/templates/apache-noindex.html ]]; then
    rm -f /root/rish/index.html
  else
    printf '%s\n' "${MSG[postupdate.incomplete]}" >&2
    printf -- "${MSG[common.file_missing]}\n" "$RED/root/rish/templates/apache-noindex.html$WHITE" >&2
    printf '%s\n' "${MSG[postupdate.reinstall]}" >&2
    exit 1
  fi
fi

# Настройка upload_tmp_dir в пользовательских пулах PHP-FPM
missing_tmp_param=()
while IFS= read -r version; do
  for conf_file in /etc/opt/remi/"$version"/php-fpm.d/*.conf; do
    [[ -f "$conf_file" && "${conf_file##*/}" != www.conf ]] || continue
    if grep -Eq '^[[:space:]]*php(_admin)?_value\[upload_tmp_dir\][[:space:]]*=' "$conf_file"; then
      continue
    elif [[ $? != 1 ]]; then
      printf -- "${MSG[common.file_read_failed]}\n" "$RED$conf_file$WHITE" >&2
      continue
    fi
    missing_tmp_param+=("$conf_file")
    printf -- "${MSG[postupdate.upload.missing]}\n" "$YELLOW$conf_file$WHITE" 'php_value[upload_tmp_dir]'
  done
done < <(get_installed_php_versions)

if ((${#missing_tmp_param[@]})); then
  printf "\n${MSG[postupdate.upload.restart]}\n" "${YELLOW}PHP-FPM${WHITE}"
  printf -- "${MSG[postupdate.upload.confirm]}\n" 'php_value[upload_tmp_dir]'
  if vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    RISH_HOME=/root/rish rish_load_messages php_fpm || exit 1
    source /root/rish/scripts/php_restart.sh || exit 1
    declare -A changed_tmp_versions=()
    for conf_file in "${missing_tmp_param[@]}"; do
      username="${conf_file##*/}"
      username="${username%.conf}"
      tmp_dir="/var/www/$username/tmp"
      if [[ ! -d "$tmp_dir" ]]; then
        if ! mkdir -- "$tmp_dir"; then
          printf -- "${MSG[common.folder_create_failed]}\n" "$RED$tmp_dir$WHITE" >&2
          continue
        fi
        if ! chown "$username:$username" "$tmp_dir"; then
          printf -- "${MSG[common.owner_failed]}\n" "$username:$username" "$RED$tmp_dir$WHITE" >&2
          rmdir -- "$tmp_dir"
          continue
        fi
        printf -- "${MSG[postupdate.upload.created]}\n" "$GREEN$tmp_dir$WHITE"
      fi

      # Подстановка команды убирает завершающий перевод строки.
      if ! last_char=$(tail -c 1 "$conf_file"); then
        printf -- "${MSG[common.file_read_failed]}\n" "$RED$conf_file$WHITE" >&2
        continue
      fi
      separator=''
      if [[ -n "$last_char" ]]; then separator=$'\n'; fi
      if ! printf '%sphp_value[upload_tmp_dir] = %s\n' "$separator" "$tmp_dir" >>"$conf_file"; then
        printf -- "${MSG[common.write_failed]}\n" "$RED$conf_file$WHITE" >&2
        continue
      fi
      php_version_dir="${conf_file%/php-fpm.d/*}"
      version="${php_version_dir##*/}"
      changed_tmp_versions["$version"]=1
      printf -- "${MSG[postupdate.upload.added]}\n" "$GREEN$username ($version)$WHITE" "$GREEN$tmp_dir$WHITE"
    done

    for version in "${!changed_tmp_versions[@]}"; do
      php_fpm_restart_version "$version"
    done
  else
    printf '%s\n' "${MSG[common.action_cancelled]}"
  fi
fi

# Удаление файла autoindex для httpd
# При обновлении Apache файл может появиться снова.
autoindex_conf=/etc/httpd/conf.d/autoindex.conf
if [[ -f "$autoindex_conf" ]] && rm -f "$autoindex_conf"; then
  printf -- "${MSG[postupdate.autoindex.removed]}\n" "$GREEN$autoindex_conf$WHITE"
  printf -- "${MSG[postupdate.autoindex.restart]}\n" "${YELLOW}Apache${WHITE}"
fi

if ! configure_httpd_tmpfiles_override update; then
  printf -- "${MSG[common.tmpfiles.failed]}\n" "${RED}/var/www${WHITE}" >&2
  exit 1
fi

check_www_permissions() {
  local root=/var/www dir owner mode current failed=0
  local -a dirs=()
  local -A owners=() modes=()

  for dir in "$root" "$root"/*; do
    if [[ "$dir" == "$root" ]]; then
      owner=root:root
      mode=751
    else
      [[ -d "$dir" && ! -L "$dir" ]] || continue
      case "${dir##*/}" in html|cgi-bin) continue ;; esac
      owner="root:${dir##*/}"
      mode=750
    fi

    if ! current=$(stat -c '%U:%G %a' "$dir"); then
      printf -- "${MSG[postupdate.www.read_failed]}\n" "$RED$dir$WHITE" >&2
      failed=1
      continue
    fi
    [[ "$current" == "$owner $mode" ]] && continue

    if ((${#dirs[@]} == 0)); then
      printf '\n%s\n\n' "${MSG[postupdate.www.title]}"
    fi
    printf -- "${MSG[postupdate.www.change]}\n" "$dir" "$YELLOW$current$WHITE" "$GREEN$owner $mode$WHITE"
    dirs+=("$dir")
    [[ "${current% *}" == "$owner" ]] || owners["$dir"]="$owner"
    [[ "${current##* }" == "$mode" ]] || modes["$dir"]="$mode"
  done

  ((${#dirs[@]})) || return 0
  printf '\n%s\n%s\n%s\n\n' "${MSG[postupdate.www.scope]}" "${MSG[postupdate.www.access]}" "${MSG[postupdate.www.sharing]}"
  printf '%s\n' "${MSG[postupdate.www.confirm]}"
  if ! vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    printf '%s\n' "${MSG[postupdate.www.skipped]}"
    return 0
  fi

  for dir in "${dirs[@]}"; do
    if [[ -n "${owners[$dir]:-}" ]] && ! chown "${owners[$dir]}" "$dir"; then
      printf -- "${MSG[common.owner_failed]}\n" "${owners[$dir]}" "$RED$dir$WHITE" >&2
      failed=1
      continue
    fi
    if [[ -n "${modes[$dir]:-}" ]] && ! chmod "${modes[$dir]}" "$dir"; then
      printf -- "${MSG[common.mode_failed]}\n" "${modes[$dir]}" "$RED$dir$WHITE" >&2
      failed=1
    fi
  done

  if ((failed)); then
    printf '%s\n' "${MSG[postupdate.www.partial]}" >&2
  else
    printf '%s\n' "${MSG[postupdate.www.done]}"
  fi
}
check_www_permissions

# Уведомление о хранении месячных резервных копий
backup_retention_config="/root/rish/rish_config.sh"
if grep -Eq '^[[:space:]]*keepmonthly[[:space:]]*=' "$backup_retention_config"; then
  : # Сохраняем выбранный срок, в том числе keepmonthly=0.
elif [[ $? != 1 ]]; then
  printf -- "${MSG[common.config_read_failed]}\n" "$backup_retention_config" >&2
  exit 1
else
  if ! printf '\n#сколько предыдущих месяцев хранить по одной резервной копии\nkeepmonthly=1\n' >> "$backup_retention_config"; then
    printf -- "${MSG[common.config_add_failed]}\n" keepmonthly "$backup_retention_config" >&2
    exit 1
  fi

  printf '\n%s\n\n' "${MSG[postupdate.monthly.title]}"
  printf '%s\n' "${MSG[postupdate.monthly.summary]}"
  printf -- "${MSG[postupdate.monthly.added]}\n" "$YELLOW$backup_retention_config$WHITE" "${GREEN}keepmonthly=1$WHITE"
  printf '%s\n' "${MSG[postupdate.monthly.space]}" "${MSG[postupdate.monthly.extend]}"
  echo
  printf -- "${MSG[postupdate.monthly.disabled]}\n" 'keepmonthly=0'
  printf -- "${MSG[postupdate.monthly.count]}\n\n" 'keepmonthly=N'
fi

# Уведомление о резервном копировании CRON
STEP=5600
if ! check_step "$STEP"; then
  RISH_HOME=/root/rish rish_load_messages mc_menu || exit 1
  RISH_HOME=/root/rish rish_load_messages backup || exit 1
  printf '\n%s\n\n' "${MSG[postupdate.cron.title]}"
  printf -- "${MSG[postupdate.cron.users]}\n\n" "${YELLOW}root$WHITE"
  printf -- "${MSG[postupdate.cron.open]}\n" "${MSG[mc.backups]}"
  printf -- "${MSG[postupdate.cron.choose]}\n\n" "${MSG[backup.menu.update_list]}"
  printf '%s\n' "${MSG[postupdate.cron.setup]}"
  printf -- "${MSG[backup.setup_remote]}\n\n" "${MSG[backup.menu.select_remote]}"
  printf -- "${MSG[backup.setup_list]}\n\n" "${MSG[backup.menu.create_list]}"
  mark_step_completed "$STEP"
fi

# Предупреждение о переходе на новую систему бэкапов
if legacy_backup_cron_is_active; then
  printf '\n%s\n' "${MSG[postupdate.legacy.title]}"
  printf -- "${MSG[postupdate.legacy.unsupported]}\n" "${YELLOW}ydcmd$WHITE"
  printf -- "${MSG[postupdate.legacy.replace]}\n\n" "${YELLOW}/root/rish/backup.sh$WHITE" "${GREEN}/root/rish/backup2.sh auto$WHITE"
fi

# Пост-апдейт проверка: в default-зоне закрыть сервис ispmanager, если он включён.

if firewall-cmd --get-services | grep -qw ispmanager; then
  ZoneName="$(firewall-cmd --get-default-zone 2>/dev/null)"

  # 1) Permanent
  if firewall-cmd --permanent --zone="$ZoneName" --query-service=ispmanager >/dev/null 2>&1; then
    printf -- "${MSG[common.firewall.remove]}\n" "${YELLOW}ispmanager${WHITE}" "$ZoneName" permanent
    firewall-cmd --permanent --zone="$ZoneName" --remove-service=ispmanager
    firewall-cmd --reload >/dev/null 2>&1
  fi

  if firewall-cmd --zone="$ZoneName" --query-service=ispmanager >/dev/null 2>&1; then
    printf -- "${MSG[common.firewall.remove]}\n" "${YELLOW}ispmanager${WHITE}" "$ZoneName" runtime
    firewall-cmd --zone="$ZoneName" --remove-service=ispmanager >/dev/null 2>&1
  fi
fi
