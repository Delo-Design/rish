#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_MENU_ARGS=("$@")
BACKUP_JOOMLA_MODE=0
BACKUP_NEW_SITE_MODE=0
BACKUP_SNAPSHOT_TIME_PATTERN='[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}(-[0-9]{2}-[0-9]{9})?'
if [[ "${1:-}" == --joomla-site ]]; then
    if ((EUID != 0)); then
        printf 'Серверный обработчик бэкапов из админки сайта запускается от root.\n' >&2
        exit 2
    fi
    if [[ "$#" -ne 4 || ! "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*[$]?$ ||
          ! "$3" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ||
          ! "$4" =~ ^[A-Za-z0-9_][A-Za-z0-9_\$.-]{0,63}$ ]]; then
        printf 'Использование: %s --joomla-site <пользователь> <сайт> <база-данных>\n' "${0##*/}" >&2
        exit 2
    fi
    BACKUP_JOOMLA_MODE=1
elif [[ "${1:-}" == --new-site ]]; then
    if [[ "$#" -ne 3 ]]; then
        printf 'Использование: %s --new-site <сайт> <родительский-каталог>\n' "${0##*/}" >&2
        exit 2
    fi
    BACKUP_NEW_SITE_MODE=1
else
    clear
fi
if [[ "${1:-}" == --no-dereference ]]; then
    shift
    if ! { [[ "${1:-}" == auto && "$#" -le 2 ]] ||
           [[ "${1:-}" == --mc && "$#" -eq 3 && -n "$2" && -n "$3" ]]; }; then
        printf 'После --no-dereference укажите auto [список] или --mc <имя-папки> <родительский-каталог>.\n' >&2
        exit 2
    fi
fi
BACKUP_MC_NAME=""
BACKUP_MC_DIRECTORY=""
BACKUP_REMOTE_MENU_MODE=""
declare -a backup_lists=()
case "${1:-}" in
    --restore-stream) BACKUP_REMOTE_MENU_MODE=stream ;;
    --download-backup) BACKUP_REMOTE_MENU_MODE=download ;;
esac
BACKUP_LIST_HEADER='# format: user;name;type(site|folder|db|cron);db;remote;archive(no|yes|crypto:<age_or_ssh_public_key>[,<age_or_ssh_public_key>]);exclude_list'
if [[ ( "${1:-}" == "--mc" && "$#" -eq 3 ) || "$BACKUP_NEW_SITE_MODE" == 1 ]]; then
    BACKUP_MC_NAME="$2"
    BACKUP_MC_DIRECTORY="$3"
fi

GREEN='\033[0;32m'
LRED='\033[1;31m'
YELLOW='\033[0;33m'
WHITE='\033[0m'

# shellcheck source=./windows.sh
# shellcheck disable=SC1091
source /root/rish/windows.sh

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Ошибка: команда '$cmd' не установлена" >&2
    exit 1
  fi
}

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

db_exists() {
    local found
    found="$(lookup_backup_database "$@")" || return 2
    [[ -n "$found" ]]
}

valid_backup_database_name() {
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_\$.-]{0,63}$ ]]
}

is_site() {
    local site_name="$1"
    compgen -G "/etc/httpd/conf.d/${site_name}*.conf" > /dev/null
}

object_type_for_target() {
    local target_name="$1"
    if is_site "$target_name"; then
        echo "site"
    else
        echo "folder"
    fi
}

is_remote_configured() {
    local remote="${1-$rclone_remote}"
    [[ -n "$remote" && "$remote" != *';'* && "$remote" != *[$'\r\n']* ]] &&
        rclone listremotes 2>/dev/null | grep -Fxq -- "${remote}:"
}

# Путь к конфигурационному файлу
config_file="/root/rish/rish_config.sh"

# Проверяем существование файла
if [[ "$BACKUP_JOOMLA_MODE" == 1 && ! -f "$config_file" ]]; then
    printf 'Не найден файл конфигурации RISH: %s\n' "$config_file" >&2
    exit 1
fi
if [[ ! -f "$config_file" && -z "$BACKUP_REMOTE_MENU_MODE" && "$BACKUP_NEW_SITE_MODE" == 0 ]]; then
    echo -e "${LRED}Не найден файл конфигурации:${WHITE} ${config_file}"
    echo
    IFS=$' \t\n'
    vertical_menu "current" 1 0 5 "default=0" "Создать файл конфигурации" "Выйти"
    choice=$?
    case "${choice}" in
      0)
        mkdir -p "$(dirname "$config_file")"
        touch "$config_file"
        echo
        echo -e "Файл конфигурации ${GREEN}создан${WHITE}. Продолжаем настройку."
      ;;
      *)
        exit 0
      ;;
    esac
fi

# Определяем переменные, их значения и комментарии
declare -A vars
vars=(
    ["backupall2"]="#\nbackupall2=/root/rish/backup_list_all"
    ["directory"]="#директория из которой создается бекап (где лежат сайты по каталогам - один каталог - один сайт)\ndirectory=/var/www/*/www"
    ["DIR_BACKUP"]="#временная папка для создания бекапа\nDIR_BACKUP=/root/backup"
    ["keeplast"]="#сколько последних архиваций хранить\nkeeplast=5"
    ["keepmonthly"]="#сколько предыдущих месяцев хранить по одной резервной копии\nkeepmonthly=6"
    ["splitarchive"]="#разбивать архив на части по сколько мегабайт\nsplitarchive=500m"
    ["backup_queue_mib"]="#максимальный объём очереди выгрузки, в МиБ\nbackup_queue_mib=5000"
    ["backup_min_free_mib"]="#сколько свободного места оставлять на диске с DIR_BACKUP, в МиБ\nbackup_min_free_mib=2048"
    ["recordsize"]="#размер записей tar\nrecordsize=1m"
    ["checkpoint"]="#через сколько записей вызывать checkpoint\ncheckpoint=10"
    ["server"]="#Директория бекапа сервера в месте архивирования (куда складывать копии).\n#Если на одном диске будут бекапы разных серверов - надо изменить название для каждого\nserver=\"backup_server\""
    ["rclone_remote"]="#имя rclone remote по умолчанию\nrclone_remote=ydisk"
)

# Функция для добавления переменной и комментария, если они отсутствуют
add_var_if_not_exists() {
    local var_name="$1"
    local var_value="$2"
    if ! grep -P "^\s*${var_name}\s*=" "$config_file" > /dev/null 2>&1; then
        echo -e "$var_value" >> "$config_file"
    fi
}

set_config_var() {
    local var_name="$1"
    local var_value="$2"
    local tmp_file

    tmp_file=$(mktemp) || return 1

    awk -v name="$var_name" -v value="$var_value" '
        BEGIN { updated=0 }
        $0 ~ "^[[:space:]]*"name"[[:space:]]*=" {
            print name"="value
            updated=1
            next
        }
        { print }
        END {
            if (!updated) {
                print name"="value
            }
        }
    ' "$config_file" > "$tmp_file" && mv "$tmp_file" "$config_file"
}

# Только штатные режимы настройки и архивации дополняют файл конфигурации.
if [[ -z "$BACKUP_REMOTE_MENU_MODE" && "$BACKUP_JOOMLA_MODE" == 0 && "$BACKUP_NEW_SITE_MODE" == 0 ]]; then
    for var in "${!vars[@]}"; do
        add_var_if_not_exists "$var" "${vars[$var]}"
    done
fi

# Конфигурационный файл создаётся на сервере и отсутствует в репозитории.
# shellcheck disable=SC1090
if [[ -f "$config_file" ]]; then
    source "$config_file"
fi
if [[ -n "$BACKUP_REMOTE_MENU_MODE" ]]; then
    server="${server:-backup_server}"
fi
if [[ "$BACKUP_NEW_SITE_MODE" == 1 ]]; then
    server="${server-backup_server}"
    rclone_remote="${rclone_remote-ydisk}"
fi
if [[ "$BACKUP_JOOMLA_MODE" == 1 ]]; then
    DIR_BACKUP="${DIR_BACKUP:-/root/backup}"
    splitarchive="${splitarchive:-500m}"
    backup_queue_mib="${backup_queue_mib:-5000}"
    backup_min_free_mib="${backup_min_free_mib:-2048}"
    recordsize="${recordsize:-1m}"
    server="${server:-backup_server}"
    rclone_remote="${rclone_remote:-ydisk}"
fi
# Переменные загружаются из rish_config.sh. Объявления нужны статическому анализатору
# и не изменяют уже загруженные значения.
declare backupall2 directory DIR_BACKUP keeplast keepmonthly splitarchive backup_queue_mib backup_min_free_mib
declare recordsize checkpoint server rclone_remote
if [[ -f /root/rish/scripts/backup_crypto.sh ]]; then
    # shellcheck source=./scripts/backup_crypto.sh
    # shellcheck disable=SC1091
    source /root/rish/scripts/backup_crypto.sh
else
    # shellcheck source=./scripts/backup_crypto.sh
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/scripts/backup_crypto.sh"
fi

# shellcheck source=scripts/backup_source.sh
source "${SCRIPT_DIR}/scripts/backup_source.sh" || exit 1
# shellcheck source=scripts/mariadb_grants.sh
source "${SCRIPT_DIR}/scripts/mariadb_grants.sh" || exit 1
if [[ "$BACKUP_NEW_SITE_MODE" == 0 ]]; then
    require_cmd rclone
fi

if [ -z "${backupall2:-}" ]; then
    backupall2="/root/rish/backup_list_all"
fi

if [[ "$1" == "auto" ]] && [ -n "${2:-}" ]; then
    backupall2="$2"
fi


selected_backup_record() {
    local current_directory="${BACKUP_MC_DIRECTORY%/}"
    local selected_user line row_user row_target row_type row_policy
    local matched_record=""

    [[ "$current_directory" =~ ^/var/www/([^/]+)/www$ ]] || return 1
    selected_user="${BASH_REMATCH[1]}"
    case "$BACKUP_MC_NAME" in
        ""|.|..|*/*) return 1 ;;
    esac
    [[ -d "$current_directory/$BACKUP_MC_NAME" ]] || return 1
    [[ -f "$backupall2" && -r "$backupall2" ]] || return 1

    while IFS= read -r line || [[ -n "$line" ]]; do
        IFS=';' read -r row_user row_target _ <<< "$line"
        [[ "$row_user" == "$selected_user" && "$row_target" == "$BACKUP_MC_NAME" ]] || continue
        # Не выбираем произвольную запись при совпадении пользователя и имени.
        [[ -z "$matched_record" ]] || return 1
        matched_record="$line"
    done < "$backupall2"
    [[ -n "$matched_record" ]] || return 1

    IFS=';' read -r _ _ row_type _ _ row_policy _ <<< "$matched_record"
    case "$row_type" in
        ""|site|folder|db) ;;
        *) return 1 ;;
    esac
    backup_parse_archive_policy "$row_policy" || return 1
    [[ "$BACKUP_ARCHIVE_MODE" != "disabled" ]] || return 1
    printf '%s\n' "$matched_record"
}

backup_single_record() (
    local selected_record="$1" backup_scope="$2" temp_list

    if ! temp_list="$(mktemp)"; then
        echo "Не удалось подготовить список для одиночной архивации."
        return 1
    fi
    trap 'rm -f -- "$temp_list"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! printf '%s\n' "$selected_record" > "$temp_list"; then
        echo "Не удалось сохранить список для одиночной архивации."
        return 1
    fi

    # Исходный список сохраняется; общий механизм получает ровно одну запись.
    backupall "$backup_scope" "$temp_list"
)

backup_selected_object() {
    local selected_record

    if ! selected_record="$(selected_backup_record)"; then
        echo -e "Архивация ${YELLOW}${BACKUP_MC_NAME}${WHITE} недоступна: проверьте каталог и запись в списке бэкапов."
        return 1
    fi
    backup_single_record "$selected_record" selected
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
        printf 'Для бэкапа из админки сайта нужен список объектов, доступный на запись только root.\n' >&2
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

backup_joomla_site() {
    local site_user="$1" site_name="$2" site_db="$3" site_uid selected_record row_policy

    if ! site_uid="$(id -u -- "$site_user")" || [[ "$site_uid" == 0 ]]; then
        printf 'Для бэкапа нужен существующий непривилегированный пользователь сайта.\n' >&2
        return 1
    fi
    selected_record="$(backup_joomla_site_records "$site_user" "$site_name" "$site_db")" || return 1
    if [[ -z "$selected_record" ]]; then
        printf 'В списке бэкапов нужна одна запись сайта %s с базой %s.\n' "$site_name" "$site_db" >&2
        return 1
    fi
    IFS=';' read -r _ _ _ _ _ row_policy _ <<< "$selected_record"
    if ! backup_parse_archive_policy "$row_policy" || [[ "$BACKUP_ARCHIVE_MODE" == disabled ]]; then
        printf 'Резервное копирование сайта %s не включено в списке RISH.\n' "$site_name" >&2
        return 1
    fi

    backup_single_record "$selected_record" joomla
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
                unit="$(systemd-escape --path -- "$job_dir")" || continue
                unit="rish-joomla-backup@$unit"
                if ! systemctl is-active --quiet "$unit.path" 2>/dev/null &&
                   ! systemctl is-enabled --quiet "$unit.path" 2>/dev/null &&
                   [[ ! "$(systemctl show --property=ActiveState --value "$unit.service" 2>/dev/null)" =~ ^(active|activating|reloading)$ ]]; then
                    continue
                fi
            fi
            printf '%s;%s\n' "$site_user" "$site_name"
        done
    done
}

backup_joomla_setup_menu() (
    local rows="" row site_user site_name site_db policy verified_record site_key site_marker action
    local _user _site _type _db _remote _rest
    local page_size=250 page_start page_end default_index=0
    local previous_index next_index choice status=0 list_status=0
    local terminal_size terminal_lines terminal_columns list_height
    local menu_y menu_x menu_height menu_width menu_right_x selected_row action_y action_x
    local action_label action_width
    local -a records=() labels=() page_labels=()
    local -A site_actions=()

    if [[ -f "$backupall2" || -L "$backupall2" ]]; then
        rows="$(backup_joomla_site_records)" || { list_status=$?; rows=""; }
    fi

    while IFS= read -r row; do
        IFS=';' read -r site_user site_name _type site_db _remote policy _rest <<< "$row"
        backup_joomla_site_name_valid "$site_user" "$site_name" || continue
        [[ "$site_db" =~ ^[A-Za-z0-9_][A-Za-z0-9_\$.-]{0,63}$ ]] || continue
        if ! backup_parse_archive_policy "$policy" || [[ "$BACKUP_ARCHIVE_MODE" == disabled ]]; then
            continue
        fi
        site_actions["$site_user/$site_name"]=enable
        records+=("$site_user;$site_name;$site_db")
    done <<< "$rows"

    while IFS=';' read -r site_user site_name; do
        site_key="$site_user/$site_name"
        if [[ -z "${site_actions[$site_key]:-}" ]]; then
            records+=("$site_user;$site_name;")
        fi
        site_actions["$site_key"]=disable
    done < <(backup_joomla_connected_sites)

    for row in "${records[@]}"; do
        IFS=';' read -r site_user site_name site_db <<< "$row"
        if [[ "${BACKUP_MC_DIRECTORY%/}" == "/var/www/$site_user/www" && "$BACKUP_MC_NAME" == "$site_name" ]]; then
            default_index=${#labels[@]}
        fi
        site_key="$site_user/$site_name"
        site_marker='[-]'
        if [[ "${site_actions[$site_key]}" == disable ]]; then
            site_marker='[+]'
        fi
        labels+=("$site_marker $site_name ($site_user)")
    done

    if ((${#records[@]} == 0)); then
        if [[ ! -f "$backupall2" && ! -L "$backupall2" ]]; then
            printf 'Сначала создайте список бэкапов в меню RISH.\n'
        elif ((list_status == 0)); then
            printf 'В списке бэкапов нет сайтов с включённой архивацией и указанной БД.\n'
        fi
        vertical_menu "current" 2 0 5 "Назад"
        return "$list_status"
    fi

    printf 'Выберите сайт для настройки бэкапов из админки.\n[+] включены, [-] отключены\n'
    page_start=$((default_index / page_size * page_size))
    while true; do
        page_end=$((page_start + page_size))
        ((page_end <= ${#labels[@]})) || page_end=${#labels[@]}
        page_labels=("${labels[@]:page_start:page_end-page_start}")
        previous_index=-1
        next_index=-1
        if ((page_start > 0)); then
            previous_index=${#page_labels[@]}
            page_labels+=("Предыдущая страница")
        fi
        if ((page_end < ${#labels[@]})); then
            next_index=${#page_labels[@]}
            page_labels+=("Следующая страница")
        fi
        page_labels+=("Назад")

        terminal_size="$(stty size)"
        read -r terminal_lines terminal_columns <<< "$terminal_size"
        list_height=$((terminal_lines - 6))
        ((list_height < 1)) && list_height=1
        ((list_height > 15)) && list_height=15
        vertical_menu "current_noclear" 2 "$list_height" 5 nomouse "default=$((default_index - page_start))" "${page_labels[@]}"
        choice=$?
        menu_y=$VERTICAL_MENU_LAST_Y
        if ((choice >= page_end - page_start)); then
            clear_last_vertical_menu
            cursor_to "$menu_y" 1
            if ((choice == previous_index)); then
                page_start=$((page_start - page_size))
            elif ((choice == next_index)); then
                page_start=$page_end
            else
                return 0
            fi
            default_index=$page_start
            continue
        fi

        default_index=$((page_start + choice))
        IFS=';' read -r site_user site_name site_db <<< "${records[default_index]}"
        site_key="$site_user/$site_name"
        action=${site_actions[$site_key]}
        if [[ "$action" == disable ]]; then
            action_label="Отключить"
        else
            action_label="Включить"
        fi
        action_width=${#action_label}
        menu_x=$VERTICAL_MENU_LAST_X
        menu_height=$VERTICAL_MENU_LAST_HEIGHT
        menu_width=$VERTICAL_MENU_LAST_OUTER_WIDTH
        menu_right_x=$VERTICAL_MENU_LAST_RIGHT_X
        selected_row=$((menu_y + VERTICAL_MENU_LAST_VISIBLE_SELECTED + 1))
        action_x="$(vertical_menu_next_x 2)"

        # vertical_menu добавляет семь столбцов к ширине текста.
        if ((action_x + action_width + 6 <= terminal_columns)); then
            action_y=$((selected_row - 1))
            ((action_y > terminal_lines - 3)) && action_y=$((terminal_lines - 3))
            ((action_y < 1)) && action_y=1
            draw_backup_action_connector "$menu_right_x" "$action_x" "$selected_row"
        else
            action_x=$menu_x
            action_y=$((menu_y + menu_height))
        fi
        vertical_menu "$action_y" "$action_x" 0 "$action_width" nomouse "default=1" "$action_label" "Назад"
        choice=$?

        # Подменю снизу может прокрутить терминал вместе со списком.
        menu_y=$((menu_y + VERTICAL_MENU_LAST_Y - action_y))
        clear_last_vertical_menu
        if ((action_x > menu_x)); then
            clear_menu_rect "$selected_row" "$menu_right_x" 1 "$((action_x - menu_right_x))"
        fi
        clear_menu_rect "$menu_y" "$menu_x" "$menu_height" "$menu_width"
        cursor_to "$menu_y" 1
        ((choice == 0)) || continue

        if [[ "$action" == disable ]]; then
            if /bin/bash "$SCRIPT_DIR/scripts/joomla_backup.sh" disable "$site_user" "$site_name"; then
                printf 'Бэкапы из админки сайта %b%s%b отключены.\n' "$GREEN" "$site_name" "$WHITE"
            else
                status=$?
                vertical_menu "current" 2 0 5 "Нажмите Enter"
            fi
            return "$status"
        fi

        printf 'Включение бэкапов из админки сайта %b%s%b. База данных %b%s%b.\n' \
            "$GREEN" "$site_name" "$WHITE" "$GREEN" "$site_db" "$WHITE"

        if ! verified_record="$(backup_joomla_site_records "$site_user" "$site_name" "$site_db")" ||
           [[ -z "$verified_record" ]]; then
            printf 'Запись сайта в списке бэкапов изменилась. Выберите сайт заново.\n' >&2
            status=1
        else
            IFS=';' read -r _user _site _type _db _remote policy _rest <<< "$verified_record"
            if ! backup_parse_archive_policy "$policy" || [[ "$BACKUP_ARCHIVE_MODE" == disabled ]]; then
                printf 'Резервное копирование сайта %s отключено или настроено неверно.\n' "$site_name" >&2
                status=1
            elif ! db_exists "$site_db" exact; then
                printf 'База данных %s недоступна в MariaDB.\n' "$site_db" >&2
                status=1
            else
                /bin/bash "$SCRIPT_DIR/scripts/joomla_backup.sh" enable "$site_user" "$site_name" "$site_db" ||
                    status=$?
            fi
        fi
        if ((status != 0)); then
            vertical_menu "current" 2 0 5 "Нажмите Enter"
        fi
        return "$status"
    done
)

addable_current_backup_site() {
    local current_directory="${BACKUP_MC_DIRECTORY%/}"
    local list_file="${1:-$backupall2}"
    local site_user site_name site_path row_user row_target _row_rest

    [[ "$current_directory" =~ ^/var/www/([^/]+)/www(/([^/]+)(/.*)?)?$ ]] || return 1
    site_user="${BASH_REMATCH[1]}"
    site_name="${BASH_REMATCH[3]:-$BACKUP_MC_NAME}"
    [[ "$site_user" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*[$]?$ ]] || return 1
    [[ "$site_name" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || return 1

    site_path="/var/www/${site_user}/www/${site_name}"
    [[ -d "$site_path" && -f "/etc/httpd/conf.d/${site_name}.conf" ]] || return 1
    awk -v site_path="$site_path" '
        tolower($1) == "documentroot" {
            root = $2
            gsub(/^"|"$/, "", root)
            if (root == site_path || index(root, site_path "/") == 1) {
                found = 1
                exit
            }
        }
        END { exit !found }
    ' "/etc/httpd/conf.d/${site_name}.conf" || return 1

    if [[ -e "$list_file" || -L "$list_file" ]]; then
        [[ -f "$list_file" && -r "$list_file" && ! -L "$list_file" ]] || return 1
        while IFS=';' read -r row_user row_target _row_rest || [[ -n "$row_user" ]]; do
            if [[ "$row_user" == "$site_user" && "$row_target" == "$site_name" ]]; then
                return 1
            fi
        done < "$list_file"
    fi
    printf '%s;%s\n' "$site_user" "$site_name"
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
            printf 'Не удалось прочитать однозначную привязку базы для %b%s%b из %b%s%b.\n' \
                "$YELLOW" "$site_name" "$WHITE" "$YELLOW" "$mapping_file" "$WHITE" >&2
            return 1
        fi
    fi
    db_name="${mapped_db:-$site_name}"
    if ! db="$(lookup_backup_database "$db_name" exact)"; then
        printf 'Не удалось проверить базу %b%s%b в MariaDB.\n' "$YELLOW" "$db_name" "$WHITE" >&2
        return 1
    fi
    if [[ -n "$mapped_db" && -z "$db" ]]; then
        printf 'Привязанная к сайту база %b%s%b не найдена в MariaDB.\n' "$YELLOW" "$mapped_db" "$WHITE" >&2
        return 1
    fi
    printf '%s\n' "$db"
}

new_site_backup_list_ready() {
    local list_file="$1"
    [[ -f "$config_file" && -f "$list_file" && -r "$list_file" && ! -L "$list_file" ]]
}

add_current_backup_site() (
    local list_file="${1:-$backupall2}" remote="${2-$rclone_remote}" expected_db="${3-}"
    local future_db="${4-}"
    local site_record site_user site_name db tmp_list list_lock_fd list_remotes target_label
    local list_lock_file="/run/lock/rish-backup-list.lock"
    umask 077
    if [[ -L "$list_lock_file" || ( -e "$list_lock_file" && ! -f "$list_lock_file" ) ]] ||
       ! exec {list_lock_fd}>>"$list_lock_file" || ! flock -n "$list_lock_fd"; then
        echo -e "${LRED}Не удалось заблокировать список бэкапов для добавления сайта.${WHITE}"
        return 1
    fi
    if (( $# > 0 )); then
        if ! new_site_backup_list_ready "$list_file" || ! is_remote_configured "$remote" ||
           ! list_remotes="$(backup_list_remote_summary "$list_file" names)"; then
            printf 'Проверьте список объектов и подключение в разделе «Бэкапы» меню MC.\n'
            return 1
        fi
        if [[ -n "$list_remotes" ]] && ! grep -Fxq -- "$remote" <<< "$list_remotes"; then
            printf 'Подключения в списке изменились. Проверьте их в разделе «Бэкапы» меню MC.\n'
            return 1
        fi
    fi
    if ! site_record="$(addable_current_backup_site "$list_file")"; then
        echo -e "${LRED}Не удалось добавить сайт:${WHITE} проверьте папку сайта и существующие записи списка."
        return 1
    fi
    IFS=';' read -r site_user site_name <<< "$site_record"
    db="$(current_backup_site_database "$site_user" "$site_name")" || return 1
    if [[ $# -gt 0 && "$db" != "$expected_db" && ( -z "$future_db" || "$db" != "$future_db" ) ]]; then
        printf 'Привязка базы изменилась. Проверьте настройки в разделе «Бэкапы» меню MC.\n'
        return 1
    fi
    db="${future_db:-$db}"
    if ! tmp_list="$(mktemp -- "$(dirname -- "$list_file")/.${list_file##*/}.site.XXXXXX")"; then
        echo -e "${LRED}Не удалось создать временный файл списка бэкапов.${WHITE}"
        return 1
    fi
    trap 'rm -f -- "$tmp_list"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ $# -gt 0 || -f "$list_file" ]]; then
        cp -p -- "$list_file" "$tmp_list" || return 1
        if [[ -s "$tmp_list" && -n "$(tail -c 1 -- "$tmp_list")" ]]; then
            printf '\n' >> "$tmp_list" || return 1
        fi
    else
        printf '%s\n' "$BACKUP_LIST_HEADER" > "$tmp_list" || return 1
    fi
    if ! printf '%s;%s;site;%s;%s;yes;\n' "$site_user" "$site_name" "$db" "$remote" >> "$tmp_list" ||
       ! mv -fT -- "$tmp_list" "$list_file"; then
        echo -e "${LRED}Не удалось сохранить список бэкапов.${WHITE}"
        return 1
    fi
    target_label="список бэкапов ($site_user)"
    if (( $# > 0 )); then
        target_label="список ${list_file##*/} ($remote)"
    fi
    if [[ -n "$future_db" ]]; then
        printf 'Сайт %b%s%b добавлен в %s с будущей базой %b%s%b.\n' \
            "$GREEN" "$site_name" "$WHITE" "$target_label" "$GREEN" "$future_db" "$WHITE"
    elif [[ -n "$db" ]]; then
        printf 'Сайт %b%s%b добавлен в %s, база %b%s%b.\n' \
            "$GREEN" "$site_name" "$WHITE" "$target_label" "$GREEN" "$db" "$WHITE"
    else
        printf 'Сайт %b%s%b добавлен в %s, только файлы.\n' "$GREEN" "$site_name" "$WHITE" "$target_label"
    fi
)

print_backup_objects_border() {
    local edge="$1" divider="$2" end="$3" width
    shift 3
    for width in "$@"; do
        printf '%s' "$edge"
        repl '─' "$((width + 2))"
        edge="$divider"
    done
    printf '%s\n' "$end"
}

print_backup_objects_cell() {
    local cell="$1" width="$2" color="${3:-}" status="${4:-}"
    local suffix="" cell_width
    if [[ -n "$status" ]]; then
        suffix=" ($status)"
        if ((${#cell} + ${#suffix} > width)); then
            case "$status" in
                "не найдена") suffix=" (нет)" ;;
                "проверка недоступна") suffix=" (сбой)" ;;
            esac
        fi
        if ((${#suffix} >= width)); then
            cell="$status"
            suffix=""
        fi
    fi
    cell_width=$((width - ${#suffix}))
    if ((${#cell} > cell_width)); then
        cell="${cell:0:cell_width-1}…"
    fi
    printf ' %b%s%s%b%*s │' "$color" "$cell" "$suffix" "$WHITE" "$((cell_width - ${#cell}))" ""
}

show_enabled_backup_objects() (
    local object_user object_name object_type object_db _remote archive_flag excludes encryption object_color
    local database_label database_color database_status database_state=unchecked database_names database
    local terminal_columns column_count row_size row_offset cell_index column table_width=1 excess pass minimum reduction
    local -a titles=("Объект" "Пользователь" "Тип" "База данных" "Шифр" "Исключения")
    local -a widths=() row=() values=() colors=() database_statuses=() shrink_order=(5 3 0 1 4 2)
    local -A databases=()
    [[ -f "$backupall2" && -r "$backupall2" ]] || return 0

    terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns=80
    [[ "$terminal_columns" =~ ^[1-9][0-9]*$ ]] || terminal_columns=80
    row_size=${#titles[@]}
    column_count=$((row_size - 1))
    for column in "${!titles[@]}"; do
        widths[column]=${#titles[column]}
    done

    while IFS=';' read -r object_user object_name object_type object_db _remote archive_flag excludes || [[ -n "$object_user" ]]; do
        [[ -n "$object_user" && -n "$object_name" && "$object_user" != \#* ]] || continue
        if [[ -z "$object_type" ]]; then
            object_type="$(object_type_for_target "$object_name")"
        fi
        backup_parse_archive_policy "$archive_flag" && [[ "$BACKUP_ARCHIVE_MODE" != disabled ]] || continue

        encryption="нет"
        if [[ "$BACKUP_ARCHIVE_MODE" == crypto ]]; then
            encryption="age"
        fi
        object_color="$GREEN"
        if [[ "$object_type" != cron && ! -d "/var/www/${object_user}/www/${object_name}" ]]; then
            object_name+=" (каталог не найден)"
            object_color="$YELLOW"
        fi

        database_label="—"
        database_color=""
        database_status=""
        if [[ "$object_type" != cron && -n "$object_db" ]]; then
            database_label="$object_db"
            if [[ "$database_state" == unchecked ]]; then
                if database_names="$(timeout -k 2s 5s mariadb --batch --raw --skip-column-names --binary-mode --skip-reconnect \
                    --execute='SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA;' </dev/null 2>/dev/null)"; then
                    database_state=available
                    while IFS= read -r database; do
                        [[ -n "$database" ]] && databases["$database"]=1
                    done <<< "$database_names"
                else
                    database_state=unavailable
                fi
            fi
            if [[ "$database_state" == unavailable ]]; then
                database_status="проверка недоступна"
                database_color="$YELLOW"
            elif [[ -n "${databases[$object_db]+x}" ]]; then
                database_color="$GREEN"
            else
                database_status="не найдена"
                database_color="$YELLOW"
            fi
        fi

        excludes="${excludes//$'\r'/}"
        excludes="${excludes//$'\t'/ }"
        if [[ -n "$excludes" ]]; then
            column_count=$row_size
        fi
        row=("$object_name" "$object_user" "$object_type" "$database_label" "$encryption" "$excludes")
        values+=("${row[@]}")
        colors+=("$object_color" "" "" "$database_color" "" "")
        database_statuses+=("$database_status")
        row[3]+="${database_status:+ ($database_status)}"
        for column in "${!row[@]}"; do
            if ((${#row[column]} > widths[column])); then
                widths[column]=${#row[column]}
            fi
        done
    done < "$backupall2"

    printf '\nОбъекты с включённой архивацией:\n'
    if ((${#values[@]} == 0)); then
        echo "  Нет объектов с включённой архивацией."
        return 0
    fi
    for ((column = 0; column < column_count; column++)); do
        table_width=$((table_width + widths[column] + 3))
    done
    excess=$((table_width - terminal_columns))
    # Сначала сокращаем исключения, при обычной ширине сохраняем заголовки целиком.
    for ((pass = 0; pass < 2 && excess > 0; pass++)); do
        for column in "${shrink_order[@]}"; do
            ((column < column_count)) || continue
            ((excess > 0)) || break
            minimum=1
            if ((pass == 0)); then
                minimum=${#titles[column]}
            fi
            reduction=$((widths[column] - minimum))
            ((reduction <= excess)) || reduction=$excess
            widths[column]=$((widths[column] - reduction))
            excess=$((excess - reduction))
        done
    done

    print_backup_objects_border '┌' '┬' '┐' "${widths[@]:0:column_count}"
    printf '│'
    for ((column = 0; column < column_count; column++)); do
        print_backup_objects_cell "${titles[column]}" "${widths[column]}"
    done
    printf '\n'
    print_backup_objects_border '├' '┼' '┤' "${widths[@]:0:column_count}"
    for ((row_offset = 0; row_offset < ${#values[@]}; row_offset += row_size)); do
        printf '│'
        for ((column = 0; column < column_count; column++)); do
            cell_index=$((row_offset + column))
            database_status=""
            if ((column == 3)); then
                database_status="${database_statuses[row_offset / row_size]}"
            fi
            print_backup_objects_cell "${values[cell_index]}" "${widths[column]}" "${colors[cell_index]}" "$database_status"
        done
        printf '\n'
    done
    print_backup_objects_border '└' '┴' '┘' "${widths[@]:0:column_count}"
)

add_cron_backup_objects() {
    local list_file="$1"
    local new_objects_remote="${2:-$rclone_remote}"
    local user target type rest user_path key cron_target suffix tmp_list
    local -a users=() new_rows=() new_users=()
    local -A candidates=(["root"]=1) cron_targets=() object_names=() duplicate_names=()

    BACKUP_CRON_ADDED=0
    [[ -f "$list_file" && ! -L "$list_file" ]] || return 1
    while IFS=';' read -r user target type rest || [[ -n "$user" ]]; do
        [[ -n "$user" && -n "$target" && "$user" != \#* ]] || continue
        candidates["$user"]=1
        key="${user}|${target}"
        [[ -n "${object_names[$key]+x}" ]] && duplicate_names["$key"]=1
        object_names["$key"]=1
        if [[ "$type" == "cron" ]]; then
            if [[ -n "${cron_targets[$user]+x}" ]]; then
                echo -e "В списке несколько объектов ${YELLOW}cron${WHITE} для пользователя ${YELLOW}${user}${WHITE}. Оставьте один объект."
                return 1
            fi
            cron_targets["$user"]="$target"
        fi
    done < "$list_file"
    for user in "${!cron_targets[@]}"; do
        key="${user}|${cron_targets[$user]}"
        if [[ -n "${duplicate_names[$key]+x}" ]]; then
            echo -e "Имя объекта CRON ${YELLOW}${cron_targets[$user]}${WHITE} (${user}) совпадает с другим объектом. Измените имя CRON в списке."
            return 1
        fi
    done

    # Пользователи RISH, а также другие учётные записи с личным crontab.
    for user_path in /home/*; do
        [[ -d "$user_path" ]] || continue
        candidates["${user_path##*/}"]=1
    done
    for user_path in /var/spool/cron/*; do
        [[ -f "$user_path" ]] || continue
        candidates["${user_path##*/}"]=1
    done
    mapfile -t users < <(printf '%s\n' "${!candidates[@]}" | LC_ALL=C sort)
    for user in "${users[@]}"; do
        [[ -n "${cron_targets[$user]+x}" ]] && continue
        id -u -- "$user" >/dev/null 2>&1 || continue
        cron_target="cron"
        suffix=0
        while [[ -n "${object_names["$user|$cron_target"]+x}" ]]; do
            suffix=$((suffix + 1))
            cron_target="cron-${suffix}"
        done
        new_rows+=("${user};${cron_target};cron;;${new_objects_remote};yes;")
        new_users+=("$user")
    done
    ((${#new_rows[@]} > 0)) || return 0

    tmp_list="$(mktemp -- "$(dirname -- "$list_file")/.${list_file##*/}.cron.XXXXXX")" || return 1
    if ! cp -p -- "$list_file" "$tmp_list"; then
        rm -f -- "$tmp_list"
        return 1
    fi
    if [[ -s "$list_file" && -n "$(tail -c 1 -- "$list_file")" ]]; then
        if ! printf '\n' >> "$tmp_list"; then
            rm -f -- "$tmp_list"
            return 1
        fi
    fi
    if ! printf '%s\n' "${new_rows[@]}" >> "$tmp_list" || ! mv -f -- "$tmp_list" "$list_file"; then
        rm -f -- "$tmp_list"
        return 1
    fi
    BACKUP_CRON_ADDED=${#new_rows[@]}
    for user in "${new_users[@]}"; do
        echo -e "Добавлен CRON: ${GREEN}${user}${WHITE}"
    done
    printf 'Новые объекты CRON: подключение %b%s%b, %bбез шифрования%b.\n' \
        "$GREEN" "$new_objects_remote" "$WHITE" "$YELLOW" "$WHITE"
}

# Подоболочка закрывает дескриптор блокировки при выходе, включая ранний return.
backupall() (
    local overall_status=0
    local backup_scope="${1:-all}"
    local backup_list_file="${2:-$backupall2}"
    local remote_override="${3:-}"
    local backup_lock_file="/run/lock/rish-backup.lock"
    local backup_lock_fd backup_lock_status=0 backup_lock_umask
    local DATE_DIR DATE_TS site_date_ts
    local age_suffix backup_dir backup_parent archive_name archive_status source_path
    local publish_site_origin
    local part_size part_unit size_mode queue_slots reserve_bytes stale_spool
    local USER TARGET TYPE DB REMOTE ARCHIVE_FLAG EXCLUDE_LIST
    local dir key OLD_DIR date_year date_month date_rest date_month_index remote_dirs_output
    local remote_files_output remote_file remote_date remote_list_error failed_removals_text first_remove_error
    local retention_file retention_object retention_group retained_dates
    local BACKUP_REMOVE_ERROR
    local current_year current_month current_month_index oldest_month_index
    local keep_last_count keep_monthly_count retention_limit=10000 failed_count failed_limit failed_more
    local -a EXCLUDE_OPTS EXCLUDE_DIRS REMOTE_DIRS DATE_DIRS FAILED_REMOVALS VALID_REMOTES
    local -A KEEP_DIRS MONTHLY_MONTHS DATE_DIR_HAS_FILES RETENTION_GROUPS GROUP_DATES

    backup_log() {
        if command -v logger >/dev/null 2>&1; then
            logger -t rish-backup -- "$1"
        fi
    }

    backup_error_detail() {
        printf '%s\n' "$1" >&2
        backup_log "$1"
    }

    if ! command -v flock >/dev/null 2>&1; then
        echo -e "Не удалось запустить архивацию: команда ${LRED}flock${WHITE} не найдена."
        return 1
    fi
    if [[ -L "$backup_lock_file" || ( -e "$backup_lock_file" && ! -f "$backup_lock_file" ) ]]; then
        echo -e "Небезопасный файл блокировки: ${LRED}${backup_lock_file}${WHITE}."
        return 1
    fi

    # Файл не удаляем: все запуски должны блокировать один и тот же inode.
    backup_lock_umask="$(umask)"
    umask 077
    if ! exec {backup_lock_fd}>> "$backup_lock_file"; then
        umask "$backup_lock_umask"
        echo -e "Не удалось открыть файл блокировки: ${LRED}${backup_lock_file}${WHITE}."
        return 1
    fi
    umask "$backup_lock_umask"

    flock -n -E 75 "$backup_lock_fd" || backup_lock_status=$?
    if [[ "$backup_lock_status" -eq 75 ]]; then
        echo -e "Архивация уже ${YELLOW}выполняется${WHITE}. Повторите позже."
        backup_log "Архивация пропущена: другой процесс уже выполняет резервное копирование."
        return 75
    fi
    if [[ "$backup_lock_status" -ne 0 ]]; then
        echo -e "Не удалось установить блокировку: ${LRED}${backup_lock_file}${WHITE}."
        return 1
    fi

    mapfile -t VALID_REMOTES < <(rclone listremotes 2>/dev/null | sed 's/:$//')

    remote_exists() {
        local remote_name="$1"
        local r
        for r in "${VALID_REMOTES[@]}"; do
            if [ "$r" = "$remote_name" ]; then
                return 0
            fi
        done
        return 1
    }

    if [[ -n "$remote_override" ]] && ! remote_exists "$remote_override"; then
        backup_error_detail "Выбранное подключение '${remote_override}' не найдено в rclone. Архивация отменена."
        return 1
    fi

    # Время относится к запуску архивации, а не к моменту открытия меню.
    if ! site_date_ts="$(/bin/date '+%Y-%m-%d_%H-%M-%S-%N')" ||
       [[ ! "$site_date_ts" =~ ^${BACKUP_SNAPSHOT_TIME_PATTERN}$ ]]; then
        echo "Не удалось определить дату и время для имени архива."
        return 1
    fi
    DATE_TS="${site_date_ts:0:16}"
    DATE_DIR="${DATE_TS%%_*}"
    DATE_DIR="${DATE_DIR//-/.}"

    if [[ -z "${DIR_BACKUP:-}" ]] || ! backup_dir="$(realpath -m -- "$DIR_BACKUP")" || [[ "$backup_dir" == "/" ]]; then
        echo -e "Небезопасное значение ${LRED}DIR_BACKUP${WHITE}: временная папка не задана или указывает на корневой каталог."
        return 1
    fi
    DIR_BACKUP="$backup_dir"

    if [[ "$backup_scope" == joomla ]]; then
        backup_parent="$DIR_BACKUP"
        while [[ ! -e "$backup_parent" ]]; do
            backup_parent="${backup_parent%/*}"
            backup_parent="${backup_parent:-/}"
        done
        if [[ ! -d "$backup_parent" ]] || ! backup_root_managed_path "$backup_parent"; then
            backup_error_detail "Для бэкапов из админки сайта нужен временный каталог под управлением root."
            return 1
        fi
    fi
    if ! mkdir -p -- "$DIR_BACKUP"; then
        echo "Не удалось создать временный каталог бэкапов: ${DIR_BACKUP}." >&2
        return 1
    fi

    if [[ ! "$backup_queue_mib" =~ ^[0-9]{1,9}$ || ! "$backup_min_free_mib" =~ ^[0-9]{1,9}$ ]]; then
        backup_error_detail "Настройки backup_queue_mib и backup_min_free_mib должны быть целыми числами в МиБ."
        return 1
    fi
    if [[ "$splitarchive" =~ ^([0-9]{1,15})b$ ]]; then
        part_size=$((10#${BASH_REMATCH[1]} * 512))
    elif [[ "$splitarchive" =~ ^([0-9]+)([kKmMgGtTpPeEzZyY]?)(iB|B)?$ ]]; then
        part_size="${BASH_REMATCH[1]}"
        part_unit="${BASH_REMATCH[2]^^}"
        size_mode=iec
        if [[ "${BASH_REMATCH[3]}" == B ]]; then
            size_mode=si
        fi
        part_size="$(LC_ALL=C numfmt --from="$size_mode" -- "${part_size}${part_unit}")" || part_size=""
    else
        part_size=""
    fi
    if [[ ! "$part_size" =~ ^[0-9]{1,18}$ ]] || ((part_size == 0)); then
        backup_error_detail "Некорректный размер части splitarchive: ${splitarchive}."
        return 1
    fi
    queue_slots=$((10#$backup_queue_mib * 1024 * 1024 / part_size))
    reserve_bytes=$((10#$backup_min_free_mib * 1024 * 1024))
    if ((queue_slots < 1)); then
        backup_error_detail "Лимит backup_queue_mib (${backup_queue_mib} МиБ) меньше размера одной части архива (${splitarchive})."
        return 1
    fi
    for stale_spool in "$DIR_BACKUP"/.rish-stream-*; do
        if [[ "${stale_spool##*/}" =~ ^\.rish-stream-[[:alnum:]]{10}$ &&
              -d "$stale_spool" && ! -L "$stale_spool" && -O "$stale_spool" ]]; then
            if ! rm -rf -- "$stale_spool"; then
                echo "Не удалось удалить временный каталог предыдущего запуска: ${stale_spool}." >&2
                return 1
            fi
        fi
    done

    declare -A CLEANUP_TARGETS CLEANUP_REMOTES

    backup_show_stage() {
        if [[ -t 2 ]]; then
            printf '\r\033[K%b' "$1" >&2
        else
            printf '%b\n' "$1"
        fi
    }

    backup_clear_stage() {
        if [[ -t 2 ]]; then
            printf '\r\033[K' >&2
        fi
    }

    backup_object_error() {
        local message="$1"
        overall_status=1
        backup_clear_stage
        echo -e "${LRED}Ошибка:${WHITE} ${message}"
        backup_log "$message"
    }

    backup_cleanup_warning() {
        local message="$1"
        echo -e "${YELLOW}Предупреждение:${WHITE} ${message}"
        backup_log "$message"
    }

    backup_cleanup_error_summary() {
        local error_text="$1"

        error_text="${error_text##*$'\n'}"
        error_text="${error_text//$'\r'/}"
        error_text="${error_text//$'\t'/ }"
        if [[ -z "$error_text" ]]; then
            error_text="неизвестная ошибка"
        fi
        printf '%.400s' "$error_text"
    }

    remove_remote_backup_dir() {
        local remote_name="$1"
        local remote_user="$2"
        local remote_dir="$3"
        local remote_path="${remote_name}:${server}/${remote_user}/${remote_dir}"
        local parent_path="${remote_name}:${server}/${remote_user}/"
        local remaining_dirs listed_dir purge_error delete_error rmdir_error verify_error
        local delete_failed=0

        BACKUP_REMOVE_ERROR=""

        if purge_error="$(rclone purge "$remote_path" 2>&1)"; then
            return 0
        fi
        if ! delete_error="$(rclone delete --rmdirs "$remote_path" 2>&1)"; then
            delete_failed=1
        fi
        if rmdir_error="$(rclone rmdir "$remote_path" 2>&1)"; then
            return 0
        fi

        if ! remaining_dirs="$(rclone lsf --dirs-only "$parent_path" 2>&1)"; then
            verify_error="$(backup_cleanup_error_summary "$remaining_dirs")"
            BACKUP_REMOVE_ERROR="не удалось проверить результат удаления: ${verify_error}"
            return 1
        fi
        while IFS= read -r listed_dir; do
            listed_dir="${listed_dir%/}"
            if [[ "$listed_dir" == "$remote_dir" ]]; then
                if ((delete_failed)); then
                    BACKUP_REMOVE_ERROR="delete: $(backup_cleanup_error_summary "$delete_error")"
                elif [[ -n "$rmdir_error" ]]; then
                    BACKUP_REMOVE_ERROR="rmdir: $(backup_cleanup_error_summary "$rmdir_error")"
                else
                    BACKUP_REMOVE_ERROR="purge: $(backup_cleanup_error_summary "$purge_error")"
                fi
                return 1
            fi
        done <<< "$remaining_dirs"
        return 0
    }

    backup_free_bytes() {
        local available
        available="$(LC_ALL=C df -B1 --output=avail -- "$1")" || return 1
        available="${available##*$'\n'}"
        available="${available//[[:space:]]/}"
        [[ "$available" =~ ^[0-9]{1,18}$ ]] || return 1
        printf '%s\n' "$available"
    }

    # GNU split ждёт завершения фильтра. Пока очередь занята, запись
    # следующей части и чтение источника приостанавливаются.
    # shellcheck disable=SC2329
    backup_stage_part() {
        local spool="$RISH_BACKUP_SPOOL"
        local available part_number
        local -a ready pending
        shopt -s nullglob dotglob
        [[ -n "$FILE" && "$FILE" != */* && "$FILE" == *-part-[0-9]* ]] || return 1
        IFS= read -r part_number < "$spool/part-number" || return 1
        [[ "$part_number" =~ ^[0-9]+$ ]] || return 1
        printf -v FILE '%s-part-%03d' "${FILE%-part-*}" "$part_number" || return 1
        # Если split начал следующую часть, предыдущая уже не последняя.
        pending=("$spool"/pending/*)
        if ((${#pending[@]} > 0)); then
            mv -- "${pending[0]}" "$spool/parts/" || return 1
        fi
        while [[ ! -e "$spool/failed" ]] && kill -0 "$RISH_BACKUP_UPLOADER" 2>/dev/null; do
            ready=("$spool"/parts/*)
            if ((${#ready[@]} < RISH_BACKUP_QUEUE_SLOTS)); then
                if ! available="$(backup_free_bytes "$spool")"; then
                    backup_error_detail "Не удалось проверить свободное место в ${spool%/*} для части ${FILE}."
                    return 1
                fi
                if ((available >= RISH_BACKUP_RESERVE + RISH_BACKUP_PART_SIZE)); then
                    cat > "$spool/writing" &&
                        [[ -s "$spool/writing" ]] &&
                        [[ ! -e "$spool/failed" ]] &&
                        kill -0 "$RISH_BACKUP_UPLOADER" 2>/dev/null &&
                        mv -- "$spool/writing" "$spool/pending/$FILE" &&
                        printf '%s\n' "$((part_number + 1))" > "$spool/part-number"
                    return $?
                fi
                if ((${#ready[@]} == 0)); then
                    backup_error_detail "Мало места в ${spool%/*} для части ${FILE}. Свободно $((available / 1048576)) МиБ, с резервом нужно $(((RISH_BACKUP_RESERVE + RISH_BACKUP_PART_SIZE + 1048575) / 1048576)) МиБ."
                    return 1
                fi
            fi
            sleep 0.2
        done
        return 1
    }

    stage_backup_parts() {
        # Каждый SQL/TAR-поток начинает собственную последовательность с 001.
        printf '1\n' > "$RISH_BACKUP_SPOOL/part-number" || return 1
        SHELL=/bin/bash split -b "$part_size" --numeric-suffixes --filter='backup_stage_part' -- - "$1"
    }

    report_storage_progress() {
        if [[ "$backup_scope" == joomla ]] && declare -F report_joomla_backup_progress >/dev/null; then
            report_joomla_backup_progress "$1" || true
        fi
    }

    upload_stream_parts() {
        local spool="$RISH_BACKUP_SPOOL"
        local remote_path="$1" owner_pid="$2" part finished transfer_pid=""
        local source_dir status cancelled=0 uploaded=0
        local clear_progress="" progress_fd=""
        local -a ready progress_opts=()
        if [[ -t 2 ]]; then
            clear_progress=$'\r\033[K'
            progress_opts=(--progress --stats-one-line --stats=1s)
            exec {progress_fd}>>"$spool/progress.lock" || exit 1
        fi
        shopt -s nullglob dotglob
        # При отмене прерываем текущий rclone и ждём его до очистки.
        trap '
            status=$?
            if [[ -n "$transfer_pid" ]]; then
                kill "$transfer_pid" 2>/dev/null || true
                wait "$transfer_pid" 2>/dev/null || true
            fi
            if ((status != 0)); then
                : > "$spool/failed"
            fi
        ' EXIT
        trap 'cancelled=1' TERM
        while ((cancelled == 0)) && kill -0 "$owner_pid" 2>/dev/null; do
            finished=0
            [[ -e "$spool/done" ]] && finished=1
            source_dir="$spool/parts"
            ready=("$source_dir"/*)
            if ((${#ready[@]} == 0)); then
                if ((finished == 0)); then
                    sleep 0.2
                    continue
                fi
                # Последнюю часть с .end отправляем после обычных частей.
                source_dir="$spool/pending"
                ready=("$source_dir"/*.end)
                ((${#ready[@]} == 1)) || exit 1
            fi

            ((cancelled == 0)) && kill -0 "$owner_pid" 2>/dev/null || exit 1
            mapfile -t ready < <(printf '%s\n' "${ready[@]}" | LC_ALL=C sort -V)
            part="${ready[0]##*/}"
            printf '%s\n' "$part" > "$spool/upload-list" || exit 1
            if [[ -n "$progress_fd" ]]; then
                flock "$progress_fd" || exit 1
            fi
            if [[ "$source_dir" == "$spool/pending" ]]; then
                : > "$spool/end-started" || exit 1
            else
                printf '%s\n' "$part" >> "$spool/attempted-parts" || exit 1
            fi
            printf '%sВыгрузка части %b%s%b.\n' "$clear_progress" "$GREEN" "$part" "$WHITE" >&2
            report_storage_progress "Отправляется часть $((uploaded + 1))."
            rclone copy --files-from-raw "$spool/upload-list" --no-traverse \
                "${progress_opts[@]}" \
                --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                "$source_dir/" "$remote_path/" </dev/null >&2 &
            transfer_pid=$!
            while kill -0 "$transfer_pid" 2>/dev/null; do
                ((cancelled == 0)) && kill -0 "$owner_pid" 2>/dev/null || exit 1
                sleep 0.2
            done
            if ! wait "$transfer_pid"; then
                transfer_pid=""
                if [[ "$backup_scope" == joomla ]]; then
                    : > "$spool/storage-error"
                fi
                exit 1
            fi
            transfer_pid=""
            uploaded=$((uploaded + 1))
            report_storage_progress "Отправлено частей: $uploaded."
            if [[ -n "$progress_fd" ]]; then
                flock -u "$progress_fd" || exit 1
            fi
            rm -- "$source_dir/$part" || exit 1
            [[ "$source_dir" == "$spool/pending" ]] && exit 0
        done
        exit 1
    }

    backup_stream_object() (
        local name="$1" available spool snapshot_remote owner_pid
        local uploader_pid="" uploader_status=0 upload_complete=0 cron_message cron_status=0
        local archive_extension=tar.gz archive_file_status=0
        local tar_name sql_name tar_next_part sql_next_part=1
        local existing_parts listing_status=0
        local -a pending
        shopt -s nullglob dotglob
        umask 077
        if ! available="$(backup_free_bytes "$DIR_BACKUP")"; then
            backup_clear_stage
            backup_error_detail "Не удалось проверить свободное место в ${DIR_BACKUP} для ${TARGET}."
            return 1
        fi
        if ((available < reserve_bytes + part_size)); then
            backup_clear_stage
            backup_error_detail "Мало места в ${DIR_BACKUP} для ${TARGET}. Свободно $((available / 1048576)) МиБ, для части с резервом нужно $(((reserve_bytes + part_size + 1048575) / 1048576)) МиБ."
            return 1
        fi
        snapshot_remote="${REMOTE}:${server}/${USER}/${DATE_DIR}"
        if [[ "$backup_scope" == joomla ]]; then
            existing_parts="$(rclone lsf --files-only --max-depth 1 --include "${name}.*" \
                --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                "$snapshot_remote/" </dev/null 2>/dev/null)" || listing_status=$?
            if ((listing_status != 0 && listing_status != 3)); then
                backup_error_detail "Не удалось проверить имя резервной копии ${name} в хранилище."
                return 23
            fi
            if [[ -n "$existing_parts" ]]; then
                backup_error_detail "Имя резервной копии ${name} уже занято в хранилище."
                return 23
            fi
        fi
        spool="$(mktemp -d -- "$DIR_BACKUP/.rish-stream-XXXXXXXXXX")" || return 1
        # shellcheck disable=SC2329
        cleanup_stream_object() {
            local delete_status=0 delete_error
            if [[ -n "$uploader_pid" ]]; then
                kill "$uploader_pid" 2>/dev/null || true
                wait "$uploader_pid" 2>/dev/null || true
            fi
            if ((archive_file_status == 1)) && [[ "$backup_scope" != joomla ]]; then
                # После остановки загрузчика предупреждение не смешается с прогрессом.
                backup_clear_stage
                backup_cleanup_warning "Файлы ${TARGET} изменились во время архивации. Копии этих файлов могут быть неточными."
            fi
            if ((upload_complete == 0)) && [[ -s "$spool/attempted-parts" ]]; then
                backup_clear_stage
                if [[ -e "$spool/end-started" ]]; then
                    # Хранилище могло принять .end даже при обрыве ответа.
                    backup_cleanup_warning "Части ${TARGET} сохранены: результат передачи последней части .end не подтверждён."
                else
                    delete_error="$(rclone delete --max-depth 1 --files-from-raw "$spool/attempted-parts" \
                        --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                        "$snapshot_remote/" </dev/null 2>&1)" || delete_status=$?
                    if ((delete_status != 0 && delete_status != 3)); then
                        backup_cleanup_warning "Не удалось убрать части неудачного бэкапа ${TARGET} на ${REMOTE}: $(backup_cleanup_error_summary "$delete_error")."
                    fi
                fi
            fi
            rm -rf -- "$spool"
        }
        trap cleanup_stream_object EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        mkdir -- "$spool/parts" "$spool/pending" || return 1
        export RISH_BACKUP_SPOOL="$spool" RISH_BACKUP_PART_SIZE="$part_size"
        export RISH_BACKUP_QUEUE_SLOTS="$queue_slots" RISH_BACKUP_RESERVE="$reserve_bytes"
        export -f backup_log backup_error_detail backup_free_bytes backup_stage_part
        owner_pid="$BASHPID"
        upload_stream_parts "$snapshot_remote" "$owner_pid" </dev/null &
        uploader_pid=$!
        export RISH_BACKUP_UPLOADER="$uploader_pid"

        if [[ "$TYPE" == cron ]]; then
            cron_message="$(create_cron_parts "${name}.tar.gz${age_suffix}-part-")" || cron_status=$?
            if ((cron_status == 2)); then
                return 2
            elif ((cron_status != 0)); then
                backup_clear_stage
                backup_error_detail "Архивация CRON ${USER} пропущена: ${cron_message}."
                return 1
            fi
        else
            if [[ "$TYPE" == db ]] || { [[ -n "$DB" ]] && rish_database_exists "$DB"; }; then
                backup_show_stage "Создаём дамп базы ${GREEN}${DB}${WHITE}..."
                report_storage_progress 'Создаётся дамп базы данных.'
                if ! create_database_parts "$DB" "${name}.sql.gz${age_suffix}-part-"; then
                    if [[ "$backup_scope" == joomla ]]; then
                        [[ ! -e "$spool/storage-error" ]] || return 23
                        return 20
                    fi
                    return 1
                fi
                if ((publish_site_origin)); then
                    IFS= read -r sql_next_part < "$spool/part-number" || return 1
                fi
            elif [[ "$backup_scope" == joomla ]]; then
                backup_error_detail "База данных сайта ${TARGET} недоступна. Полная копия не создана."
                return 24
            elif [[ -n "$DB" ]]; then
                backup_clear_stage
                echo -e "${YELLOW}База ${DB} не найдена: архивируем только файлы сайта.${WHITE}"
            fi
            if [[ "$TYPE" == db ]]; then
                archive_extension=sql.gz
            else
                report_storage_progress 'Создаётся архив файлов сайта.'
                create_file_parts "${name}.tar.gz${age_suffix}-part-" "$spool/progress.lock" || archive_file_status=$?
                if [[ "$backup_scope" == joomla && "$archive_file_status" -ne 0 ]]; then
                    backup_error_detail "Не удалось получить полный архив файлов ${TARGET} (код tar: ${archive_file_status})."
                    [[ ! -e "$spool/storage-error" ]] || return 23
                    ((archive_file_status != 1)) || return 22
                    return 21
                fi
                ((archive_file_status < 2)) || return 1
            fi
        fi

        pending=("$spool"/pending/*)
        if ((${#pending[@]} != 1)) ||
           [[ "${pending[0]##*/}" != "${name}.${archive_extension}${age_suffix}-part-"* ]]; then
            backup_clear_stage
            echo "Не удалось определить последнюю часть архива." >&2
            return 1
        fi
        mv -- "${pending[0]}" "${pending[0]}.end" || return 1
        : > "$spool/done" || return 1
        wait "$uploader_pid" || uploader_status=$?
        uploader_pid=""
        if ((uploader_status == 0)); then
            upload_complete=1
            if ((publish_site_origin && sql_next_part > 1 && archive_file_status == 0)); then
                tar_name="${name}.tar.gz${age_suffix}"
                sql_name="${name}.sql.gz${age_suffix}"
                if ! IFS= read -r tar_next_part < "$spool/part-number" ||
                   ! printf 'rish-site-root-only-v2\n%s;%s;%s\n%s;%s\n%d;%d\n' \
                        "$USER" "$TARGET" "$DB" "$tar_name" "$sql_name" \
                        "$((tar_next_part - 1))" "$((sql_next_part - 1))" > "$spool/origin" ||
                   ! rclone copyto --immutable --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                        "$spool/origin" "$snapshot_remote/$tar_name.rish-origin.txt" </dev/null >&2; then
                    backup_error_detail "Копия ${TARGET} загружена, но не удалось записать отметку для скачивания из админки."
                    [[ "$backup_scope" != joomla ]] || return 23
                fi
            fi
        elif [[ "$backup_scope" == joomla && -e "$spool/storage-error" ]]; then
            return 23
        fi
        return "$uploader_status"
    )

    create_database_parts() {
        local db_name="$1"
        local output_prefix="$2"

        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            (set -o pipefail; mariadb-dump \
                --extended-insert \
                --single-transaction \
                --quick \
                --routines \
                --events \
                --triggers \
                --quote-names \
                --order-by-primary \
                --hex-blob \
                "$db_name" \
                | sed '1{/999999.*sandbox/d}' \
                | sed '/NOTE_VERBOSITY/d' \
                | gzip \
                | age "${BACKUP_AGE_ARGS[@]}" \
                | stage_backup_parts "$output_prefix")
        else
            (set -o pipefail; mariadb-dump \
                --extended-insert \
                --single-transaction \
                --quick \
                --routines \
                --events \
                --triggers \
                --quote-names \
                --order-by-primary \
                --hex-blob \
                "$db_name" \
                | sed '1{/999999.*sandbox/d}' \
                | sed '/NOTE_VERBOSITY/d' \
                | gzip \
                | stage_backup_parts "$output_prefix")
        fi
    }

    create_file_parts() (
        local output_prefix="$1" progress_lock="$2"
        local transform
        local -a pipeline_status=() progress_opts=()
        local -a tar_command=(/usr/bin/env -u TAR_OPTIONS /usr/bin/tar -czf -)
        local tar_status
        local age_status=0
        local split_status

        if [[ "$backup_scope" != joomla && -t 2 ]]; then
            # Пропускаем кадр, пока строку терминала обновляет rclone.
            # shellcheck disable=SC2016
            progress_opts=(--checkpoint="$checkpoint"
                --checkpoint-action=exec='flock -n "$RISH_BACKUP_SPOOL/progress.lock" printf "\rОбработано: %sMB\033[K" "$TAR_CHECKPOINT" >&2 || :')
            flock -n "$progress_lock" printf '\r\033[K%s' "Идёт создание архива файлов..." >&2 || true
        else
            echo "Идет создание архива файлов..."
        fi

        if [[ "$backup_scope" == joomla ]]; then
            exec {backup_lock_fd}>&- </dev/null
            tar_command=(/usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C /usr/bin/tar -czf -)
        fi
        backup_source_enter_user "/var/www/$USER" "$source_path" || return 2
        transform="$(backup_source_tar_transform "$TARGET")" || return 2
        tar_command+=(--transform="$transform" --record-size="$recordsize" "${progress_opts[@]}" "${EXCLUDE_OPTS[@]}" -- .)

        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            "${tar_command[@]}" \
                | age "${BACKUP_AGE_ARGS[@]}" \
                | stage_backup_parts "$output_prefix"
            pipeline_status=("${PIPESTATUS[@]}")
            tar_status="${pipeline_status[0]}"
            age_status="${pipeline_status[1]}"
            split_status="${pipeline_status[2]}"
        else
            "${tar_command[@]}" \
                | stage_backup_parts "$output_prefix"
            pipeline_status=("${PIPESTATUS[@]}")
            tar_status="${pipeline_status[0]}"
            split_status="${pipeline_status[1]}"
        fi
        if ((${#progress_opts[@]} > 0)); then
            flock -n "$progress_lock" printf '\r\033[K' >&2 || true
        fi
        if (( (tar_status != 0 && tar_status != 1) || age_status != 0 || split_status != 0 )); then
            return 2
        fi
        # Как у tar: 0 означает успех, 1 означает изменившиеся файлы.
        return "$tar_status"
    )

    create_cron_parts() (
        local output_prefix="$1"
        local cron_file="crontab_${USER}.txt"
        local cron_dir cron_message cron_status

        # Открытый crontab не должен попасть в общий каталог загрузки rclone.
        umask 077
        set -o pipefail
        if ! cron_dir="$(mktemp -d)"; then
            echo "не удалось создать временный каталог для crontab"
            return 1
        fi
        trap 'rm -rf -- "$cron_dir"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM

        # Код 2 означает штатный пропуск отсутствующего или пустого crontab.
        if LC_ALL=C crontab -l -u "$USER" > "$cron_dir/$cron_file" 2> "$cron_dir/error"; then
            [[ -s "$cron_dir/$cron_file" ]] || return 2
        else
            cron_status=$?
            cron_message="$(cat "$cron_dir/error")"
            if [[ "$cron_status" -eq 1 && "$cron_message" == "no crontab for ${USER}" && ! -s "$cron_dir/$cron_file" ]]; then
                return 2
            else
                printf 'не удалось прочитать crontab: %s\n' "$(backup_cleanup_error_summary "$cron_message")"
                return 1
            fi
        fi

        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            if ! tar -czf - -C "$cron_dir" "$cron_file" \
                | age "${BACKUP_AGE_ARGS[@]}" \
                | stage_backup_parts "$output_prefix"; then
                echo "не удалось создать зашифрованный архив crontab"
                return 1
            fi
        else
            if ! tar -czf - -C "$cron_dir" "$cron_file" \
                | stage_backup_parts "$output_prefix"; then
                echo "не удалось создать архив crontab"
                return 1
            fi
        fi
    )

    while IFS=';' read -r USER TARGET TYPE DB REMOTE ARCHIVE_FLAG EXCLUDE_LIST || [[ -n "$USER" ]]; do
        if [ -z "$USER" ] || [ -z "$TARGET" ]; then
            continue
        fi
        case "$USER" in
            \#*)
                continue
                ;;
        esac
        if [[ "$USER" == */* || "$USER" == "." || "$USER" == ".." ||
              "$TARGET" == */* || "$TARGET" == "." || "$TARGET" == ".." ]]; then
            backup_object_error "Архивация пропущена: недопустимое имя пользователя или объекта."
            continue
        fi

        if ! backup_parse_archive_policy "$ARCHIVE_FLAG"; then
            backup_object_error "Архивация ${TARGET} пропущена: ${BACKUP_ARCHIVE_POLICY_ERROR}."
            continue
        fi
        if [[ "$BACKUP_ARCHIVE_MODE" == "disabled" ]]; then
            echo -e "Пропускаем ${YELLOW}${TARGET}${WHITE}: архивирование отключено."
            continue
        fi
        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            if ! backup_validate_age_recipients; then
                backup_object_error "Зашифрованная архивация ${TARGET} пропущена: ${BACKUP_ARCHIVE_POLICY_ERROR}."
                continue
            fi
            age_suffix=".age"
        else
            age_suffix=""
        fi

        if [ -z "$TYPE" ]; then
            TYPE="$(object_type_for_target "$TARGET")"
        fi

        if [[ -n "$remote_override" ]]; then
            REMOTE="$remote_override"
        else
            REMOTE="${REMOTE#"${REMOTE%%[![:space:]]*}"}"
            REMOTE="${REMOTE%"${REMOTE##*[![:space:]]}"}"
            REMOTE="${REMOTE:-$rclone_remote}"
            if [[ "$backup_scope" != auto ]] && ! remote_exists "$REMOTE"; then
                REMOTE="${REMOTE%%[[:space:]]*}"
                if ! remote_exists "$REMOTE"; then
                    echo -e "Подключение ${LRED}'${REMOTE}'${WHITE} не найдено, используем ${YELLOW}'${rclone_remote}'${WHITE}."
                    REMOTE="$rclone_remote"
                fi
            fi
            if ! remote_exists "$REMOTE"; then
                backup_object_error "Подключение '${REMOTE}' не найдено в rclone. Архивация ${TARGET} пропущена."
                [[ "$backup_scope" != joomla ]] || return 23
                continue
            fi
        fi

        source_path="/var/www/${USER}/www/${TARGET}"
        if [[ "$TYPE" == "cron" ]]; then
            if ! id -u -- "$USER" >/dev/null 2>&1; then
                backup_object_error "Архивация CRON пропущена: пользователь ${USER} не найден."
                continue
            fi
            if ! awk -F';' -v user="${USER//\\/\\\\}" -v target="${TARGET//\\/\\\\}" '
                ($1 "") == (user "") && (($2 "") == (target "") || $3 == "cron") { count++ }
                END { exit count != 1 }
            ' < "$backup_list_file"; then
                backup_object_error "Архивация CRON ${USER} пропущена: повторный объект CRON или совпадение имени '${TARGET}' с другим объектом."
                continue
            fi
        elif [[ ! -d "$source_path" ]]; then
            backup_object_error "Архивация ${TARGET} пропущена: каталог ${source_path} не найден."
            continue
        elif [[ "$TYPE" != db ]] && ! (backup_source_enter_user "/var/www/$USER" "$source_path"); then
            backup_object_error "Архивация ${TARGET} пропущена: не удалось открыть каталог сайта."
            continue
        fi

        publish_site_origin=0
        if [[ "$TYPE" == site && "$USER" =~ ^[a-z_][a-z0-9_-]*$ &&
              "$TARGET" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ &&
              "$DB" =~ ^[A-Za-z0-9_][A-Za-z0-9_\$.-]{0,63}$ ]]; then
            publish_site_origin=1
        fi
        if [[ "$TYPE" == "cron" ]]; then
            archive_name="cron_${USER}_${DATE_TS}"
        elif ((publish_site_origin)); then
            archive_name="${TARGET}_${site_date_ts}"
        else
            archive_name="${TARGET}_${DATE_TS}"
        fi
        EXCLUDE_OPTS=()
        if [ -n "$EXCLUDE_LIST" ]; then
            IFS=',' read -r -a EXCLUDE_DIRS <<< "$EXCLUDE_LIST"
            for dir in "${EXCLUDE_DIRS[@]}"; do
                dir="${dir#"${dir%%[![:space:]]*}"}"
                dir="${dir%"${dir##*[![:space:]]}"}"
                dir="${dir#/}"
                dir="${dir%/}"
                if [ -n "$dir" ]; then
                    EXCLUDE_OPTS+=(--exclude="./${dir}/*")
                    EXCLUDE_OPTS+=(--exclude="./${dir}/.*")
                fi
            done
        fi

        if [[ "$TYPE" == db && -z "$DB" ]]; then
            backup_object_error "Для ${TARGET} не указана база данных. Архивация пропущена."
            continue
        fi
        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            echo -e "Шифрование: ${GREEN}age${WHITE}, публичных ключей: ${YELLOW}${#BACKUP_AGE_RECIPIENTS[@]}${WHITE}."
        fi
        if [ "$TYPE" = "cron" ]; then
            backup_show_stage "Архивация CRON пользователя ${GREEN}${USER}${WHITE}."
        elif [ "$TYPE" = "site" ]; then
            backup_show_stage "Архивация сайта ${GREEN}${TARGET}${WHITE}."
        elif [ "$TYPE" = "db" ]; then
            backup_show_stage "Архивация базы сайта ${GREEN}${TARGET}${WHITE}."
        else
            backup_show_stage "Архивация папки ${GREEN}${TARGET}${WHITE}."
        fi
        archive_status=0
        backup_stream_object "$archive_name" || archive_status=$?
        backup_clear_stage
        if ((archive_status == 0)); then
            echo -e "Бэкап ${GREEN}${TARGET}${WHITE} выгружен в ${GREEN}${REMOTE}${WHITE}."
            CLEANUP_TARGETS["$REMOTE|$USER"]=1
            CLEANUP_REMOTES["$REMOTE"]=1
        elif [[ "$TYPE" == cron && "$archive_status" -eq 2 ]]; then
            echo -e "Пропускаем CRON пользователя ${YELLOW}${USER}${WHITE}: crontab отсутствует или пуст."
        elif ((archive_status == 130 || archive_status == 143)); then
            return "$archive_status"
        else
            backup_object_error "Не удалось создать или подтвердить выгрузку бэкапа ${TARGET} в подключение '${REMOTE}'."
            # В этом режиме список состоит из одной записи, а код нужен обработчику Joomla.
            [[ "$backup_scope" != joomla ]] || return "$archive_status"
        fi
    done < "$backup_list_file" || return 1

    # Каталоги с датами общие для разных объектов пользователя.
    # Одиночный запуск не выполняет ротацию и очистку всего хранилища.
    if [[ "$backup_scope" != all && "$backup_scope" != auto ]]; then
        return "$overall_status"
    fi

    keep_last_count=""
    keep_monthly_count=""
    if [[ ! "${keeplast:-}" =~ ^[0-9]+$ || ${#keeplast} -gt 5 ]]; then
        backup_object_error "Очистка старых архивов пропущена: keeplast должен быть целым числом от 1 до ${retention_limit}."
    else
        keep_last_count=$((10#$keeplast))
        if ((keep_last_count < 1 || keep_last_count > retention_limit)); then
            backup_object_error "Очистка старых архивов пропущена: keeplast должен быть целым числом от 1 до ${retention_limit}."
            keep_last_count=""
        fi
    fi
    if [[ ! "${keepmonthly:-}" =~ ^[0-9]+$ || ${#keepmonthly} -gt 5 ]]; then
        backup_object_error "Очистка старых архивов пропущена: keepmonthly должен быть целым числом от 0 до ${retention_limit}."
    else
        keep_monthly_count=$((10#$keepmonthly))
        if ((keep_monthly_count > retention_limit)); then
            backup_object_error "Очистка старых архивов пропущена: keepmonthly должен быть целым числом от 0 до ${retention_limit}."
            keep_monthly_count=""
        fi
    fi

    current_year="${DATE_DIR%%.*}"
    date_rest="${DATE_DIR#*.}"
    current_month="${date_rest%%.*}"
    current_month_index=$((10#$current_year * 12 + 10#$current_month))

    for key in "${!CLEANUP_TARGETS[@]}"; do
        REMOTE="${key%%|*}"
        USER="${key##*|}"
        if [ -z "$REMOTE" ] || [ -z "$USER" ]; then
            continue
        fi
        echo "Очистка старых архивов для $USER на ${REMOTE}:"
        if [[ -z "$keep_last_count" || -z "$keep_monthly_count" ]]; then
            continue
        fi
        REMOTE_DIRS=()
        DATE_DIRS=()
        KEEP_DIRS=()
        MONTHLY_MONTHS=()
        DATE_DIR_HAS_FILES=()
        RETENTION_GROUPS=()
        GROUP_DATES=()
        if ! remote_dirs_output="$(rclone lsf --dirs-only "${REMOTE}:${server}/${USER}/" 2>&1)"; then
            remote_list_error="$(backup_cleanup_error_summary "$remote_dirs_output")"
            backup_cleanup_warning "Не удалось получить список архивов для ${USER} на ${REMOTE}: ${remote_list_error}. Ротация пропущена."
            continue
        fi
        if ! remote_files_output="$(rclone lsf -R --max-depth 3 --files-only "${REMOTE}:${server}/${USER}/" 2>&1)"; then
            remote_list_error="$(backup_cleanup_error_summary "$remote_files_output")"
            backup_cleanup_warning "Не удалось проверить содержимое архивов для ${USER} на ${REMOTE}: ${remote_list_error}. Ротация пропущена."
            continue
        fi
        if [[ -n "$remote_dirs_output" ]]; then
            mapfile -t REMOTE_DIRS < <(printf '%s\n' "$remote_dirs_output" | sed 's:/$::' | LC_ALL=C sort -r)
        fi
        if [[ -n "$remote_files_output" ]]; then
            while IFS= read -r remote_file; do
                [[ "$remote_file" == */* ]] || continue
                remote_date="${remote_file%%/*}"
                if [[ "$remote_date" =~ ^[0-9]{4}\.(0[1-9]|1[0-2])\.(0[1-9]|[12][0-9]|3[01])$ ]]; then
                    DATE_DIR_HAS_FILES["$remote_date"]=1
                    retention_file="${remote_file#*/}"
                    # Отметка хранится и удаляется вместе с частями того же дня.
                    if [[ "$retention_file" =~ ^[^/]+_${BACKUP_SNAPSHOT_TIME_PATTERN}\.tar\.gz(\.age)?\.rish-origin\.txt$ ]]; then
                        continue
                    fi
                    if [[ "$retention_file" != */* && "$retention_file" =~ ^(.+)\.(tar|sql)\.gz(\.age)?-part-[0-9]+(\.end)?$ ]]; then
                        retention_object="${BASH_REMATCH[1]}"
                        if [[ "$retention_object" =~ ^(.+)_${BACKUP_SNAPSHOT_TIME_PATTERN}$ ]]; then
                            retention_object="${BASH_REMATCH[1]}"
                        fi
                        RETENTION_GROUPS["all|$retention_object"]=1
                        GROUP_DATES["all|$retention_object|$remote_date"]=1
                        if [[ "$retention_file" == *.end ]]; then
                            RETENTION_GROUPS["complete|$retention_object"]=1
                            GROUP_DATES["complete|$retention_object|$remote_date"]=1
                        fi
                    else
                        # Не удаляем каталог с файлами неизвестного назначения.
                        KEEP_DIRS["$remote_date"]=1
                    fi
                fi
            done <<< "$remote_files_output"
        fi
        for OLD_DIR in "${REMOTE_DIRS[@]}"; do
            if [[ "$OLD_DIR" =~ ^[0-9]{4}\.(0[1-9]|1[0-2])\.(0[1-9]|[12][0-9]|3[01])$ && -n "${DATE_DIR_HAS_FILES[$OLD_DIR]+x}" ]]; then
                DATE_DIRS+=("$OLD_DIR")
            fi
        done

        # CRON и другие объекты не должны вытеснять копии друг друга.
        # Каталог с датой удаляется только тогда, когда он не нужен ни одному объекту.
        # Незавершённые выгрузки не вытесняют завершённые копии (.end).
        oldest_month_index=$((current_month_index - keep_monthly_count))
        for retention_group in "${!RETENTION_GROUPS[@]}"; do
            retained_dates=0
            MONTHLY_MONTHS=()
            for OLD_DIR in "${DATE_DIRS[@]}"; do
                [[ -n "${GROUP_DATES["$retention_group|$OLD_DIR"]+x}" ]] || continue
                if ((retained_dates < keep_last_count)); then
                    KEEP_DIRS["$OLD_DIR"]=1
                    retained_dates=$((retained_dates + 1))
                fi
                ((keep_monthly_count > 0)) || continue
                date_year="${OLD_DIR%%.*}"
                date_rest="${OLD_DIR#*.}"
                date_month="${date_rest%%.*}"
                date_month_index=$((10#$date_year * 12 + 10#$date_month))
                if ((date_month_index < oldest_month_index || date_month_index >= current_month_index)); then
                    continue
                fi
                if [[ -z "${MONTHLY_MONTHS[$date_year.$date_month]+x}" ]]; then
                    MONTHLY_MONTHS["$date_year.$date_month"]=1
                    KEEP_DIRS["$OLD_DIR"]=1
                fi
            done
        done

        FAILED_REMOVALS=()
        first_remove_error=""
        for OLD_DIR in "${DATE_DIRS[@]}"; do
            if [[ -z "${KEEP_DIRS[$OLD_DIR]+x}" ]]; then
                if ! remove_remote_backup_dir "$REMOTE" "$USER" "$OLD_DIR"; then
                    FAILED_REMOVALS+=("$OLD_DIR")
                    if [[ -z "$first_remove_error" ]]; then
                        first_remove_error="$BACKUP_REMOVE_ERROR"
                    fi
                fi
            fi
        done
        failed_count=${#FAILED_REMOVALS[@]}
        if ((failed_count > 0)); then
            failed_limit=10
            failed_removals_text=""
            for ((i=0; i<failed_count && i<failed_limit; i++)); do
                if [[ -n "$failed_removals_text" ]]; then
                    failed_removals_text+=", "
                fi
                failed_removals_text+="${FAILED_REMOVALS[$i]}"
            done
            if ((failed_count > failed_limit)); then
                failed_more=$((failed_count - failed_limit))
                failed_removals_text+=", еще ${failed_more}"
            fi
            backup_cleanup_warning "Не удалось удалить старые архивы для ${USER} на ${REMOTE} (${failed_count}): ${failed_removals_text}. Причина: ${first_remove_error:-неизвестная ошибка}. Бэкап создан, но ротация этих каталогов не выполнена."
        fi
    done

    for REMOTE in "${!CLEANUP_REMOTES[@]}"; do
        if [ -z "$REMOTE" ]; then
            continue
        fi
        if rclone cleanup "${REMOTE}:" >/dev/null 2>&1; then
            echo -e "${GREEN}${REMOTE}${WHITE}: cleanup выполнен."
        else
            echo -e "${YELLOW}${REMOTE}${WHITE}: cleanup недоступен или завершился с ошибкой."
        fi
    done

    return "$overall_status"
)

createlist() {
	echo
	echo "Создаем список объектов для архивации."
	echo

	if [ -f "$backupall2" ]; then
		echo -e "${YELLOW}Внимание:${WHITE} файл списка уже существует: ${YELLOW}${backupall2}${WHITE}"
		echo "Перезапись удалит текущие настройки объектов (включая type/archive/exclude и шифрование)."
		echo
		vertical_menu "current" 1 0 5 "default=1" "Стереть старый файл и создать заново" "Отмена"
		choice=$?
		case "${choice}" in
		  0)
		    ;;
		  255)
		    echo "Операция отменена (Esc)."
		    return 1
		  ;;
		  *)
		    echo "Операция отменена."
		    return 1
		  ;;
		esac
	fi

	echo -n "" > "$backupall2"
    printf '%s\n' "$BACKUP_LIST_HEADER" >> "$backupall2"
    ii=0
    maxlen=0
    shopt -s nullglob

    # directory содержит настраиваемый glob, например /var/www/*/www.
    # shellcheck disable=SC2231
    for file in $directory/*
	do
		if [ -d "$file" ]
		then
			r="${file##*/}"
			if [[ "$r" == "000-default" ]]; then
			   continue
			fi
			len=${#r}
			if (( len > maxlen ))
			then
				maxlen=$len
			fi
		fi
	done

    # directory содержит настраиваемый glob, например /var/www/*/www.
    # shellcheck disable=SC2231
    for file in $directory/*
	do
		if [ -d "$file" ]
		then
			r="${file##*/}"
			if [[ "$r" == "000-default" ]]
			then
			   continue
			fi

			TYPE="$(object_type_for_target "$r")"
			db=""
			if [ "$TYPE" = "site" ] && db_exists "$r"; then
				db="$r"
			fi

            ii=$((ii + 1))
			printf "%3s. " $ii
			if [ "$TYPE" = "site" ]; then
				if [ -n "$db" ]; then
					db_output="Сайт, база данных $db"
				else
					db_output="Сайт, база: ----"
				fi
			else
				db_output="Папка"
			fi
			printf "${GREEN}%-${maxlen}s${WHITE} %-35s\n" "$r" "$db_output"

            currentuser=$(basename "$(dirname "$(dirname "$file")")")
			echo "${currentuser};${r};${TYPE};${db};${rclone_remote};yes;" >> "$backupall2"
		fi
	done
    shopt -u nullglob
    if ! add_cron_backup_objects "$backupall2"; then
        echo -e "Не удалось ${LRED}добавить объекты CRON${WHITE} в список архивации."
        return 1
    fi
    echo
}

updatelist() (
    local list_file="$1"
    local new_objects_remote=""
    local list_target tmp_list remote_summary remote_color="$GREEN" detected_db db_name db_status i
    local write_error="Не удалось записать временный файл списка. Исходный список сохранён."
    local -a database_updates=()
    local removed=0
    local added=0
    local kept=0
    local line_no=0

    echo
    printf 'Обновляем список объектов для архивации %b%s%b.\n' "$YELLOW" "$list_file" "$WHITE"
    echo

    if [[ ! -f "$list_file" || ! -r "$list_file" ]] || ! list_target="$(realpath -e -- "$list_file")"; then
        printf 'Файл списка недоступен: %b%s%b.\n' "$LRED" "$list_file" "$WHITE"
        return 1
    fi
    if ! remote_summary="$(backup_list_remote_summary "$list_file" 2>/dev/null)"; then
        remote_summary="не удалось прочитать"
        remote_color="$YELLOW"
    fi
    printf 'Текущие подключения списка: %b%s%b\n\n' "$remote_color" "$remote_summary" "$WHITE"
    echo "Выберите подключение для новых объектов в этом списке."
    select_backup_remote new_objects_remote update || return 1

    if ! tmp_list="$(mktemp -- "${list_target%/*}/.${list_target##*/}.rish-tmp.XXXXXX")"; then
        printf 'Не удалось создать временный файл для списка %b%s%b.\n' "$LRED" "$list_file" "$WHITE" >&2
        return 1
    fi
    trap 'rm -f -- "$tmp_list"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf '%s\n' "$BACKUP_LIST_HEADER" > "$tmp_list" || { printf '%s\n' "$write_error" >&2; return 1; }
    declare -A EXISTING_TARGETS

    while IFS=';' read -r USER TARGET TYPE DB REMOTE ARCHIVE_FLAG EXCLUDE_LIST || [[ -n "$USER" ]]; do
        local kind_label
        line_no=$((line_no + 1))
        if [ -z "$USER" ] || [ -z "$TARGET" ]; then
            continue
        fi
        case "$USER" in
            \#*)
                continue
                ;;
        esac

        if [ -z "$TYPE" ]; then
            TYPE="$(object_type_for_target "$TARGET")"
        fi
        if [[ "$TYPE" == "cron" ]]; then
            if ! id -u -- "$USER" >/dev/null 2>&1; then
                echo -e "${YELLOW}Удаляем строку ${line_no}:${WHITE} пользователь CRON ${LRED}${USER}${WHITE} не найден."
                removed=$((removed + 1))
                continue
            fi
            # Сохраняем собственные remote, archive и имя существующего объекта.
            printf '%s;%s;%s;%s;%s;%s;%s\n' "$USER" "$TARGET" "$TYPE" "$DB" "$REMOTE" "$ARCHIVE_FLAG" "$EXCLUDE_LIST" \
                >> "$tmp_list" || { printf '%s\n' "$write_error" >&2; return 1; }
            kept=$((kept + 1))
            continue
        fi
        if [ "$TYPE" = "site" ]; then
            kind_label="сайт"
        elif [ "$TYPE" = "db" ]; then
            kind_label="база сайта"
        else
            kind_label="папка"
        fi

        if [ ! -d "/var/www/${USER}/www/${TARGET}" ]; then
            echo -e "${YELLOW}Удаляем строку ${line_no}:${WHITE} ${kind_label} ${LRED}${TARGET}${WHITE} (${USER}) не найден."
            removed=$((removed + 1))
            continue
        fi

        old_type="$TYPE"
        if [ -z "$old_type" ]; then
            old_type="unknown"
        fi

        if [ "$old_type" != "db" ]; then
            TYPE="$(object_type_for_target "$TARGET")"
        fi
        if [ "$old_type" != "$TYPE" ] && [ "$old_type" != "unknown" ]; then
            echo -e "Изменен тип: ${GREEN}${TARGET}${WHITE} (${USER}) ${YELLOW}${old_type}${WHITE} -> ${GREEN}${TYPE}${WHITE}"
        fi

        if [[ "$TYPE" == site && -z "$DB" ]]; then
            if detected_db="$(current_backup_site_database "$USER" "$TARGET")" && [[ -n "$detected_db" ]]; then
                DB="$detected_db"
                database_updates+=("$USER" "$TARGET" "$DB")
            fi
        elif [ "$TYPE" = "site" ] || [ "$TYPE" = "db" ]; then
            db_name="${DB:-$TARGET}"
            db_status=0
            db_exists "$db_name" || db_status=$?
            case "$db_status" in
                0) DB="$db_name" ;;
                1) [[ "$TYPE" == site ]] || DB="" ;;
                *)
                    printf 'Не удалось проверить базу %b%s%b в MariaDB. Поле базы для %b%s%b (%s) сохранено.\n' \
                        "$YELLOW" "$db_name" "$WHITE" "$YELLOW" "$TARGET" "$WHITE" "$USER" >&2
                    ;;
            esac
        else
            DB=""
        fi

        # Для существующих строк не меняем подключение, если оно уже задано.
        # Подставляем дефолт только для пустого поля.
        if [ -z "$REMOTE" ]; then
            REMOTE="$rclone_remote"
        fi
        if [ -z "$ARCHIVE_FLAG" ]; then
            ARCHIVE_FLAG="yes"
        fi

        printf '%s;%s;%s;%s;%s;%s;%s\n' "$USER" "$TARGET" "$TYPE" "$DB" "$REMOTE" "$ARCHIVE_FLAG" "$EXCLUDE_LIST" \
            >> "$tmp_list" || { printf '%s\n' "$write_error" >&2; return 1; }
        EXISTING_TARGETS["${USER}|${TARGET}"]=1
        kept=$((kept + 1))
    done < "$list_target" || return 1

    # directory содержит настраиваемый glob, например /var/www/*/www.
    shopt -s nullglob
    # shellcheck disable=SC2231
    for file in $directory/*
    do
        if [ ! -d "$file" ]; then
            continue
        fi

        r="${file##*/}"
        if [[ "$r" == "000-default" ]]; then
            continue
        fi

        currentuser=$(basename "$(dirname "$(dirname "$file")")")
        key="${currentuser}|${r}"
        if [ -n "${EXISTING_TARGETS[$key]}" ]; then
            continue
        fi

        TYPE="$(object_type_for_target "$r")"
        db=""
        if [[ "$TYPE" == site ]] && detected_db="$(current_backup_site_database "$currentuser" "$r")" && [[ -n "$detected_db" ]]; then
            db="$detected_db"
            database_updates+=("$currentuser" "$r" "$db")
        fi

        printf '%s;%s;%s;%s;%s;yes;\n' "$currentuser" "$r" "$TYPE" "$db" "$new_objects_remote" \
            >> "$tmp_list" || { printf '%s\n' "$write_error" >&2; return 1; }
        EXISTING_TARGETS["$key"]=1
        added=$((added + 1))
        if [ "$TYPE" = "site" ]; then
            echo -e "Добавлен сайт: ${GREEN}${r}${WHITE} (${currentuser})"
        else
            echo -e "Добавлена папка: ${GREEN}${r}${WHITE} (${currentuser})"
        fi
    done
    shopt -u nullglob

    if ! add_cron_backup_objects "$tmp_list" "$new_objects_remote"; then
        echo -e "Не удалось ${LRED}обновить объекты CRON${WHITE}. Исходный список сохранён."
        return 1
    fi
    added=$((added + BACKUP_CRON_ADDED))

    if ! chown --reference="$list_target" "$tmp_list" || ! chmod --reference="$list_target" "$tmp_list" ||
       ! mv -fT -- "$tmp_list" "$list_target"; then
        printf 'Не удалось сохранить список %b%s%b.\n' "$LRED" "$list_file" "$WHITE" >&2
        return 1
    fi
    trap - EXIT

    echo
    echo "Обновление завершено."
    for ((i = 0; i < ${#database_updates[@]}; i += 3)); do
        printf 'Для сайта %b%s%b (%s) добавлена база %b%s%b.\n' \
            "$GREEN" "${database_updates[i + 1]}" "$WHITE" "${database_updates[i]}" \
            "$GREEN" "${database_updates[i + 2]}" "$WHITE"
    done
    echo "Оставлено: $kept"
    echo "Удалено: $removed"
    echo "Добавлено: $added"
    if ((added > 0)); then
        printf 'Новым объектам назначено подключение %b%s%b.\n' "$GREEN" "$new_objects_remote" "$WHITE"
    else
        printf 'Подключение %b%s%b не применялось. Новых объектов нет.\n' "$YELLOW" "$new_objects_remote" "$WHITE"
    fi
    echo
)

if [[ "$BACKUP_JOOMLA_MODE" == 1 ]]; then
    backup_joomla_site "$2" "$3" "$4"
    exit $?
fi

if [[ "$1" == "auto" ]]; then
    if [[ ! -f "$backupall2" || ! -r "$backupall2" ]]; then
        echo -e "Автоматическая архивация пропущена: файл списка не найден или недоступен: ${LRED}${backupall2}${WHITE}"
        exit 1
    fi
    echo "Автоматическая архивация"
    backupall auto
    exit $?
fi

edit_backup_config() {
    local editor_status choice

    if ! command -v mcedit >/dev/null 2>&1; then
        echo -e "${LRED}Не удалось открыть файл настроек:${WHITE} команда mcedit не найдена."
        return 1
    fi

    while true; do
        mcedit "$config_file"
        editor_status=$?

        if ! /bin/bash -n "$config_file"; then
            echo
            echo -e "${LRED}В файле настроек обнаружена синтаксическая ошибка.${WHITE}"
            echo "Архивация с некорректным файлом настроек не будет запущена."
            echo
            vertical_menu "current" 2 0 5 "default=0" "Исправить файл" "Выйти"
            choice=$?
            if [[ "$choice" -eq 0 ]]; then
                continue
            fi
            exit 1
        fi

        if [[ "$editor_status" -ne 0 ]]; then
            echo -e "${LRED}Редактор завершился с ошибкой.${WHITE}"
            return 1
        fi

        exec /bin/bash "${SCRIPT_DIR}/backup2.sh" "${BACKUP_MENU_ARGS[@]}"
    done
}

configcnf() {
   echo "Конфигурируем rclone (Yandex Disk)"
   echo
   bash /root/rish/ydisk_oauth_device_login.sh ydisk
}

remote_info() {
    local selected_remote="$rclone_remote"
    local remote_features about_supported about_output
    local folder_output folder_status connection_output

    echo
    echo -e "Информация о подключении"
    echo -e "Подключение по умолчанию: ${GREEN}${selected_remote}${WHITE}"
    echo -e "Папка бэкапов: ${GREEN}${server}${WHITE}"
    echo

    if ! rclone listremotes 2>/dev/null | grep -q "^${selected_remote}:$"; then
        echo -e "${LRED}Подключение '${selected_remote}' не найдено в rclone.${WHITE}"
        echo
        return 1
    fi

    about_supported=""
    if remote_features="$(rclone backend features "${selected_remote}:" 2>/dev/null)"; then
        about_supported="$(
            printf '%s' "$remote_features" \
                | jq -r '.Features.About | if . == null then empty else tostring end' 2>/dev/null
        )"
    fi

    case "$about_supported" in
        false)
            echo "Общая квота хранилища не предоставляется этим типом подключения."
            ;;
        *)
            if about_output="$(rclone about "${selected_remote}:")"; then
                if [[ "$about_output" =~ [^[:space:]] ]]; then
                    echo "Общая информация о хранилище:"
                    printf '%s\n' "$about_output"
                else
                    echo "Хранилище не предоставило данные о квоте."
                fi
            else
                echo "Не удалось получить общую информацию о хранилище."
            fi
            ;;
    esac
    echo
    if folder_output="$(rclone lsf --dirs-only --max-depth 1 "${selected_remote}:${server}" 2>&1)"; then
        echo "Размер папки бэкапов:"
        if ! rclone size "${selected_remote}:${server}"; then
            echo -e "Не удалось получить размер папки ${YELLOW}${server}${WHITE}."
        fi
    else
        folder_status=$?
        if [[ "$folder_status" -eq 3 ]]; then
            # Проверяем корень, чтобы не принять недоступный путь подключения за отсутствие папки бэкапов.
            if connection_output="$(rclone lsf --dirs-only --max-depth 1 "${selected_remote}:" 2>&1)"; then
                echo -e "Папка бэкапов ${YELLOW}${server}${WHITE} ещё не создана."
            else
                echo -e "Не удалось проверить доступ к хранилищу ${YELLOW}${selected_remote}${WHITE}."
                printf '%s\n' "$connection_output"
            fi
        else
            echo -e "Не удалось проверить папку бэкапов ${YELLOW}${server}${WHITE}."
            printf '%s\n' "$folder_output"
        fi
    fi
    echo
}

backup_list_remote_data() {
    local list_file="$1" new_remote="$2" mode="$3"

    [[ -n "$new_remote" && "$new_remote" != *';'* && "$new_remote" != *$'\n'* && "$new_remote" != *$'\r'* ]] || return 1
    [[ "$mode" == "summary" || "$mode" == "update" ]] || return 1
    [[ -f "$list_file" && ! -L "$list_file" ]] || return 1

    awk -F';' -v OFS=';' -v remote="${new_remote//\\/\\\\}" -v mode="$mode" '
        /^[[:space:]]*(#|$)/ {
            if (mode == "update") print
            next
        }
        NF < 6 || $1 == "" || $2 == "" {
            invalid=1
            exit 2
        }
        {
            total++
            if (($5 "") != (remote "")) {
                changed++
                if (mode == "update") $5=remote
            }
            if (mode == "update") print
        }
        END {
            if (invalid) exit 2
            if (mode == "summary") print total + 0 ";" changed + 0
        }
    ' < "$list_file"
}

offer_backup_list_remote_update() {
    local list_file="$1" new_remote="$2"
    local summary total changed choice list_dir list_name tmp_file

    if [[ ! -e "$list_file" && ! -L "$list_file" ]]; then
        echo -e "Файл списка архивации ещё не создан: ${YELLOW}${list_file}${WHITE}"
        return 0
    fi
    if [[ -L "$list_file" ]]; then
        printf 'Назначение подключения недоступно для списка по символической ссылке %b%s%b.\n' \
            "$YELLOW" "$list_file" "$WHITE"
        return 1
    fi
    if ! summary="$(backup_list_remote_data "$list_file" "$new_remote" summary)"; then
        echo -e "Не удалось ${LRED}прочитать список архивации${WHITE}: ${YELLOW}${list_file}${WHITE}"
        echo "Проверьте формат записей и доступ к файлу. Подключения объектов не изменены."
        return 1
    fi
    IFS=';' read -r total changed <<< "$summary"
    if ((total == 0)); then
        echo "В списке архивации нет объектов."
        return 0
    fi
    if ((changed == 0)); then
        echo -e "Все объекты списка уже используют подключение ${GREEN}${new_remote}${WHITE}."
        return 0
    fi

    echo -e "Список архивации: ${YELLOW}${list_file}${WHITE}"
    echo "Применить подключение ко всем объектам существующего списка?"
    echo -e "Будет изменено записей: ${YELLOW}${changed}${WHITE}. Остальные настройки объектов сохранятся."
    vertical_menu "current" 1 0 5 "default=0" \
        "Оставить текущие подключения объектов" \
        "Назначить ${new_remote} всем объектам списка"
    choice=$?
    if [[ "$choice" -ne 1 ]]; then
        echo "Подключения существующих объектов не изменены."
        return 0
    fi

    list_dir="$(dirname -- "$list_file")"
    list_name="${list_file##*/}"
    if ! tmp_file="$(mktemp "${list_dir}/.${list_name}.rish-tmp.XXXXXX")"; then
        echo -e "Не удалось ${LRED}создать временный файл${WHITE}. Подключения объектов не изменены."
        return 1
    fi
    # Копируем права и владельца; исходный список заменяем только после подготовки.
    if ! cp -p -- "$list_file" "$tmp_file" || \
       ! backup_list_remote_data "$list_file" "$new_remote" update > "$tmp_file" || \
       ! mv -fT -- "$tmp_file" "$list_file"; then
        rm -f -- "$tmp_file"
        echo -e "Не удалось ${LRED}обновить подключения объектов${WHITE}: ${YELLOW}${list_file}${WHITE}"
        return 1
    fi
    echo -e "Объектам списка назначено подключение ${GREEN}${new_remote}${WHITE}. Изменено записей: ${GREEN}${changed}${WHITE}."
}

select_default_remote() {
    local choice selected_remote exit_index
    local -a remotes menu_items

    while true; do
        menu_items=("Создать/Удалить новое подключение rclone")
        mapfile -t remotes < <(rclone listremotes 2>/dev/null | sed 's/:$//')

        echo
        if is_remote_configured; then
            echo -e "Текущее подключение по умолчанию: ${GREEN}${rclone_remote}${WHITE}"
        else
            echo -e "Текущее подключение по умолчанию: ${LRED}${rclone_remote}${WHITE} (не найдено в rclone)"
        fi

        if [ "${#remotes[@]}" -gt 0 ]; then
            for selected_remote in "${remotes[@]}"; do
                menu_items+=("Выбрать ${selected_remote} подключением по умолчанию")
            done
        fi
        menu_items+=("Выйти")
        exit_index=$(( ${#menu_items[@]} - 1 ))

        vertical_menu "current" 1 0 5 "default=0" "${menu_items[@]}"
        choice=$?

        case "$choice" in
            255)
                return 0
                ;;
            0)
                echo "Запуск интерактивной конфигурации rclone..."
                [ -f "$HOME/.config/rclone/rclone.conf" ] || touch "$HOME/.config/rclone/rclone.conf"
                rclone config
                ;;
            *)
                if [ "$choice" -eq "$exit_index" ]; then
                    return 0
                fi
                selected_remote="${remotes[$((choice - 1))]}"
                if [ -z "$selected_remote" ]; then
                    echo -e "${LRED}Некорректный выбор.${WHITE}"
                    continue
                fi
                if ! set_config_var "rclone_remote" "$selected_remote"; then
                    echo -e "${LRED}Не удалось обновить ${config_file}.${WHITE}"
                    continue
                fi
                rclone_remote="$selected_remote"
                echo
                echo -e "Подключение по умолчанию изменено на ${GREEN}${rclone_remote}${WHITE}."
                offer_backup_list_remote_update "$backupall2" "$rclone_remote"
                ;;
        esac
    done
}

clear_last_vertical_menu() {
    local row
    local y="$VERTICAL_MENU_LAST_Y"
    local x="$VERTICAL_MENU_LAST_X"
    local h="$VERTICAL_MENU_LAST_HEIGHT"
    local w="$VERTICAL_MENU_LAST_OUTER_WIDTH"

    if [ -z "$y" ] || [ -z "$x" ] || [ -z "$h" ] || [ -z "$w" ]; then
        return 0
    fi

    for ((row=0; row<h; row++)); do
        cursor_to "$((y + row))" "$x"
        printf "%*s" "$w" ""
    done
}

clear_menu_rect() {
    local y="$1"
    local x="$2"
    local h="$3"
    local w="$4"
    local row

    if [ -z "$y" ] || [ -z "$x" ] || [ -z "$h" ] || [ -z "$w" ]; then
        return 0
    fi

    for ((row=0; row<h; row++)); do
        cursor_to "$((y + row))" "$x"
        printf "%*s" "$w" ""
    done
}

backup_crypto_menu_height() {
    local terminal_size lines height

    if ! terminal_size="$(stty size 2>/dev/null)"; then
        printf '20'
        return
    fi
    lines="${terminal_size% *}"
    if [[ ! "$lines" =~ ^[0-9]+$ ]]; then
        printf '20'
        return
    fi
    height=$((lines - 9))
    ((height < 5)) && height=5
    printf '%s' "$height"
}

backup_list_set_archive_policy() {
    local line_no="$1"
    local new_policy="$2"
    local list_dir list_name tmp_file

    [[ "$line_no" =~ ^[0-9]+$ ]] || return 1
    [[ "$new_policy" != *';'* && "$new_policy" != *$'\n'* && "$new_policy" != *$'\r'* ]] || return 1
    [[ -f "$backupall2" && ! -L "$backupall2" ]] || return 1

    list_dir="$(dirname "$backupall2")"
    list_name="$(basename "$backupall2")"
    tmp_file="$(mktemp "${list_dir}/.${list_name}.rish-tmp.XXXXXX")" || return 1

    if ! awk -F';' -v OFS=';' -v wanted_line="$line_no" -v policy="$new_policy" '
        NR == wanted_line {
            if (NF < 6) {
                exit 2
            }
            $6=policy
            updated=1
        }
        { print }
        END {
            if (!updated) {
                exit 3
            }
        }
    ' "$backupall2" > "$tmp_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi

    if ! chmod 600 "$tmp_file" || ! chown --reference="$backupall2" "$tmp_file" || ! mv -f -- "$tmp_file" "$backupall2"; then
        rm -f -- "$tmp_file"
        return 1
    fi
    return 0
}

backup_list_describe_archive_policy_scope_changes() {
    local scope="$1"
    local scope_user="$2"
    local new_policy="$3"

    [[ "$scope" == "user" || "$scope" == "server" ]] || return 1
    [[ -f "$backupall2" ]] || return 1

    awk -F';' -v scope="$scope" -v wanted_user="$scope_user" -v policy="$new_policy" '
        function trim(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            return value
        }
        /^[[:space:]]*#/ || NF < 6 { next }
        {
            current=tolower(trim($6))
            enabled=(current == "yes" || current == "y" || current == "true" ||
                     current == "on" || current == "archive" || current == "да" ||
                     current ~ /^crypto:/)
            in_scope=(scope == "server" || $1 == wanted_user)
            if (enabled && in_scope && $6 != policy) {
                changed++
                object_type=trim($3)
                if (object_type == "") {
                    object_type="object"
                }
                changed_objects[changed]=sprintf("%s (%s, %s)", trim($2), trim($1), object_type)
                if (current ~ /^crypto:/) {
                    replaced++
                }
            }
        }
        END {
            print changed + 0 ";" replaced + 0
            for (i=1; i <= changed; i++) {
                print changed_objects[i]
            }
        }
    ' "$backupall2"
}

backup_list_apply_archive_policy_scope() {
    local scope="$1"
    local scope_user="$2"
    local new_policy="$3"
    local list_dir list_name tmp_file

    [[ "$scope" == "user" || "$scope" == "server" ]] || return 1
    [[ "$new_policy" != *';'* && "$new_policy" != *$'\n'* && "$new_policy" != *$'\r'* ]] || return 1
    [[ -f "$backupall2" && ! -L "$backupall2" ]] || return 1

    list_dir="$(dirname "$backupall2")"
    list_name="$(basename "$backupall2")"
    tmp_file="$(mktemp "${list_dir}/.${list_name}.rish-tmp.XXXXXX")" || return 1

    if ! awk -F';' -v OFS=';' -v scope="$scope" -v wanted_user="$scope_user" -v policy="$new_policy" '
        function trim(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            return value
        }
        /^[[:space:]]*#/ || NF < 6 { print; next }
        {
            current=tolower(trim($6))
            enabled=(current == "yes" || current == "y" || current == "true" ||
                     current == "on" || current == "archive" || current == "да" ||
                     current ~ /^crypto:/)
            in_scope=(scope == "server" || $1 == wanted_user)
            if (enabled && in_scope && $6 != policy) {
                $6=policy
                changed++
            }
            print
        }
        END {
            if (!changed) {
                exit 3
            }
        }
    ' "$backupall2" > "$tmp_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi

    if ! chmod 600 "$tmp_file" || ! chown --reference="$backupall2" "$tmp_file" || ! mv -f -- "$tmp_file" "$backupall2"; then
        rm -f -- "$tmp_file"
        return 1
    fi
    return 0
}

backup_crypto_wait() {
    vertical_menu "current" 2 0 5 "$@" "Нажмите Enter"
}

backup_crypto_apply_policy() {
    local line_no="$1"
    local new_policy="$2"

    if backup_list_set_archive_policy "$line_no" "$new_policy"; then
        return 0
    fi
    clear
    echo -e "Не удалось ${LRED}обновить настройку шифрования${WHITE}."
    echo -e "Проверьте файл ${YELLOW}${backupall2}${WHITE} и права на его каталог."
    backup_crypto_wait
    return 1
}

backup_crypto_apply_policy_scope() {
    local scope="$1"
    local user="$2"
    local new_policy="$3"
    local change_report counts changed_count replaced_count title warning changed_object
    local -a change_lines=() changed_objects=()

    change_report="$(backup_list_describe_archive_policy_scope_changes "$scope" "$user" "$new_policy")" || change_report=""
    mapfile -t change_lines <<< "$change_report"
    counts="${change_lines[0]:-}"
    if ((${#change_lines[@]} > 1)); then
        changed_objects=("${change_lines[@]:1}")
    fi
    IFS=';' read -r changed_count replaced_count <<< "$counts"
    if [[ ! "$changed_count" =~ ^[0-9]+$ || ! "$replaced_count" =~ ^[0-9]+$ ]]; then
        clear
        echo -e "Не удалось ${LRED}прочитать список объектов${WHITE}."
        echo -e "Проверьте файл ${YELLOW}${backupall2}${WHITE}."
        backup_crypto_wait
        return 1
    fi
    if ((changed_count == 0)); then
        clear
        echo "Все подходящие объекты уже используют эти публичные ключи."
        echo "Строки с archive=no оставлены без изменений."
        backup_crypto_wait
        return 0
    fi

    if ((replaced_count > 0)); then
        if [[ "$scope" == "user" ]]; then
            title="Замена публичных ключей у объектов пользователя ${GREEN}${user}${WHITE}"
            warning="Будут заменены существующие публичные ключи у объектов: ${YELLOW}${replaced_count}${WHITE}."
        else
            title="Замена публичных ключей у объектов ${GREEN}всего сервера${WHITE}"
            warning="Будут заменены существующие публичные ключи у объектов: ${YELLOW}${replaced_count}${WHITE}.\nКомпрометация любого соответствующего ${YELLOW}приватного ключа${WHITE} откроет доступ к новым бэкапам всех изменённых объектов."
        fi
        warning+="\nВсего будут изменены настройки объектов: ${YELLOW}${changed_count}${WHITE}."
        warning+="\nСтроки с archive=no останутся без изменений."
        warning+="\nСуществующие архивы не изменятся: для них могут потребоваться прежние приватные ключи."

        if ! backup_crypto_confirm "$title" "$warning" "Заменить ключи"; then
            return 0
        fi
    fi
    if backup_list_apply_archive_policy_scope "$scope" "$user" "$new_policy"; then
        clear
        echo "Публичные ключи назначены объектам:"
        echo
        for changed_object in "${changed_objects[@]}"; do
            printf '  %b%s%b\n' "$GREEN" "$changed_object" "$WHITE"
        done
        echo
        echo -e "Всего изменено: ${GREEN}${changed_count}${WHITE}."
        backup_crypto_wait nomouse
        return 0
    fi

    clear
    echo -e "Не удалось ${LRED}обновить настройки шифрования${WHITE}."
    echo -e "Проверьте файл ${YELLOW}${backupall2}${WHITE} и права на его каталог."
    backup_crypto_wait
    return 1
}

backup_crypto_show_info() {
    local user="$1"
    local target="$2"
    local type="$3"
    local policy="$4"
    local recipient
    local index=0

    clear
    echo -e "Объект: ${GREEN}${target}${WHITE}"
    echo -e "Пользователь: ${YELLOW}${user}${WHITE}"
    echo -e "Тип: ${YELLOW}${type}${WHITE}"
    echo

    if ! backup_parse_archive_policy "$policy"; then
        echo -e "Состояние: ${LRED}ошибка настройки${WHITE}"
        echo -e "Причина: ${YELLOW}${BACKUP_ARCHIVE_POLICY_ERROR}${WHITE}"
    elif [[ "$BACKUP_ARCHIVE_MODE" == "plain" ]]; then
        echo -e "Состояние: резервные копии создаются ${YELLOW}без шифрования${WHITE}."
    elif [[ "$BACKUP_ARCHIVE_MODE" == "disabled" ]]; then
        echo -e "Состояние: резервное копирование ${YELLOW}отключено${WHITE}."
    elif ! backup_validate_age_recipients; then
        echo -e "Состояние: ${LRED}ошибка настройки${WHITE}"
        echo -e "Причина: ${YELLOW}${BACKUP_ARCHIVE_POLICY_ERROR}${WHITE}"
    else
        echo -e "Состояние: шифрование ${GREEN}включено${WHITE}."
        echo -e "Публичных ключей: ${YELLOW}${#BACKUP_AGE_RECIPIENTS[@]}${WHITE}"
        echo
        for recipient in "${BACKUP_AGE_RECIPIENTS[@]}"; do
            index=$((index + 1))
            if ((index == 1)); then
                if [[ "$recipient" == ssh-* ]]; then
                    echo -e "Основной публичный SSH-ключ: ${GREEN}${recipient}${WHITE}"
                else
                    echo -e "Основной публичный ключ age: ${GREEN}${recipient}${WHITE}"
                fi
            else
                if [[ "$recipient" == ssh-* ]]; then
                    echo -e "Запасной публичный SSH-ключ: ${GREEN}${recipient}${WHITE}"
                else
                    echo -e "Запасной публичный ключ age: ${GREEN}${recipient}${WHITE}"
                fi
            fi
        done
    fi
    echo
    backup_crypto_wait nomouse
}

backup_crypto_confirm() {
    local title="$1"
    local warning="$2"
    local confirm_label="$3"
    local choice

    clear
    echo -e "$title"
    echo
    [[ -z "$warning" ]] || echo -e "$warning"
    echo
    vertical_menu "current" 2 0 48 "Отмена" "$confirm_label"
    choice=$?
    [[ "$choice" -eq 1 ]]
}

BACKUP_GENERATED_RECIPIENT=""

backup_crypto_generate_identity() {
    local user="$1"
    local target="$2"
    local temp_dir identity_file recipient_log recipient
    local challenge_file encrypted_challenge restored_challenge
    local verification_error verification_failure=""
    local export_choice export_file export_name safe_user timestamp verification_identity
    local line armor_complete=0 input_cancelled=0 typographic_dash=0
    local original_umask

    BACKUP_GENERATED_RECIPIENT=""
    if ! backup_crypto_available || ! backup_crypto_keygen_available; then
        clear
        echo -e "Не найдены команды ${LRED}age${WHITE} и ${LRED}age-keygen${WHITE}."
        backup_crypto_wait
        return 1
    fi

    original_umask="$(umask)"
    temp_dir="$(mktemp -d)" || return 1
    if ! chmod 700 "$temp_dir"; then
        rm -rf -- "$temp_dir"
        return 1
    fi
    backup_crypto_cleanup_identity_temp() {
        trap - EXIT
        if [[ -n "${temp_dir:-}" && -d "$temp_dir" ]]; then
            rm -rf -- "$temp_dir"
        fi
        temp_dir=""
        if [[ -n "${original_umask:-}" ]]; then
            umask "$original_umask"
            original_umask=""
        fi
    }
    trap 'backup_crypto_cleanup_identity_temp' EXIT
    identity_file="${temp_dir}/identity.age"
    recipient_log="${temp_dir}/recipient.log"
    challenge_file="${temp_dir}/challenge"
    encrypted_challenge="${temp_dir}/challenge.age"
    restored_challenge="${temp_dir}/challenge.restored"
    verification_error="${temp_dir}/verification.error"

    clear
    echo -e "Создание ключа шифрования для ${GREEN}${target}${WHITE}."
    echo
    echo "Сейчас age попросит пароль для защиты приватного ключа."
    echo "Вводимый пароль не отображается на экране — это нормальное поведение age."
    echo "Если оставить поле пустым и нажать Enter, age создаст пароль и покажет его один раз."
    echo "Сохраните пароль отдельно от файла ключа."
    echo

    umask 077
    if ! (set -o pipefail; age-keygen 2> "$recipient_log" | age -p -a -o "$identity_file"); then
        backup_crypto_cleanup_identity_temp
        echo -e "Не удалось ${LRED}создать защищённый ключ${WHITE}."
        backup_crypto_wait
        return 1
    fi

    echo
    echo "Если age создала пароль автоматически, скопируйте и сохраните его сейчас."
    echo "Если вы ввели пароль самостоятельно, сохраните его в надёжном месте."
    echo "RISH не хранит этот пароль и не сможет показать его повторно."
    backup_crypto_wait nomouse

    recipient="$(sed -n 's/^Public key: //p' "$recipient_log" | head -n 1)"
    if ! backup_parse_archive_policy "crypto:${recipient}" || ! backup_validate_age_recipients; then
        backup_crypto_cleanup_identity_temp
        echo -e "Не удалось ${LRED}определить созданный публичный ключ${WHITE}."
        backup_crypto_wait
        return 1
    fi

    clear
    echo -e "Защищённый приватный ключ для ${GREEN}${target}${WHITE} создан."
    echo -e "Публичный ключ шифрования: ${GREEN}${recipient}${WHITE}"
    safe_user="${user//[![:alnum:]._-]/_}"
    timestamp="$(date '+%Y%m%d-%H%M%S')"
    export_name="${safe_user}-age-identity-${timestamp}.age"
    echo
    echo "Для восстановления зашифрованных бэкапов потребуется файл приватного ключа."
    echo "Без этого файла и пароля к нему расшифровать архивы невозможно."
    echo
    echo "RISH не может сохранить файл прямо на вашем компьютере."
    echo "Выберите, как получить защищённый паролем файл ключа."
    echo "После сохранения ключ будет проверен, и только затем шифрование будет включено."
    echo
    vertical_menu "current" 2 0 50 \
        "Сохранить на свой компьютер через буфер обмена" \
        "Сохранить в /root для последующего скачивания" \
        "Отмена — не включать шифрование"
    export_choice=$?

    case "$export_choice" in
        0)
            clear
            echo -e "Защищённый ключ для ${GREEN}${target}${WHITE}:"
            echo
            cat "$identity_file"
            echo
            echo "Скопируйте защищённый ключ в буфер обмена и сохраните его"
            echo -e "на своём компьютере в файл ${GREEN}${export_name}${WHITE}."
            echo
            echo "Скопируйте блок целиком, включая строки BEGIN и END."
            echo "Последнюю строку END обязательно копируйте вместе с переводом строки!"
            echo "После сохранения нажмите Enter — экран будет очищен."
            backup_crypto_wait nomouse
            clear
            verification_identity="${temp_dir}/copied-identity.age"
            echo "Для проверки вставьте сохранённый защищённый блок обратно."
            echo "Ввод завершится после строки END и перевода строки за ней."
            echo "Для отмены нажмите Enter на пустой строке."
            echo
            : > "$verification_identity"
            while IFS= read -r line; do
                if [[ "$typographic_dash" -eq 1 ]]; then
                    backup_crypto_line_is_key_end "$line" age && break
                    [[ -z "$line" ]] && break
                    continue
                fi
                if backup_crypto_has_typographic_dash "$line"; then
                    typographic_dash=1
                    backup_crypto_line_is_key_end "$line" age && break
                    continue
                fi
                if [[ -z "$line" ]]; then
                    input_cancelled=1
                    break
                fi
                printf '%s\n' "$line" >> "$verification_identity"
                if [[ "$line" == "-----END AGE ENCRYPTED FILE-----" ]]; then
                    armor_complete=1
                    break
                fi
            done
            if [[ "$typographic_dash" -eq 1 ]]; then
                backup_crypto_cleanup_identity_temp
                backup_crypto_warn_typographic_dash
                echo "Настройка не изменена."
                backup_crypto_wait
                return 1
            fi
            if [[ "$input_cancelled" -eq 1 ]]; then
                backup_crypto_cleanup_identity_temp
                echo -e "Проверка ключа ${YELLOW}отменена${WHITE}. Шифрование не включено."
                backup_crypto_wait
                return 1
            fi
            if [[ "$armor_complete" -ne 1 ]] || ! grep -Fqx -- "-----BEGIN AGE ENCRYPTED FILE-----" "$verification_identity"; then
                backup_crypto_cleanup_identity_temp
                echo -e "Защищённый ключ введён ${LRED}не полностью${WHITE}. Настройка не изменена."
                backup_crypto_wait
                return 1
            fi
            ;;
        1)
            export_file="/root/${export_name}"
            if ! install -m 600 "$identity_file" "$export_file"; then
                backup_crypto_cleanup_identity_temp
                echo -e "Не удалось сохранить защищённый ключ в ${LRED}/root${WHITE}."
                backup_crypto_wait
                return 1
            fi
            echo
            echo -e "Ключ сохранён: ${GREEN}${export_file}${WHITE}"
            echo "Скопируйте его с сервера и затем удалите серверную копию."
            backup_crypto_wait
            verification_identity="$export_file"
            ;;
        *)
            backup_crypto_cleanup_identity_temp
            return 1
            ;;
    esac

    printf 'rish-age-key-check:%s:%s\n' "$target" "$RANDOM" > "$challenge_file"
    if ! age -r "$recipient" -o "$encrypted_challenge" "$challenge_file"; then
        backup_crypto_cleanup_identity_temp
        echo -e "Не удалось выполнить ${LRED}проверочное шифрование${WHITE}."
        backup_crypto_wait
        return 1
    fi

    clear
    echo "Проверяем защищённый ключ."
    echo "Повторно введите пароль, который указали при его создании."
    echo "Вводимый пароль не отображается на экране."
    echo
    verification_failure=""
    if ! age -d -i "$verification_identity" -o "$restored_challenge" "$encrypted_challenge" 2> "$verification_error"; then
        if grep -Fqi -- "incorrect passphrase" "$verification_error"; then
            verification_failure="incorrect_passphrase"
        else
            verification_failure="decrypt_failed"
        fi
    elif ! cmp -s "$challenge_file" "$restored_challenge"; then
        verification_failure="mismatch"
    fi
    if [[ -n "$verification_failure" ]]; then
        backup_crypto_cleanup_identity_temp
        if [[ "$verification_failure" == "incorrect_passphrase" ]]; then
            echo -e "Введён ${LRED}неверный пароль${WHITE} приватного ключа. Настройка не изменена."
        else
            echo -e "Проверка ключа ${LRED}не пройдена${WHITE}. Настройка не изменена."
        fi
        backup_crypto_wait
        return 1
    fi
    rm -f -- "$verification_error"

    backup_crypto_cleanup_identity_temp
    BACKUP_GENERATED_RECIPIENT="$recipient"
    echo -e "Ключ для ${GREEN}${target}${WHITE} успешно проверен."
    return 0
}

backup_crypto_read_recipient() {
    local result_var="$1"
    local recipient

    clear
    echo "Введите существующий публичный ключ age (age1...):"
    echo
    read -r -e recipient
    recipient="$(backup_crypto_trim "$recipient")"

    if [[ ! "$recipient" =~ ^age1[023456789acdefghjklmnpqrstuvwxyz]+$ ]]; then
        echo
        echo -e "${LRED}Некорректный публичный ключ age.${WHITE}"
        backup_crypto_wait
        return 1
    fi
    if ! backup_parse_archive_policy "crypto:${recipient}" || ! backup_validate_age_recipients; then
        echo
        echo -e "${LRED}Некорректный публичный ключ:${WHITE} ${BACKUP_ARCHIVE_POLICY_ERROR}"
        backup_crypto_wait
        return 1
    fi
    printf -v "$result_var" '%s' "$recipient"
}

backup_crypto_choose_ssh_recipient() {
    local result_var="$1"
    local authorized_keys_file="/root/.ssh/authorized_keys"
    local line key_type key_data comment recipient label choice menu_height
    local -a recipients=() labels=()
    local -A seen=()

    clear
    echo "Публичный SSH-ключ для шифрования бэкапов"
    echo -e "Источник: ${GREEN}${authorized_keys_file}${WHITE}"
    echo

    if [[ ! -f "$authorized_keys_file" ]]; then
        echo -e "Файл ${YELLOW}${authorized_keys_file}${WHITE} не найден."
        backup_crypto_wait
        return 1
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(backup_crypto_trim "$line")"
        [[ "$line" =~ ^(ssh-ed25519|ssh-rsa)[[:space:]]+([A-Za-z0-9+/]+={0,2})([[:space:]]+(.*))?$ ]] || continue
        key_type="${BASH_REMATCH[1]}"
        key_data="${BASH_REMATCH[2]}"
        comment="${BASH_REMATCH[4]:-}"
        recipient="${key_type} ${key_data}"
        [[ -z "${seen[$recipient]+x}" ]] || continue
        if ! backup_parse_archive_policy "crypto:${recipient}" || ! backup_validate_age_recipients; then
            continue
        fi
        seen["$recipient"]=1
        recipients+=("$recipient")
        comment="$(printf '%s' "$comment" | LC_ALL=C tr -d '\000-\010\013\014\016-\037\177')"
        if [[ -n "$comment" ]]; then
            printf -v label '%s · %s' "$(backup_crypto_short_recipient "$recipient")" "${comment:0:48}"
        else
            label="$(backup_crypto_short_recipient "$recipient")"
        fi
        labels+=("$label")
    done < "$authorized_keys_file"

    if ((${#recipients[@]} == 0)); then
        echo "Поддерживаемые ключи ssh-ed25519 и ssh-rsa не найдены."
        echo "Строки с параметрами перед ключом в этом меню не используются."
        backup_crypto_wait
        return 1
    fi

    echo "Выберите ключ. Приватная часть должна быть сохранена на вашем компьютере."
    labels+=("Отмена")
    menu_height="$(backup_crypto_menu_height)"
    vertical_menu "current" 2 "$menu_height" 62 "${labels[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#recipients[@]})); then
        return 1
    fi
    printf -v "$result_var" '%s' "${recipients[$choice]}"
}

backup_crypto_verify_ssh_recipient_ownership() (
    local recipient="$1"
    local temp_dir private_key_file line expected_end="" derived_public_key
    local derived_type derived_data
    local input_started=0 input_cancelled=0 invalid_format=0 key_complete=0 typographic_dash=0

    if ! command -v ssh-keygen >/dev/null 2>&1; then
        clear
        echo -e "Не найдена команда ${LRED}ssh-keygen${WHITE}. Проверить SSH-ключ невозможно."
        backup_crypto_wait
        return 1
    fi

    temp_dir="$(mktemp -d /run/rish-ssh-key-check.XXXXXX)" || {
        clear
        echo -e "Не удалось ${LRED}подготовить временный файл${WHITE} для проверки SSH-ключа."
        backup_crypto_wait
        return 1
    }
    if ! chmod 700 "$temp_dir"; then
        rm -rf -- "$temp_dir"
        clear
        echo -e "Не удалось ${LRED}защитить временный файл${WHITE} для проверки SSH-ключа."
        backup_crypto_wait
        return 1
    fi
    trap 'rm -rf -- "$temp_dir"' EXIT
    umask 077
    private_key_file="${temp_dir}/private-ssh-key"
    : > "$private_key_file"

    clear
    echo "Подтверждение владения SSH-ключом"
    echo -e "Выбранный публичный ключ: ${GREEN}$(backup_crypto_short_recipient "$recipient")${WHITE}"
    echo
    echo "Вставьте соответствующий приватный SSH-ключ целиком, начиная со строки BEGIN."
    echo "Вставляемый блок не скрывается и будет виден на экране."
    echo "Ввод завершится после строки END и перевода строки за ней."
    echo "Если ключ защищён паролем, ssh-keygen попросит его после вставки."
    echo "Для отмены нажмите Enter на пустой строке."
    echo

    while IFS= read -r line; do
        if [[ "$typographic_dash" -eq 1 ]]; then
            backup_crypto_line_is_key_end "$line" ssh && break
            [[ -z "$line" ]] && break
            continue
        fi
        if backup_crypto_has_typographic_dash "$line"; then
            typographic_dash=1
            backup_crypto_line_is_key_end "$line" ssh && break
            continue
        fi
        if [[ -z "$line" ]]; then
            if [[ "$input_started" -eq 0 ]]; then
                input_cancelled=1
            fi
            break
        fi
        if [[ "$input_started" -eq 0 ]]; then
            case "$line" in
                "-----BEGIN OPENSSH PRIVATE KEY-----") expected_end="-----END OPENSSH PRIVATE KEY-----" ;;
                "-----BEGIN RSA PRIVATE KEY-----") expected_end="-----END RSA PRIVATE KEY-----" ;;
                "-----BEGIN PRIVATE KEY-----") expected_end="-----END PRIVATE KEY-----" ;;
                "-----BEGIN ENCRYPTED PRIVATE KEY-----") expected_end="-----END ENCRYPTED PRIVATE KEY-----" ;;
                *) invalid_format=1; break ;;
            esac
            input_started=1
        fi
        printf '%s\n' "$line" >> "$private_key_file"
        if [[ "$line" == "$expected_end" ]]; then
            key_complete=1
            break
        fi
    done

    if [[ "$typographic_dash" -eq 1 ]]; then
        backup_crypto_warn_typographic_dash
        echo "Настройка не изменена."
        backup_crypto_wait
        return 1
    fi
    if [[ "$input_cancelled" -eq 1 ]]; then
        clear
        echo -e "Проверка SSH-ключа ${YELLOW}отменена${WHITE}. Настройка не изменена."
        backup_crypto_wait
        return 1
    fi
    if [[ "$invalid_format" -eq 1 ]]; then
        clear
        echo -e "Вставленный текст ${LRED}не является${WHITE} приватным SSH-ключом."
        echo "Настройка не изменена."
        backup_crypto_wait
        return 1
    fi
    if [[ "$key_complete" -ne 1 ]]; then
        clear
        echo -e "Приватный SSH-ключ вставлен ${LRED}не полностью${WHITE}."
        echo "Настройка не изменена."
        backup_crypto_wait
        return 1
    fi

    echo
    echo "Проверяем соответствие приватного и публичного SSH-ключей."
    if ! derived_public_key="$(LC_ALL=C ssh-keygen -y -f "$private_key_file")"; then
        clear
        echo -e "Не удалось ${LRED}прочитать приватный SSH-ключ${WHITE}."
        echo "Проверьте формат ключа и пароль. Настройка не изменена."
        backup_crypto_wait
        return 1
    fi
    read -r derived_type derived_data _ <<< "$derived_public_key"
    if [[ "${derived_type} ${derived_data}" != "$recipient" ]]; then
        clear
        echo -e "Приватный SSH-ключ ${LRED}не соответствует${WHITE} выбранному публичному ключу."
        echo "Настройка не изменена."
        backup_crypto_wait
        return 1
    fi

    clear
    echo -e "Владение SSH-ключом ${GREEN}подтверждено${WHITE}."
    return 0
)

backup_crypto_choose_recipient_index() {
    local result_var="$1"
    shift
    local -a recipients=("$@") labels=()
    local recipient choice index=0

    if ((${#recipients[@]} == 1)); then
        printf -v "$result_var" '0'
        return 0
    fi
    clear
    echo "Выберите ключ:"
    echo
    for recipient in "${recipients[@]}"; do
        if ((index == 0)); then
            labels+=("Основной: $(backup_crypto_short_recipient "$recipient")")
        else
            labels+=("Запасной: $(backup_crypto_short_recipient "$recipient")")
        fi
        index=$((index + 1))
    done
    labels+=("Отмена")
    vertical_menu "current" 2 0 42 "${labels[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#recipients[@]})); then
        return 1
    fi
    printf -v "$result_var" '%s' "$choice"
}

draw_backup_action_connector() {
    local from_x="$1"
    local to_x="$2"
    local row="$3"
    local length

    length=$((to_x - from_x))
    ((length > 1)) || return 0
    cursor_to "$row" "$from_x"
    printf '├'
    repl '─' "$((length - 1))"
}

BACKUP_COPIED_POLICY=""
BACKUP_COPIED_SOURCE=""

backup_crypto_choose_policy_from_site() {
    local current_user="$1"
    local current_target="$2"
    local user target type db _remote policy _exclude normalized_policy details key_label label
    local choice index key_count set_number next_set_number=1 menu_height
    local target_width=0 details_width=0
    local -a labels=() source_users=() source_targets=() source_types=()
    local -a source_policies=() source_key_labels=() source_set_numbers=()
    local -A set_number_by_policy=() valid_policy_by_value=()

    BACKUP_COPIED_POLICY=""
    BACKUP_COPIED_SOURCE=""

    while IFS=';' read -r user target type db _remote policy _exclude || [[ -n "$user" ]]; do
        [[ -n "$user" && -n "$target" && "$user" != \#* ]] || continue
        type="$(backup_crypto_trim "$type")"
        [[ "${type,,}" == "site" ]] || continue
        [[ "$user" == "$current_user" && "$target" == "$current_target" ]] && continue
        backup_parse_archive_policy "$policy" || continue
        [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]] || continue

        normalized_policy="$(backup_crypto_policy_value "${BACKUP_AGE_RECIPIENTS[@]}")"
        if [[ -z "${valid_policy_by_value[$normalized_policy]+x}" ]]; then
            if backup_validate_age_recipients; then
                valid_policy_by_value["$normalized_policy"]=1
            else
                valid_policy_by_value["$normalized_policy"]=0
            fi
        fi
        [[ "${valid_policy_by_value[$normalized_policy]}" -eq 1 ]] || continue
        if [[ -z "${set_number_by_policy[$normalized_policy]+x}" ]]; then
            set_number_by_policy["$normalized_policy"]="$next_set_number"
            next_set_number=$((next_set_number + 1))
        fi
        set_number="${set_number_by_policy[$normalized_policy]}"
        key_count="${#BACKUP_AGE_RECIPIENTS[@]}"
        if ((key_count == 1)); then
            key_label="1 ключ "
        else
            key_label="${key_count} ключа"
        fi
        details="(${user}, ${type})"

        source_users+=("$user")
        source_targets+=("$target")
        source_types+=("$type")
        source_policies+=("$normalized_policy")
        source_key_labels+=("$key_label")
        source_set_numbers+=("$set_number")
        ((${#target} > target_width)) && target_width=${#target}
        ((${#details} > details_width)) && details_width=${#details}
        if ((${#source_targets[@]} >= 247)); then
            break
        fi
    done < "$backupall2"

    clear
    echo "Скопировать публичные ключи с другого сайта"
    echo
    if ((${#source_targets[@]} == 0)); then
        echo -e "В списке ${YELLOW}нет других сайтов${WHITE} с настроенным шифрованием."
        backup_crypto_wait
        return 1
    fi

    for index in "${!source_targets[@]}"; do
        details="(${source_users[$index]}, ${source_types[$index]})"
        printf -v label '%-*s  %-*s  %s · набор #%s' \
            "$target_width" "${source_targets[$index]}" \
            "$details_width" "$details" \
            "${source_key_labels[$index]}" "${source_set_numbers[$index]}"
        labels+=("$label")
    done
    labels+=("Отмена")

    echo "Выберите сайт-источник:"
    menu_height="$(backup_crypto_menu_height)"
    vertical_menu "current" 2 "$menu_height" 54 "${labels[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#source_targets[@]})); then
        return 1
    fi

    BACKUP_COPIED_POLICY="${source_policies[$choice]}"
    BACKUP_COPIED_SOURCE="${source_targets[$choice]} (${source_users[$choice]})"
    return 0
}

backup_crypto_object_actions() {
    local line_no="$1"
    local user="$2"
    local target="$3"
    local type="$4"
    local policy="$5"
    local selected_row="$6"
    local menu_right_x="$7"
    local action_x="$8"
    local mode choice action new_recipient selected_index other_index new_policy current_policy
    local -a recipients=() labels=() actions=()

    if backup_parse_archive_policy "$policy"; then
        mode="$BACKUP_ARCHIVE_MODE"
        if [[ "$mode" == "crypto" ]] && ! backup_validate_age_recipients; then
            mode="invalid"
        else
            recipients=("${BACKUP_AGE_RECIPIENTS[@]}")
        fi
    else
        mode="invalid"
    fi

    labels+=("Инфо")
    actions+=("info")
    case "$mode" in
        plain)
            labels+=("Создать ключ age и включить шифрование" "Добавить существующий публичный ключ age" "Включить шифрование с публичным SSH-ключом" "Скопировать публичные ключи с другого сайта")
            actions+=("create" "add" "add_ssh" "copy_from_site")
            ;;
        disabled)
            labels+=("Создать ключ age и включить шифрование" "Включить с существующим публичным ключом age" "Включить с публичным SSH-ключом" "Скопировать публичные ключи с другого сайта")
            actions+=("create" "add" "add_ssh" "copy_from_site")
            ;;
        crypto)
            if ((${#recipients[@]} < 2)); then
                labels+=("Создать запасной ключ age" "Добавить запасной публичный ключ age" "Добавить запасной публичный SSH-ключ")
                actions+=("create_spare" "add_spare" "add_spare_ssh")
            fi
            labels+=("Заменить один публичный ключ")
            actions+=("reissue")
            labels+=("Скопировать публичные ключи с другого сайта")
            actions+=("copy_from_site")
            labels+=("Назначить эти ключи всем объектам пользователя ${user}")
            actions+=("apply_user")
            labels+=("Назначить эти ключи всем объектам сервера")
            actions+=("apply_server")
            if ((${#recipients[@]} > 1)); then
                labels+=("Удалить один публичный ключ")
                actions+=("remove_one")
            fi
            labels+=("Удалить ключи и отключить шифрование")
            actions+=("disable_crypto")
            ;;
        *)
            labels+=("Создать ключ age и исправить настройку" "Исправить существующим публичным ключом age" "Исправить публичным SSH-ключом" "Скопировать публичные ключи с другого сайта")
            actions+=("create" "add" "add_ssh" "copy_from_site")
            ;;
    esac
    labels+=("Назад")
    actions+=("back")

    selected_row=$((selected_row - 1))
    ((selected_row < 1)) && selected_row=1
    draw_backup_action_connector "$menu_right_x" "$action_x" "$((selected_row + 1))"
    vertical_menu "$selected_row" "$action_x" 0 30 "${labels[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#actions[@]})); then
        return 0
    fi
    action="${actions[$choice]}"

    case "$action" in
        info)
            backup_crypto_show_info "$user" "$target" "$type" "$policy"
            ;;
        create)
            if [[ "$mode" == "disabled" ]] && ! backup_crypto_confirm \
                "Включение зашифрованных бэкапов для ${GREEN}${target}${WHITE}" \
                "Одновременно будут включены резервное копирование и шифрование." \
                "Продолжить"; then
                return 0
            fi
            if backup_crypto_generate_identity "$user" "$target"; then
                new_policy="$(backup_crypto_policy_value "$BACKUP_GENERATED_RECIPIENT")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Шифрование для ${GREEN}${target}${WHITE} включено."
                    backup_crypto_wait
                fi
            fi
            ;;
        add)
            if [[ "$mode" == "disabled" ]] && ! backup_crypto_confirm \
                "Включение зашифрованных бэкапов для ${GREEN}${target}${WHITE}" \
                "Одновременно будут включены резервное копирование и шифрование." \
                "Продолжить"; then
                return 0
            fi
            if backup_crypto_read_recipient new_recipient; then
                new_policy="$(backup_crypto_policy_value "$new_recipient")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Шифрование для ${GREEN}${target}${WHITE} включено."
                    backup_crypto_wait
                fi
            fi
            ;;
        add_ssh)
            if [[ "$mode" == "disabled" ]] && ! backup_crypto_confirm \
                "Включение зашифрованных бэкапов для ${GREEN}${target}${WHITE}" \
                "Одновременно будут включены резервное копирование и шифрование." \
                "Продолжить"; then
                return 0
            fi
            if backup_crypto_choose_ssh_recipient new_recipient &&
                backup_crypto_verify_ssh_recipient_ownership "$new_recipient"; then
                new_policy="$(backup_crypto_policy_value "$new_recipient")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Шифрование для ${GREEN}${target}${WHITE} включено с публичным SSH-ключом."
                    backup_crypto_wait
                fi
            fi
            ;;
        copy_from_site)
            if ! backup_crypto_choose_policy_from_site "$user" "$target"; then
                return 0
            fi
            new_policy="$BACKUP_COPIED_POLICY"
            if [[ "$mode" == "crypto" ]]; then
                current_policy="$(backup_crypto_policy_value "${recipients[@]}")"
                if [[ "$new_policy" == "$current_policy" ]]; then
                    clear
                    echo -e "Для ${GREEN}${target}${WHITE} уже назначен тот же набор публичных ключей."
                    backup_crypto_wait
                    return 0
                fi
                if ! backup_crypto_confirm \
                    "Замена публичных ключей для ${GREEN}${target}${WHITE}" \
                    "Будут назначены публичные ключи сайта ${GREEN}${BACKUP_COPIED_SOURCE}${WHITE}.\n${YELLOW}Прежние приватные ключи${WHITE} потребуются для ранее созданных архивов." \
                    "Заменить ключи"; then
                    return 0
                fi
            elif [[ "$mode" == "disabled" ]] && ! backup_crypto_confirm \
                "Включение зашифрованных бэкапов для ${GREEN}${target}${WHITE}" \
                "Будут назначены публичные ключи сайта ${GREEN}${BACKUP_COPIED_SOURCE}${WHITE}.\nОдновременно будут включены резервное копирование и шифрование." \
                "Продолжить"; then
                return 0
            fi
            if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                clear
                echo "Публичные ключи скопированы:"
                echo
                echo -e "${GREEN}${BACKUP_COPIED_SOURCE}${WHITE}  →  ${GREEN}${target}${WHITE}"
                backup_crypto_wait
            fi
            ;;
        create_spare)
            if backup_crypto_generate_identity "$user" "$target"; then
                if [[ "$BACKUP_GENERATED_RECIPIENT" == "${recipients[0]}" ]]; then
                    echo -e "Созданный публичный ключ ${LRED}совпадает с основным${WHITE}."
                    backup_crypto_wait
                    return 1
                fi
                new_policy="$(backup_crypto_policy_value "${recipients[0]}" "$BACKUP_GENERATED_RECIPIENT")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Запасной ключ age для ${GREEN}${target}${WHITE} добавлен."
                    backup_crypto_wait
                fi
            fi
            ;;
        add_spare)
            if backup_crypto_read_recipient new_recipient; then
                if [[ "$new_recipient" == "${recipients[0]}" ]]; then
                    echo -e "Этот публичный ключ уже указан как ${LRED}основной${WHITE}."
                    backup_crypto_wait
                    return 1
                fi
                new_policy="$(backup_crypto_policy_value "${recipients[0]}" "$new_recipient")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Запасной публичный ключ для ${GREEN}${target}${WHITE} добавлен."
                    backup_crypto_wait
                fi
            fi
            ;;
        add_spare_ssh)
            if backup_crypto_choose_ssh_recipient new_recipient; then
                if [[ "$new_recipient" == "${recipients[0]}" ]]; then
                    echo -e "Этот публичный SSH-ключ уже указан как ${LRED}основной${WHITE}."
                    backup_crypto_wait
                    return 1
                fi
                if ! backup_crypto_verify_ssh_recipient_ownership "$new_recipient"; then
                    return 0
                fi
                new_policy="$(backup_crypto_policy_value "${recipients[0]}" "$new_recipient")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Запасной публичный SSH-ключ для ${GREEN}${target}${WHITE} добавлен."
                    backup_crypto_wait
                fi
            fi
            ;;
        reissue)
            if ! backup_crypto_choose_recipient_index selected_index "${recipients[@]}"; then
                return 0
            fi
            if [[ "${recipients[$selected_index]}" == ssh-* ]]; then
                if ! backup_crypto_choose_ssh_recipient new_recipient; then
                    return 0
                fi
                if [[ "$new_recipient" == "${recipients[$selected_index]}" ]]; then
                    clear
                    echo -e "Для ${GREEN}${target}${WHITE} уже назначен этот публичный SSH-ключ."
                    backup_crypto_wait
                    return 0
                fi
                if ((${#recipients[@]} > 1)); then
                    other_index=$((1 - selected_index))
                    if [[ "$new_recipient" == "${recipients[$other_index]}" ]]; then
                        clear
                        echo -e "Этот публичный SSH-ключ уже назначен объекту ${GREEN}${target}${WHITE}."
                        backup_crypto_wait
                        return 0
                    fi
                fi
                if ! backup_crypto_confirm \
                    "Замена публичного SSH-ключа для ${GREEN}${target}${WHITE}" \
                    "Будет назначен другой готовый SSH-ключ из ${GREEN}/root/.ssh/authorized_keys${WHITE}.\n${YELLOW}Прежний приватный ключ${WHITE} потребуется для ранее созданных архивов." \
                    "Заменить SSH-ключ"; then
                    return 0
                fi
                if ! backup_crypto_verify_ssh_recipient_ownership "$new_recipient"; then
                    return 0
                fi
                recipients[selected_index]="$new_recipient"
                new_policy="$(backup_crypto_policy_value "${recipients[@]}")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Публичный SSH-ключ для ${GREEN}${target}${WHITE} заменён для будущих бэкапов."
                    backup_crypto_wait
                fi
                return 0
            fi
            if ! backup_crypto_confirm \
                "Замена публичного ключа age для ${GREEN}${target}${WHITE}" \
                "${YELLOW}Старый приватный ключ${WHITE} потребуется для ранее созданных архивов.\nНе удаляйте его, пока старые копии не выйдут из срока хранения." \
                "Создать новый ключ age"; then
                return 0
            fi
            if backup_crypto_generate_identity "$user" "$target"; then
                recipients[selected_index]="$BACKUP_GENERATED_RECIPIENT"
                new_policy="$(backup_crypto_policy_value "${recipients[@]}")"
                if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                    echo -e "Публичный ключ age для ${GREEN}${target}${WHITE} заменён для будущих бэкапов."
                    backup_crypto_wait
                fi
            fi
            ;;
        apply_user)
            new_policy="$(backup_crypto_policy_value "${recipients[@]}")"
            backup_crypto_apply_policy_scope "user" "$user" "$new_policy"
            ;;
        apply_server)
            new_policy="$(backup_crypto_policy_value "${recipients[@]}")"
            backup_crypto_apply_policy_scope "server" "$user" "$new_policy"
            ;;
        remove_one)
            if ! backup_crypto_choose_recipient_index selected_index "${recipients[@]}"; then
                return 0
            fi
            if ! backup_crypto_confirm \
                "Удаление публичного ключа для ${GREEN}${target}${WHITE}" \
                "Старые архивы не изменятся. Убедитесь, что оставшийся ключ сохранён и проверен." \
                "Удалить публичный ключ"; then
                return 0
            fi
            if ((selected_index == 0)); then
                new_policy="$(backup_crypto_policy_value "${recipients[1]}")"
            else
                new_policy="$(backup_crypto_policy_value "${recipients[0]}")"
            fi
            if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                echo -e "Публичный ключ для ${GREEN}${target}${WHITE} удалён из настройки."
                backup_crypto_wait
            fi
            ;;
        disable_crypto)
            if backup_crypto_confirm \
                "Удаление ключей шифрования для ${GREEN}${target}${WHITE}" \
                "${YELLOW}Новые резервные копии${WHITE} будут сохраняться без шифрования.\nСуществующие зашифрованные архивы не изменятся." \
                "Удалить ключи"; then
                if backup_crypto_apply_policy "$line_no" "yes"; then
                    echo -e "Шифрование для ${YELLOW}${target}${WHITE} отключено."
                    backup_crypto_wait
                fi
            fi
            ;;
        back)
            return 0
            ;;
    esac
}

backup_crypto_management_menu() {
    local default_index=0
    local menu_height choice line_no user target type db _remote policy _exclude status label details
    local target_width details_width index normalized_policy key_count ssh_key_count key_type recipient
    local menu_y menu_right_x action_x selected_row
    local -a labels=() line_numbers=() users=() targets=() types=() policies=() statuses=()
    local -A policy_validity=()

    if ! backup_crypto_available; then
        clear
        echo -e "Команда ${YELLOW}age не установлена${WHITE}. Управление шифрованием недоступно."
        backup_crypto_wait
        return 1
    fi

    while true; do
        labels=()
        line_numbers=()
        users=()
        targets=()
        types=()
        policies=()
        statuses=()
        policy_validity=()
        target_width=0
        details_width=0
        line_no=0

        while IFS=';' read -r user target type db _remote policy _exclude || [[ -n "$user" ]]; do
            line_no=$((line_no + 1))
            [[ -n "$user" && -n "$target" && "$user" != \#* ]] || continue
            if backup_parse_archive_policy "$policy"; then
                case "$BACKUP_ARCHIVE_MODE" in
                    plain) status="без шифрования" ;;
                    disabled) status="бэкап отключён" ;;
                    crypto)
                        normalized_policy="$(backup_crypto_policy_value "${BACKUP_AGE_RECIPIENTS[@]}")"
                        if [[ -z "${policy_validity[$normalized_policy]+x}" ]]; then
                            if backup_validate_age_recipients; then
                                policy_validity["$normalized_policy"]=1
                            else
                                policy_validity["$normalized_policy"]=0
                            fi
                        fi
                        if [[ "${policy_validity[$normalized_policy]}" -eq 1 ]]; then
                            key_count="${#BACKUP_AGE_RECIPIENTS[@]}"
                            ssh_key_count=0
                            for recipient in "${BACKUP_AGE_RECIPIENTS[@]}"; do
                                [[ "$recipient" == ssh-* ]] && ssh_key_count=$((ssh_key_count + 1))
                            done
                            if ((ssh_key_count == 0)); then
                                key_type="age"
                            elif ((ssh_key_count == key_count)); then
                                key_type="SSH"
                            else
                                key_type="age + SSH"
                            fi
                            status="шифрование · ${key_count} ключ"
                            ((key_count == 2)) && status+="а"
                            status+=" ${key_type}"
                        else
                            status="ошибка настройки"
                        fi
                        ;;
                esac
            else
                status="ошибка настройки"
            fi
            type="${type:-object}"
            details="(${user}, ${type})"
            line_numbers+=("$line_no")
            users+=("$user")
            targets+=("$target")
            types+=("$type")
            policies+=("$policy")
            statuses+=("$status")
            ((${#target} > target_width)) && target_width=${#target}
            ((${#details} > details_width)) && details_width=${#details}
            if ((${#targets[@]} >= 247)); then
                break
            fi
        done < "$backupall2"

        for index in "${!targets[@]}"; do
            details="(${users[$index]}, ${types[$index]})"
            printf -v label '%-*s  %-*s  %s' \
                "$target_width" "${targets[$index]}" \
                "$details_width" "$details" \
                "${statuses[$index]}"
            labels+=("$label")
        done

        clear
        echo "Управление шифрованием резервных копий"
        echo -e "Список: ${GREEN}${backupall2}${WHITE}"
        echo -e "Утилита шифрования age: ${GREEN}установлена${WHITE}"
        echo
        if ((${#labels[@]} == 0)); then
            echo -e "В списке ${YELLOW}нет объектов${WHITE} для резервного копирования."
            backup_crypto_wait
            return 0
        fi
        labels+=("Назад")
        menu_height="$(backup_crypto_menu_height)"
        vertical_menu "current_noclear" 2 "$menu_height" 48 "default=${default_index}" "${labels[@]}"
        choice=$?
        menu_y="$VERTICAL_MENU_LAST_Y"
        menu_right_x="$VERTICAL_MENU_LAST_RIGHT_X"
        action_x="$(vertical_menu_next_x 2)"
        selected_row=$((menu_y + VERTICAL_MENU_LAST_VISIBLE_SELECTED + 1))

        if ((choice == 255 || choice >= ${#line_numbers[@]})); then
            return 0
        fi
        default_index="$choice"
        backup_crypto_object_actions \
            "${line_numbers[$choice]}" \
            "${users[$choice]}" \
            "${targets[$choice]}" \
            "${types[$choice]}" \
            "${policies[$choice]}" \
            "$selected_row" \
            "$menu_right_x" \
            "$action_x"
    done
}

declare -A CACHE_READY
declare -A CACHE_SITES
declare -A CACHE_SNAPSHOT_META

progress_line_stderr() {
    local row="$1"
    local col="$2"
    local text="$3"
    printf '%s' "${ESC}[${row};${col}H" >&2
    printf '%b' "$text" >&2
    printf '%s' "${ESC}[K" >&2
}

ensure_remote_index() {
    local remote_name="$1"
    local status_row="${2:-}"
    local status_col="${3:-1}"
    local rel_path user_name rest_path date_dir file_name archive_base site_name site_cache_key site_prefix
    local ts_part date_part time_part label pair_key archive_kind encrypted has_sql snapshot_key
    local is_completion_part part_number archive_key part_key part_count
    local processed_files=0 progress_step=50
    local -a sorted_sites labels_for_site
    local -A seen_users seen_user_dates seen_sites seen_site_labels snapshot_meta
    local -A snapshot_user snapshot_date snapshot_site snapshot_ts snapshot_encrypted snapshot_has_tar snapshot_has_sql snapshot_complete
    local -A archive_part_counts seen_archive_parts

    if [ "${CACHE_READY[$remote_name]:-0}" = "1" ]; then
        return 0
    fi

    if [ -n "$status_row" ]; then
        progress_line_stderr "$status_row" "$status_col" "Сканирование ${YELLOW}${remote_name}${WHITE}: получение списка файлов..."
    fi

    while IFS= read -r rel_path; do
        [ -z "$rel_path" ] && continue
        processed_files=$((processed_files + 1))

        user_name="${rel_path%%/*}"
        [ -z "$user_name" ] && continue
        rest_path="${rel_path#*/}"
        [ "$rest_path" = "$rel_path" ] && continue

        date_dir="${rest_path%%/*}"
        [ -z "$date_dir" ] && continue
        file_name="${rest_path#*/}"
        [ "$file_name" = "$rest_path" ] && continue
        [[ -n "$file_name" && "$file_name" != */* ]] || continue

        seen_users["$user_name"]=1
        seen_user_dates["$user_name|$date_dir"]=1
        if [ -n "$status_row" ] && (( processed_files == 1 || processed_files % progress_step == 0 )); then
            progress_line_stderr "$status_row" "$status_col" "Сканирование ${YELLOW}${remote_name}${WHITE}: обработано файлов ${YELLOW}${processed_files}${WHITE}, пользователей ${YELLOW}${#seen_users[@]}${WHITE}, дат ${YELLOW}${#seen_user_dates[@]}${WHITE}, найдено сайтов ${YELLOW}${#seen_sites[@]}${WHITE}"
        fi

        archive_kind="full"
        encrypted=0
        is_completion_part=0
        [[ "$file_name" =~ ^(.+)\.(tar|sql)\.gz(\.age)?-part-([0-9]+)(\.end)?$ ]] || continue
        archive_base="${BASH_REMATCH[1]}"
        [[ "${BASH_REMATCH[2]}" == sql ]] && archive_kind=sql
        [[ -n "${BASH_REMATCH[3]}" ]] && encrypted=1
        part_number="${BASH_REMATCH[4]}"
        if [[ -n "${BASH_REMATCH[5]}" ]]; then
            is_completion_part=1
        fi

        archive_key="${user_name}|${date_dir}|${archive_base}|${archive_kind}|${encrypted}"
        part_key="${archive_key}|${part_number}"
        # Обычная и завершающая .end с одним номером — одна логическая часть.
        if [[ -z "${seen_archive_parts[$part_key]:-}" ]]; then
            seen_archive_parts["$part_key"]=1
            archive_part_counts["$archive_key"]=$(( ${archive_part_counts[$archive_key]:-0} + 1 ))
        fi

        if [[ "$archive_base" =~ ^(.+)_(${BACKUP_SNAPSHOT_TIME_PATTERN})$ ]]; then
            site_name="${BASH_REMATCH[1]}"
            ts_part="${BASH_REMATCH[2]}"
        else
            site_name="$archive_base"
            date_part="$date_dir"
            if [[ "$date_part" =~ ^([0-9]{4})\.([0-9]{2})\.([0-9]{2})$ ]]; then
                date_part="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
            fi
            ts_part="${date_part}_00-00"
        fi

        snapshot_key="${user_name}|${date_dir}|${site_name}|${ts_part}|${encrypted}"
        if [[ "$is_completion_part" -eq 1 ]]; then
            snapshot_complete["$snapshot_key|$archive_kind"]=1
        fi
        [[ "$part_number" == 00 || "$part_number" == 001 ]] || continue
        snapshot_user["$snapshot_key"]="$user_name"
        snapshot_date["$snapshot_key"]="$date_dir"
        snapshot_site["$snapshot_key"]="$site_name"
        snapshot_ts["$snapshot_key"]="$ts_part"
        snapshot_encrypted["$snapshot_key"]="$encrypted"
        if [[ "$archive_kind" == "sql" ]]; then
            snapshot_has_sql["$snapshot_key"]=1
        else
            snapshot_has_tar["$snapshot_key"]=1
        fi
    done < <(
        rclone lsf -R --max-depth 3 --files-only \
            --include "*.tar.gz-part-*" \
            --include "*.sql.gz-part-*" \
            --include "*.tar.gz.age-part-*" \
            --include "*.sql.gz.age-part-*" \
            --fast-list "${remote_name}:${server}/" 2>/dev/null
    )
    if [ -n "$status_row" ]; then
        progress_line_stderr "$status_row" "$status_col" "Сканирование ${YELLOW}${remote_name}${WHITE} завершено: обработано файлов ${YELLOW}${processed_files}${WHITE}, пользователей ${YELLOW}${#seen_users[@]}${WHITE}, дат ${YELLOW}${#seen_user_dates[@]}${WHITE}, найдено сайтов ${YELLOW}${#seen_sites[@]}${WHITE}"
    fi

    for snapshot_key in "${!snapshot_site[@]}"; do
        site_name="${snapshot_site[$snapshot_key]}"
        ts_part="${snapshot_ts[$snapshot_key]}"
        encrypted="${snapshot_encrypted[$snapshot_key]}"
        has_sql="${snapshot_has_sql[$snapshot_key]:-0}"
        if [[ "${snapshot_has_tar[$snapshot_key]:-0}" == 1 &&
              "${snapshot_complete["$snapshot_key|full"]:-0}" == 1 ]]; then
            archive_kind=full
        elif [[ "$has_sql" == 1 && "${snapshot_complete["$snapshot_key|sql"]:-0}" == 1 ]]; then
            archive_kind=sql
            has_sql=0
        else
            continue
        fi
        seen_sites["${snapshot_user[$snapshot_key]}|$site_name"]=1
        date_part="${ts_part%%_*}"
        time_part="${ts_part##*_}"
        if [[ "$time_part" =~ ^([0-9]{2})-([0-9]{2})-([0-9]{2})-([0-9]{9})$ ]]; then
            label="${date_part} ${BASH_REMATCH[1]}:${BASH_REMATCH[2]}:${BASH_REMATCH[3]}.${BASH_REMATCH[4]}"
        else
            label="${date_part} ${time_part//-/:}"
        fi
        if [[ "$archive_kind" == sql ]]; then
            label="${label} [SQL]"
        fi
        if [[ "$encrypted" == "1" ]]; then
            label="${label} [шифр]"
        fi
        archive_key="${snapshot_user[$snapshot_key]}|${snapshot_date[$snapshot_key]}|${site_name}_${ts_part}|${archive_kind}|${encrypted}"
        part_count="${archive_part_counts[$archive_key]:-0}"
        if ((part_count == 0)); then
            # Как при восстановлении: старое имя используем, если нового нет.
            archive_key="${snapshot_user[$snapshot_key]}|${snapshot_date[$snapshot_key]}|${site_name}|${archive_kind}|${encrypted}"
            part_count="${archive_part_counts[$archive_key]:-0}"
        fi
        label="${label} [ok] (${part_count})"
        pair_key="${snapshot_user[$snapshot_key]}|${site_name}|${label}"
        if [ -z "${seen_site_labels[$pair_key]:-}" ]; then
            seen_site_labels["$pair_key"]=1
            snapshot_meta["$pair_key"]="${snapshot_user[$snapshot_key]};${snapshot_date[$snapshot_key]};${site_name};${ts_part};${archive_kind};${encrypted};${has_sql}"
        fi
    done

    CACHE_SITES["$remote_name"]=""
    if [ "${#seen_sites[@]}" -eq 0 ]; then
        CACHE_READY["$remote_name"]=1
        return 0
    fi

    mapfile -t sorted_sites < <(printf '%s\n' "${!seen_sites[@]}" | LC_ALL=C sort)
    CACHE_SITES["$remote_name"]="$(printf '%s\n' "${sorted_sites[@]}")"

    for site_cache_key in "${sorted_sites[@]}"; do
        user_name="${site_cache_key%%|*}"
        site_name="${site_cache_key#*|}"
        site_prefix="${user_name}|${site_name}|"
        mapfile -t labels_for_site < <(
            for pair_key in "${!seen_site_labels[@]}"; do
                if [[ "$pair_key" == "${site_prefix}"* ]]; then
                    printf '%s\n' "${pair_key#"${site_prefix}"}"
                fi
            done | sort -r
        )
        if [ "${#labels_for_site[@]}" -gt 0 ]; then
            for label in "${labels_for_site[@]}"; do
                pair_key="${user_name}|${site_name}|${label}"
                CACHE_SNAPSHOT_META["$remote_name|$user_name|$site_name|$label"]="${snapshot_meta[$pair_key]}"
            done
        fi
    done

    CACHE_READY["$remote_name"]=1
}

collect_sites_for_remote() {
    local remote_name="$1"
    local site_name user_name site_cache_key
    local sites_blob
    sites_blob="${CACHE_SITES[$remote_name]:-}"
    if [ -z "$sites_blob" ]; then
        return 0
    fi

    while IFS= read -r site_cache_key; do
        [ -z "$site_cache_key" ] && continue
        user_name="${site_cache_key%%|*}"
        site_name="${site_cache_key#*|}"
        printf '%s|%s\n' "$site_name" "$user_name"
    done <<< "$sites_blob"
}

collect_snapshots_for_site() {
    local remote_name="$1"
    local site_name="$2"
    local _user_name="$3"
    local archive_kind_filter="${4:-}"
    local key prefix label metadata
    local -a metadata_fields=()
    local -A seen_labels

    prefix="${remote_name}|${_user_name}|${site_name}|"
    for key in "${!CACHE_SNAPSHOT_META[@]}"; do
        if [[ "$key" == "${prefix}"* ]]; then
            label="${key#"${prefix}"}"
            [ -n "$label" ] && seen_labels["$label"]=1
        fi
    done

    if [ "${#seen_labels[@]}" -eq 0 ]; then
        return 0
    fi

    while IFS= read -r label; do
        [ -z "$label" ] && continue
        metadata="${CACHE_SNAPSHOT_META["$remote_name|$_user_name|$site_name|$label"]}"
        if [[ -n "$archive_kind_filter" ]]; then
            IFS=';' read -r -a metadata_fields <<< "$metadata"
            [[ "${metadata_fields[4]:-}" == "$archive_kind_filter" ]] || continue
        fi
        printf '%s|%s\n' "$label" "$metadata"
    done < <(printf '%s\n' "${!seen_labels[@]}" | sort -r)
}

download_site_snapshot_archive() {
    local remote_name="$1"
    local user_name="$2"
    local date_dir="$3"
    local site_name="$4"
    local ts_part="$5"
    local status_row="$6"
    local archive_kind="${7:-full}"
    local encrypted="${8:-0}"
    local has_sql="${9:-0}"
    local tmp_dir target_dir archive_extension age_suffix archive_filename
    local download_filename download_sql_filename
    local legacy_filename="" sql_filename="" assembled_archive="" assembled_sql=""
    local target_archive="" target_sql="" staged_archive="" staged_sql=""
    local archive_combined=0
    local -a include_opts

    combine_downloaded_parts() {
        local source_prefix="$1"
        local output_file="$2"
        local require_completion="${3:-0}"
        local part_prefix="${tmp_dir}/${source_prefix}-part-"
        local part_file normal_part expected_part
        local end_count=0
        local suffix_width=2 suffix_number=0
        local -a all_part_files=() part_files=()
        local -A completed_parts=()

        shopt -s nullglob
        all_part_files=("$part_prefix"*)
        shopt -u nullglob
        ((${#all_part_files[@]} > 0)) || return 1
        mapfile -t all_part_files < <(printf '%s\n' "${all_part_files[@]}" | LC_ALL=C sort -V)
        normal_part="${all_part_files[0]:-}"
        if [[ "${normal_part%.end}" == "${part_prefix}001" ]]; then
            suffix_width=3
            suffix_number=1
        fi
        for part_file in "${all_part_files[@]}"; do
            if [[ "$part_file" == *.end ]]; then
                normal_part="${part_file%.end}"
                completed_parts["$normal_part"]=1
                end_count=$((end_count + 1))
            fi
        done
        ((end_count <= 1 && end_count >= require_completion)) || return 1
        for part_file in "${all_part_files[@]}"; do
            if [[ "$part_file" != *.end && -n "${completed_parts[$part_file]+x}" ]]; then
                continue
            fi
            printf -v expected_part '%s%0*d' "$part_prefix" "$suffix_width" "$suffix_number"
            [[ "${part_file%.end}" == "$expected_part" ]] || return 1
            part_files+=("$part_file")
            suffix_number=$((suffix_number + 1))
        done
        ((${#part_files[@]} > 0)) || return 1
        if ((end_count == 1)) && [[ "${part_files[$((${#part_files[@]} - 1))]}" != *.end ]]; then
            return 1
        fi
        rm -f -- "$output_file"
        if ! mv -- "${part_files[0]}" "$output_file"; then
            rm -f -- "$output_file"
            return 1
        fi
        for part_file in "${part_files[@]:1}"; do
            if ! cat -- "$part_file" >> "$output_file"; then
                rm -f -- "$output_file"
                return 1
            fi
            if ! rm -f -- "$part_file"; then
                rm -f -- "$output_file"
                return 1
            fi
        done
        [[ -s "$output_file" ]]
    }

    if [ "$archive_kind" = "sql" ]; then
        archive_extension=".sql.gz"
    else
        archive_extension=".tar.gz"
    fi
    if [[ "$encrypted" == "1" ]]; then
        age_suffix=".age"
    else
        age_suffix=""
    fi

    tmp_dir="$(mktemp -d)" || return 1
    target_dir="$(pwd)"
    archive_filename="${site_name}_${ts_part}${archive_extension}${age_suffix}"
    download_filename="$archive_filename"
    assembled_archive="${tmp_dir}/${archive_filename}"

    cursor_to "$status_row" 1
    printf '\033[K'
    echo -e "Загрузка архива в ${GREEN}${target_dir}/${download_filename}${WHITE}"

    include_opts=(--max-depth 1 --include "${archive_filename}-part-*")
    if [ "$archive_kind" != "sql" ]; then
        legacy_filename="${site_name}.tar.gz${age_suffix}"
        include_opts+=(--include "${legacy_filename}-part-*")
        if [[ "$has_sql" == "1" ]]; then
            sql_filename="${site_name}_${ts_part}.sql.gz${age_suffix}"
            include_opts+=(--include "${sql_filename}-part-*")
        fi
    fi

    if ! rclone copy --progress --stats-one-line --stats=1s \
        "${remote_name}:${server}/${user_name}/${date_dir}/" "$tmp_dir/" \
        "${include_opts[@]}"; then
        printf '\033[1A\r\033[K'
        cursor_to "$status_row" 1
        printf '\033[K'
        echo -e "Не удалось ${LRED}скачать архив${WHITE} из удаленного хранилища."
        rm -rf "$tmp_dir"
        return 1
    fi
    printf '\033[1A\r\033[K'

    if combine_downloaded_parts "$archive_filename" "$assembled_archive" 1; then
        archive_combined=1
    elif [[ -n "$legacy_filename" ]]; then
        archive_filename="$legacy_filename"
        assembled_archive="${tmp_dir}/${archive_filename}"
        if combine_downloaded_parts "$archive_filename" "$assembled_archive" 1; then
            archive_combined=1
        fi
    fi
    if [[ "$archive_combined" -ne 1 || ! -s "$assembled_archive" ]]; then
        cursor_to "$status_row" 1
        printf '\033[K'
        echo -e "Не удалось ${LRED}найти или собрать части архива${WHITE} после скачивания."
        rm -rf "$tmp_dir"
        return 1
    fi

    if [[ "$archive_kind" != "sql" && "$has_sql" == "1" ]]; then
        assembled_sql="${tmp_dir}/${sql_filename}"
        if ! combine_downloaded_parts "$sql_filename" "$assembled_sql" || [[ ! -s "$assembled_sql" ]]; then
            cursor_to "$status_row" 1
            printf '\033[K'
            echo -e "Не удалось собрать ${LRED}соседний архив базы данных${WHITE}."
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    # Сохраняем исходное имя для восстановления сайта и базы данных.
    download_filename="$archive_filename"
    target_archive="${target_dir}/${download_filename}"
    if [[ -d "$target_archive" ]]; then
        echo -e "Путь назначения ${LRED}${target_archive}${WHITE} занят каталогом."
        rm -rf "$tmp_dir"
        return 1
    fi
    if [[ -n "$assembled_sql" ]]; then
        download_sql_filename="$sql_filename"
        target_sql="${target_dir}/${download_sql_filename}"
        if [[ -d "$target_sql" ]]; then
            echo -e "Путь назначения ${LRED}${target_sql}${WHITE} занят каталогом."
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    staged_archive="${target_dir}/.${download_filename}.rish-download.$$"
    if ! mv -f -- "$assembled_archive" "$staged_archive"; then
        echo -e "Не удалось сохранить скачанный архив в ${LRED}${target_dir}${WHITE}."
        rm -rf "$tmp_dir"
        return 1
    fi
    if [[ -n "$assembled_sql" ]]; then
        staged_sql="${target_dir}/.${download_sql_filename}.rish-download.$$"
        if ! mv -f -- "$assembled_sql" "$staged_sql"; then
            rm -f -- "$staged_archive"
            rm -rf "$tmp_dir"
            echo -e "Не удалось сохранить соседний архив базы в ${LRED}${target_dir}${WHITE}."
            return 1
        fi
    fi

    if [[ -n "$staged_sql" ]] && ! mv -f -- "$staged_sql" "$target_sql"; then
        rm -f -- "$staged_archive" "$staged_sql"
        rm -rf "$tmp_dir"
        echo -e "Не удалось опубликовать архив базы ${LRED}${download_sql_filename}${WHITE}."
        return 1
    fi
    if ! mv -f -- "$staged_archive" "$target_archive"; then
        rm -f -- "$staged_archive"
        rm -rf "$tmp_dir"
        echo -e "Не удалось опубликовать архив ${LRED}${download_filename}${WHITE}."
        return 1
    fi

    rm -rf "$tmp_dir"
    cursor_to "$status_row" 1
    printf '\033[K'
    echo -e "Архив ${GREEN}${download_filename}${WHITE} загружен в ${GREEN}${target_dir}${WHITE}"
    if [[ -n "$sql_filename" && "$has_sql" == "1" ]]; then
        printf '\033[1A\r\033[K'
        echo -e "Архив ${GREEN}${download_filename}${WHITE} и архив базы ${GREEN}${download_sql_filename}${WHITE}"
        echo -e "загружены в ${GREEN}${target_dir}${WHITE}"
    fi
    return 0
}

restore_backup_menu() {
    local restore_mode="${1:-download}"
    local target_hint="${2:-}"
    local snapshot_kind_filter=""
    local menu_start_row status_header_row remote_choice remote_exit_index
    local selected_remote selected_site selected_snapshot site_owner
    local site_line site_index
    local site_name_from_line site_user_from_line
    local snapshot_line snapshot_label snapshot_meta_line
    local right_x right_y snapshot_x snapshot_y
    local snapshot_meta snapshot_user snapshot_date snapshot_site snapshot_ts snapshot_kind snapshot_encrypted snapshot_has_sql status_row
    local remote_menu_y remote_menu_h snapshot_menu_y snapshot_menu_h
    local site_menu_y site_menu_x site_menu_h site_menu_w site_menu_drawn
    local -a remotes remote_menu site_entries sites site_owners site_menu snapshot_entries snapshots snapshot_menu
    local -A snapshot_map

    echo
    if [[ "$restore_mode" == "stream" ]]; then
        snapshot_kind_filter=full
        echo "Потоковое восстановление из удалённого бэкапа."
        if [[ -n "$target_hint" ]]; then
            echo -e "Предлагаемая папка назначения: ${GREEN}${target_hint}${WHITE}"
        else
            echo "Папка назначения будет выбрана после выбора копии."
        fi
    else
        echo -e "Загрузка будет выполнена в текущую директорию: ${GREEN}$(pwd)${WHITE}"
    fi
    menu_start_row=$(get_cursor_row)
    status_header_row=$((menu_start_row - 2))
    if [ "$status_header_row" -lt 1 ]; then
        status_header_row=1
    fi

    while true; do
        mapfile -t remotes < <(rclone listremotes 2>/dev/null | sed 's/:$//' | sort)
        if [ "${#remotes[@]}" -eq 0 ]; then
            echo -e "${LRED}Нет доступных подключений rclone.${WHITE}"
            return 1
        fi

        remote_menu=()
        for selected_remote in "${remotes[@]}"; do
            remote_menu+=("Открыть $selected_remote")
        done
        remote_menu+=("Выход")
        remote_exit_index=$(( ${#remote_menu[@]} - 1 ))

        cursor_to "$menu_start_row" 1
        vertical_menu "$menu_start_row" 1 12 5 "default=0" "${remote_menu[@]}"
        remote_choice=$?
        remote_menu_y="$VERTICAL_MENU_LAST_Y"
        remote_menu_h="$VERTICAL_MENU_LAST_HEIGHT"
        menu_start_row="$remote_menu_y"
        status_header_row=$((menu_start_row - 2))
        if [ "$status_header_row" -lt 1 ]; then
            status_header_row=1
        fi

        if [ "$remote_choice" -eq 255 ] || [ "$remote_choice" -eq "$remote_exit_index" ]; then
            clear_last_vertical_menu
            cursor_to "$menu_start_row" 1
            return 0
        fi

        selected_remote="${remotes[$remote_choice]}"
        right_x="$(vertical_menu_next_x 2)"
        right_y="$VERTICAL_MENU_LAST_Y"
        site_menu_drawn=0

        while true; do
            status_row=$((remote_menu_y + remote_menu_h + 1))

            if [ "$site_menu_drawn" -eq 1 ]; then
                clear_menu_rect "$site_menu_y" "$site_menu_x" "$site_menu_h" "$site_menu_w"
                site_menu_drawn=0
            fi

            if [ "${CACHE_READY[$selected_remote]:-0}" != "1" ]; then
                cursor_to "$status_row" 1
                printf '\033[K'
                echo -e "${YELLOW}Подготовка списка сайтов для ${selected_remote}...${WHITE}"
                cursor_blink_off
                ensure_remote_index "$selected_remote" "$status_row" "1"
                cursor_blink_on
            fi
            cursor_to "$status_row" 1
            printf '\033[K'
            mapfile -t site_entries < <(collect_sites_for_remote "$selected_remote")

            sites=()
            site_owners=()
            for site_line in "${site_entries[@]}"; do
                [ -z "$site_line" ] && continue
                site_name_from_line="${site_line%%|*}"
                site_user_from_line="${site_line#*|}"
                [ -z "$site_name_from_line" ] && continue
                if [[ "$restore_mode" == "stream" ]]; then
                    mapfile -t snapshot_entries < <(collect_snapshots_for_site \
                        "$selected_remote" "$site_name_from_line" "$site_user_from_line" "$snapshot_kind_filter")
                    ((${#snapshot_entries[@]} > 0)) || continue
                fi
                sites+=("$site_name_from_line")
                site_owners+=("$site_user_from_line")
            done

            cursor_to "$status_row" 1
            printf '\033[K'

            if [ "${#sites[@]}" -eq 0 ]; then
                cursor_to "$status_row" 1
                if [[ "$restore_mode" == "stream" ]]; then
                    echo -e "На ${YELLOW}${selected_remote}${WHITE} нет копий с файлами сайта для потокового восстановления."
                else
                    echo -e "${YELLOW}На ${selected_remote} нет архивов.${WHITE}"
                fi
                sleep 1
                cursor_to "$status_row" 1
                printf '\033[K'
                break
            fi

            site_menu=()
            for site_index in "${!sites[@]}"; do
                site_menu+=("${sites[$site_index]} (${site_owners[$site_index]})")
            done
            site_menu+=("Выход")

            vertical_menu "$right_y" "$right_x" 20 5 "default=0" "${site_menu[@]}"
            remote_choice=$?
            site_menu_y="$VERTICAL_MENU_LAST_Y"
            site_menu_x="$VERTICAL_MENU_LAST_X"
            site_menu_h="$VERTICAL_MENU_LAST_HEIGHT"
            site_menu_w="$VERTICAL_MENU_LAST_OUTER_WIDTH"
            right_y="$site_menu_y"
            remote_menu_y="$site_menu_y"
            menu_start_row="$remote_menu_y"
            status_header_row=$((menu_start_row - 2))
            if [ "$status_header_row" -lt 1 ]; then
                status_header_row=1
            fi
            site_menu_drawn=1
            if [ "$remote_choice" -eq 255 ] || [ "$remote_choice" -eq "${#sites[@]}" ]; then
                clear_last_vertical_menu
                site_menu_drawn=0
                break
            fi

            selected_site="${sites[$remote_choice]}"
            site_owner="${site_owners[$remote_choice]}"
            status_row=$((site_menu_y + site_menu_h + 1))
            if [ -z "$site_owner" ]; then
                cursor_to "$status_row" 1
                echo -e "${LRED}Не удалось определить пользователя для сайта ${selected_site}.${WHITE}"
                continue
            fi

            mapfile -t snapshot_entries < <(collect_snapshots_for_site \
                "$selected_remote" "$selected_site" "$site_owner" "$snapshot_kind_filter")
            snapshots=()
            snapshot_map=()
            for snapshot_line in "${snapshot_entries[@]}"; do
                [ -z "$snapshot_line" ] && continue
                snapshot_label="${snapshot_line%%|*}"
                snapshot_meta_line="${snapshot_line#*|}"
                [ -z "$snapshot_label" ] && continue
                snapshots+=("$snapshot_label")
                snapshot_map["$snapshot_label"]="$snapshot_meta_line"
            done

            if [ "${#snapshots[@]}" -eq 0 ]; then
                echo -e "${YELLOW}Для сайта ${selected_site} не найдено доступных дат.${WHITE}"
                continue
            fi

            snapshot_menu=()
            for selected_snapshot in "${snapshots[@]}"; do
                snapshot_menu+=("$selected_snapshot")
            done
            snapshot_menu+=("Назад")

            snapshot_x="$(vertical_menu_next_x 2)"
            snapshot_y="$VERTICAL_MENU_LAST_Y"
            vertical_menu "$snapshot_y" "$snapshot_x" 20 5 "default=0" "${snapshot_menu[@]}"
            remote_choice=$?
            snapshot_menu_y="$VERTICAL_MENU_LAST_Y"
            snapshot_menu_h="$VERTICAL_MENU_LAST_HEIGHT"
            site_menu_y="$snapshot_menu_y"
            right_y="$snapshot_menu_y"
            remote_menu_y="$snapshot_menu_y"
            menu_start_row="$remote_menu_y"
            status_header_row=$((menu_start_row - 2))
            if [ "$status_header_row" -lt 1 ]; then
                status_header_row=1
            fi
            status_row=$((snapshot_menu_y + snapshot_menu_h + 1))
            clear_last_vertical_menu

            if [ "$remote_choice" -eq 255 ] || [ "$remote_choice" -eq "${#snapshots[@]}" ]; then
                continue
            fi

            selected_snapshot="${snapshots[$remote_choice]}"
            snapshot_meta="${snapshot_map[$selected_snapshot]}"
            IFS=';' read -r snapshot_user snapshot_date snapshot_site snapshot_ts snapshot_kind snapshot_encrypted snapshot_has_sql <<< "$snapshot_meta"
            if [ -z "$snapshot_user" ] || [ -z "$snapshot_date" ] || [ -z "$snapshot_site" ] || [ -z "$snapshot_ts" ]; then
                cursor_to "$status_row" 1
                echo -e "${LRED}Не удалось разобрать выбранную копию.${WHITE}"
                continue
            fi

            if [ "$site_menu_drawn" -eq 1 ]; then
                clear_menu_rect "$site_menu_y" "$site_menu_x" "$site_menu_h" "$site_menu_w"
                site_menu_drawn=0
            fi

            if [[ "$restore_mode" == "stream" ]]; then
                clear
                bash /root/rish/archive.sh --restore-remote \
                    "$selected_remote" "$snapshot_user" "$snapshot_date" "$snapshot_site" "$snapshot_ts" \
                    "$snapshot_kind" "$snapshot_encrypted" "$snapshot_has_sql" "$target_hint"
                return $?
            fi
            download_site_snapshot_archive "$selected_remote" "$snapshot_user" "$snapshot_date" "$snapshot_site" "$snapshot_ts" "$status_header_row" "$snapshot_kind" "$snapshot_encrypted" "$snapshot_has_sql"
        done

        cursor_to "$menu_start_row" 1
    done
}

choose_backup_menu_item() {
    local result_var="$1"
    shift
    local offset=0 page_size=250 page_count choice has_done=0
    local -a page menu_options=(nomouse)

    if [[ "${1:-}" == --done ]]; then
        has_done=1
        menu_options=("default=0")
        shift
    fi

    while true; do
        # vertical_menu возвращает индекс через код выхода. Код 255 означает Esc.
        page=("${@:offset+1:page_size}")
        page_count=${#page[@]}
        if ((has_done)); then
            page=("Готово" "${page[@]}")
        fi
        ((offset == 0)) || page+=("Предыдущая страница")
        ((offset + page_count >= $#)) || page+=("Следующая страница")
        ((has_done)) || page+=("Отмена")
        vertical_menu "current" 2 12 5 "${menu_options[@]}" "${page[@]}"
        choice=$?
        if ((has_done && choice == 0)); then
            return 1
        fi
        if ((choice < page_count + has_done)); then
            printf -v "$result_var" '%d' "$((offset + choice - has_done))"
            return 0
        fi
        case "${page[choice]:-}" in
            "Предыдущая страница") offset=$((offset - page_size)) ;;
            "Следующая страница") offset=$((offset + page_size)) ;;
            *) return 1 ;;
        esac
    done
}

backup_list_remote_summary() {
    local list_file="$1" format="${2:-summary}"

    awk -F';' -v default_remote="${rclone_remote//\\/\\\\}" -v format="$format" '
        /^[[:space:]]*(#|$)/ || $1 == "" || $2 == "" { next }
        {
            remote = $5 ""
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", remote)
            if (remote == "") {
                remote = default_remote ""
                uses_default = 1
            }
            if (!(remote in seen)) {
                seen[remote] = 1
                remotes[++count] = remote
            }
        }
        END {
            if (format == "names") {
                if (count == 1 && remotes[1] == "") exit 2
                for (i = 1; i <= count; i++) {
                    if (remotes[i] != "") print remotes[i]
                }
                exit
            }
            if (!count) {
                print "нет объектов"
                exit
            }
            for (i = 1; i <= count; i++) {
                remote = remotes[i]
                if (uses_default && remote == (default_remote "")) {
                    remote = (remote == "" ? "по умолчанию не задано" : remote " по умолчанию")
                }
                if (format == "labels") {
                    print remote
                } else {
                    printf "%s%s", (i == 1 ? "" : ", "), remote
                }
            }
            if (format != "labels") print ""
        }
    ' < "$list_file"
}

select_backup_list() {
    local -n selected_list_ref="$1"
    local list_file list_name first_list_name remote_summary list_choice=0
    local -a list_menu=()

    if ((${#backup_lists[@]} > 1)); then
        first_list_name="${backup_lists[0]##*/}"
        for list_file in "${backup_lists[@]}"; do
            list_name="${list_file##*/}"
            # Основной список может иметь то же имя в другом каталоге.
            if [[ "$list_name" == "$first_list_name" ]] && ((${#list_menu[@]} > 0)); then
                list_menu[0]+=" (основной)"
            fi
            case "$list_name" in
                default=*|nomouse) list_name="'$list_name'" ;;
            esac
            if ! remote_summary="$(backup_list_remote_summary "$list_file" 2>/dev/null)"; then
                remote_summary="подключения недоступны"
            fi
            list_menu+=("$list_name ($remote_summary)")
        done
        echo "Выберите файл списка архивации."
        choose_backup_menu_item list_choice "${list_menu[@]}" || return 1
    fi
    selected_list_ref="${backup_lists[list_choice]:-}"
    if [[ ! -f "$selected_list_ref" || ! -r "$selected_list_ref" ]]; then
        echo "Файл списка архивации недоступен."
        return 1
    fi
}

select_backup_remote() {
    local result_var="$1"
    local mode="$2" allowed_remotes="${3:-}" remotes_output remote remote_choice=0
    local -a remotes=() remote_menu=()

    if ! remotes_output="$(rclone listremotes 2>/dev/null)" || [[ -z "$remotes_output" ]]; then
        echo "Нет доступных подключений rclone."
        [[ "$mode" == update ]] || return 1
        remotes=("$rclone_remote")
        remote_menu=("Записать подключение по умолчанию ${rclone_remote}")
    else
        if [[ "$mode" == archive ]]; then
            remotes=("")
            remote_menu=("По настройкам из файла")
        fi
        while IFS= read -r remote; do
            remote="${remote%:}"
            if [[ -n "$allowed_remotes" ]] && ! grep -Fxq -- "$remote" <<< "$allowed_remotes"; then
                continue
            fi
            remotes+=("$remote")
            remote_menu+=("Использовать $remote")
        done <<< "$remotes_output"
    fi
    if ((${#remote_menu[@]} == 0)); then
        echo "Подключения из списка отсутствуют в настройках rclone."
        return 1
    fi
    choose_backup_menu_item remote_choice "${remote_menu[@]}" || return 1
    printf -v "$result_var" '%s' "${remotes[remote_choice]}"
}

select_new_site_backup_remote() {
    local result_var="$1" list_file="$2" list_remotes

    if ! list_remotes="$(backup_list_remote_summary "$list_file" names)"; then
        printf 'Проверьте подключения списка в разделе «Бэкапы» меню MC.\n'
        return 1
    fi
    if [[ -z "$list_remotes" || "$list_remotes" == *$'\n'* ]]; then
        printf 'Выберите подключение для этого сайта.\n'
        select_backup_remote "$result_var" assign "$list_remotes"
        return $?
    fi
    if ! is_remote_configured "$list_remotes"; then
        printf 'Подключение %b%s%b отсутствует в настройках rclone.\n' "$YELLOW" "$list_remotes" "$WHITE"
        return 1
    fi
    printf -v "$result_var" '%s' "$list_remotes"
}

new_site_backup_list_label() {
    local list_file="$1" label_width="$2" marker="${3:-}"
    local list_name="${list_file##*/}" prefix="Добавить в список бэкапов "
    local remote_output remote_text="" summary="" candidate index remaining remote_width name_width label
    local -a remote_labels

    if ! remote_output="$(backup_list_remote_summary "$list_file" labels 2>/dev/null)"; then
        remote_output="подключения недоступны"
    fi
    mapfile -t remote_labels <<< "$remote_output"

    for index in "${!remote_labels[@]}"; do
        remote_text="${remote_text:+$remote_text, }${remote_labels[index]}"
        remaining=$((${#remote_labels[@]} - index - 1))
        candidate="$remote_text"
        if ((remaining > 0)); then
            candidate+=", ещё $remaining"
        fi
        if ((${#prefix} + ${#marker} + ${#list_name} + ${#candidate} + 3 <= label_width)); then
            summary="$candidate"
        fi
    done
    if [[ -n "$summary" ]]; then
        printf '%s%s%s (%s)\n' "$prefix" "$marker" "$list_name" "$summary"
        return 0
    fi

    summary="${remote_labels[0]}"
    if ((${#remote_labels[@]} > 1)); then
        summary="несколько подключений"
    else
        remote_width=$((label_width - ${#prefix} - ${#marker} - ${#list_name} - 3))
        if ((remote_width > 1 && ${#summary} > remote_width)); then
            summary="${summary:0:remote_width-1}…"
        fi
    fi
    name_width=$((label_width - ${#prefix} - ${#marker} - ${#summary} - 3))
    if ((name_width < 1)); then
        prefix="В "
        name_width=$((label_width - ${#prefix} - ${#marker} - ${#summary} - 3))
    fi
    if ((name_width > 0 && ${#list_name} > name_width)); then
        list_name="…${list_name:${#list_name}-name_width+1}"
    fi
    label="$prefix$marker$list_name ($summary)"
    if ((${#label} > label_width)); then
        label="${label:0:label_width-1}…"
    fi
    printf '%s\n' "$label"
}

select_future_backup_database() {
    local result_var="$1"
    local db_name="$2" db_status read_status

    while true; do
        printf 'Введите имя будущей базы. Пустая строка отменяет добавление.\n%b' "$GREEN"
        read_status=0
        read -r -e -i "$db_name" db_name || read_status=$?
        printf '%b' "$WHITE"
        if ((read_status != 0)) || [[ -z "$db_name" ]]; then
            return 1
        fi
        if ! valid_backup_database_name "$db_name"; then
            printf 'Имя базы %b%s%b некорректно. Проверьте символы и длину имени.\n' "$YELLOW" "$db_name" "$WHITE"
            continue
        fi

        db_status=0
        rish_database_exists "$db_name" || db_status=$?
        case "$db_status" in
            0)
                printf 'База %b%s%b уже существует. Укажите имя будущей базы.\n' "$YELLOW" "$db_name" "$WHITE"
                ;;
            1)
                printf -v "$result_var" '%s' "$db_name"
                return 0
                ;;
            *)
                printf 'Не удалось проверить базу %b%s%b в MariaDB.\n' "$YELLOW" "$db_name" "$WHITE"
                vertical_menu "current" 2 0 5 "Готово"
                return 1
                ;;
        esac
    done
}

offer_new_site_backup() {
    local list_file list_name first_list_name="" list_choice terminal_size terminal_columns label_width
    local site_record site_user site_name db selected_remote future_db="" choice
    local -a backup_lists list_paths=() list_menu=()

    terminal_size="$(stty size 2>/dev/null)" || terminal_size=""
    terminal_columns="${terminal_size##* }"
    [[ "$terminal_columns" =~ ^[1-9][0-9]*$ ]] || terminal_columns=120
    # При x=2 рамка vertical_menu занимает ещё восемь колонок.
    label_width=$((terminal_columns > 8 ? terminal_columns - 8 : 1))

    collect_backup_lists "$SCRIPT_DIR" "$backupall2" backup_lists
    for list_file in "${backup_lists[@]}"; do
        [[ ! -L "$list_file" ]] || continue
        list_name="${list_file##*/}"
        if [[ -z "$first_list_name" ]]; then
            first_list_name="$list_name"
        elif [[ "$list_name" == "$first_list_name" ]]; then
            list_menu[0]="$(new_site_backup_list_label "${list_paths[0]}" "$label_width" "основной ")"
        fi
        list_paths+=("$list_file")
        list_menu+=("$(new_site_backup_list_label "$list_file" "$label_width")")
    done
    if ((${#list_menu[@]} == 0)); then
        list_menu+=("Добавить сайт в список бэкапов")
    fi

    choose_backup_menu_item list_choice --done "${list_menu[@]}" || return 0
    list_file="${list_paths[list_choice]:-}"
    if [[ -z "$list_file" ]]; then
        printf 'Настройте список и хранилище в разделе «Бэкапы» меню MC.\n'
    elif ! new_site_backup_list_ready "$list_file"; then
        printf 'Проверьте список объектов и хранилище в разделе «Бэкапы» меню MC.\n'
    elif ! site_record="$(addable_current_backup_site "$list_file")"; then
        printf 'Проверьте папку сайта и существующие записи в списке %b%s%b.\n' "$YELLOW" "$list_file" "$WHITE"
    else
        IFS=';' read -r site_user site_name <<< "$site_record"
        if select_new_site_backup_remote selected_remote "$list_file" &&
           db="$(current_backup_site_database "$site_user" "$site_name")"; then
            printf 'Список бэкапов: %b%s%b.\n' "$YELLOW" "$list_file" "$WHITE"
            printf 'Хранилище: %b%s:%s/%s%b (без шифрования RISH).\n' \
                "$GREEN" "$selected_remote" "$server" "$site_user" "$WHITE"
            if [[ -n "$db" ]]; then
                printf 'В бэкап войдут файлы и база %b%s%b.\n' "$GREEN" "$db" "$WHITE"
                vertical_menu "current" 2 0 5 "default=0" "Отмена" "Добавить в список"
                [[ "$?" == 1 ]] || return 0
            else
                printf 'У сайта пока нет базы. Если указать её имя, дамп войдёт в копию после создания базы.\n'
                vertical_menu "current" 2 0 5 "default=1" "Отмена" "Добавить с будущей базой" "Добавить без базы"
                choice=$?
                case "$choice" in
                    1) select_future_backup_database future_db "$site_name" || return 0 ;;
                    2) ;;
                    *) return 0 ;;
                esac
            fi
            if ! add_current_backup_site "$list_file" "$selected_remote" "$db" "$future_db"; then
                printf 'Не удалось добавить сайт в список %b%s%b (%b%s%b).\n' \
                    "$YELLOW" "$list_file" "$WHITE" "$YELLOW" "$selected_remote" "$WHITE"
            elif [[ -z "$db" && -z "$future_db" ]]; then
                printf 'Чтобы включить базу, созданную позже, выберите «Обновить файл-список всех архивируемых объектов».\n'
            fi
        fi
    fi
    vertical_menu "current" 2 0 5 "Готово"
    return 0
}

backup_all_from_menu() {
    local selected_list backup_remote=""

    select_backup_list selected_list || return 1
    printf 'Список архивации: %b%s%b\n' "$YELLOW" "$selected_list" "$WHITE"
    echo "Выберите подключение для этой выгрузки."
    select_backup_remote backup_remote archive || return 1
    backupall all "$selected_list" "$backup_remote"
}

assign_backup_list_remote_from_menu() {
    local selected_list selected_remote=""

    select_backup_list selected_list || return 1
    printf 'Выберите подключение для всех объектов списка %b%s%b.\n' "$YELLOW" "${selected_list##*/}" "$WHITE"
    select_backup_remote selected_remote assign || return 1
    offer_backup_list_remote_update "$selected_list" "$selected_remote"
}

if [[ "$BACKUP_NEW_SITE_MODE" == 1 ]]; then
    offer_new_site_backup
    exit 0
fi

if [[ -n "$BACKUP_REMOTE_MENU_MODE" ]]; then
    restore_backup_menu "$BACKUP_REMOTE_MENU_MODE" "${2:-}"
    exit $?
fi

if is_remote_configured
then
    echo
    echo -e "Конфигурационный файл настроен ${GREEN}корректно${WHITE}"
    echo -e "Подключение: ${GREEN}${rclone_remote}${WHITE}"
    echo -e "Папка бэкапов: ${GREEN}${server}${WHITE}"
else
    echo -e "Подключение по умолчанию не настроено (подключение ${LRED}'${rclone_remote}'${WHITE} не найдено в rclone)."
fi
echo "Настройки хранения резервных копий:"
echo -e "Файл настроек: ${YELLOW}${config_file}${WHITE}"
echo -e "Последних резервных копий хранить: ${GREEN}${keeplast}${WHITE} (keeplast)"
echo -e "Предыдущих месяцев хранить по одной копии: ${GREEN}${keepmonthly}${WHITE} (keepmonthly)"

collect_backup_lists "$SCRIPT_DIR" "$backupall2" backup_lists
if [[ ! -f "$backupall2" ]] && ((${#backup_lists[@]} > 0)); then
    printf 'Списки архивации найдены в %b%s%b.\n' "$YELLOW" "$SCRIPT_DIR" "$WHITE"
elif [ ! -f "$backupall2" ]
then
	echo
	echo -e "${LRED}Файл списка архивируемых объектов не найден:${WHITE} ${backupall2}"
	echo "┌───────────────────────────────────────────────────────────────────────────────────┐"
	echo "│ Первый запуск: перед началом работы выполните первичную настройку.                │"
	echo "│ 1) Создайте список сайтов и папок для резервного копирования:                     │"
	echo "│    \"Создать файл-список всех архивируемых объектов\"                               │"
	echo "│ 2) Настройте подключение (remote) к хранилищу бэкапов:                            │"
	echo "│    - для Яндекс.Диска: \"Создать/Обновить подключение яндекс-диска\"                │"
	echo "│    - для других хранилищ: \"Создать/Выбрать подключение по умолчанию\"              │"
	echo "└───────────────────────────────────────────────────────────────────────────────────┘"
	echo
else
	echo -e "Список объектов для архивации ${GREEN}найден${WHITE} (${backupall2})"
	if ! backup_crypto_available && awk -F';' 'tolower($6) ~ /^crypto:/{found=1} END{exit !found}' "$backupall2"; then
		echo -e "В списке есть зашифрованные бэкапы, но команда ${LRED}age не установлена${WHITE}."
	fi
fi
if [[ ! -f "$backupall2" || ! -r "$backupall2" ]] && ((${#backup_lists[@]} > 0)); then
    echo
    printf 'Основной список архивации недоступен: %b%s%b.\n' "$YELLOW" "$backupall2" "$WHITE"
    echo 'В задании CRON укажите полный путь к нужному списку.'
    echo '  /root/rish/backup2.sh auto "<путь к списку>"'
    echo
elif crontab -l 2>/dev/null | grep -Eq '^[[:space:]]*[^#].*/root/rish/backup2\.sh[[:space:]]+auto([[:space:]]|$)'; then
    echo
    echo -e "Задание ${GREEN}/root/rish/backup2.sh auto${WHITE} найдено в CRON.${WHITE}"
    echo
else
    minute=$(shuf -i 0-59 -n 1)
    minute=$(printf "%02d" "$minute")
    hour=$(shuf -i 1-5 -n 1)
    echo
    echo "┌───────────────────────────────────────────────────────────────────────────────────┐"
    echo "│ Для автоматической ежедневной архивации вам нужно добавить скрипт в задания CRON. │"
    echo "│ Сделать это можно из меню MC (Управление CRON). Скопируйте команду:               │"
    echo "│ $minute $hour * * * /root/rish/backup2.sh auto >/dev/null 2>&1                             │"
    echo "└───────────────────────────────────────────────────────────────────────────────────┘"
    echo
fi
show_enabled_backup_objects
echo
while true
do
    local_has_list=0
    local_remote_ready=0
    local_has_remote=0
    menu_items=()
    menu_actions=()
    IFS=$' \t\n'

    collect_backup_lists "$SCRIPT_DIR" "$backupall2" backup_lists
    if [ -f "$backupall2" ]; then
        local_has_list=1
    fi
    if is_remote_configured; then
        local_remote_ready=1
    fi
    if [[ -n "$(rclone listremotes 2>/dev/null)" ]]; then
        local_has_remote=1
    fi

    if current_site_record="$(addable_current_backup_site)"; then
        menu_items+=("Добавить ${current_site_record#*;} в список бэкапов")
        menu_actions+=("add_current_site")
    fi
    if ((${#backup_lists[@]} == 0)); then
        menu_items+=("Создать файл-список всех архивируемых объектов")
        menu_actions+=("create_list")
    fi
    if selected_backup_record >/dev/null; then
        menu_items+=("Архивация ${BACKUP_MC_NAME}")
        menu_actions+=("backup_selected")
    fi
    if ((${#backup_lists[@]} > 0 && local_has_remote)); then
        menu_items+=("Архивация всех сайтов сервера")
        menu_actions+=("backup_all")
    fi
    if ((local_has_remote)); then
        menu_items+=("Скачать копию из бекапа на сервер" "Восстановить сайт из бэкапа потоком")
        menu_actions+=("restore" "restore_stream")
    fi
    if ((local_has_list)) && backup_crypto_available; then
        menu_items+=("Управление шифрованием бэкапов")
        menu_actions+=("crypto")
    fi
    menu_items+=("Бэкапы из админки сайта")
    menu_actions+=("joomla_backup")
    if ((${#backup_lists[@]} > 0)); then
        menu_items+=("Обновить файл-список всех архивируемых объектов")
        menu_actions+=("update_list")
        if ((local_has_remote)); then
            menu_items+=("Назначить подключение всем объектам списка")
            menu_actions+=("assign_list_remote")
        fi
        menu_items+=("Создать файл-список всех архивируемых объектов")
        menu_actions+=("create_list")
    fi
    menu_items+=("Создать/Обновить подключение яндекс-диска" "Создать/Выбрать подключение по умолчанию")
    menu_actions+=("config_yandex" "select_remote")
    if [ "$local_remote_ready" -eq 1 ]; then
        menu_items+=("О подключении по умолчанию ${rclone_remote}")
        menu_actions+=("remote_info")
    fi
    menu_items+=("Редактировать файл настроек")
    menu_actions+=("edit_config")
    menu_items+=("Выйти")
    menu_actions+=("exit")

    menu_default=$((${#menu_items[@]} - 1))
    vertical_menu "current" 2 0 5 nomouse "default=${menu_default}" "${menu_items[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#menu_actions[@]})); then
        break
    fi
    case "${menu_actions[$choice]}" in
        add_current_site) add_current_backup_site ;;
        backup_selected) backup_selected_object ;;
        backup_all) backup_all_from_menu ;;
        restore) restore_backup_menu ;;
        restore_stream) restore_backup_menu stream ;;
        crypto) backup_crypto_management_menu ;;
        joomla_backup) backup_joomla_setup_menu ;;
        update_list)
            selected_backup_list=""
            select_backup_list selected_backup_list && updatelist "$selected_backup_list"
            ;;
        assign_list_remote) assign_backup_list_remote_from_menu ;;
        create_list) createlist ;;
        config_yandex) configcnf ;;
        select_remote) select_default_remote ;;
        remote_info) remote_info ;;
        edit_config) edit_backup_config ;;
        exit) break ;;
    esac
done
