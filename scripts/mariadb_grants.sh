#!/usr/bin/env bash

rish_database_escape_identifier() {
  local value="$1"

  value="${value//\`/\`\`}"
  printf '%s' "$value"
}

rish_database_grant_name() {
  local db_name="$1"

  # MariaDB treats unescaped underscores and percent signs as wildcards in database grants.
  db_name="${db_name//\\/\\\\}"
  db_name="${db_name//_/\\_}"
  db_name="${db_name//%/\\%}"
  printf '%s' "$db_name"
}

rish_database_exists() {
  local db_name="$1"
  shift
  local db_name_sql="${db_name//\'/\'\'}"
  local found

  if ! found="$(mariadb "$@" -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SELECT EXISTS (
      SELECT 1 FROM INFORMATION_SCHEMA.SCHEMATA
      WHERE BINARY IF(@@lower_case_table_names, LOWER(SCHEMA_NAME), SCHEMA_NAME)
        = BINARY IF(@@lower_case_table_names, LOWER('${db_name_sql}'), '${db_name_sql}')
    );" 2>/dev/null)"; then
    return 2
  fi
  [[ "$found" == 1 ]]
}

rish_database_get_revoke_privileges() {
  local grant_name_sql="$1" user="$2"
  shift 2
  local results privilege grantable privilege_list
  local revoke_grant_option=0
  local -a privileges=()

  if ! results="$(mariadb "$@" -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SELECT PRIVILEGE_TYPE, IS_GRANTABLE
    FROM INFORMATION_SCHEMA.SCHEMA_PRIVILEGES
    WHERE BINARY TABLE_SCHEMA = BINARY IF(@@lower_case_table_names, LOWER('${grant_name_sql}'), '${grant_name_sql}')
      AND BINARY SUBSTRING_INDEX(GRANTEE, '@', 1) = CONCAT(CHAR(39), '${user}', CHAR(39))
      AND LOWER(SUBSTRING_INDEX(GRANTEE, '@', -1)) = CONCAT(CHAR(39), 'localhost', CHAR(39));")"; then
    return 1
  fi

  while IFS=$'\t' read -r privilege grantable; do
    [[ -n "$privilege" ]] || continue
    [[ "$privilege" == 'USAGE' ]] || privileges+=("$privilege")
    [[ "$grantable" == 'YES' ]] && revoke_grant_option=1
  done <<< "$results"
  if ((revoke_grant_option)); then
    privileges+=('GRANT OPTION')
  fi
  ((${#privileges[@]} > 0)) || return 0
  printf -v privilege_list '%s, ' "${privileges[@]}"
  printf '%s' "${privilege_list%, }"
}

rish_database_revoke_user_grant() {
  local grant_name="$1" user="$2" host="$3"
  shift 3
  local grant_name_sql="${grant_name//\'/\'\'}"
  local grant_name_ident privileges

  [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ && "${host,,}" == 'localhost' ]] || return 1
  privileges="$(rish_database_get_revoke_privileges "$grant_name_sql" "$user" "$@")" || return 1
  [[ -n "$privileges" ]] || return 0

  grant_name_ident="$(rish_database_escape_identifier "$grant_name")"
  # MariaDB can revoke grants at database level after the schema has been dropped.
  mariadb "$@" -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    REVOKE ${privileges} ON \`${grant_name_ident}\`.* FROM '${user}'@'${host}';"
}

rish_database_get_local_grantees() {
  local grant_name="$1"
  shift
  local grant_name_sql="${grant_name//\'/\'\'}"

  mariadb "$@" -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SET @rish_grant_name = IF(@@lower_case_table_names, LOWER('${grant_name_sql}'), '${grant_name_sql}');
    SELECT DISTINCT BINARY CONCAT(User, '@', Host) AS account
    FROM mysql.db
    WHERE LOWER(Host) = 'localhost'
      AND BINARY @rish_grant_name = BINARY IF(@@lower_case_table_names, LOWER(Db), Db)
    ORDER BY account;"
}

# delete_site.sh уже загрузил переводы. Для database_manager.sh читаем их
# только при выводе и не меняем настройки вызывающего скрипта.
rish_database_grant_message() (
  local key="$1" database
  if ! declare -F rish_load_messages >/dev/null || ! declare -p MSG &>/dev/null; then
    local RISH_HOME="${RISH_HOME:-/root/rish}" RISH_LANG=ru
    if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
      # shellcheck source=/dev/null
      source "$RISH_HOME/rish_config.sh" >/dev/null || return 1
    fi
    # shellcheck source=scripts/i18n.sh
    source "$RISH_HOME/scripts/i18n.sh" || return 1
  fi
  [[ -n "${MSG[$key]:-}" ]] || rish_load_messages mariadb_grants || return 1

  if (($# == 1)); then
    printf '%s\n' "${MSG[$key]}"
  else
    printf -v database '%b%s%b' "$2" "$3" "${WHITE:-}"
    # Формат берём из каталога, имя базы передаём отдельным аргументом.
    # shellcheck disable=SC2059
    printf -- "${MSG[$key]}\n" "$database"
  fi
)

rish_database_cleanup_dropped_grants() {
  local db_name="$1"
  shift
  local grant_name grantees account user host
  local database_status=0

  grant_name="$(rish_database_grant_name "$db_name")"
  if ! grantees="$(rish_database_get_local_grantees "$grant_name" "$@")"; then
    rish_database_grant_message grants.list_failed >&2
    return 1
  fi
  [[ -n "$grantees" ]] || return 0

  rish_database_exists "$db_name" "$@" || database_status=$?
  case "$database_status" in
    0)
      rish_database_grant_message grants.recreated "${YELLOW:-}" "$db_name" >&2
      return 1
      ;;
    2)
      rish_database_grant_message grants.check_failed >&2
      return 1
      ;;
  esac

  while IFS= read -r account; do
    user="${account%@*}"
    host="${account##*@}"
    rish_database_revoke_user_grant "$grant_name" "$user" "$host" "$@" || continue
  done <<< "$grantees"

  if ! grantees="$(rish_database_get_local_grantees "$grant_name" "$@")"; then
    rish_database_grant_message grants.verify_failed >&2
    return 1
  fi
  if [[ -n "$grantees" ]]; then
    rish_database_grant_message grants.remaining "${YELLOW:-}" "$db_name" >&2
    printf '%s\n' "$grantees" >&2
    return 1
  fi
  rish_database_grant_message grants.revoked "${GREEN:-}" "$db_name"
}
