#!/usr/bin/env bash

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  source "$RISH_HOME/rish_config.sh" || exit 1
fi
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages user_credentials || exit 1
rish_load_messages mariadb_grants || exit 1
rish_load_messages cms_database || exit 1
rish_load_messages database_manager || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
LRED=$'\033[1;31m'
WHITE=$'\033[0m'

source "${RISH_HOME}/windows.sh" || exit 1
source "${RISH_HOME}/scripts/user_credentials.sh" || exit 1
source "${RISH_HOME}/scripts/cms_database.sh" || exit 1
source "${RISH_HOME}/scripts/mariadb_grants.sh" || exit 1

SITE_DATABASES_FILE="${RISH_HOME}/site_databases"
CALL_DIRECTORY="${1:-}"
CALL_NAME="${2:-}"
DEFAULT_SITE_PATH=""
DEFAULT_SITE_NAME=""
DEFAULT_USER=""
DEFAULT_DB_NAME=""
SELECTED_DATABASE=""
SELECTED_SYSTEM_USER=""
LAST_DATABASE_MENU_Y=0
LAST_DATABASE_MENU_ACTION_X=0
LAST_DATABASE_MENU_RIGHT_X=0
LAST_DATABASE_SELECTED_ROW=0
DATABASE_CACHE_LOADED=0
DATABASE_CACHE_NAMES=()
DATABASE_CACHE_GRANTEES=()
DATABASE_CACHE_LABELS=()
DATABASE_MENU_DEFAULT_INDEX=0
# Borders and padding added to the content width by vertical_menu.
DATABASE_MENU_FRAME_WIDTH=7
DATABASE_PASSWORD_CHARACTERS='A-Za-z0-9!@%_+=:,./?~-'

wait_for_enter() {
  vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
}

validate_db_name() {
  local db_name="$1"

  [[ "$db_name" =~ ^[A-Za-z0-9_][A-Za-z0-9_\$.-]{0,63}$ ]]
}

validate_site_name() {
  local site_name="$1"

  [[ "$site_name" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]
}

sql_escape_string() {
  local value="$1"

  value="${value//\\/\\\\}"
  value="${value//\'/\\\'}"
  printf '%s' "$value"
}

validate_database_grant_name() {
  local grant_name="$1"

  ((${#grant_name} <= 64)) && return 0
  printf -- "${MSG[database_manager.grant_name_long]}\n" "${YELLOW}64$WHITE"
  return 1
}

is_system_database() {
  local db_name="$1"

  case "$db_name" in
    information_schema | mysql | performance_schema | sys)
      return 0
      ;;
  esac

  return 1
}

get_database_grantees() {
  local db_name="$1"
  local db_name_sql grant_name_sql
  local grantee host results
  local i
  local grantees=()

  db_name_sql="${db_name//\'/\'\'}"
  grant_name_sql="$(rish_database_grant_name "$db_name")"
  grant_name_sql="${grant_name_sql//\'/\'\'}"
  if ! results="$(mariadb -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SELECT DISTINCT GRANTEE
    FROM INFORMATION_SCHEMA.SCHEMA_PRIVILEGES
    WHERE BINARY TABLE_SCHEMA IN ('${db_name_sql}', '${grant_name_sql}')
    ORDER BY GRANTEE;" 2>/dev/null)"; then
    printf '%s' "${MSG[common.check_failed]}"
    return
  fi
  while IFS= read -r grantee; do
    [[ -n "$grantee" ]] || continue
    grantee="${grantee#\'}"
    if [[ "$grantee" == *\'@\'*\' ]]; then
      host="${grantee##*\'@\'}"
      host="${host%\'}"
      grantee="${grantee%\'@\'*}"
      if [[ -n "$host" && "${host,,}" != localhost ]]; then
        grantee+="@$host"
      fi
    fi
    grantees+=("$grantee")
  done <<< "$results"

  if ((${#grantees[@]} == 0)); then
    printf '%s' "${MSG[database_manager.no_grants]}"
    return
  fi

  printf '%s' "${grantees[0]}"
  for ((i = 1; i < ${#grantees[@]}; i++)); do
    printf ', %s' "${grantees[$i]}"
  done
}

get_database_size_label() {
  local db_name="$1"
  local db_name_sql
  local size_mb

  db_name_sql="$(sql_escape_string "$db_name")"
  if ! size_mb="$(mariadb -N -B -e "SELECT COALESCE(ROUND(SUM(data_length + index_length) / 1024 / 1024, 1), 0) FROM information_schema.tables WHERE table_schema='${db_name_sql}';" 2>/dev/null)" || [[ -z "$size_mb" ]]; then
    printf '%s' "${MSG[common.unknown]}"
    return
  fi

  printf '%s %s' "$size_mb" "${MSG[common.mib]}"
}

get_database_server_version() {
  local version

  if ! version="$(mariadb -N -B -e "SELECT VERSION();" 2>/dev/null)" || [[ -z "$version" ]]; then
    printf '%s' "${MSG[common.unknown]}"
    return
  fi

  printf '%s' "$version"
}

show_database_info() {
  local db_name="$1"
  local db_name_sql
  local stats
  local table_count
  local data_mb
  local index_mb
  local total_mb
  local charset_name
  local collation_name

  db_name_sql="$(sql_escape_string "$db_name")"
  clear
  printf -- "${MSG[common.database]}\n" "$GREEN$db_name$WHITE"
  printf -- "${MSG[common.mariadb_version]}\n" "$GREEN$(get_database_server_version)$WHITE"
  printf -- "${MSG[database_manager.grantees]}\n" "$YELLOW$(get_database_grantees "$db_name")$WHITE"
  if ! stats="$(
    mariadb -N -B -e "
      SELECT
        COUNT(*),
        COALESCE(ROUND(SUM(data_length) / 1024 / 1024, 1), 0),
        COALESCE(ROUND(SUM(index_length) / 1024 / 1024, 1), 0),
        COALESCE(ROUND(SUM(data_length + index_length) / 1024 / 1024, 1), 0)
      FROM information_schema.tables
      WHERE table_schema='${db_name_sql}';
      SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME
      FROM information_schema.SCHEMATA
      WHERE SCHEMA_NAME='${db_name_sql}';
    " 2>/dev/null
  )" || ! {
    read -r table_count data_mb index_mb total_mb
    read -r charset_name collation_name
  } <<< "$stats"; then
    printf -- "${MSG[database_manager.stats_failed]}\n" "$RED$db_name$WHITE" >&2
    wait_for_enter
    return 1
  fi

  printf -- "${MSG[database_manager.size]}\n" "$GREEN$total_mb ${MSG[common.mib]}$WHITE"
  printf -- "${MSG[database_manager.tables]}\n" "$GREEN$table_count$WHITE"
  printf -- "${MSG[database_manager.data]}\n" "$GREEN$data_mb ${MSG[common.mib]}$WHITE"
  printf -- "${MSG[database_manager.indexes]}\n" "$GREEN$index_mb ${MSG[common.mib]}$WHITE"
  printf -- "${MSG[database_manager.charset]}\n" "$GREEN$charset_name$WHITE"
  printf -- "${MSG[database_manager.collation]}\n" "$GREEN$collation_name$WHITE"
  wait_for_enter
}

load_database_cache() {
  local db_name databases
  local grantees
  local max_db_name_length=0
  local db_padding
  local i

  DATABASE_CACHE_NAMES=()
  DATABASE_CACHE_GRANTEES=()
  DATABASE_CACHE_LABELS=()

  if ! databases="$(mariadb -N -B -e "SHOW DATABASES;" 2>/dev/null)"; then
    printf '%s\n' "${MSG[database_manager.list_failed]}" >&2
    return 1
  fi
  while IFS= read -r db_name; do
    [[ -n "$db_name" ]] || continue
    is_system_database "$db_name" && continue
    DATABASE_CACHE_NAMES+=("$db_name")
    grantees="$(get_database_grantees "$db_name")"
    DATABASE_CACHE_GRANTEES+=("$grantees")
    if ((${#db_name} > max_db_name_length)); then
      max_db_name_length=${#db_name}
    fi
  done <<< "$databases"

  for i in "${!DATABASE_CACHE_NAMES[@]}"; do
    db_name="${DATABASE_CACHE_NAMES[$i]}"
    grantees="${DATABASE_CACHE_GRANTEES[$i]}"
    printf -v db_padding "%*s" "$((max_db_name_length - ${#db_name}))" ""
    DATABASE_CACHE_LABELS+=("${db_name}${db_padding}  (${grantees})")
  done

  DATABASE_CACHE_LOADED=1
}

invalidate_database_cache() {
  DATABASE_CACHE_LOADED=0
}

# Подготавливаем весь список рядом с исходным файлом. При ошибке он останется на месте.
update_site_db_mappings() (
  local action="$1" match="$2" db_name="${3:-}" tmp_file line
  local found=0
  if [[ ! -f "$SITE_DATABASES_FILE" ]]; then
    [[ ! -e "$SITE_DATABASES_FILE" && ! -L "$SITE_DATABASES_FILE" ]] || return 1
    [[ "$action" == set ]] || return 0
  fi
  tmp_file="$(mktemp "${SITE_DATABASES_FILE}.XXXXXX")" || return 1
  trap 'rm -f -- "$tmp_file"' EXIT

  if [[ -f "$SITE_DATABASES_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ -n "$line" && "$line" != \#* ]]; then
        if [[ "$action" == remove_database ]]; then
          [[ "${line#*;}" != "$match" ]] || continue
        elif [[ "${line%%;*}" == "$match" ]]; then
          [[ "$action" == set ]] || continue
          line="$match;$db_name"
          found=1
        fi
      fi
      printf '%s\n' "$line" || return 1
    done < "$SITE_DATABASES_FILE" > "$tmp_file" || return 1
  else
    printf '%s\n' '# site_path;db_name' > "$tmp_file" || return 1
  fi
  if [[ "$action" == set && "$found" == 0 ]]; then
    printf '%s;%s\n' "$match" "$db_name" >> "$tmp_file" || return 1
  fi
  chmod 600 "$tmp_file" && mv -f -- "$tmp_file" "$SITE_DATABASES_FILE"
)

detect_context() {
  local directory="$CALL_DIRECTORY"
  local name="$CALL_NAME"
  local candidate_path
  local site_user

  directory="${directory%/}"
  candidate_path="${directory}/${name}"

  if [[ "$directory" =~ ^/var/www/([^/]+)/www$ ]]; then
    site_user="${BASH_REMATCH[1]}"

    if [[ -d "$candidate_path" ]] && validate_site_name "$name"; then
      DEFAULT_USER="$site_user"
      DEFAULT_SITE_NAME="$name"
      DEFAULT_SITE_PATH="$candidate_path"
      DEFAULT_DB_NAME="$name"
      return
    fi
  fi

  if [[ "$directory" =~ ^/var/www/([^/]+)(/|$) ]]; then
    site_user="${BASH_REMATCH[1]}"
    DEFAULT_USER="$site_user"
  fi

}

select_system_user() {
  local default_user="$1"
  local choice
  local default_index=0
  local i
  local -a users=() user_labels=()

  mapfile -t users < <(awk -F: '$6 ~ /^\/home\// { print $1 }' /etc/passwd | sort)
  if ((${#users[@]} == 0)); then
    printf '%s\n' "${MSG[database_manager.no_users]}"
    return 1
  fi

  for i in "${!users[@]}"; do
    user_labels+=("${users[$i]}@localhost")
    [[ "${users[$i]}" == "$default_user" ]] && default_index="$i"
  done

  printf '%s\n' "${MSG[database_manager.choose_grantee]}"
  vertical_menu "current" 2 0 30 "default=${default_index}" "${user_labels[@]}" "${MSG[common.exit]}"
  choice=$?
  if ((choice == 255 || choice == ${#users[@]})); then
    return 1
  fi

  SELECTED_SYSTEM_USER="${users[$choice]}"
}

apply_site_db_mapping_after_create() {
  local db_name="$1"

  [[ -n "$DEFAULT_SITE_PATH" && -n "$DEFAULT_SITE_NAME" ]] || return 0

  if [[ "$db_name" == "$DEFAULT_SITE_NAME" ]]; then
    update_site_db_mappings remove_site "${DEFAULT_SITE_PATH%/}"
    return
  fi

  update_site_db_mappings set "${DEFAULT_SITE_PATH%/}" "$db_name"
}

with_database_write_lock() {
  local lock_file="/run/lock/rish-database-manager.lock"

  if [[ -L "$lock_file" || ( -e "$lock_file" && ! -f "$lock_file" ) ]]; then
    printf '%s\n' "${MSG[database_manager.lock_failed]}" >&2
    return 1
  fi
  {
    if ! flock -n 9; then
      printf '%s\n' "${MSG[database_manager.lock_failed]}" >&2
      return 1
    fi
    "$@"
  } 9>>"$lock_file"
}

get_conflicting_database_grantees() {
  local db_name="$1" grant_name="$2" user_name="$3"
  local grant_name_sql="${grant_name//\'/\'\'}"
  local user_name_sql="${user_name//\'/\'\'}"

  # Grant tables can still refer to a name after DROP DATABASE.
  mariadb -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SET @rish_database_name = IF(@@lower_case_table_names, LOWER('${db_name}'), '${db_name}');
    SET @rish_grant_name = IF(@@lower_case_table_names, LOWER('${grant_name_sql}'), '${grant_name_sql}');
    SELECT DISTINCT BINARY CONCAT(QUOTE(User), '@', QUOTE(Host)) AS account
    FROM (
      SELECT User, Host FROM mysql.db
      WHERE BINARY @rish_grant_name = BINARY IF(@@lower_case_table_names, LOWER(Db), Db)
      UNION ALL
      SELECT User, Host FROM mysql.tables_priv
      WHERE BINARY @rish_database_name = BINARY IF(@@lower_case_table_names, LOWER(Db), Db)
      UNION ALL
      SELECT User, Host FROM mysql.columns_priv
      WHERE BINARY @rish_database_name = BINARY IF(@@lower_case_table_names, LOWER(Db), Db)
      UNION ALL
      SELECT User, Host FROM mysql.procs_priv
      WHERE BINARY @rish_database_name = BINARY IF(@@lower_case_table_names, LOWER(Db), Db)
    ) AS previous_grants
    WHERE BINARY User <> '${user_name_sql}' OR LOWER(Host) <> 'localhost'
    ORDER BY account;"
}

create_database() {
  local db_name="$DEFAULT_DB_NAME"
  local grant_name user_name choice

  printf '%s\n%s' "${MSG[database_manager.name_prompt]}" "$GREEN"
  read -r -e -i "$db_name" db_name || db_name=""
  printf '%s' "$WHITE"

  if [[ -z "$db_name" ]]; then
    printf '%s\n' "${MSG[database_manager.create_cancelled]}"
    return
  fi

  if ! validate_db_name "$db_name"; then
    printf -- "${MSG[common.db_name_invalid]}\n" "$RED$db_name$WHITE"
    return
  fi

  if rish_database_exists "$db_name"; then
    printf -- "${MSG[common.db_exists]}\n" "$GREEN$db_name$WHITE"
    return
  elif [[ $? == 2 ]]; then
    printf -- "${MSG[common.db_check_failed]}\n" "$RED$db_name$WHITE" >&2
    return 1
  fi

  grant_name="$(rish_database_grant_name "$db_name")"
  validate_database_grant_name "$grant_name" || return

  select_system_user "$DEFAULT_USER" || return
  user_name="$SELECTED_SYSTEM_USER"

  echo
  printf -- "${MSG[database_manager.create_name]}\n" "$GREEN$db_name$WHITE"
  printf -- "${MSG[database_manager.create_user]}\n" "$GREEN$user_name@localhost$WHITE"
  if [[ -n "$DEFAULT_SITE_PATH" ]]; then
    printf -- "${MSG[common.site]}\n" "$GREEN$DEFAULT_SITE_PATH$WHITE"
  fi
  vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
  choice=$?
  if ((choice != 0)); then
    printf '%s\n' "${MSG[database_manager.create_cancelled]}"
    return
  fi

  with_database_write_lock create_database_and_grant "$db_name" "$grant_name" "$user_name"
}

create_database_and_grant() {
  local db_name="$1" grant_name="$2" user_name="$3"
  local db_name_ident grant_name_ident conflicting_grantees
  local user_name_sql="${user_name//\'/\'\'}"

  if ! conflicting_grantees="$(get_conflicting_database_grantees "$db_name" "$grant_name" "$user_name")"; then
    printf -- "${MSG[database_manager.grants_check_failed]}\n" "$RED$db_name$WHITE"
    return 1
  fi
  if [[ -n "$conflicting_grantees" ]]; then
    printf -- "${MSG[database_manager.grants_conflict]}\n" "$YELLOW$db_name$WHITE"
    printf '%s\n' "$conflicting_grantees"
    return 1
  fi

  db_name_ident="$(rish_database_escape_identifier "$db_name")"
  if ! mariadb -e "CREATE DATABASE \`${db_name_ident}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
    printf -- "${MSG[common.db_create_failed]}\n" "$RED$db_name$WHITE"
    return 1
  fi
  invalidate_database_cache

  grant_name_ident="$(rish_database_escape_identifier "$grant_name")"
  if ! mariadb -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES,NO_AUTO_CREATE_USER';
    GRANT ALL PRIVILEGES ON \`${grant_name_ident}\`.* TO '${user_name_sql}'@'localhost';"; then
    printf -- "${MSG[database_manager.grant_incomplete]}\n" "$RED$user_name@localhost$WHITE"
    printf '%s\n' "${MSG[database_manager.grant_hint]}"
    return 1
  fi

  if ! apply_site_db_mapping_after_create "$db_name"; then
    printf '%s\n' "${MSG[database_manager.mapping_failed]}" >&2
    return 1
  fi

  printf -- "${MSG[database_manager.created]}\n" "$GREEN$db_name$WHITE" "$GREEN$user_name@localhost$WHITE"
}

get_database_menu_columns() {
  local terminal_size columns

  terminal_size="$(stty size 2>/dev/null || true)"
  columns="${terminal_size##* }"
  if [[ ! "$columns" =~ ^[0-9]+$ ]] || ((columns == 0)); then
    columns=80
  fi
  printf '%d\n' "$columns"
}

select_database() {
  local choice columns left_x=2 max_label_width i
  local -a labels

  if [[ "$DATABASE_CACHE_LOADED" -eq 0 ]]; then
    load_database_cache || return 3
  fi

  columns="$(get_database_menu_columns)"
  max_label_width=$((columns - left_x - DATABASE_MENU_FRAME_WIDTH + 1))
  ((max_label_width >= 1)) || max_label_width=1
  labels=("${MSG[database_manager.create]}" "${DATABASE_CACHE_LABELS[@]}" "${MSG[common.exit]}")
  for i in "${!labels[@]}"; do
    if ((${#labels[$i]} > max_label_width)); then
      labels[$i]="${labels[$i]:0:$((max_label_width - 1))}…"
    fi
  done
  vertical_menu "current_noclear" "$left_x" 20 5 "default=${DATABASE_MENU_DEFAULT_INDEX}" "${labels[@]}"
  choice=$?
  LAST_DATABASE_MENU_Y="$VERTICAL_MENU_LAST_Y"
  LAST_DATABASE_MENU_ACTION_X="$(vertical_menu_next_x 2)"
  LAST_DATABASE_MENU_RIGHT_X="$VERTICAL_MENU_LAST_RIGHT_X"
  LAST_DATABASE_SELECTED_ROW=$((LAST_DATABASE_MENU_Y + VERTICAL_MENU_LAST_VISIBLE_SELECTED + 1))

  if ((choice == 255 || choice == ${#DATABASE_CACHE_NAMES[@]} + 1)); then
    return 1
  fi

  if ((choice == 0)); then
    DATABASE_MENU_DEFAULT_INDEX=0
    SELECTED_DATABASE=""
    return 2
  fi

  DATABASE_MENU_DEFAULT_INDEX="$choice"
  SELECTED_DATABASE="${DATABASE_CACHE_NAMES[$((choice - 1))]}"
}

delete_database() {
  local db_name="$1"
  local choice

  printf -- "${MSG[database_manager.drop_confirm]}\n" "$LRED$db_name$WHITE"
  printf '%s\n' "${MSG[database_manager.drop_grants]}"
  vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
  choice=$?
  if ((choice != 1)); then
    printf '%s\n' "${MSG[database_manager.drop_cancelled]}"
    return
  fi

  with_database_write_lock drop_database_and_cleanup "$db_name"
}

drop_database_and_cleanup() {
  local db_name="$1"
  local db_name_ident

  db_name_ident="$(rish_database_escape_identifier "$db_name")"
  if ! mariadb -e "DROP DATABASE \`${db_name_ident}\`;"; then
    printf -- "${MSG[common.db_remove_failed]}\n" "$RED$db_name$WHITE"
    return 1
  fi

  invalidate_database_cache
  if ((DATABASE_MENU_DEFAULT_INDEX > 1)); then
    DATABASE_MENU_DEFAULT_INDEX=$((DATABASE_MENU_DEFAULT_INDEX - 1))
  else
    DATABASE_MENU_DEFAULT_INDEX=0
  fi
  printf -- "${MSG[common.db_removed]}\n" "$GREEN$db_name$WHITE"
  if ! update_site_db_mappings remove_database "$db_name"; then
    printf -- "${MSG[database_manager.mapping_remove_failed]}\n" "$YELLOW$SITE_DATABASES_FILE$WHITE" >&2
  fi
  rish_database_cleanup_dropped_grants "$db_name"
}

draw_database_action_connector() {
  local from_x="$LAST_DATABASE_MENU_RIGHT_X"
  local to_x="$LAST_DATABASE_MENU_ACTION_X"
  local row="$LAST_DATABASE_SELECTED_ROW"
  local length

  length=$((to_x - from_x))
  if ((length <= 1)); then
    return
  fi

  cursor_to "$row" "$from_x"
  printf "├"
  repl "─" "$((length - 1))"
}

change_database_access() {
  local db_name="$1" action="$2"
  local grant_name grant_name_sql results user exact_grant home
  local choice default_index=0 button
  local -a users=() user_labels=()
  local -A system_users=()

  clear
  printf -- "${MSG[common.database]}\n\n" "$GREEN$db_name$WHITE"
  grant_name="$(rish_database_grant_name "$db_name")"
  if [[ "$action" == 'grant' ]]; then
    validate_database_grant_name "$grant_name" || return 1
  fi
  grant_name_sql="${grant_name//\'/\'\'}"
  if ! results="$(mariadb -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SELECT u.User, COUNT(p.GRANTEE) > 0
    FROM mysql.user AS u
    LEFT JOIN INFORMATION_SCHEMA.SCHEMA_PRIVILEGES AS p
      ON BINARY p.GRANTEE = CONCAT(CHAR(39), u.User, CHAR(39), '@', CHAR(39), u.Host, CHAR(39))
      AND BINARY p.TABLE_SCHEMA = BINARY IF(@@lower_case_table_names, LOWER('${grant_name_sql}'), '${grant_name_sql}')
    WHERE u.Host = 'localhost' AND u.User <> 'root'
    GROUP BY u.User
    ORDER BY u.User;")"; then
    printf '%s\n' "${MSG[database_manager.users_failed]}" >&2
    return 1
  fi

  if [[ "$action" == 'grant' ]]; then
    while IFS=: read -r user _ _ _ _ home _; do
      [[ -n "$user" && "$home" == /home/* ]] && system_users["$user"]=1
    done < /etc/passwd
  fi
  while IFS=$'\t' read -r user exact_grant; do
    [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || continue
    if [[ "$action" == 'grant' ]]; then
      [[ -n "${system_users[$user]:-}" && "$exact_grant" == 0 ]] || continue
    else
      [[ "$exact_grant" == 1 ]] || continue
    fi
    [[ "$user" == "$DEFAULT_USER" ]] && default_index="${#users[@]}"
    users+=("$user")
    user_labels+=("$user@localhost")
  done <<< "$results"

  if ((${#users[@]} == 0)); then
    if [[ "$action" == 'grant' ]]; then
      printf '%s\n' "${MSG[database_manager.no_grantees]}"
    else
      printf '%s\n' "${MSG[database_manager.no_exact_grants]}"
    fi
    return 0
  fi

  printf -- "${MSG[database_manager.choose_user]}\n" "${GREEN}localhost$WHITE"
  vertical_menu "current" 2 15 30 "default=${default_index}" "${user_labels[@]}" "${MSG[common.cancel]}"
  choice=$?
  ((choice < ${#users[@]} && choice != 255)) || return 0
  user="${users[$choice]}"

  if [[ "$action" == 'grant' ]]; then
    button="${MSG[database_manager.grant]}"
    printf -- "\n${MSG[database_manager.grant_confirm]}\n" "$GREEN$db_name$WHITE" "$GREEN$user@localhost$WHITE"
  else
    button="${MSG[database_manager.remove_user]}"
    printf '\n%s\n' "${MSG[database_manager.revoke_warning]}"
    printf -- "\n${MSG[database_manager.revoke_confirm]}\n" "$GREEN$user@localhost$WHITE" "$GREEN$db_name$WHITE"
  fi
  vertical_menu "current" 2 0 5 "default=1" "$button" "${MSG[common.cancel]}" || return 0

  with_database_write_lock apply_database_access_change "$db_name" "$grant_name" "$user" "$action"
}

apply_database_access_change() {
  local db_name="$1" grant_name="$2" user="$3" action="$4"
  local grant_name_ident

  invalidate_database_cache
  if [[ "$action" == 'grant' ]]; then
    grant_name_ident="$(rish_database_escape_identifier "$grant_name")"
    if ! mariadb -B --binary-mode --skip-reconnect -e "
      SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES,NO_AUTO_CREATE_USER';
      USE \`$(rish_database_escape_identifier "$db_name")\`;
      GRANT ALL PRIVILEGES ON \`${grant_name_ident}\`.* TO '${user}'@'localhost';"; then
      printf -- "${MSG[database_manager.grant_failed]}\n" "$RED$user@localhost$WHITE" >&2
      return 1
    fi
    printf -- "${MSG[database_manager.granted]}\n" "$GREEN$db_name$WHITE" "$GREEN$user@localhost$WHITE"
  else
    if ! rish_database_revoke_user_grant "$grant_name" "$user" localhost; then
      printf -- "${MSG[database_manager.revoke_failed]}\n" "$RED$user@localhost$WHITE" >&2
      return 1
    fi
    printf -- "${MSG[database_manager.revoked]}\n" "$GREEN$user@localhost$WHITE" "$GREEN$db_name$WHITE"
  fi
}

database_password_is_valid() {
  local password="$1"
  local LC_ALL=C

  [[ -n "$password" && "$password" != *[!$DATABASE_PASSWORD_CHARACTERS]* ]]
}

generate_database_password() {
  local password attempt

  for ((attempt = 0; attempt < 32; attempt++)); do
    password="$(LC_ALL=C tr -dc "$DATABASE_PASSWORD_CHARACTERS" < /dev/urandom | head -c 24)"
    if ((${#password} == 24)) && database_password_is_valid "$password" && [[ "$password" == *[a-z]* && "$password" == *[A-Z]* &&
      "$password" == *[0-9]* && "$password" == *[![:alnum:]]* ]]; then
      printf '%s' "$password"
      return 0
    fi
  done
  return 1
}

read_database_password() {
  local choice password

  NEW_DATABASE_PASSWORD=""
  DATABASE_PASSWORD_INPUT_ACTIVE=0
  vertical_menu "current" 2 0 5 "${MSG[common.password_generate]}" "${MSG[common.password_manual]}" "${MSG[common.cancel]}"
  choice=$?
  case "$choice" in
    0)
      NEW_DATABASE_PASSWORD="$(generate_database_password)" || {
        printf '%s\n' "${MSG[common.password_generate_failed]}" >&2
        return 1
      }
      printf -- "${MSG[database_manager.password.generated]}\n" "$GREEN${#NEW_DATABASE_PASSWORD}$WHITE"
      ;;
    1)
      # A separate input screen allows removing wrapped input and scrollback, too.
      clear
      while true; do
        printf -- "${MSG[database_manager.password.visible]}\n" "${GREEN}Enter$WHITE"
        printf -- "${MSG[database_manager.password.allowed]}\n" "$GREEN${DATABASE_PASSWORD_CHARACTERS#A-Za-z0-9}$WHITE"
        printf -- "${MSG[common.blank_cancel]}\n" "${GREEN}Enter$WHITE"
        echo
        printf '%s: ' "${MSG[common.password]}"
        DATABASE_PASSWORD_INPUT_ACTIVE=1
        IFS= read -r -e password
        choice=$?
        printf '\033[H\033[2J\033[3J'
        DATABASE_PASSWORD_INPUT_ACTIVE=0
        ((choice == 0)) && [[ -n "$password" ]] || return 1
        if database_password_is_valid "$password"; then
          NEW_DATABASE_PASSWORD="$password"
          break
        fi
        printf '%s\n\n' "${MSG[database_manager.password.invalid]}"
      done
      ;;
    *)
      return 1
      ;;
  esac
}

select_database_password_user() {
  local db_name="$1" db_name_sql grant_name_sql result user choice
  local default_index=0
  local -a users=() user_labels=()

  db_name_sql="${db_name//\'/\'\'}"
  grant_name_sql="$(rish_database_grant_name "$db_name")"
  grant_name_sql="${grant_name_sql//\'/\'\'}"
  if ! result="$(mariadb -N -B --binary-mode --skip-reconnect -e "
    SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
    SELECT DISTINCT u.User FROM mysql.user AS u
    JOIN INFORMATION_SCHEMA.SCHEMA_PRIVILEGES AS p
      ON p.GRANTEE = CONCAT(CHAR(39), u.User, CHAR(39), '@', CHAR(39), u.Host, CHAR(39))
    WHERE BINARY p.TABLE_SCHEMA IN ('${db_name_sql}', '${grant_name_sql}') AND u.Host = 'localhost'
      AND u.plugin = 'mysql_native_password' AND u.User <> 'root'
    ORDER BY u.User;" 2>/dev/null)"; then
    printf '%s\n' "${MSG[database_manager.users_failed]}" >&2
    return 1
  fi
  while IFS= read -r user; do
    [[ -n "$user" ]] || continue
    if validate_user_credentials "$user"; then
      [[ "$user" == "$DEFAULT_USER" ]] && default_index="${#users[@]}"
      users+=("$user")
      user_labels+=("$user@localhost")
    fi
  done <<< "$result"
  if ((${#users[@]} == 0)); then
    printf -- "${MSG[database_manager.password.no_users]}\n" "${GREEN}mysql_native_password$WHITE" "${GREEN}credentials$WHITE"
    return 1
  fi

  printf -- "${MSG[database_manager.password.choose_user]}\n" "${GREEN}localhost$WHITE"
  vertical_menu "current" 2 0 30 "default=${default_index}" "${user_labels[@]}" "${MSG[common.cancel]}"
  choice=$?
  ((choice >= 0 && choice < ${#users[@]})) || return 1
  SELECTED_DATABASE_PASSWORD_USER="${users[$choice]}"
}

set_database_user_password() {
  local user="$1" password="$2" password_sql

  [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ && "$user" != "root" ]] || return 1
  database_password_is_valid "$password" || return 1
  password_sql="${password//\'/\'\'}"
  # SQL containing the password goes through stdin, never process arguments/history.
  printf "SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';\nSET SESSION old_passwords = 0;\nSET PASSWORD FOR '%s'@'localhost' = PASSWORD('%s');\n" \
    "$user" "$password_sql" | mariadb --batch --binary-mode --skip-reconnect \
      --default-character-set=utf8mb4 --skip-column-names >/dev/null 2>&1
}

change_database_password() (
  local db_name="$1" user databases password credential_file affected_db
  local choice credentials_saved=1 preserve_password_temp=0 password_recovery_reported=0

  # Invoked by the EXIT trap in this subshell.
  # shellcheck disable=SC2329
  cleanup_database_password() {
    if [[ "${DATABASE_PASSWORD_INPUT_ACTIVE:-0}" == 1 ]]; then
      printf '\033[H\033[2J\033[3J'
    fi
    if ((preserve_password_temp == 0)); then
      discard_user_mariadb_password
    elif [[ -n "$RISH_MARIADB_PASSWORD_TEMP_FILE" ]] && ((password_recovery_reported == 0)); then
      printf '\n%s\n' "${MSG[database_manager.password.interrupted]}" >&2
      printf -- "${MSG[database_manager.password.recovery]}\n" "$GREEN$RISH_MARIADB_PASSWORD_TEMP_FILE$WHITE" >&2
    fi
  }
  trap cleanup_database_password EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  clear
  printf -- "${MSG[common.database]}\n\n" "$GREEN$db_name$WHITE"
  select_database_password_user "$db_name" || return 1
  user="$SELECTED_DATABASE_PASSWORD_USER"
  credential_file="$(rish_credentials_file "$user")" || return 1
  echo
  printf '%s\n' "${MSG[database_manager.password.method]}"
  read_database_password || return 1
  password="$NEW_DATABASE_PASSWORD"
  unset NEW_DATABASE_PASSWORD
  if ! databases="$(mariadb -N -B -e "
    SELECT DISTINCT s.SCHEMA_NAME
    FROM INFORMATION_SCHEMA.SCHEMA_PRIVILEGES AS p
    INNER JOIN INFORMATION_SCHEMA.SCHEMATA AS s
      ON BINARY p.TABLE_SCHEMA IN (
        BINARY s.SCHEMA_NAME,
        BINARY REPLACE(REPLACE(REPLACE(s.SCHEMA_NAME,
          CHAR(92), CONCAT(CHAR(92), CHAR(92))),
          '_', CONCAT(CHAR(92), '_')), '%', CONCAT(CHAR(92), '%'))
      )
    WHERE p.GRANTEE = CONCAT(CHAR(39), '${user}', CHAR(39), '@', CHAR(39), 'localhost', CHAR(39))
    ORDER BY s.SCHEMA_NAME;" 2>/dev/null)"; then
    printf '\n%s\n' "${MSG[database_manager.password.databases_failed]}" >&2
    return 1
  fi
  printf -- "\n${MSG[database_manager.password.account]}\n" "$GREEN$user@localhost$WHITE"
  printf '%s\n' "${MSG[database_manager.password.shared]}"
  echo
  printf '%s\n' "${MSG[database_manager.password.affected]}"
  while IFS= read -r affected_db; do
    [[ -n "$affected_db" ]] || continue
    printf '  %s\n' "$GREEN$affected_db$WHITE"
  done <<< "$databases"
  cms_database_find_sites "$user" "$databases"
  cms_database_show_sites
  echo
  printf '%s\n' "${MSG[database_manager.password.update_offer]}" "${MSG[database_manager.password.warning]}"
  if ! prepare_user_mariadb_password "$user" "$password"; then
    printf -- "\n${MSG[database_manager.password.prepare_failed]}\n" "${RED}credentials$WHITE" >&2
    return 1
  fi

  printf -- "\n${MSG[database_manager.password.confirm]}\n" "$GREEN$user@localhost$WHITE"
  vertical_menu "current" 2 0 5 "default=1" "${MSG[common.password_change]}" "${MSG[common.cancel]}"
  choice=$?
  if ((choice != 0)); then
    printf '\n%s\n' "${MSG[database_manager.password.cancelled]}"
    return 1
  fi
  echo
  printf '%s\n' "${MSG[database_manager.password.result]}"
  # The server may have applied SET PASSWORD even if the client is interrupted.
  preserve_password_temp=1
  if ! set_database_user_password "$user" "$password"; then
    password_recovery_reported=1
    printf '%s\n' "${MSG[database_manager.password.unconfirmed]}" "${MSG[database_manager.password.unchanged_files]}" >&2
    printf -- "${MSG[database_manager.password.recovery]}\n" "$GREEN$RISH_MARIADB_PASSWORD_TEMP_FILE$WHITE" >&2
    return 1
  fi
  printf -- "${MSG[database_manager.password.changed]}\n" "$GREEN$user@localhost$WHITE"
  if commit_user_mariadb_password; then
    preserve_password_temp=0
    printf -- "${MSG[database_manager.password.saved]}\n" "$GREEN$credential_file$WHITE"
  else
    credentials_saved=0
    password_recovery_reported=1
    printf -- "${MSG[database_manager.password.save_failed]}\n" "${RED}credentials$WHITE" >&2
    printf -- "${MSG[database_manager.password.recovery]}\n" "$GREEN$RISH_MARIADB_PASSWORD_TEMP_FILE$WHITE" >&2
    echo >&2
    printf '%s\n' "${MSG[database_manager.password.restore]}" >&2
  fi
  cms_database_offer_updates "$password" || return 1
  ((credentials_saved == 1))
)

database_actions_menu() {
  local db_name="$1"
  local size_label info_label
  local choice
  local action_menu_x action_menu_y columns label
  local content_width=5
  local -a labels

  size_label="$(get_database_size_label "$db_name")"
  printf -v info_label -- "${MSG[database_manager.info]}" "$size_label"
  labels=(
    "$info_label" "${MSG[database_manager.change_password]}"
    "${MSG[database_manager.add_user]}" "${MSG[database_manager.remove_user]}"
    "${MSG[database_manager.drop]}" "${MSG[common.back]}"
  )
  for label in "${labels[@]}"; do
    if ((${#label} > content_width)); then
      content_width=${#label}
    fi
  done
  while true; do
    columns="$(get_database_menu_columns)"
    action_menu_x="$LAST_DATABASE_MENU_ACTION_X"
    if ((action_menu_x + content_width + DATABASE_MENU_FRAME_WIDTH - 1 <= columns)); then
      action_menu_y=$((LAST_DATABASE_SELECTED_ROW - 1))
      draw_database_action_connector
    else
      clear
      printf -- "${MSG[common.database]}\n\n" "$GREEN$db_name$WHITE"
      action_menu_y=current
      action_menu_x=2
    fi
    vertical_menu "$action_menu_y" "$action_menu_x" 0 5 "${labels[@]}"
    choice=$?

    case "$choice" in
      0)
        show_database_info "$db_name"
        return
        ;;
      1)
        change_database_password "$db_name"
        wait_for_enter
        return
        ;;
      2)
        change_database_access "$db_name" grant
        wait_for_enter
        return
        ;;
      3)
        change_database_access "$db_name" revoke
        wait_for_enter
        return
        ;;
      4)
        clear
        echo
        printf -- "${MSG[common.database]}\n" "$GREEN$db_name$WHITE"
        printf -- "${MSG[database_manager.grantees]}\n" "$YELLOW$(get_database_grantees "$db_name")$WHITE"
        delete_database "$db_name"
        wait_for_enter
        return
        ;;
      5 | 255)
        return
        ;;
    esac
  done
}

database_manager_menu() {
  local select_result

  while true; do
    clear
    printf -- "${MSG[database_manager.title]}\n" "${GREEN}RISH$WHITE"
    printf -- "${MSG[common.mariadb_version]}\n" "$GREEN$(get_database_server_version)$WHITE"
    if [[ -n "$DEFAULT_USER" ]]; then
      printf -- "${MSG[database_manager.default_user]}\n" "$GREEN$DEFAULT_USER$WHITE"
    fi
    if [[ -n "$DEFAULT_DB_NAME" ]]; then
      printf -- "${MSG[database_manager.default_db]}\n" "$GREEN$DEFAULT_DB_NAME$WHITE"
    fi
    echo

    select_database
    select_result=$?
    case "$select_result" in
      1)
        exit 0
        ;;
      2)
        clear
        create_database
        wait_for_enter
        ;;
      3)
        wait_for_enter
        exit 1
        ;;
      0)
        database_actions_menu "$SELECTED_DATABASE"
        ;;
    esac
  done
}

detect_context
database_manager_menu
