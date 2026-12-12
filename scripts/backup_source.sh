#!/bin/bash

site_backup_group_gid() {
    local user="$1" uid="$2" site_gid="$3" allow_empty="${4:-0}"
    local entry gid members apache_groups
    entry="$(getent group "rish-backup-$uid")" || return 1
    IFS=: read -r _ _ gid members <<< "$entry"
    [[ "$gid" =~ ^[1-9][0-9]*$ && "$gid" != "$site_gid" ]] || return 1
    [[ "$members" == "$user" || ( "$allow_empty" == 1 && -z "$members" ) ]] || return 1

    apache_groups="$(id -G -- apache)" || return 1
    [[ " $apache_groups " != *" $gid "* ]] || return 1
    printf '%s\n' "$gid"
}

# Выполняется в подоболочке архиватора: tar читает открытый рабочий каталог.
backup_source_enter_user() {
    local base="$1" path="$2" resolved
    if [[ "$(/usr/bin/realpath -e -- "$base")" != "$base" ]] ||
       ! resolved="$(/usr/bin/realpath -e -- "$path")" ||
       [[ "$resolved" != "$base/"* || "$resolved" == "$base/backups" || "$resolved" == "$base/backups/"* ]] ||
       [[ "$path" == "$resolved/"* ]] ||
       ! backup_source_enter_resolved "$resolved"; then
        if declare -F rish_load_messages >/dev/null; then
            printf -- "${MSG[common.source_failed]}\n" "$path" "$base" >&2
        fi
        return 1
    fi
}

backup_source_enter_resolved() {
    local resolved="$1" opened
    cd -P -- "$resolved" &&
        opened="$(/usr/bin/readlink -- /proc/self/cwd)" &&
        [[ "$opened" == "$resolved" ]]
}

backup_source_tar_transform() {
    local name="$1"
    name=${name//\\/\\\\}
    name=${name//&/'\&'}
    name=${name//|/'\|'}
    # Преобразуем имена записей и жёстких ссылок, сохраняя текст симлинков.
    printf 'flags=rh;s|^\\./|%s/|;s|^\\.$|%s/|' "$name" "$name"
}

# Удаляем только служебные команды mariadb-dump. В INSERT те же слова могут быть данными сайта.
backup_filter_sql_dump() {
    LC_ALL=C sed -E '
        1 { /^\/\*M?!999999\\- enable the sandbox mode \*\/[[:space:]]*$/d; }
        /^\/\*M?![0-9]+ SET @OLD_NOTE_VERBOSITY=@@NOTE_VERBOSITY, NOTE_VERBOSITY=0 \*\/;[[:space:]]*$/d
        /^\/\*M?![0-9]+ SET NOTE_VERBOSITY=@OLD_NOTE_VERBOSITY \*\/;[[:space:]]*$/d
    '
}

backup_dump_gzip() (
    set -o pipefail
    mariadb-dump --extended-insert --single-transaction --quick --routines --events \
        --triggers --quote-names --order-by-primary --hex-blob -- "$1" |
        backup_filter_sql_dump | gzip
)

collect_backup_lists() {
    local directory="$1" main_list="$2" list_file
    local -n lists_ref="$3"
    lists_ref=()
    if [[ -f "$main_list" && -r "$main_list" ]]; then
        lists_ref+=("$main_list")
    fi
    for list_file in "$directory"/backup_list*; do
        [[ -f "$list_file" && -r "$list_file" && ! -L "$list_file" ]] || continue
        [[ "$list_file" -ef "$main_list" ]] && continue
        lists_ref+=("$list_file")
    done
}
