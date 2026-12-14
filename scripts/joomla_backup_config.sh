#!/bin/bash

# Общие проверки для меню, обработчика заявок и обновления cloud-enabled.
lookup_backup_database() {
    local db_name_sql="${1//\'/\'\'}" schema_column=SCHEMA_NAME
    if [[ "${2:-}" == exact ]]; then
        schema_column='BINARY SCHEMA_NAME'
    fi
    mariadb --batch --raw --skip-column-names --binary-mode --skip-reconnect --execute="
        SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
        SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE ${schema_column}='${db_name_sql}';
    " 2>/dev/null
}

valid_backup_database_name() {
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_\$.-]{0,63}$ ]]
}

is_site() {
    local site_name="$1" site_path="${2:-}" suffix vhost
    for suffix in "" -ssl -le-ssl -selectel-ssl; do
        vhost="/etc/httpd/conf.d/${site_name}${suffix}.conf"
        [[ -f "$vhost" ]] || continue
        [[ -n "$site_path" ]] || return 0
        # У разных пользователей могут быть одноимённые каталоги.
        # Учитываем и DocumentRoot в подкаталоге сайта, например public.
        if awk -v path="$site_path" '
            tolower($1) == "documentroot" {
                root = $2
                gsub(/^"|"$/, "", root)
                if (root == path || index(root, path "/") == 1) found = 1
            }
            END { exit !found }
        ' "$vhost"; then
            return 0
        fi
    done
    return 1
}

backup_root_managed_path() {
    local path="$1" mode

    # Проверяем канонический путь и родителей. Sticky-каталог root защищает
    # вложенный объект root от переименования другими пользователями.
    while [[ "$path" != / ]]; do
        if [[ ! -O "$path" || -L "$path" ]] || ! mode="$(stat -c '%a' -- "$path")" ||
           [[ ! "$mode" =~ ^[0-7]{1,4}$ ]]; then
            return 1
        fi
        if ((8#$mode & 022)) && { [[ ! -d "$path" ]] || ! ((8#$mode & 01000)); }; then
            return 1
        fi
        path="${path%/*}"
        path="${path:-/}"
    done
}

backup_joomla_site_records() {
    local list_path site_user="${1:-}" site_name="${2:-}" site_db="${3:-}"
    if [[ ! -f "$backupall2" || -L "$backupall2" ]] ||
       ! list_path="$(realpath -e -- "$backupall2")" || ! backup_root_managed_path "$list_path"; then
        printf '%s\n' "${MSG[common.backup_list_owner]}" >&2
        return 1
    fi
    awk -F';' -v user="$site_user" -v site="$site_name" -v db="$site_db" '
        $1 != "" && $2 != "" && $1 !~ /^#/ &&
        (user == "" || ($1 "") == (user "")) && (site == "" || ($2 "") == (site "")) {
            key = $1 SUBSEP $2
            count[key]++
            if ((NF == 6 || NF == 7) && $3 == "site" && $4 != "" && (db == "" || ($4 "") == (db ""))) {
                order[++size] = key
                record[key] = $0
            }
        }
        END {
            for (i = 1; i <= size; i++)
                if (count[order[i]] == 1) print record[order[i]]
        }
    ' "$list_path"
}

backup_joomla_site_name_valid() {
    [[ "$1" =~ ^[a-z_][a-z0-9_-]*$ &&
       "$2" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]
}

backup_joomla_connected_sites() {
    local user_dir backups_dir job_dir site_user site_name site_uid site_gid backup_gid inbox_mode unit

    for backups_dir in /var/www/*/backups; do
        [[ -d "$backups_dir" ]] || continue
        user_dir=${backups_dir%/backups}
        site_user=${user_dir##*/}
        [[ "$site_user" =~ ^[a-z_][a-z0-9_-]*$ ]] || continue
        if ! backup_root_managed_path "$backups_dir" ||
           ! site_uid="$(id -u -- "$site_user")" || [[ "$site_uid" == 0 ]] ||
           ! site_gid="$(id -g -- "$site_user")" ||
           ! backup_gid="$(site_backup_group_gid "$site_user" "$site_uid" "$site_gid")" ||
           [[ "$(stat -c '%u:%g:%a' -- "$backups_dir")" != "0:$backup_gid:750" ]]; then
            continue
        fi

        for job_dir in "$backups_dir"/*; do
            site_name=${job_dir##*/}
            [[ -d "$job_dir" && ! -L "$job_dir" ]] || continue
            backup_joomla_site_name_valid "$site_user" "$site_name" || continue
            [[ "$(stat -c '%u:%g:%a' -- "$job_dir")" == "0:$site_gid:750" ]] || continue

            inbox_mode=""
            if [[ -d "$job_dir/inbox" && ! -L "$job_dir/inbox" ]]; then
                inbox_mode="$(stat -c '%u:%g:%a' -- "$job_dir/inbox")"
            fi
            # Даже при закрытом приёме заявок служба может ещё работать.
            if [[ "$inbox_mode" != "0:$site_gid:730" ]]; then
                [[ "${1:-}" != open ]] || continue
                unit="$(systemd-escape --path -- "$job_dir")" || continue
                unit="rish-joomla-backup@$unit"
                if ! systemctl is-active --quiet "$unit.path" 2>/dev/null &&
                   ! systemctl is-enabled --quiet "$unit.path" 2>/dev/null &&
                   [[ ! "$(systemctl show --property=ActiveState --value "$unit.service" 2>/dev/null)" =~ ^(active|activating|reloading)$ ]]; then
                    continue
                fi
            fi
            printf '%s;%s;%s\n' "$site_user" "$site_name" "$site_gid"
        done
    done
}

current_backup_site_database() {
    local site_user="$1" site_name="$2" mapped_db="" db_name db
    local site_path="/var/www/${site_user}/www/${site_name}"
    local mapping_file="/root/rish/site_databases"
    if [[ -e "$mapping_file" || -L "$mapping_file" ]]; then
        if [[ ! -f "$mapping_file" || ! -r "$mapping_file" ]] ||
           ! mapped_db="$(awk -F';' -v site_path="${site_path//\\/\\\\}" '
               $1 == site_path {
                   if (NF != 2 || $2 == "" || (found && (db "") != ($2 ""))) {
                       invalid = 1
                   }
                   db = $2
                   found = 1
               }
               END {
                   if (invalid) exit 1
                   if (found) print db
               }
           ' "$mapping_file")" ||
           { [[ -n "$mapped_db" ]] && ! valid_backup_database_name "$mapped_db"; }; then
            printf -- "${MSG[common.db_mapping_failed]}\n" "$YELLOW$site_name$WHITE" "$YELLOW$mapping_file$WHITE" >&2
            return 1
        fi
    fi
    # У ранее подключённых сайтов имя БД могло быть задано вручную.
    db_name="${mapped_db:-${3:-$site_name}}"
    if ! db="$(lookup_backup_database "$db_name" exact)"; then
        printf -- "${MSG[common.db_check_failed]}\n" "$YELLOW$db_name$WHITE" >&2
        return 2
    fi
    if [[ -n "$mapped_db" && -z "$db" ]]; then
        printf -- "${MSG[common.db_mapped_missing]}\n" "$YELLOW$mapped_db$WHITE" >&2
        return 1
    fi
    printf '%s\n' "$db"
}

backup_joomla_saved_database() {
    local file="/var/www/$1/backups/$2/database" db
    [[ -f "$file" && ! -L "$file" && "$(stat -c '%u:%g:%a' -- "$file")" == 0:0:600 ]] &&
        IFS= read -r db < "$file" && valid_backup_database_name "$db" &&
        printf '%s\n' "$db"
}

backup_joomla_activation_database() {
    local user="$1" site="$2" saved="" job="/var/www/$1/backups/$2"
    if [[ -d "$job" ]] && backup_root_managed_path "$job"; then
        saved="$(backup_joomla_saved_database "$user" "$site")" || saved=""
    fi
    current_backup_site_database "$user" "$site" "$saved"
}

backup_joomla_check_site() {
    local user="$1" site="$2" db="$3" current
    [[ -d "/var/www/$user/www/$site" ]] && is_site "$site" "/var/www/$user/www/$site" &&
        valid_backup_database_name "$db" &&
        current="$(current_backup_site_database "$user" "$site" "$db")" &&
        [[ "$current" == "$db" ]]
}

# Загружаем настройки хранилища только при проверке облачных операций.
# Невозможность прочитать список или запустить rclone не мешает экспорту.
backup_joomla_read_config() {
    local config="$1/rish_config.sh"
    [[ -f "$config" && ! -L "$config" ]] && backup_root_managed_path "$config" || return 1
    # shellcheck disable=SC1090
    source "$config" >&2 || return 1
    backupall2="${backupall2:-$1/backup_list_all}"
    rclone_remote="${rclone_remote:-ydisk}"
    server="${server:-backup_server}"
}

backup_joomla_storage_valid() {
    local remote="$1"
    [[ -n "$remote" && "$remote" != *[:/]* && "$remote" != *[$'\n\r']* &&
       -n "$server" && "$server" != /* && "$server" != *[$'\n\r']* &&
       "/$server/" != */../* && "/$server/" != */./* ]]
}

# Одна выборка списка и подключений на все сайты. При передаче пользователя,
# домена и БД проверяется только эта тройка. Выход — user;site;db;путь.
backup_joomla_cloud_sites() (
    local RISH_HOME="$1" backupall2="" server="" rclone_remote="" rows available
    local user site db remote policy
    shift
    backup_joomla_read_config "$RISH_HOME" || return 1
    [[ -f "$backupall2" ]] || return 0
    rows="$(backup_joomla_site_records "$@")" || return 1
    [[ -n "$rows" ]] || return 0
    rish_load_messages archive || return 1
    # shellcheck source=scripts/backup_crypto.sh
    source "$RISH_HOME/scripts/backup_crypto.sh" || return 1
    command -v rclone >/dev/null 2>&1 || return 0
    available="$(timeout -k 2s 5s rclone listremotes </dev/null 2>/dev/null)" || return 2
    while IFS=';' read -r user site _ db remote policy _; do
        backup_joomla_site_name_valid "$user" "$site" && valid_backup_database_name "$db" || continue
        backup_parse_archive_policy "$policy" && [[ "$BACKUP_ARCHIVE_MODE" != disabled ]] || continue
        remote="$(backup_crypto_trim "$remote")"
        remote="${remote:-$rclone_remote}"
        backup_joomla_storage_valid "$remote" && grep -Fxq -- "$remote:" <<< "$available" || continue
        printf '%s;%s;%s;%s\n' "$user" "$site" "$db" "$remote:$server/$user"
    done <<< "$rows"
    return 0
)

backup_joomla_cloud_index() {
    local -n index_ref="$1"
    local user site db rows
    index_ref=()
    rows="$(backup_joomla_cloud_sites "$2")" || return $?
    [[ -n "$rows" ]] || return 0
    while IFS=';' read -r user site db _; do
        # shellcheck disable=SC2034
        index_ref["$user/$site"]="$db"
    done <<< "$rows"
}
