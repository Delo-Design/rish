#!/bin/bash

BACKUP_EXPORT_RESERVE_BYTES=536870912

# Вызывать под общей блокировкой до создания нового рабочего каталога.
backup_cleanup_exports() {
    local downloads="$1"
    [[ "$downloads" == /*/downloads && -d "$downloads" && ! -L "$downloads" ]] || return 1
    find "${downloads%/*}" "$downloads" -mindepth 1 -maxdepth 1 -type d -uid 0 -name '.export.????????' \
        -exec rm -rf -- {} +
}

backup_free_bytes() {
    local available
    available="$(LC_ALL=C df -B1 --output=avail -- "$1")" || return 1
    available="${available##*$'\n'}"
    available="${available//[[:space:]]/}"
    [[ "$available" =~ ^[0-9]{1,18}$ ]] || return 1
    printf '%s\n' "$available"
}

# Лимит размера очередного файла в КиБ для ulimit -f. Пересчитываем его
# после каждого этапа экспорта или скачивания в каталог сайта.
backup_export_blocks() {
    local available reserve="$BACKUP_EXPORT_RESERVE_BYTES"
    if ! available="$(backup_free_bytes "$1")"; then
        printf -- "${MSG[common.parts.space_failed]}\n" "$1" >&2
        return 1
    fi
    if ((available < reserve + 1024)); then
        printf -- "${MSG[joomla_backup.reserve]}\n" "$((reserve / 1024 / 1024))" >&2
        return 1
    fi
    printf '%s\n' "$(((available - reserve) / 1024))"
}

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

# Для скачивания кладём дамп рядом с каталогом сайта в один архив.
# В хранилище файлы и SQL передаются отдельными потоками.
backup_source_tar_gzip() (
    local base="$1" path="$2" name="$3" scope="$4" dump_dir="$5" transform
    shift 5
    local -a tar_env=(/usr/bin/env -u TAR_OPTIONS) entries=(-- .)
    if [[ "$scope" == admin ]]; then
        tar_env=(/usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C)
    fi
    if [[ -n "$dump_dir" ]]; then
        entries=(. -C "$dump_dir" -- "$name.sql.gz")
    fi
    backup_source_enter_user "$base" "$path" || return 2
    transform="$(backup_source_tar_transform "$name")" || return 2
    "${tar_env[@]}" /usr/bin/tar -czf - --transform="$transform" "$@" "${entries[@]}"
)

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

# Расписание, CRON_TZ и путь к списку через табуляцию. Пустой путь означает основной список.
backup_cron_jobs() {
    local cron
    if ! cron="$(LC_ALL=C crontab -l -u root 2>&1)"; then
        [[ "$cron" == "no crontab for root" ]] && return 0
        return 1
    fi
    awk -v script="$1" '
        # Читаем аргументы без исполнения команд из crontab.
        function argument(    token, quote, c) {
            sub(/^[[:space:]]+/, "", rest)
            if (rest ~ /^(#|[0-9]*[<>]|[&|;])/) return ""
            while (length(rest)) {
                c = substr(rest, 1, 1)
                if (!quote && c ~ /[[:space:]<>&|;]/) break
                rest = substr(rest, 2)
                if (!quote && (c == "\"" || c == "\047")) quote = c
                else if (c == quote) quote = ""
                else if (c == "\\" && quote != "\047") {
                    token = token substr(rest, 1, 1)
                    rest = substr(rest, 2)
                } else token = token c
            }
            return quote ? "-" : token
        }
        /^[[:space:]]*($|#)/ { next }
        /^[[:space:]]*CRON_TZ[[:space:]]*=/ {
            rest = $0
            sub(/^[^=]*=/, "", rest)
            zone = argument()
            if (zone !~ /^[[:alnum:]_.+\/-]+$/) zone = ""
            next
        }
        /^[[:space:]]*[[:alpha:]_][[:alnum:]_]*[[:space:]]*=/ { next }
        {
            if ($1 ~ /^@(reboot|yearly|annually|monthly|weekly|daily|midnight|hourly)$/) fields = 1
            else if (NF >= 6) fields = 5
            else next
            rest = $0
            expression = ""
            for (i = 1; i <= fields; i++) {
                expression = expression (i > 1 ? " " : "") $i
                sub(/^[[:space:]]*[^[:space:]]+/, "", rest)
            }
            command = argument()
            if (command ~ /^(\/(usr\/)?bin\/)?(ba)?sh$/) {
                command = argument()
                if (command == "--") command = argument()
            }
            if (command != script) next
            mode = argument()
            if (mode == "--no-dereference") mode = argument()
            if (mode == "auto") print expression "\t" zone "\t" argument()
        }
    ' <<< "$cron"
}
