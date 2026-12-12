#!/usr/bin/env bash

# This module is sourced by scripts/user_management.sh.
# shellcheck disable=SC2154
check_user_home_for_deletion() {
  local user="$1"
  local home_dir="$2"
  local user_uid="${3:-}"
  local home_uid
  local canonical_home
  local mounted_paths
  local passwd_entries
  local other_user
  local other_home

  if [[ ! "$user" =~ ^[a-z0-9_][a-z0-9_-]*$ || "$home_dir" != "/home/${user}" ]]; then
    printf -- "${MSG[delete.home.unsafe]}\n" "${RED}${home_dir}${WHITE}"
    return 1
  fi
  if [[ ! "$user_uid" =~ ^[0-9]+$ ]]; then
    printf -- "${MSG[delete.home.uid]}\n" "${RED}${user}${WHITE}"
    return 1
  fi
  if [[ ! -d /home || -L /home ]]; then
    printf -- "${MSG[delete.home.parent]}\n" "${RED}/home${WHITE}"
    return 1
  fi
  if [[ (-e "$home_dir" || -L "$home_dir") && (! -d "$home_dir" || -L "$home_dir") ]]; then
    printf -- "${MSG[delete.home.type]}\n" "${RED}${home_dir}${WHITE}"
    return 1
  fi
  if ! canonical_home="$(realpath -m -- "$home_dir" 2>/dev/null)" || [[ "$canonical_home" != "$home_dir" ]]; then
    printf -- "${MSG[delete.home.path]}\n" "${RED}${home_dir}${WHITE}"
    return 1
  fi
  if [[ -d "$home_dir" ]]; then
    if ! home_uid="$(stat -c '%u' -- "$home_dir" 2>/dev/null)" || [[ ! "$home_uid" =~ ^[0-9]+$ ]]; then
      printf -- "${MSG[delete.home.owner]}\n" "${RED}${home_dir}${WHITE}"
      return 1
    fi
    if [[ "$home_uid" != 0 && "$home_uid" != "$user_uid" ]]; then
      printf -- "${MSG[delete.home.owner_uid]}\n" "${RED}${home_dir}${WHITE}" "${YELLOW}${home_uid}${WHITE}" "${YELLOW}0${WHITE}" "${YELLOW}${user_uid}${WHITE}"
      return 1
    fi
  fi

  # Mountinfo also detects bind mounts on the same filesystem.
  if [[ ! -r /proc/self/mountinfo ]] || ! mounted_paths="$(
    awk -v home="$home_dir" '$5 == home || index($5, home "/") == 1 { print $5 }' /proc/self/mountinfo
  )"; then
    printf -- "${MSG[delete.home.mounts_error]}\n" "${RED}${home_dir}${WHITE}"
    return 1
  fi
  if [[ -n "$mounted_paths" ]]; then
    printf -- "${MSG[delete.home.mounts]}\n" "${RED}${home_dir}${WHITE}"
    printf '%s\n' "$mounted_paths"
    return 1
  fi

  if ! passwd_entries="$(getent passwd)"; then
    printf -- "${MSG[delete.home.others_error]}\n" "${RED}${home_dir}${WHITE}"
    return 1
  fi
  while IFS=: read -r other_user _ _ _ _ other_home _; do
    [[ "$other_user" == "$user" || "$other_home" != /* ]] && continue
    if ! canonical_home="$(realpath -m -- "$other_home" 2>/dev/null)"; then
      printf -- "${MSG[delete.home.other_error]}\n" "${RED}${other_user}${WHITE}"
      return 1
    fi
    if [[ "$other_home" == "$home_dir" || "$other_home" == "$home_dir/"* ||
      "$canonical_home" == "$home_dir" || "$canonical_home" == "$home_dir/"* ]]; then
      printf -- "${MSG[delete.home.other]}\n" "${RED}${home_dir}${WHITE}" "${YELLOW}${other_user}${WHITE}"
      return 1
    fi
  done <<< "$passwd_entries"

  return 0
}

DeleteUser() {
  local user="$1"
  local user_uid
  local user_root
  local sites_dir
  local home_dir
  local sftp_authorized_keys_file
  local credentials_file
  local user_sql
  local database_output
  local global_privilege_output
  local process_output
  local cron_output=""
  local cron_exists=0
  local cron_status
  local blockers=0
  local deletion_errors=0
  local choice
  local version
  local pool_dir
  local pool_file
  local pool_candidate
  local pool_backup
  local www_conf
  local www_backup
  local www_temp
  local www_existed
  local default_pool_written
  local remaining_pool_count
  local php_error php_error_value
  local php_test_output
  local pool_removed
  local rollback_version
  local rollback_pool_file
  local rollback_www_conf
  local rollback_failed
  local apache_group_membership_removed=0
  local group_entry
  local group_members
  local backup_group
  local backup_gid=""
  local current_gid
  local backup_dir=""
  local php_template="${RISH_HOME}/templates/php-fpm-www.conf.template"
  local -a server_users=()
  local -a site_entries=()
  local -a databases=()
  local -a vhost_candidates=()
  local -a vhost_files=()
  local -a pool_candidates=()
  local -a affected_versions=()
  local -a affected_pool_files=()
  local -a processed_versions=()
  local -A version_default_pool_written=()
  local -A version_www_existed=()

  if [[ -z "$user" || ! "$user" =~ ^[a-z0-9_][a-z0-9_-]*$ ]]; then
    printf -- "${MSG[delete.invalid]}\n" "${RED}${user:-${MSG[delete.empty]}}${WHITE}"
    return 1
  fi
  if ! id "$user" > /dev/null 2>&1; then
    printf -- "${MSG[delete.missing]}\n" "${RED}${user}${WHITE}"
    return 1
  fi
  if ! id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -Fxq sftp; then
    printf -- "${MSG[delete.not_member]}\n" "${RED}${user}${WHITE}" "${YELLOW}sftp${WHITE}"
    printf '%s\n' "${MSG[delete.forbidden]}"
    return 1
  fi

  mapfile -t server_users < <(get_sftp_users)
  if ((${#server_users[@]} <= 1)); then
    printf -- "${MSG[delete.last]}\n" "${YELLOW}${user}${WHITE}"
    printf '%s\n' "${MSG[delete.minimum]}"
    printf '%s\n' "${MSG[delete.create_first]}"
    return 1
  fi

  if ! user_uid="$(id -u "$user" 2>/dev/null)" || [[ ! "$user_uid" =~ ^[0-9]+$ ]]; then
    printf -- "${MSG[delete.uid]}\n" "${RED}${user}${WHITE}"
    return 1
  fi
  home_dir="$(getent passwd "$user" | awk -F: '{ print $6 }')"
  if [[ "$home_dir" != "/home/${user}" ]]; then
    printf -- "${MSG[delete.home.layout]}\n" "${RED}${user}${WHITE}" "${YELLOW}${home_dir:-${MSG[common.unknown]}}${WHITE}"
    return 1
  fi
  check_user_home_for_deletion "$user" "$home_dir" "$user_uid" || return 1

  user_root="/var/www/${user}"
  sites_dir="${user_root}/www"
  sftp_authorized_keys_file="${RISH_SFTP_AUTHORIZED_KEYS_DIR}/${user}"
  credentials_file="$(rish_credentials_file "$user")" || return 1
  if [[ ! -d "$user_root" || -L "$user_root" || ! -d "$sites_dir" || -L "$sites_dir" ]]; then
    printf -- "${MSG[delete.layout]}\n" "${RED}${user}${WHITE}"
    printf -- "${MSG[delete.expected]}\n" "${YELLOW}${sites_dir}${WHITE}"
    return 1
  fi
  if [[ -e "$credentials_file" || -L "$credentials_file" ]]; then
    if [[ ! -f "$credentials_file" || -L "$credentials_file" ]]; then
      printf -- "${MSG[delete.credentials_type]}\n" "${RED}${credentials_file}${WHITE}"
      return 1
    fi
  fi

  mapfile -t site_entries < <(find "$sites_dir" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
  if ((${#site_entries[@]} > 0)); then
    printf -- "${MSG[delete.sites]}\n" "${YELLOW}${user}${WHITE}"
    for pool_candidate in "${site_entries[@]}"; do
      printf '  - %s\n' "${YELLOW}${pool_candidate}${WHITE}"
    done
    blockers=1
  fi

  user_sql="${user//\\/\\\\}"
  user_sql="${user_sql//\'/\\\'}"
  if ! database_output="$(
    mariadb -N -B -e "
      SELECT DISTINCT existing_schemas.SCHEMA_NAME
      FROM (
        SELECT TABLE_SCHEMA AS DATABASE_NAME, 1 AS IS_SCHEMA_GRANT
        FROM INFORMATION_SCHEMA.SCHEMA_PRIVILEGES
        WHERE GRANTEE = CONCAT(CHAR(39), '${user_sql}', CHAR(39), '@', CHAR(39), 'localhost', CHAR(39))
        UNION ALL
        SELECT TABLE_SCHEMA, 0
        FROM INFORMATION_SCHEMA.TABLE_PRIVILEGES
        WHERE GRANTEE = CONCAT(CHAR(39), '${user_sql}', CHAR(39), '@', CHAR(39), 'localhost', CHAR(39))
        UNION ALL
        SELECT TABLE_SCHEMA, 0
        FROM INFORMATION_SCHEMA.COLUMN_PRIVILEGES
        WHERE GRANTEE = CONCAT(CHAR(39), '${user_sql}', CHAR(39), '@', CHAR(39), 'localhost', CHAR(39))
        UNION ALL
        SELECT Db, 0
        FROM mysql.procs_priv
        WHERE User = '${user_sql}' AND Host = 'localhost'
      ) AS granted_objects
      INNER JOIN INFORMATION_SCHEMA.SCHEMATA AS existing_schemas
        ON existing_schemas.SCHEMA_NAME = granted_objects.DATABASE_NAME
        OR (granted_objects.IS_SCHEMA_GRANT = 1 AND BINARY granted_objects.DATABASE_NAME =
          BINARY REPLACE(REPLACE(REPLACE(existing_schemas.SCHEMA_NAME, CHAR(92), CONCAT(CHAR(92), CHAR(92))),
            '_', CONCAT(CHAR(92), '_')), '%', CONCAT(CHAR(92), '%')))
      ORDER BY existing_schemas.SCHEMA_NAME;
    " 2>&1
  )"; then
    echo
    printf -- "${MSG[delete.databases_error]}\n" "${RED}${user}${WHITE}"
    [[ -n "$database_output" ]] && printf '%s\n' "$database_output"
    blockers=1
  elif [[ -n "$database_output" ]]; then
    mapfile -t databases <<< "$database_output"
    echo
    printf -- "${MSG[delete.databases]}\n" "${YELLOW}${user}${WHITE}"
    for pool_candidate in "${databases[@]}"; do
      printf '  - %s\n' "${YELLOW}${pool_candidate}${WHITE}"
    done
    blockers=1
  fi

  if ! global_privilege_output="$(
    mariadb -N -B -e "
      SELECT PRIVILEGE_TYPE
      FROM INFORMATION_SCHEMA.USER_PRIVILEGES
      WHERE GRANTEE = CONCAT(CHAR(39), '${user_sql}', CHAR(39), '@', CHAR(39), 'localhost', CHAR(39))
        AND PRIVILEGE_TYPE <> 'USAGE'
      ORDER BY PRIVILEGE_TYPE;
    " 2>&1
  )"; then
    echo
    printf -- "${MSG[delete.privileges_error]}\n" "${RED}${user}${WHITE}"
    [[ -n "$global_privilege_output" ]] && printf '%s\n' "$global_privilege_output"
    blockers=1
  elif [[ -n "$global_privilege_output" ]]; then
    echo
    printf -- "${MSG[delete.privileges]}\n" "${YELLOW}${user}${WHITE}"
    while IFS= read -r pool_candidate; do
      printf '  - %s\n' "${YELLOW}${pool_candidate}${WHITE}"
    done <<< "$global_privilege_output"
    blockers=1
  fi

  shopt -s nullglob
  vhost_candidates=(/etc/httpd/conf.d/*.conf)
  shopt -u nullglob
  if ((${#vhost_candidates[@]} > 0)); then
    mapfile -t vhost_files < <(grep -lF -- "${user_root}/" "${vhost_candidates[@]}" 2>/dev/null | sort)
  fi
  if ((${#vhost_files[@]} > 0)); then
    echo
    printf -- "${MSG[delete.apache]}\n" "${YELLOW}${user}${WHITE}"
    for pool_candidate in "${vhost_files[@]}"; do
      printf '  - %s\n' "${YELLOW}${pool_candidate}${WHITE}"
    done
    blockers=1
  fi

  process_output="$(ps -u "$user" -o pid=,comm=,args= 2>/dev/null | awk '$2 != "php-fpm"')"
  if [[ -n "$process_output" ]]; then
    echo
    printf -- "${MSG[delete.processes]}\n" "${YELLOW}${user}${WHITE}"
    while IFS= read -r pool_candidate; do
      printf '  - %s\n' "${YELLOW}${pool_candidate}${WHITE}"
    done <<< "$process_output"
    blockers=1
  fi

  cron_output="$(LC_ALL=C crontab -l -u "$user" 2>&1)"
  cron_status=$?
  if ((cron_status == 0)); then
    cron_exists=1
  elif grep -Fqi "no crontab for" <<< "$cron_output"; then
    cron_output=""
  else
    echo
    printf -- "${MSG[delete.cron_error]}\n" "${RED}${user}${WHITE}"
    [[ -n "$cron_output" ]] && printf '%s\n' "$cron_output"
    blockers=1
  fi

  shopt -s nullglob
  pool_candidates=(/etc/opt/remi/php[0-9][0-9]/php-fpm.d/"${user}.conf")
  shopt -u nullglob
  for pool_file in "${pool_candidates[@]}"; do
    version="${pool_file#/etc/opt/remi/}"
    version="${version%%/*}"
    if [[ -f "$pool_file" && ! -L "$pool_file" ]]; then
      if [[ ! -x "/opt/remi/${version}/root/usr/sbin/php-fpm" ]]; then
        echo
        printf -- "${MSG[delete.pool_binary]}\n" "${RED}${pool_file}${WHITE}" "${RED}/opt/remi/${version}/root/usr/sbin/php-fpm${WHITE}"
        blockers=1
      else
        affected_versions+=("$version")
        affected_pool_files+=("$pool_file")
      fi
    elif [[ -e "$pool_file" || -L "$pool_file" ]]; then
      echo
      printf -- "${MSG[delete.pool_type]}\n" "${RED}${pool_file}${WHITE}"
      blockers=1
    fi
  done

  if ((blockers != 0)); then
    echo
    printf -- "${MSG[delete.blocked]}\n" "${RED}${user}${WHITE}"
    echo
    printf '%s\n' "${MSG[delete.prepare]}"
    echo
    printf -- "  1. ${MSG[delete.open_menu]}\n" "${YELLOW}F2${WHITE}"
    printf -- "     ${MSG[delete.select_site]}\n" "${YELLOW}${MSG[mc.site]}${WHITE}" "${YELLOW}${MSG[delete.delete_site]}${WHITE}"
    printf '     %s\n' "${MSG[delete.remove_sites]}"
    echo
    printf -- "  2. ${MSG[delete.select_databases]}\n" "${YELLOW}${MSG[mc.databases]}${WHITE}"
    printf '     %s\n' "${MSG[delete.remove_databases]}"
    echo
    printf -- "  3. ${MSG[delete.files]}\n" "${YELLOW}F8${WHITE}"
    echo
    printf '%s\n' "${MSG[delete.retry]}"
    return 1
  fi

  echo
  printf -- "${MSG[users.user]}\n" "${YELLOW}${user}${WHITE}"
  printf '%s\n' "${MSG[delete.heading]}"
  printf -- "  - ${MSG[delete.account]}\n" "${YELLOW}${home_dir}${WHITE}"
  printf -- "  - ${MSG[delete.data]}\n" "${YELLOW}${user_root}${WHITE}"
  printf -- "  - ${MSG[delete.database]}\n" "${YELLOW}'${user}'@'localhost'${WHITE}"
  if [[ -e "$sftp_authorized_keys_file" || -L "$sftp_authorized_keys_file" ]]; then
    printf -- "  - ${MSG[delete.keys]}\n" "${YELLOW}${sftp_authorized_keys_file}${WHITE}"
  fi
  if [[ -f "$credentials_file" && ! -L "$credentials_file" ]]; then
    printf -- "  - ${MSG[delete.credentials]}\n" "${YELLOW}${credentials_file}${WHITE}"
  fi
  for pool_file in "${affected_pool_files[@]}"; do
    printf -- "  - ${MSG[delete.pool]}\n" "${YELLOW}${pool_file}${WHITE}"
  done
  if ((cron_exists == 1)); then
    if [[ -n "$cron_output" ]]; then
      printf -- "  - ${MSG[delete.cron]}\n" "${YELLOW}CRON${WHITE}"
      while IFS= read -r pool_candidate; do
        printf '      %s\n' "$pool_candidate"
      done <<< "$cron_output"
    else
      printf -- "  - ${MSG[delete.empty_cron]}\n" "${YELLOW}CRON${WHITE}"
    fi
  fi

  echo
  printf -- "${MSG[delete.confirm]}\n" "${RED}${user}${WHITE}"
  vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
  choice=$?
  if ((choice != 1)); then
    printf -- "${CURSORUP}${MSG[delete.cancelled]}\033[K\n" "${GREEN}${user}${WHITE}"
    return 1
  fi

  if ((${#affected_versions[@]} > 0)); then
    backup_dir="$(mktemp -d "/tmp/rish-delete-${user}.XXXXXX")" || {
      printf '%s\n' "${MSG[delete.backup_dir]}"
      return 1
    }
    for version in "${affected_versions[@]}"; do
      pool_file="/etc/opt/remi/${version}/php-fpm.d/${user}.conf"
      pool_backup="${backup_dir}/${version}-${user}.conf"
      if ! cp -a -- "$pool_file" "$pool_backup"; then
        printf -- "${MSG[delete.backup_pool]}\n" "${RED}${pool_file}${WHITE}"
        rm -rf -- "$backup_dir"
        return 1
      fi
    done
  fi

  if ((cron_exists == 1)); then
    if ! crontab -r -u "$user"; then
      printf -- "${MSG[delete.remove_cron]}\n" "${RED}${user}${WHITE}"
      [[ -n "$backup_dir" ]] && rm -rf -- "$backup_dir"
      printf '%s\n' "${MSG[delete.stopped]}"
      return 1
    fi
    printf -- "${MSG[delete.cron_removed]}\n" "${GREEN}${user}${WHITE}"
  fi

  for version in "${affected_versions[@]}"; do
    pool_dir="/etc/opt/remi/${version}/php-fpm.d"
    pool_file="${pool_dir}/${user}.conf"
    pool_backup="${backup_dir}/${version}-${user}.conf"
    www_conf="${pool_dir}/www.conf"
    www_backup="${backup_dir}/${version}-www.conf"
    www_existed=0
    default_pool_written=0
    php_error=""
    php_test_output=""
    pool_removed=0

    if ! rm -f -- "$pool_file"; then
      php_error="delete.php.remove"
      php_error_value="${pool_file}"
    else
      pool_removed=1
    fi

    if ((pool_removed == 1)); then
      remaining_pool_count=0
      shopt -s nullglob
      for pool_candidate in "${pool_dir}"/*.conf; do
        [[ "${pool_candidate##*/}" == "www.conf" ]] && continue
        remaining_pool_count=$((remaining_pool_count + 1))
      done
      shopt -u nullglob

      if ((remaining_pool_count == 0)); then
        if [[ ! -f "$php_template" ]]; then
          php_error="delete.php.template"
          php_error_value="${php_template}"
        else
          if [[ -e "$www_conf" || -L "$www_conf" ]]; then
            if [[ ! -f "$www_conf" || -L "$www_conf" ]] || ! cp -a -- "$www_conf" "$www_backup"; then
              php_error="delete.php.backup"
              php_error_value="${www_conf}"
            else
              www_existed=1
            fi
          fi
          if [[ -z "$php_error" ]]; then
            www_temp="$(mktemp "${pool_dir}/.www.conf.rish-tmp.XXXXXX")" || {
              php_error="delete.php.prepare"
              php_error_value="${www_conf}"
            }
          fi
          if [[ -z "$php_error" ]]; then
            if ! sed "s/{{PHP_VERSION}}/${version}/g" "$php_template" > "$www_temp" ||
              ! chown root:root "$www_temp" ||
              ! chmod 644 "$www_temp" ||
              ! mv -f -- "$www_temp" "$www_conf"; then
              rm -f -- "$www_temp"
              php_error="delete.php.install"
              php_error_value="${www_conf}"
            else
              default_pool_written=1
            fi
          fi
        fi
      fi

      processed_versions+=("$version")
      version_default_pool_written["$version"]="$default_pool_written"
      version_www_existed["$version"]="$www_existed"
    fi

    if [[ -z "$php_error" ]]; then
      if ! php_test_output="$(/opt/remi/${version}/root/usr/sbin/php-fpm -t 2>&1)"; then
        php_error="delete.php.test"
        php_error_value="${version}-php-fpm"
      elif ! systemctl restart "${version}-php-fpm"; then
        php_error="delete.php.restart"
        php_error_value="${version}-php-fpm"
      fi
    fi

    if [[ -n "$php_error" ]]; then
      printf -- "${MSG[$php_error]}\n" "${RED}${php_error_value}${WHITE}"
      [[ -n "$php_test_output" ]] && printf '%s\n' "$php_test_output"
      rollback_failed=0
      for rollback_version in "${processed_versions[@]}"; do
        rollback_pool_file="/etc/opt/remi/${rollback_version}/php-fpm.d/${user}.conf"
        rollback_www_conf="/etc/opt/remi/${rollback_version}/php-fpm.d/www.conf"

        if [[ "${version_default_pool_written[$rollback_version]}" -eq 1 ]]; then
          if [[ "${version_www_existed[$rollback_version]}" -eq 1 ]]; then
            if ! cp -a -- "${backup_dir}/${rollback_version}-www.conf" "$rollback_www_conf"; then
              printf -- "${MSG[delete.php.restore_default]}\n" "${RED}${rollback_www_conf}${WHITE}"
              rollback_failed=1
            fi
          elif ! rm -f -- "$rollback_www_conf"; then
            printf -- "${MSG[delete.php.remove_default]}\n" "${RED}${rollback_www_conf}${WHITE}"
            rollback_failed=1
          fi
        fi
        if ! cp -a -- "${backup_dir}/${rollback_version}-${user}.conf" "$rollback_pool_file"; then
          printf -- "${MSG[delete.php.restore]}\n" "${RED}${rollback_pool_file}${WHITE}"
          rollback_failed=1
          continue
        fi
        if ! /opt/remi/${rollback_version}/root/usr/sbin/php-fpm -t > /dev/null 2>&1 ||
          ! systemctl restart "${rollback_version}-php-fpm"; then
          printf -- "${MSG[delete.php.rollback_restart]}\n" "${RED}${rollback_version}-php-fpm${WHITE}"
          rollback_failed=1
        else
          printf -- "${MSG[delete.php.restored]}\n" "${YELLOW}${rollback_pool_file}${WHITE}"
        fi
      done
      rm -rf -- "$backup_dir"
      if ((rollback_failed != 0)); then
        printf '%s\n' "${MSG[delete.php.rollback_failed]}"
      fi
      if ((cron_exists == 1)) && ! printf '%s\n' "$cron_output" | crontab -u "$user" -; then
        printf -- "${MSG[delete.restore_cron]}\n" "${RED}${user}${WHITE}"
      fi
      printf '%s\n' "${MSG[delete.stopped]}"
      return 1
    fi

    printf -- "${MSG[delete.php.removed]}\n" "${YELLOW}${pool_file}${WHITE}" "${GREEN}${version}-php-fpm${WHITE}"
  done

  if id -nG apache 2>/dev/null | tr ' ' '\n' | grep -Fxq "$user"; then
    if gpasswd -d apache "$user" > /dev/null 2>&1; then
      apache_group_membership_removed=1
    else
      printf -- "${MSG[common.remove_membership]}\n" "${RED}apache${WHITE}" "${RED}${user}${WHITE}"
      printf '%s\n' "${MSG[delete.continue_linux]}"
    fi
  fi

  backup_group="rish-backup-$user_uid"
  if getent group "$backup_group" >/dev/null; then
    # shellcheck source=scripts/backup_source.sh
    if ! source "$RISH_HOME/scripts/backup_source.sh" ||
      ! backup_gid="$(site_backup_group_gid "$user" "$user_uid" "$(id -g -- "$user")" 1)"; then
      printf -- "${MSG[delete.backup_owner]}\n" "${YELLOW}${backup_group}${WHITE}"
      deletion_errors=1
    fi
  fi

  if ! check_user_home_for_deletion "$user" "$home_dir" "$user_uid" || ! userdel --remove "$user"; then
    if id "$user" > /dev/null 2>&1; then
      printf -- "${MSG[common.remove_linux]}\n" "${RED}${user}${WHITE}"
      rollback_failed=0
      for rollback_version in "${processed_versions[@]}"; do
        rollback_pool_file="/etc/opt/remi/${rollback_version}/php-fpm.d/${user}.conf"
        rollback_www_conf="/etc/opt/remi/${rollback_version}/php-fpm.d/www.conf"

        if [[ "${version_default_pool_written[$rollback_version]}" -eq 1 ]]; then
          if [[ "${version_www_existed[$rollback_version]}" -eq 1 ]]; then
            if ! cp -a -- "${backup_dir}/${rollback_version}-www.conf" "$rollback_www_conf"; then
              printf -- "${MSG[delete.php.restore_default]}\n" "${RED}${rollback_www_conf}${WHITE}"
              rollback_failed=1
            fi
          elif ! rm -f -- "$rollback_www_conf"; then
            printf -- "${MSG[delete.php.remove_default]}\n" "${RED}${rollback_www_conf}${WHITE}"
            rollback_failed=1
          fi
        fi
        if ! cp -a -- "${backup_dir}/${rollback_version}-${user}.conf" "$rollback_pool_file"; then
          printf -- "${MSG[delete.php.restore]}\n" "${RED}${rollback_pool_file}${WHITE}"
          rollback_failed=1
          continue
        fi
        if ! /opt/remi/${rollback_version}/root/usr/sbin/php-fpm -t > /dev/null 2>&1 ||
          ! systemctl restart "${rollback_version}-php-fpm"; then
          printf -- "${MSG[delete.php.rollback_restart]}\n" "${RED}${rollback_version}-php-fpm${WHITE}"
          rollback_failed=1
        else
          printf -- "${MSG[delete.php.restored]}\n" "${YELLOW}${rollback_pool_file}${WHITE}"
        fi
      done
      if ((apache_group_membership_removed == 1)) && ! usermod -aG "$user" apache; then
        printf -- "${MSG[delete.restore_membership]}\n" "${RED}apache${WHITE}" "${RED}${user}${WHITE}"
        rollback_failed=1
      fi
      [[ -n "$backup_dir" ]] && rm -rf -- "$backup_dir"
      if ((rollback_failed != 0)); then
        printf '%s\n' "${MSG[delete.rollback_failed]}"
      fi
      if ((cron_exists == 1)); then
        if printf '%s\n' "$cron_output" | crontab -u "$user" -; then
          printf -- "${MSG[delete.cron_restored]}\n" "${YELLOW}${user}${WHITE}"
        else
          printf -- "${MSG[delete.restore_cron]}\n" "${RED}${user}${WHITE}"
        fi
      fi
      return 1
    fi

    printf -- "${MSG[delete.partial_linux]}\n" "${GREEN}${user}${WHITE}"
    printf '%s\n' "${MSG[delete.continue_cleanup]}"
    deletion_errors=1
  fi
  [[ -n "$backup_dir" ]] && rm -rf -- "$backup_dir"

  if [[ -e "$home_dir" || -L "$home_dir" ]]; then
    if id "$user" > /dev/null 2>&1; then
      printf -- "${MSG[delete.recreated]}\n" "${RED}${user}${WHITE}"
      return 1
    fi
    if ! check_user_home_for_deletion "$user" "$home_dir" "$user_uid"; then
      printf -- "${MSG[delete.home.kept]}\n" "${YELLOW}${home_dir}${WHITE}"
      deletion_errors=1
    elif ! rm -rf --one-file-system -- "$home_dir"; then
      printf -- "${MSG[delete.home.remove]}\n" "${RED}${home_dir}${WHITE}"
      deletion_errors=1
    elif [[ ! -e "$home_dir" && ! -L "$home_dir" ]]; then
      printf -- "${MSG[delete.home.removed]}\n" "${YELLOW}${home_dir}${WHITE}"
    fi
  fi

  if group_entry="$(getent group "$user")"; then
    group_members="${group_entry##*:}"
    if tr ',' '\n' <<< "$group_members" | grep -Fxq apache; then
      if ! gpasswd -d apache "$user" > /dev/null 2>&1; then
        printf -- "${MSG[delete.remaining_membership]}\n" "${RED}apache${WHITE}" "${RED}${user}${WHITE}"
        deletion_errors=1
      fi
    fi

    if group_entry="$(getent group "$user")"; then
      group_members="${group_entry##*:}"
      if [[ -z "$group_members" ]]; then
        if groupdel "$user"; then
          printf -- "${MSG[delete.group_removed]}\n" "${GREEN}${user}${WHITE}"
        else
          printf -- "${MSG[common.remove_group]}\n" "${RED}${user}${WHITE}"
          deletion_errors=1
        fi
      else
        printf -- "${MSG[common.remove_group_members]}\n" "${RED}${user}${WHITE}" "${YELLOW}${group_members//,/, }${WHITE}"
        deletion_errors=1
      fi
    fi
  fi

  if ! rm -rf -- "$user_root"; then
    printf -- "${MSG[common.remove_directory]}\n" "${RED}${user_root}${WHITE}"
    deletion_errors=1
  elif [[ -n "$backup_gid" ]] && group_entry="$(getent group "$backup_group")"; then
    IFS=: read -r _ _ current_gid group_members <<< "$group_entry"
    if [[ -e "$user_root" || -L "$user_root" || "$current_gid" != "$backup_gid" || -n "$group_members" ]] ||
      getent passwd "$user" >/dev/null || getent passwd "$user_uid" >/dev/null; then
      printf -- "${MSG[delete.backup_keep]}\n" "${YELLOW}${backup_group}${WHITE}"
      deletion_errors=1
    elif groupdel -- "$backup_group"; then
      printf -- "${MSG[delete.backup_removed]}\n" "${GREEN}${backup_group}${WHITE}"
    else
      printf -- "${MSG[delete.backup_remove]}\n" "${RED}${backup_group}${WHITE}"
      deletion_errors=1
    fi
  fi
  if ! rm -f -- "$sftp_authorized_keys_file"; then
    printf -- "${MSG[common.remove_keys]}\n" "${RED}${sftp_authorized_keys_file}${WHITE}"
    deletion_errors=1
  fi
  if mariadb -e "DROP USER IF EXISTS '${user_sql}'@'localhost';"; then
    if ! remove_user_credentials "$user"; then
      printf -- "${MSG[delete.remove_credentials]}\n" "${RED}${credentials_file}${WHITE}"
      deletion_errors=1
    fi
  else
    printf -- "${MSG[common.remove_database]}\n" "${RED}'${user}'@'localhost'${WHITE}"
    printf -- "${MSG[delete.keep_credentials]}\n" "${YELLOW}${credentials_file}${WHITE}"
    deletion_errors=1
  fi
  if ! create_hotlist; then
    printf -- "${MSG[delete.hotlist]}\n" "${RED}hotlist${WHITE}"
    deletion_errors=1
  fi
  if [[ -e "$home_dir" || -L "$home_dir" ]]; then
    printf -- "${MSG[delete.home.remaining]}\n" "${RED}${home_dir}${WHITE}"
    deletion_errors=1
  fi

  if ((deletion_errors != 0)); then
    echo
    printf -- "${MSG[delete.partial]}\n" "${GREEN}${user}${WHITE}"
    return 1
  fi

  echo
  printf -- "${MSG[delete.success]}\n" "${GREEN}${user}${WHITE}"
}
