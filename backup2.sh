#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_MENU_ARGS=("$@")
BACKUP_SITE_MODE=""
BACKUP_NEW_SITE_MODE=0
BACKUP_USAGE_ERROR=0
BACKUP_SNAPSHOT_TIME_PATTERN='[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}(-[0-9]{2}(-[0-9]{9})?)?'
if [[ "${1:-}" == --site-backup ]]; then
    BACKUP_SITE_MODE="${4:-invalid}"
elif [[ "${1:-}" == --joomla-site ]]; then
    # Совместимость с ранее установленным обработчиком заявок.
    BACKUP_SITE_MODE=storage
elif [[ "${1:-}" == --new-site ]]; then
    BACKUP_NEW_SITE_MODE=1
else
    clear
fi
if [[ "${1:-}" == --no-dereference ]]; then
    shift
    if ! { [[ "${1:-}" == auto && "$#" -le 2 ]] ||
           [[ "${1:-}" == --mc && "$#" -eq 3 && -n "$2" && -n "$3" ]]; }; then
        BACKUP_USAGE_ERROR=1
    fi
fi
BACKUP_MC_NAME=""
BACKUP_MC_DIRECTORY=""
BACKUP_REMOTE_MENU_MODE=""
declare -a backup_lists=()
declare -A selected_backup_records=()
case "${1:-}" in
    --restore-stream) BACKUP_REMOTE_MENU_MODE=stream ;;
    --download-backup) BACKUP_REMOTE_MENU_MODE=download ;;
esac
BACKUP_LIST_HEADER='# format: user;name;type(site|folder|db|cron);db;remote;archive(no|yes|crypto:<age_or_ssh_public_key>[,<age_or_ssh_public_key>]);exclude_list'
if [[ "$#" -eq 3 && ( "$1" == --mc || "$BACKUP_NEW_SITE_MODE" == 1 ) ]]; then
    BACKUP_MC_NAME="$2"
    BACKUP_MC_DIRECTORY="$3"
fi

GREEN=$'\033[0;32m'
LRED=$'\033[1;31m'
YELLOW=$'\033[0;33m'
LYELLOW=$'\033[1;33m'
WHITE=$'\033[0m'

if [[ "$BACKUP_SITE_MODE" != local ]]; then
    # shellcheck source=./windows.sh
    # shellcheck disable=SC1091
    source /root/rish/windows.sh
fi

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf -- "${MSG[common.command_missing]}\n" "$cmd" >&2
    exit 1
  fi
}

# shellcheck source=scripts/joomla_backup_config.sh
source "$SCRIPT_DIR/scripts/joomla_backup_config.sh" || exit 1

db_exists() {
    local found
    found="$(lookup_backup_database "$@")" || return 2
    [[ -n "$found" ]]
}

object_type_for_target() {
    local target_name="$1"
    if is_site "$target_name"; then
        echo "site"
    else
        echo "folder"
    fi
}

backup_object_type_label() {
    local type_name
    case "$1" in
        site) type_name="${MSG[common.site_label]}" ;;
        folder) type_name="${MSG[common.folder_label]}" ;;
        db) type_name="${MSG[common.database_label]}" ;;
        cron) type_name="CRON" ;;
        object) type_name="${MSG[backup.table.object]}" ;;
        *) type_name="$1" ;;
    esac
    printf -v "$2" '%s' "$type_name"
}

is_remote_configured() {
    local remote="${1-$rclone_remote}" remotes="${2:-}"
    [[ -n "$remote" && "$remote" != *';'* && "$remote" != *[$'\r\n']* ]] || return 1
    if (($# < 2)); then
        remotes="$(rclone listremotes 2>/dev/null)" || return 1
    fi
    grep -Fxq -- "${remote}:" <<< "$remotes"
}

# Путь к конфигурационному файлу
config_file="/root/rish/rish_config.sh"
if [[ "$BACKUP_SITE_MODE" == local ]]; then
    RISH_LANG="${RISH_LANG:-ru}"
else
    RISH_LANG=ru
fi
# shellcheck source=scripts/i18n.sh
source "$SCRIPT_DIR/scripts/i18n.sh" || exit 1
RISH_HOME="$SCRIPT_DIR" rish_load_messages common || exit 1

# Только штатные режимы настройки и архивации создают и дополняют конфиг.
config_writable=0
if [[ -z "$BACKUP_REMOTE_MENU_MODE" && "$BACKUP_NEW_SITE_MODE" == 0 && -z "$BACKUP_SITE_MODE" && "$BACKUP_USAGE_ERROR" == 0 ]]; then
    config_writable=1
fi
if [[ ! -f "$config_file" && "$config_writable" == 1 ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$LRED$config_file$WHITE" >&2
    [[ "${1:-}" != auto ]] || exit 1
    vertical_menu current 1 0 5 default=0 "${MSG[common.create_config]}" "${MSG[common.exit]}" || exit 0
    if ! mkdir -p -- "${config_file%/*}" || ! printf 'RISH_LANG=ru\n' > "$config_file"; then
        printf -- "${MSG[common.write_failed]}\n" "$LRED$config_file$WHITE" >&2
        exit 1
    fi
    printf -- "${MSG[common.config_created]}\n" "$GREEN$config_file$WHITE"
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
    if grep -Eq "^[[:space:]]*${var_name}[[:space:]]*=" "$config_file"; then
        return 0
    elif [[ $? != 1 ]]; then
        return 1
    fi
    printf '%b\n' "$var_value" >> "$config_file"
}

set_config_var() {
    local var_name="$1" assignment tmp_file

    # Конфиг подключается через source. ENVIRON передаёт экранирование Bash в awk без повторной обработки.
    printf -v assignment '%s=%q' "$var_name" "$2"
    tmp_file=$(mktemp -- "${config_file%/*}/.rish_config.sh.XXXXXX") || return 1

    if ! RISH_CONFIG_LINE="$assignment" awk -v name="$var_name" '
        $0 ~ "^[[:space:]]*"name"[[:space:]]*=" {
            print ENVIRON["RISH_CONFIG_LINE"]
            updated=1
            next
        }
        { print }
        END { if (!updated) print ENVIRON["RISH_CONFIG_LINE"] }
    ' "$config_file" > "$tmp_file" ||
       ! chown --reference="$config_file" "$tmp_file" || ! chmod --reference="$config_file" "$tmp_file" ||
       ! mv -fT -- "$tmp_file" "$config_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi
}

config_write_failed=0
if ((config_writable)); then
    for var in "${!vars[@]}"; do
        if ! add_var_if_not_exists "$var" "${vars[$var]}"; then
            config_write_failed=1
            break
        fi
    done
fi

# Конфигурационный файл создаётся на сервере и отсутствует в репозитории.
# shellcheck disable=SC1090
if [[ "$BACKUP_SITE_MODE" != local && -f "$config_file" ]] && ! source "$config_file"; then
    printf -- "${MSG[common.config_read_failed]}\n" "$LRED$config_file$WHITE" >&2
    exit 1
fi
if [[ "$RISH_LANG" != ru ]]; then
    RISH_HOME="$SCRIPT_DIR" rish_load_messages common || exit 1
fi
if ((config_write_failed)); then
    printf -- "${MSG[common.write_failed]}\n" "$LRED$config_file$WHITE" >&2
    exit 1
fi
RISH_HOME="$SCRIPT_DIR" rish_load_messages archive || exit 1
RISH_HOME="$SCRIPT_DIR" rish_load_messages backup || exit 1
if ((BACKUP_USAGE_ERROR)); then
    printf '%s\n' "${MSG[backup.run.usage]}" >&2
    exit 2
fi
if [[ -n "$BACKUP_REMOTE_MENU_MODE" ]]; then
    server="${server:-backup_server}"
fi
if [[ "$BACKUP_NEW_SITE_MODE" == 1 ]]; then
    server="${server-backup_server}"
    rclone_remote="${rclone_remote-ydisk}"
fi
if [[ -n "$BACKUP_SITE_MODE" ]]; then
    if ((EUID != 0)); then
        printf '%s\n' "${MSG[common.root_required]}" >&2
        exit 2
    fi
    RISH_HOME="$SCRIPT_DIR" rish_load_messages joomla_backup || exit 1
    if [[ "$1" == --site-backup ]]; then
        if [[ "$#" -ne 4 || ( "$4" != local && "$4" != storage ) ]] ||
           ! backup_joomla_site_name_valid "$2" "$3"; then
            printf -- "${MSG[joomla_backup.usage_backup]}\n" "${0##*/}" >&2
            exit 2
        fi
    elif [[ "$#" -ne 4 || ! "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*[$]?$ ||
            ! "$3" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] ||
         ! valid_backup_database_name "$4"; then
        printf -- "${MSG[joomla_backup.usage_site]}\n" "${0##*/}" >&2
        exit 2
    fi
fi
if [[ "$BACKUP_SITE_MODE" == storage ]]; then
    if [[ ! -f "$config_file" ]]; then
        printf -- "${MSG[common.file_missing]}\n" "$config_file" >&2
        exit 1
    fi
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
if [[ "$BACKUP_SITE_MODE" == storage || -n "$BACKUP_REMOTE_MENU_MODE" || "$1" == auto ]]; then
    require_cmd rclone
fi

if [ -z "${backupall2:-}" ]; then
    backupall2="/root/rish/backup_list_all"
fi

if [[ "$1" == "auto" ]] && [ -n "${2:-}" ]; then
    backupall2="$2"
fi


selected_backup_record() {
    local list_file="$1" current_directory="${BACKUP_MC_DIRECTORY%/}"
    local selected_user line row_user row_target row_type row_policy
    local matched_record=""

    [[ "$current_directory" =~ ^/var/www/([^/]+)/www$ ]] || return 1
    selected_user="${BASH_REMATCH[1]}"
    case "$BACKUP_MC_NAME" in
        ""|.|..|*/*) return 1 ;;
    esac
    [[ -d "$current_directory/$BACKUP_MC_NAME" ]] || return 1
    [[ -f "$list_file" && -r "$list_file" ]] || return 1

    while IFS= read -r line || [[ -n "$line" ]]; do
        IFS=';' read -r row_user row_target _ <<< "$line"
        [[ "$row_user" == "$selected_user" && "$row_target" == "$BACKUP_MC_NAME" ]] || continue
        # Не выбираем произвольную запись при совпадении пользователя и имени.
        [[ -z "$matched_record" ]] || return 1
        matched_record="$line"
    done < "$list_file"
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

collect_selected_backup_records() {
    local list_file record
    selected_backup_records=()
    [[ -n "$BACKUP_MC_NAME" ]] || return 1

    for list_file in "${backup_lists[@]}"; do
        if record="$(selected_backup_record "$list_file")"; then
            selected_backup_records["$list_file"]="$record"
        fi
    done
    ((${#selected_backup_records[@]} > 0))
}

backup_single_record() (
    local selected_record="$1" backup_scope="$2" remote_override="${3:-}" temp_list

    if ! temp_list="$(mktemp)"; then
        printf '%s\n' "${MSG[backup.run.single_create_failed]}"
        return 1
    fi
    trap 'rm -f -- "$temp_list"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! printf '%s\n' "$selected_record" > "$temp_list"; then
        printf '%s\n' "${MSG[backup.run.single_save_failed]}"
        return 1
    fi

    # Исходный список сохраняется; общий механизм получает ровно одну запись.
    backup_from_list "$backup_scope" "$temp_list" "$remote_override"
)

backup_selected_object() {
    local selected_list selected_record selected_remote=""

    select_backup_list selected_list selected_backup_records || return 1
    # За время выбора могли измениться подключение или настройки архивации.
    if ! selected_record="$(selected_backup_record "$selected_list")" ||
       [[ "$selected_record" != "${selected_backup_records[$selected_list]}" ]]; then
        printf -- "${MSG[backup.run.selection_unavailable]}\n" "$YELLOW$BACKUP_MC_NAME$WHITE"
        return 1
    fi
    printf -- "${MSG[backup.list_found]}\n" "$GREEN$selected_list$WHITE"
    # При выборе списка или запуске из дополнительного не подменяем хранилище.
    # Для единственного основного списка сохраняем прежний порядок поиска подключения.
    if ((${#selected_backup_records[@]} > 1)) || [[ "$selected_list" != "$backupall2" ]]; then
        IFS=';' read -r _ _ _ _ selected_remote _ <<< "$selected_record"
        selected_remote="$(backup_crypto_trim "$selected_remote")"
        selected_remote="${selected_remote:-$rclone_remote}"
    fi
    backupall selected "$selected_record" "$selected_remote"
}

backup_admin_site() {
    local destination="$1" site_user="$2" site_name="$3" site_db="${4:-}"
    local site_uid selected_list selected_record row_policy

    if ! site_uid="$(id -u -- "$site_user")" || [[ "$site_uid" == 0 ]]; then
        printf '%s\n' "${MSG[joomla_backup.user_required]}" >&2
        return 1
    fi
    # Только прежний --joomla-site передаёт уже проверенное имя БД.
    if [[ -z "$site_db" ]]; then
        if ! backup_joomla_check_site "$site_user" "$site_name"; then
            printf '%s\n' "${MSG[joomla_backup.site_invalid]}" >&2
            return 1
        fi
        if ! site_db="$(current_backup_site_database "$site_user" "$site_name")" ||
           ! valid_backup_database_name "$site_db"; then
            printf -- "${MSG[backup.run.db_unavailable]}\n" "$site_name" >&2
            return 24
        fi
    fi
    if [[ "$destination" == local ]]; then
        backup_local_export "$site_user" "$site_name" "$site_db"
        return $?
    fi
    if ! selected_list="$(backup_joomla_bound_list "$SCRIPT_DIR" "$site_user" "$site_name")"; then
        printf '%s\n' "${MSG[joomla_backup.list_invalid]}" >&2
        return 1
    fi
    selected_record="$(backup_joomla_site_records "$site_user" "$site_name" "$site_db" "$selected_list")" || return 1
    if [[ -z "$selected_record" ]]; then
        printf -- "${MSG[common.backup_list_entry]}\n" "$site_name" "$site_db" >&2
        return 1
    fi
    IFS=';' read -r _ _ _ _ _ row_policy _ <<< "$selected_record"
    if ! backup_parse_archive_policy "$row_policy" || [[ "$BACKUP_ARCHIVE_MODE" == disabled ]]; then
        printf -- "${MSG[joomla_backup.policy_invalid]}\n" "$site_name" >&2
        return 1
    fi

    backup_single_record "$selected_record" admin
}

# Список для подключения строится по сайтам, а не по настройкам хранилища.
# Оставшиеся задания добавляем в конец, чтобы их можно было отключить.
backup_joomla_menu_rows() {
    local path user site key gid state unit
    local -A connected=() cloud=()
    local -a jobs=()

    backup_joomla_cloud_index cloud "$SCRIPT_DIR" || :
    while IFS=';' read -r user site gid; do
        connected["$user/$site"]="$gid"
        jobs+=("$user/$site")
    done < <(backup_joomla_connected_sites)

    for path in /var/www/*/www/*; do
        [[ -d "$path" ]] || continue
        site=${path##*/}
        user=${path%/www/*}
        user=${user##*/}
        backup_joomla_site_name_valid "$user" "$site" && is_site "$site" "$path" || continue
        key="$user/$site"
        gid=${connected[$key]:-}
        if [[ -z "$gid" ]]; then
            printf '%s;%s;off\n' "$user" "$site"
            continue
        fi

        unset 'connected[$key]'
        state=local
        if [[ "$(stat -c '%u:%g:%a' -- "/var/www/$user/backups/$site/inbox" 2>/dev/null)" != "0:$gid:730" ]]; then
            state=closed
        elif ! unit="$(systemd-escape --path -- "/var/www/$user/backups/$site")" ||
             ! systemctl is-active --quiet "rish-joomla-backup@$unit.path" 2>/dev/null; then
            state=stopped
        elif [[ -n "${cloud[$key]:-}" ]]; then
            state=cloud
        fi
        printf '%s;%s;%s;%s\n' "$user" "$site" "$state" "${cloud[$key]:-}"
    done
    for key in "${jobs[@]}"; do
        [[ -n "${connected[$key]:-}" ]] || continue
        printf '%s;%s;missing\n' "${key%/*}" "${key##*/}"
    done
}

backup_joomla_choose_list() {
    local -n selection_ref="$1"
    local rows remote path label current_list="" list_choice=0
    local -a labels=() paths=() remotes=()
    selection_ref=()
    if [[ "$4" == set-list ]]; then
        current_list="$(backup_joomla_bound_list "$SCRIPT_DIR" "$2" "$3")" || current_list=""
    fi
    rows="$(backup_joomla_cloud_sites "$SCRIPT_DIR" --choices "$2" "$3")" || rows=""
    while IFS=$'\t' read -r remote path; do
        [[ -n "$path" ]] || continue
        paths+=("$path")
        remotes+=("$remote")
        label="$path"
        if [[ "${path%/*}" == "$SCRIPT_DIR" ]]; then
            label="${path##*/}"
        fi
        label+=" ($remote)"
        [[ "$path" != "$current_list" ]] || label+=" — ${MSG[joomla_backup.current_list]}"
        labels+=("$label")
    done <<< "$rows"
    if ((${#paths[@]} == 0)); then
        if [[ "$4" == set-list ]]; then
            printf '%s\n' "${MSG[joomla_backup.no_lists]}"
            vertical_menu current 2 0 5 "${MSG[common.back]}"
            return 1
        fi
        return 0
    fi
    if ((${#paths[@]} > 1)) || [[ "$4" == set-list ]]; then
        printf -- "${MSG[joomla_backup.choose_list]}\n" "$GREEN$3$WHITE"
        choose_backup_menu_item list_choice "${labels[@]}" || return 1
    fi
    # shellcheck disable=SC2034
    selection_ref=("${paths[list_choice]}" "${remotes[list_choice]}")
}

backup_joomla_setup_menu() (
    local site_user site_name state marker label remote action
    local site_width=0 user_width=0 index
    local page_size=250 page_start page_end default_index=0
    local previous_index next_index choice status=0
    local terminal_size terminal_lines terminal_columns list_height
    local menu_y menu_x menu_height menu_width menu_right_x selected_row action_y action_x
    local action_label action_width back_index
    local -a records=() page_labels=() actions=() selection=()

    RISH_HOME="$SCRIPT_DIR" rish_load_messages joomla_backup || return 1
    # Ширина колонок одинакова на всех страницах списка.
    while IFS=';' read -r site_user site_name state remote; do
        if [[ "${BACKUP_MC_DIRECTORY%/}" == "/var/www/$site_user/www" && "$BACKUP_MC_NAME" == "$site_name" ]]; then
            default_index=${#records[@]}
        fi
        ((${#site_name} > site_width)) && site_width=${#site_name}
        ((${#site_user} > user_width)) && user_width=${#site_user}
        records+=("$site_user;$site_name;$state;$remote")
    done < <(backup_joomla_menu_rows)

    if ((${#records[@]} == 0)); then
        printf '%s\n' "${MSG[backup.joomla.no_sites]}"
        vertical_menu "current" 2 0 5 "${MSG[common.back]}"
        return 0
    fi

    printf '%s\n' "${MSG[backup.joomla.choose]}"
    printf -- "${MSG[backup.joomla.legend]}\n" '[+]' '[-]' '[!]'
    page_start=$((default_index / page_size * page_size))
    while true; do
        page_end=$((page_start + page_size))
        ((page_end <= ${#records[@]})) || page_end=${#records[@]}
        page_labels=()
        for ((index = page_start; index < page_end; index++)); do
            IFS=';' read -r site_user site_name state remote <<< "${records[index]}"
            case "$state" in
                off) marker='[-]' ;;
                local|cloud) marker='[+]' ;;
                *) marker='[!]' ;;
            esac
            printf -v label '%s %-*s  (%s)' "$marker" "$site_width" "$site_name" "$site_user"
            if [[ "$state" != off ]]; then
                printf -v label '%s%*s — %s' "$label" "$((user_width - ${#site_user}))" "" "${MSG[backup.joomla.$state]}"
                [[ "$state" != cloud ]] || label+=" ($remote)"
            fi
            page_labels+=("$label")
        done
        previous_index=-1
        next_index=-1
        if ((page_start > 0)); then
            previous_index=${#page_labels[@]}
            page_labels+=("${MSG[common.previous_page]}")
        fi
        if ((page_end < ${#records[@]})); then
            next_index=${#page_labels[@]}
            page_labels+=("${MSG[common.next_page]}")
        fi
        page_labels+=("${MSG[common.back]}")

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
        IFS=';' read -r site_user site_name state remote <<< "${records[default_index]}"
        if [[ "$state" == off ]]; then
            actions=("${MSG[common.enable]}")
        else
            actions=("${MSG[common.disable]}")
            if [[ "$state" == local || "$state" == cloud ]]; then
                actions+=("${MSG[joomla_backup.change_list]}")
            fi
        fi
        back_index=${#actions[@]}
        actions+=("${MSG[common.back]}")
        action_width=0
        for action_label in "${actions[@]}"; do
            ((action_width < ${#action_label})) && action_width=${#action_label}
        done
        menu_x=$VERTICAL_MENU_LAST_X
        menu_height=$VERTICAL_MENU_LAST_HEIGHT
        menu_width=$VERTICAL_MENU_LAST_OUTER_WIDTH
        menu_right_x=$VERTICAL_MENU_LAST_RIGHT_X
        selected_row=$((menu_y + VERTICAL_MENU_LAST_VISIBLE_SELECTED + 1))
        action_x="$(vertical_menu_next_x 2)"

        # vertical_menu добавляет семь столбцов к ширине текста.
        if ((action_x + action_width + 6 <= terminal_columns)); then
            action_y=$((selected_row - 1))
            ((action_y > terminal_lines - ${#actions[@]} - 1)) && action_y=$((terminal_lines - ${#actions[@]} - 1))
            ((action_y < 1)) && action_y=1
            draw_backup_action_connector "$menu_right_x" "$action_x" "$selected_row"
        else
            action_x=$menu_x
            action_y=$((menu_y + menu_height))
        fi
        vertical_menu "$action_y" "$action_x" 0 "$action_width" nomouse "default=$back_index" "${actions[@]}"
        choice=$?

        # Подменю снизу может прокрутить терминал вместе со списком.
        menu_y=$((menu_y + VERTICAL_MENU_LAST_Y - action_y))
        clear_last_vertical_menu
        if ((action_x > menu_x)); then
            clear_menu_rect "$selected_row" "$menu_right_x" 1 "$((action_x - menu_right_x))"
        fi
        clear_menu_rect "$menu_y" "$menu_x" "$menu_height" "$menu_width"
        cursor_to "$menu_y" 1
        ((choice < back_index)) || continue

        if [[ "$state" != off && "$choice" == 0 ]]; then
            if /bin/bash "$SCRIPT_DIR/scripts/joomla_backup.sh" disable "$site_user" "$site_name"; then
                printf -- "${MSG[backup.joomla.disabled]}\n" "$GREEN$site_name$WHITE"
            else
                status=$?
                vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
            fi
            return "$status"
        fi

        action=enable
        [[ "$state" == off ]] || action=set-list
        backup_joomla_choose_list selection "$site_user" "$site_name" "$action" || continue
        if [[ "$action" == enable ]]; then
            printf -- "${MSG[backup.joomla.enabling]}\n" "$GREEN$site_name$WHITE"
        fi

        if ! backup_joomla_check_site "$site_user" "$site_name"; then
            printf '%s\n' "${MSG[backup.joomla.changed]}" >&2
            status=1
        elif /bin/bash "$SCRIPT_DIR/scripts/joomla_backup.sh" "$action" "$site_user" "$site_name" "${selection[@]}"; then
            printf -- "${MSG[backup.joomla.enabled]}\n" "$GREEN$site_name$WHITE"
            if ((${#selection[@]})); then
                printf -- "${MSG[joomla_backup.selected_list]}\n" "${selection[0]}" "$GREEN${selection[1]}$WHITE"
            else
                printf '%s\n' "${MSG[backup.joomla.local]}"
            fi
        else
            status=$?
        fi
        if ((status != 0)); then
            vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
        fi
        return "$status"
    done
)

current_backup_site() {
    local current_directory="${BACKUP_MC_DIRECTORY%/}"
    local site_user site_name site_path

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
    printf '%s;%s\n' "$site_user" "$site_name"
}

backup_site_absent_from_list() {
    local list_file="$1" site_record="$2" row_user row_target _row_rest
    [[ -f "$list_file" && -r "$list_file" && ! -L "$list_file" ]] || return 1
    while IFS=';' read -r row_user row_target _row_rest || [[ -n "$row_user" ]]; do
        [[ "$row_user;$row_target" != "$site_record" ]] || return 1
    done < "$list_file" || return 1
    return 0
}

declare -A addable_backup_sites=()
collect_addable_backup_sites() {
    local list_file
    addable_backup_sites=()
    current_site_record="$(current_backup_site)" || return 1
    if ((${#backup_lists[@]} == 0)); then
        ((local_remote_ready)) && [[ ! -e "$backupall2" && ! -L "$backupall2" ]]
        return $?
    fi
    for list_file in "${backup_lists[@]}"; do
        if backup_site_absent_from_list "$list_file" "$current_site_record"; then
            addable_backup_sites["$list_file"]=""
        fi
    done
    ((${#addable_backup_sites[@]} > 0))
}

new_site_backup_list_ready() {
    local list_file="$1"
    [[ -f "$config_file" && -f "$list_file" && -r "$list_file" && ! -L "$list_file" ]]
}

add_current_backup_site() (
    local list_file="${1:-$backupall2}" remote="${2-$rclone_remote}" expected_db="${3-}"
    local future_db="${4-}"
    local site_record site_user site_name db tmp_list list_lock_fd list_remotes
    local list_lock_file="/run/lock/rish-backup-list.lock"
    umask 077
    if [[ -L "$list_lock_file" || ( -e "$list_lock_file" && ! -f "$list_lock_file" ) ]] ||
       ! exec {list_lock_fd}>>"$list_lock_file" || ! flock -n "$list_lock_fd"; then
        printf '%s\n' "${MSG[backup.site.locked]}" >&2
        return 1
    fi
    if (( $# > 0 )); then
        if ! new_site_backup_list_ready "$list_file" ||
           ! list_remotes="$(backup_list_remote_summary "$list_file" names)"; then
            printf '%s\n' "${MSG[backup.site.check_list]}" >&2
            return 1
        fi
        # Только из F2 можно дополнить уже существующий список без доступа к rclone.
        if (( $# == 2 && !local_has_remote )); then
            [[ -n "$remote" && "$remote" == "${list_remotes:-$rclone_remote}" ]] || {
                printf '%s\n' "${MSG[backup.site.remote_changed]}" >&2
                return 1
            }
        elif ! is_remote_configured "$remote"; then
            printf -- "${MSG[backup.site.remote_missing]}\n" "$YELLOW$remote$WHITE" >&2
            return 1
        fi
        if [[ -n "$list_remotes" ]] && ! grep -Fxq -- "$remote" <<< "$list_remotes"; then
            printf '%s\n' "${MSG[backup.site.remote_changed]}" >&2
            return 1
        fi
    elif [[ -e "$list_file" || -L "$list_file" ]] || ! is_remote_configured "$remote"; then
        printf '%s\n' "${MSG[backup.site.check_list]}" >&2
        return 1
    fi
    if ! site_record="$(current_backup_site)" ||
       { (( $# > 0 )) && ! backup_site_absent_from_list "$list_file" "$site_record"; }; then
        printf -- "${MSG[backup.site.check_site]}\n" "$YELLOW$list_file$WHITE" >&2
        return 1
    fi
    IFS=';' read -r site_user site_name <<< "$site_record"
    db="$(current_backup_site_database "$site_user" "$site_name")" || return 1
    if [[ $# -ge 3 && "$db" != "$expected_db" && ( -z "$future_db" || "$db" != "$future_db" ) ]]; then
        printf '%s\n' "${MSG[backup.site.db_changed]}" >&2
        return 1
    fi
    db="${future_db:-$db}"
    if ! tmp_list="$(mktemp -- "$(dirname -- "$list_file")/.${list_file##*/}.site.XXXXXX")"; then
        printf '%s\n' "${MSG[common.temp_file_failed]}" >&2
        return 1
    fi
    trap 'rm -f -- "$tmp_list"; printf -- "${MSG[backup.list.save_failed]}\n" "$LRED$list_file$WHITE" >&2' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if (( $# > 0 )); then
        cp -p -- "$list_file" "$tmp_list" || return 1
        if [[ -s "$tmp_list" && -n "$(tail -c 1 -- "$tmp_list")" ]]; then
            printf '\n' >> "$tmp_list" || return 1
        fi
    else
        printf '%s\n' "$BACKUP_LIST_HEADER" > "$tmp_list" || return 1
    fi
    printf '%s;%s;site;%s;%s;yes;\n' "$site_user" "$site_name" "$db" "$remote" >> "$tmp_list" || return 1
    if (( $# > 0 )); then
        mv -fT -- "$tmp_list" "$list_file" || return 1
    else
        install_new_backup_list "$tmp_list" "$list_file" || return 1
    fi
    trap - EXIT

    if [[ -n "$future_db" ]]; then
        printf -- "${MSG[backup.site.added_future]}\n" "$GREEN$site_name$WHITE" "${list_file##*/}" "$GREEN$future_db$WHITE"
    elif [[ -n "$db" ]]; then
        printf -- "${MSG[backup.site.added_db]}\n" "$GREEN$site_name$WHITE" "${list_file##*/}" "$GREEN$db$WHITE"
    else
        printf -- "${MSG[backup.site.added_files]}\n" "$GREEN$site_name$WHITE" "${list_file##*/}"
        printf -- "${MSG[backup.site.update_hint]}\n" "${MSG[backup.menu.update_list]}"
    fi
)

add_current_site_from_menu() {
    local selected_list selected_remote
    if ((${#backup_lists[@]} == 0)); then
        site_added_message="$(add_current_backup_site)"
    else
        select_backup_list selected_list addable_backup_sites || return 1
        select_new_site_backup_remote selected_remote "$selected_list" menu || return 1
        site_added_message="$(add_current_backup_site "$selected_list" "$selected_remote")"
    fi
}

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
    local cell="$1" width="$2" color="${3:-}" status="${4:-}" short_status="${5:-}"
    local suffix="" cell_width
    if [[ -n "$status" ]]; then
        suffix=" ($status)"
        if ((${#cell} + ${#suffix} > width)) && [[ -n "$short_status" ]]; then
            suffix=" ($short_status)"
        fi
        if ((${#suffix} >= width)); then
            cell="${short_status:-$status}"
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
    local list_file="${1:-$backupall2}"
    local object_user object_name object_type object_db _remote archive_flag excludes encryption object_color
    local type_label object_status object_short_status has_encrypted=0
    local database_label database_color database_status database_short_status database_state=unchecked database_names database
    local terminal_columns row_offset column table_width=1 excess pass minimum reduction
    local -a titles=("${MSG[backup.table.object]}" "${MSG[common.user_label]}" "${MSG[common.type]}"
                     "${MSG[common.database_label]}" "${MSG[backup.table.encryption]}" "${MSG[backup.table.exclusions]}")
    local -a widths=() row=() values=() colors=() statuses=() short_statuses=() shrink_order=(5 3 0 1 4 2)
    local -a compact=(6 4 4 5 3 3)
    local -a all_rows=() object_rows=() cron_rows=() object_widths=() cron_widths=() cron_users=()
    local sites_only=1 object_width=1 cron_width=1 gap=2 title="${MSG[backup.table.title]}"
    local -A databases=()
    [[ -f "$list_file" && -r "$list_file" ]] || return 0

    terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns=80
    [[ "$terminal_columns" =~ ^[1-9][0-9]*$ ]] || terminal_columns=80
    for column in 0 1 2 3 4; do
        widths[column]=${#titles[column]}
    done
    object_widths=("${widths[@]}")
    object_widths[0]=0
    cron_widths=([1]=${widths[1]} [4]=${widths[4]})

    # Индексы ширин задают видимые столбцы. Исключения показываем, когда они есть.
    measure_objects_row() {
        local -n measured_widths="$1"
        local column
        if [[ -n "${row[5]}" && -z "${measured_widths[5]+x}" ]]; then
            measured_widths[5]=${#titles[5]}
        fi
        for column in "${!measured_widths[@]}"; do
            if ((${#row[column]} > measured_widths[column])); then
                measured_widths[column]=${#row[column]}
            fi
        done
    }

    while IFS=';' read -r object_user object_name object_type object_db _remote archive_flag excludes || [[ -n "$object_user" ]]; do
        [[ -n "$object_user" && -n "$object_name" && "$object_user" != \#* ]] || continue
        if [[ -z "$object_type" ]]; then
            object_type="$(object_type_for_target "$object_name")"
        fi
        backup_parse_archive_policy "$archive_flag" && [[ "$BACKUP_ARCHIVE_MODE" != disabled ]] || continue

        backup_object_type_label "$object_type" type_label
        encryption="${MSG[common.no]}"
        if [[ "$BACKUP_ARCHIVE_MODE" == crypto ]]; then
            encryption="age"
            has_encrypted=1
        fi
        object_color="$GREEN"
        object_status=""
        object_short_status=""
        if [[ "$object_type" != cron && ! -d "/var/www/${object_user}/www/${object_name}" ]]; then
            object_status="${MSG[backup.table.folder_missing]}"
            object_short_status="${MSG[backup.table.folder_missing_short]}"
            object_color="$YELLOW"
        fi

        database_label="—"
        database_color=""
        database_status=""
        database_short_status=""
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
                database_status="${MSG[backup.table.db_unavailable]}"
                database_short_status="${MSG[backup.table.db_unavailable_short]}"
                database_color="$YELLOW"
            elif [[ -n "${databases[$object_db]+x}" ]]; then
                database_color="$GREEN"
            else
                database_status="${MSG[backup.table.db_missing]}"
                database_short_status="${MSG[backup.table.db_missing_short]}"
                database_color="$YELLOW"
            fi
        fi

        excludes="${excludes//$'\r'/}"
        row=("$object_name" "$object_user" "$type_label" "$database_label" "$encryption" "$excludes")
        # Управляющие символы в именах не должны сдвигать рамки таблиц.
        row=("${row[@]//[[:cntrl:]]/ }")
        row_offset=${#values[@]}
        values+=("${row[@]}")
        colors+=("$object_color" "" "" "$database_color" "" "")
        statuses+=("$object_status" "" "" "$database_status" "" "")
        short_statuses+=("$object_short_status" "" "" "$database_short_status" "" "")
        row[0]+="${object_status:+ ($object_status)}"
        row[3]+="${database_status:+ ($database_status)}"
        # В узком окне оставляем начало имени, многоточие и короткий статус в скобках.
        [[ -z "$object_short_status" ]] || compact[0]=$((${#object_short_status} + 6))
        [[ -z "$database_short_status" ]] || compact[3]=$((${#database_short_status} + 6))
        all_rows+=("$row_offset")
        measure_objects_row widths
        if [[ "$object_type" == cron ]]; then
            cron_rows+=("$row_offset")
            # При совпадении с именем папки RISH создаёт cron-1, cron-2 и т. д.
            if [[ "$object_name" != cron ]]; then
                row[1]+=" (${row[0]})"
                cron_users[row_offset]="${row[1]}"
            fi
            measure_objects_row cron_widths
        else
            object_rows+=("$row_offset")
            [[ "$object_type" == site ]] || sites_only=0
            measure_objects_row object_widths
        fi
    done < "$list_file"

    if ((${#values[@]} == 0)); then
        printf '\n%s\n' "${MSG[backup.table.empty]}"
        return 0
    fi
    if ((has_encrypted)) && ! backup_crypto_available; then
        printf -- "${MSG[backup.age_missing]}\n" "${LRED}age${WHITE}"
    fi

    print_objects_table() {
        local -n rows_ref="$1" widths_ref="$2"
        local column row_offset cell_index
        print_backup_objects_border '┌' '┬' '┐' "${widths_ref[@]}"
        printf '│'
        for column in "${!widths_ref[@]}"; do
            print_backup_objects_cell "${titles[column]}" "${widths_ref[column]}"
        done
        printf '\n'
        print_backup_objects_border '├' '┼' '┤' "${widths_ref[@]}"
        for row_offset in "${rows_ref[@]}"; do
            printf '│'
            for column in "${!widths_ref[@]}"; do
                cell_index=$((row_offset + column))
                print_backup_objects_cell "${values[cell_index]}" "${widths_ref[column]}" "${colors[cell_index]}" \
                    "${statuses[cell_index]}" "${short_statuses[cell_index]}"
            done
            printf '\n'
        done
        print_backup_objects_border '└' '┴' '┘' "${widths_ref[@]}"
    }

    # Разделяем только если обе таблицы помещаются без сокращения данных.
    if ((${#object_rows[@]} && ${#cron_rows[@]})); then
        local object_title="${titles[0]}" width line padding
        local -a left=() right=()
        if ((sites_only)); then
            object_title="${MSG[common.site_label]}"
            unset 'object_widths[2]'
        fi
        if ((object_widths[0] < ${#object_title})); then
            object_widths[0]=${#object_title}
        fi
        for width in "${object_widths[@]}"; do
            object_width=$((object_width + width + 3))
        done
        for width in "${cron_widths[@]}"; do
            cron_width=$((cron_width + width + 3))
        done
        if ((object_width < ${#title})); then
            gap=$((gap + ${#title} - object_width))
        fi
        if ((object_width + gap + cron_width <= terminal_columns)); then
            titles[0]="$object_title"
            for row_offset in "${!cron_users[@]}"; do
                values[row_offset+1]="${cron_users[row_offset]}"
            done
            mapfile -t left < <(print_objects_table object_rows object_widths)
            mapfile -t right < <(print_objects_table cron_rows cron_widths)
            printf '\n%s%*sCRON\n' "$title" "$((object_width + gap - ${#title}))" ""
            printf -v padding '%*s' "$object_width" ""
            for ((line = 0; line < ${#left[@]} || line < ${#right[@]}; line++)); do
                printf '%s' "${left[line]:-$padding}"
                if ((line < ${#right[@]})); then
                    printf '%*s%s' "$gap" "" "${right[line]}"
                fi
                printf '\n'
            done
            return 0
        fi
    fi

    printf '\n%s\n' "$title"
    for column in "${!widths[@]}"; do
        table_width=$((table_width + widths[column] + 3))
    done
    excess=$((table_width - terminal_columns))
    # Сначала сохраняем заголовки, затем сокращаем их. В очень узком окне помещаем рамку.
    for ((pass = 0; pass < 3 && excess > 0; pass++)); do
        for column in "${shrink_order[@]}"; do
            [[ -n "${widths[column]+x}" ]] || continue
            ((excess > 0)) || break
            minimum=1
            if ((pass < 2)); then
                minimum=${compact[column]}
            fi
            if ((pass == 0 && ${#titles[column]} > minimum)); then
                minimum=${#titles[column]}
            fi
            ((widths[column] > minimum)) || continue
            reduction=$((widths[column] - minimum))
            ((reduction <= excess)) || reduction=$excess
            widths[column]=$((widths[column] - reduction))
            excess=$((excess - reduction))
        done
    done

    print_objects_table all_rows widths
)

# Создание и обновление вызывают эту функцию только для подготовленного временного списка.
add_cron_backup_objects() {
    local list_file="$1"
    local new_objects_remote="${2:-$rclone_remote}"
    local user target type rest user_path key cron_target suffix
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
                printf -- "${MSG[backup.list.cron_duplicate]}\n" "$YELLOW$user$WHITE" >&2
                return 1
            fi
            cron_targets["$user"]="$target"
        fi
    done < "$list_file"
    for user in "${!cron_targets[@]}"; do
        key="${user}|${cron_targets[$user]}"
        if [[ -n "${duplicate_names[$key]+x}" ]]; then
            printf -- "${MSG[backup.list.cron_conflict]}\n" "$YELLOW${cron_targets[$user]}$WHITE" "$user" >&2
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

    printf '%s\n' "${new_rows[@]}" >> "$list_file" || return 1
    BACKUP_CRON_ADDED=${#new_rows[@]}
    for user in "${new_users[@]}"; do
        printf -- "${MSG[backup.list.cron_added]}\n" "$GREEN$user$WHITE"
    done
    printf -- "${MSG[backup.list.cron_settings]}\n" "$GREEN$new_objects_remote$WHITE"
}

# Единственный результат в stdout — имя полностью записанного архива.
backup_local_export() (
    local SITE_USER="$1" SITE_NAME="$2" db="$3" SITE_GID
    local DOWNLOADS="/var/www/$SITE_USER/backups/$SITE_NAME/downloads"
    local site_base="/var/www/$SITE_USER" site_path="/var/www/$SITE_USER/www/$SITE_NAME"
    local temporary archive_id archive blocks tar_status=0
    umask 077
    if ! SITE_GID="$(id -g -- "$SITE_USER")" ||
       [[ ! -d "$DOWNLOADS" || "$(realpath -e -- "$DOWNLOADS")" != "$DOWNLOADS" ||
          "$(stat -c '%u:%g:%a' -- "$DOWNLOADS")" != "0:$SITE_GID:750" ]] ||
       ! backup_root_managed_path "$DOWNLOADS"; then
        printf '%s\n' "${MSG[joomla_backup.job_permissions]}" >&2
        return 1
    fi
    (backup_source_enter_user "$site_base" "$site_path") || return 21
    backup_cleanup_exports "$DOWNLOADS" || return 1
    temporary="$(mktemp -d -- "$DOWNLOADS/.export.XXXXXXXX")" || return 1
    trap 'rm -rf -- "$temporary"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' HUP TERM
    archive_id="$(date +%Y-%m-%d_%H-%M-%S)" && [[ "$archive_id" =~ ^${BACKUP_SNAPSHOT_TIME_PATTERN}$ ]] || return 1
    archive="${SITE_NAME}_$archive_id.tar.gz"

    blocks="$(backup_export_blocks "$DOWNLOADS")" || return 1
    if ! (ulimit -f "$blocks" && backup_dump_gzip "$db") > "$temporary/$SITE_NAME.sql.gz"; then
        return 20
    fi
    blocks="$(backup_export_blocks "$DOWNLOADS")" || return 1
    (
        ulimit -f "$blocks" || exit 2
        backup_source_tar_gzip "$site_base" "$site_path" "$SITE_NAME" admin "$temporary" \
            {backup_lock_fd}>&- </dev/null
    ) > "$temporary/archive" || tar_status=$?
    ((tar_status == 0 || tar_status == 1)) || return 21
    [[ -s "$temporary/archive" ]] || return 21
    if ((tar_status == 1)); then
        gzip -t -- "$temporary/archive" || return 21
    fi
    if ! chgrp -- "$SITE_GID" "$temporary/archive" || ! chmod 0640 -- "$temporary/archive" ||
       ! mv -nT -- "$temporary/archive" "$DOWNLOADS/$archive" || [[ -e "$temporary/archive" ]]; then
        return 1
    fi
    printf '%s\n' "$archive" || return 1
    ((tar_status == 0)) || return 25
)

# Подоболочка закрывает дескриптор блокировки при выходе, включая ранний return.
backupall() (
    local backup_scope="${1:-all}"
    local backup_lock_file="/run/lock/rish-backup.lock"
    local backup_lock_fd backup_lock_status=0 backup_lock_umask
    local -a lock_options=(-n)

    backup_log() {
        if command -v logger >/dev/null 2>&1; then
            logger -t rish-backup -- "$1"
        fi
    }

    backup_error_detail() {
        local message
        printf -v message -- "$@"
        printf '%s\n' "$message" >&2
        backup_log "$message"
    }

    if ! command -v flock >/dev/null 2>&1; then
        printf -- "${MSG[common.command_missing]}\n" "${LRED}flock$WHITE" >&2
        return 1
    fi
    if [[ -L "$backup_lock_file" || ( -e "$backup_lock_file" && ! -f "$backup_lock_file" ) ]]; then
        printf -- "${MSG[backup.run.lock_unsafe]}\n" "$LRED$backup_lock_file$WHITE" >&2
        return 1
    fi

    # Файл не удаляем: все запуски должны блокировать один и тот же inode.
    backup_lock_umask="$(umask)"
    umask 077
    if ! exec {backup_lock_fd}>> "$backup_lock_file"; then
        umask "$backup_lock_umask"
        printf -- "${MSG[backup.run.lock_open_failed]}\n" "$LRED$backup_lock_file$WHITE" >&2
        return 1
    fi
    umask "$backup_lock_umask"

    if [[ "$backup_scope" == local ]]; then
        lock_options=(-w 300)
    fi
    flock "${lock_options[@]}" -E 75 "$backup_lock_fd" || backup_lock_status=$?
    if [[ "$backup_lock_status" -eq 75 ]]; then
        printf '%s\n' "${MSG[backup.run.busy]}" >&2
        backup_log "${MSG[backup.run.busy]}"
        return 75
    fi
    if [[ "$backup_lock_status" -ne 0 ]]; then
        printf -- "${MSG[backup.run.lock_failed]}\n" "$LRED$backup_lock_file$WHITE" >&2
        return 1
    fi

    # За время ожидания могли измениться сайт и привязка БД.
    # Для обеих заявок из админки определяем их под общей блокировкой.
    case "$backup_scope" in
        local|storage)
            local site_status=0
            backup_admin_site "$@" || site_status=$?
            if ((site_status == 25)); then
                backup_error_detail "${MSG[archive.files_changed]}" "$3"
            fi
            return "$site_status"
            ;;
        selected) backup_single_record "$2" selected "${3:-}" ;;
        *) backup_from_list "$@" ;;
    esac
)

backup_from_list() {
    local overall_status=0
    local backup_scope="${1:-all}" backup_list_file="${2:-$backupall2}" remote_override="${3:-}"
    local DATE_DIR DATE_TS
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
    local valid_remotes requested_remote
    local -a EXCLUDE_OPTS EXCLUDE_DIRS REMOTE_DIRS DATE_DIRS FAILED_REMOVALS
    local -A KEEP_DIRS MONTHLY_MONTHS DATE_DIR_HAS_FILES RETENTION_GROUPS GROUP_DATES

    if ! valid_remotes="$(rclone listremotes 2>/dev/null)"; then
        backup_error_detail "${MSG[backup.list_failed]}"
        [[ "$backup_scope" != admin ]] || return 23
        return 1
    elif [[ -z "$valid_remotes" ]]; then
        backup_error_detail "${MSG[backup.no_remotes]}"
        [[ "$backup_scope" != admin ]] || return 23
        return 1
    fi
    if [[ -n "$remote_override" ]] && ! is_remote_configured "$remote_override" "$valid_remotes"; then
        backup_error_detail "${MSG[backup.site.remote_missing]}" "$remote_override"
        return 1
    fi

    # Все облачные архивы одного запуска получают общую метку с точностью до минуты.
    if ! DATE_TS="$(/bin/date '+%Y-%m-%d_%H-%M')" ||
       [[ ! "$DATE_TS" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}$ ]]; then
        printf '%s\n' "${MSG[backup.run.date_failed]}"
        return 1
    fi
    DATE_DIR="${DATE_TS%%_*}"
    DATE_DIR="${DATE_DIR//-/.}"

    if [[ -z "${DIR_BACKUP:-}" ]] || ! backup_dir="$(realpath -m -- "$DIR_BACKUP")" || [[ "$backup_dir" == "/" ]]; then
        printf -- "${MSG[backup.run.unsafe_dir]}\n" "${LRED}DIR_BACKUP$WHITE"
        return 1
    fi
    DIR_BACKUP="$backup_dir"

    if [[ "$backup_scope" == admin ]]; then
        backup_parent="$DIR_BACKUP"
        while [[ ! -e "$backup_parent" ]]; do
            backup_parent="${backup_parent%/*}"
            backup_parent="${backup_parent:-/}"
        done
        if [[ ! -d "$backup_parent" ]] || ! backup_root_managed_path "$backup_parent"; then
            backup_error_detail "${MSG[backup.run.root_dir]}"
            return 1
        fi
    fi
    if ! mkdir -p -- "$DIR_BACKUP"; then
        printf -- "${MSG[common.folder_create_failed]}\n" "$DIR_BACKUP" >&2
        return 1
    fi

    if [[ ! "$backup_queue_mib" =~ ^[0-9]{1,9}$ || ! "$backup_min_free_mib" =~ ^[0-9]{1,9}$ ]]; then
        backup_error_detail "${MSG[backup.run.invalid_limits]}"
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
        backup_error_detail "${MSG[backup.run.invalid_split]}" "$splitarchive"
        return 1
    fi
    queue_slots=$((10#$backup_queue_mib * 1024 * 1024 / part_size))
    reserve_bytes=$((10#$backup_min_free_mib * 1024 * 1024))
    if ((queue_slots < 1)); then
        backup_error_detail "${MSG[backup.run.queue_small]}" "$backup_queue_mib" "$splitarchive"
        return 1
    fi
    for stale_spool in "$DIR_BACKUP"/.rish-stream-*; do
        if [[ "${stale_spool##*/}" =~ ^\.rish-stream-[[:alnum:]]{10}$ &&
              -d "$stale_spool" && ! -L "$stale_spool" && -O "$stale_spool" ]]; then
            if ! rm -rf -- "$stale_spool"; then
                printf -- "${MSG[backup.run.stale_failed]}\n" "$stale_spool" >&2
                return 1
            fi
        fi
    done

    declare -A CLEANUP_TARGETS CLEANUP_REMOTES

    backup_show_stage() {
        local message
        printf -v message -- "$@"
        if [[ -t 2 ]]; then
            printf '\r\033[K%s' "$message" >&2
        else
            printf '%s\n' "$message"
        fi
    }

    backup_clear_stage() {
        if [[ -t 2 ]]; then
            printf '\r\033[K' >&2
        fi
    }

    backup_object_error() {
        local message
        printf -v message -- "$@"
        overall_status=1
        backup_clear_stage
        printf '%s: %s\n' "$LRED${MSG[common.error]}$WHITE" "$message"
        backup_log "$message"
    }

    backup_cleanup_warning() {
        local message
        printf -v message -- "$@"
        printf '%s: %s\n' "$YELLOW${MSG[common.warning]}$WHITE" "$message"
        backup_log "$message"
    }

    backup_cleanup_error_summary() {
        local error_text="$1"

        error_text="${error_text##*$'\n'}"
        error_text="${error_text//$'\r'/}"
        error_text="${error_text//$'\t'/ }"
        if [[ -z "$error_text" ]]; then
            error_text="${MSG[common.unknown_error]}"
        fi
        printf '%.400s' "$error_text"
    }

    remove_remote_backup_dir() {
        local remote_name="$1"
        local remote_user="$2"
        local remote_dir="$3"
        local has_files="${4:-0}"
        local remote_path="${remote_name}:${server}/${remote_user}/${remote_dir}"
        local parent_path="${remote_name}:${server}/${remote_user}/"
        local remaining_dirs listed_dir purge_error delete_error rmdir_error verify_error
        local delete_failed=0

        BACKUP_REMOVE_ERROR=""

        # Если при обходе файлов не видно, пробуем только rmdir.
        # В каталоге могут быть подкаталоги или уже появиться новые файлы.
        if [[ "$has_files" == 1 ]]; then
            if purge_error="$(rclone purge "$remote_path" 2>&1)"; then
                return 0
            fi
            if ! delete_error="$(rclone delete --rmdirs "$remote_path" 2>&1)"; then
                delete_failed=1
            fi
        fi
        if rmdir_error="$(rclone rmdir "$remote_path" 2>&1)"; then
            return 0
        fi

        if ! remaining_dirs="$(rclone lsf --dirs-only "$parent_path" 2>&1)"; then
            verify_error="$(backup_cleanup_error_summary "$remaining_dirs")"
            printf -v BACKUP_REMOVE_ERROR -- "${MSG[backup.run.verify_removal_failed]}" "$verify_error"
            return 1
        fi
        while IFS= read -r listed_dir; do
            listed_dir="${listed_dir%/}"
            if [[ "$listed_dir" == "$remote_dir" ]]; then
                if ((delete_failed)); then
                    BACKUP_REMOVE_ERROR="delete: $(backup_cleanup_error_summary "$delete_error")"
                elif [[ "$has_files" != 1 || -n "$rmdir_error" ]]; then
                    BACKUP_REMOVE_ERROR="rmdir: $(backup_cleanup_error_summary "$rmdir_error")"
                else
                    BACKUP_REMOVE_ERROR="purge: $(backup_cleanup_error_summary "$purge_error")"
                fi
                return 1
            fi
        done <<< "$remaining_dirs"
        return 0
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
                    backup_error_detail "$RISH_BACKUP_SPACE_CHECK_FAILED" "${spool%/*}" "$FILE"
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
                    backup_error_detail "$RISH_BACKUP_LOW_SPACE" "${spool%/*}" "$FILE" \
                        "$((available / 1048576))" "$(((RISH_BACKUP_RESERVE + RISH_BACKUP_PART_SIZE + 1048575) / 1048576))"
                    : > "$spool/low-space"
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
        # Статусы для админки Joomla не зависят от языка панели RISH.
        if [[ "$backup_scope" == admin ]] && declare -F report_joomla_backup_progress >/dev/null; then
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
            printf -- "%s${MSG[backup.run.uploading_part]}\n" "$clear_progress" "$GREEN$part$WHITE" >&2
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
                if [[ "$backup_scope" == admin ]]; then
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
        local existing_parts listing_status=0 include_db=0
        local -a pending
        shopt -s nullglob dotglob
        umask 077
        # Не начинаем отправку файлов, если не удалось проверить наличие базы.
        if [[ "$TYPE" == db ]]; then
            include_db=1
        elif [[ "$TYPE" != cron && -n "$DB" ]]; then
            if rish_database_exists "$DB"; then
                include_db=1
            elif [[ $? == 2 ]]; then
                backup_clear_stage
                backup_error_detail "${MSG[common.db_check_failed]}" "$DB"
                [[ "$backup_scope" != admin ]] || return 24
                return 1
            fi
        fi
        if ! available="$(backup_free_bytes "$DIR_BACKUP")"; then
            backup_clear_stage
            backup_error_detail "${MSG[backup.run.space_check_failed]}" "$DIR_BACKUP" "$TARGET"
            return 1
        fi
        if ((available < reserve_bytes + part_size)); then
            backup_clear_stage
            backup_error_detail "${MSG[backup.run.low_space]}" "$DIR_BACKUP" "$TARGET" \
                "$((available / 1048576))" "$(((reserve_bytes + part_size + 1048575) / 1048576))"
            [[ "$backup_scope" != admin ]] || return 26
            return 1
        fi
        snapshot_remote="${REMOTE}:${server}/${USER}/${DATE_DIR}"
        if [[ "$backup_scope" == admin ]] || ((publish_site_origin)); then
            existing_parts="$(
                [[ "$backup_scope" == admin ]] || exec 2>/dev/null
                rclone lsf --files-only --max-depth 1 --include "${name}.*" \
                    --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                    "$snapshot_remote/" </dev/null
            )" || listing_status=$?
            if ((listing_status != 0 && listing_status != 3)); then
                backup_error_detail "${MSG[backup.run.name_check_failed]}" "$name"
                return 23
            fi
            if [[ -n "$existing_parts" ]]; then
                backup_error_detail "${MSG[backup.run.name_taken]}" "$name"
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
            if ((archive_file_status == 1)) && [[ "$backup_scope" != admin ]]; then
                # После остановки загрузчика предупреждение не смешается с прогрессом.
                backup_clear_stage
                backup_cleanup_warning "${MSG[archive.files_changed]}" "$TARGET"
            fi
            if ((upload_complete == 0)) && [[ -s "$spool/attempted-parts" ]]; then
                backup_clear_stage
                if [[ -e "$spool/end-started" ]]; then
                    # Хранилище могло принять .end даже при обрыве ответа.
                    backup_cleanup_warning "${MSG[backup.run.parts_kept]}" "$TARGET"
                else
                    delete_error="$(rclone delete --max-depth 1 --files-from-raw "$spool/attempted-parts" \
                        --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                        "$snapshot_remote/" </dev/null 2>&1)" || delete_status=$?
                    if ((delete_status != 0 && delete_status != 3)); then
                        backup_cleanup_warning "${MSG[backup.run.parts_remove_failed]}" "$TARGET" "$REMOTE" \
                            "$(backup_cleanup_error_summary "$delete_error")"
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
        # Фильтр split запускается в отдельном Bash без массива MSG.
        export RISH_BACKUP_SPACE_CHECK_FAILED="${MSG[backup.run.space_check_failed]}"
        export RISH_BACKUP_LOW_SPACE="${MSG[backup.run.low_space]}"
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
                backup_error_detail "${MSG[backup.run.cron_failed]}" "$USER" "$cron_message"
                return 1
            fi
        else
            if ((include_db)); then
                backup_show_stage "${MSG[archive.creating_dump]}" "$GREEN$DB$WHITE"
                report_storage_progress 'Создаётся дамп базы данных.'
                if ! create_database_parts "$DB" "${name}.sql.gz${age_suffix}-part-"; then
                    if [[ "$backup_scope" == admin ]]; then
                        [[ ! -e "$spool/storage-error" ]] || return 23
                        [[ ! -e "$spool/low-space" ]] || return 26
                        return 20
                    fi
                    return 1
                fi
                if ((publish_site_origin)); then
                    IFS= read -r sql_next_part < "$spool/part-number" || return 1
                fi
            elif [[ "$backup_scope" == admin ]]; then
                backup_error_detail "${MSG[backup.run.db_unavailable]}" "$TARGET"
                return 24
            elif [[ -n "$DB" ]]; then
                backup_clear_stage
                printf -- "${MSG[backup.run.files_only]}\n" "$YELLOW$DB$WHITE"
            fi
            if [[ "$TYPE" == db ]]; then
                archive_extension=sql.gz
            else
                report_storage_progress 'Создаётся архив файлов сайта.'
                create_file_parts "${name}.tar.gz${age_suffix}-part-" "$spool/progress.lock" || archive_file_status=$?
                # Прежний обработчик --joomla-site не знает о готовой копии с предупреждением.
                if ((archive_file_status >= 2)) ||
                   [[ "$archive_file_status" == 1 && "${BACKUP_MENU_ARGS[0]:-}" == --joomla-site ]]; then
                    [[ "$backup_scope" == admin ]] || return 1
                    backup_error_detail "${MSG[archive.tar_failed]}" "$TARGET" "$archive_file_status"
                    [[ ! -e "$spool/storage-error" ]] || return 23
                    [[ ! -e "$spool/low-space" ]] || return 26
                    ((archive_file_status != 1)) || return 22
                    return 21
                fi
            fi
        fi

        pending=("$spool"/pending/*)
        if ((${#pending[@]} != 1)) ||
           [[ "${pending[0]##*/}" != "${name}.${archive_extension}${age_suffix}-part-"* ]]; then
            backup_clear_stage
            printf '%s\n' "${MSG[archive.last_part_failed]}" >&2
            return 1
        fi
        mv -- "${pending[0]}" "${pending[0]}.end" || return 1
        : > "$spool/done" || return 1
        wait "$uploader_pid" || uploader_status=$?
        uploader_pid=""
        if ((uploader_status == 0)); then
            upload_complete=1
            if ((publish_site_origin && sql_next_part > 1)); then
                tar_name="${name}.tar.gz${age_suffix}"
                sql_name="${name}.sql.gz${age_suffix}"
                if ! IFS= read -r tar_next_part < "$spool/part-number" ||
                   ! printf 'rish-site-root-only-v2\n%s;%s;%s\n%s;%s\n%d;%d\n' \
                        "$USER" "$TARGET" "$DB" "$tar_name" "$sql_name" \
                        "$((tar_next_part - 1))" "$((sql_next_part - 1))" > "$spool/origin" ||
                   ! rclone copyto --immutable --contimeout 30s --timeout 2m --retries 3 --low-level-retries 3 \
                        "$spool/origin" "$snapshot_remote/$tar_name.rish-origin.txt" </dev/null >&2; then
                    backup_error_detail "${MSG[backup.run.origin_failed]}" "$TARGET"
                    [[ "$backup_scope" != admin ]] || return 23
                fi
            fi
            if [[ "$backup_scope" == admin && "$archive_file_status" -eq 1 ]]; then
                return 25
            fi
        elif [[ "$backup_scope" == admin && -e "$spool/storage-error" ]]; then
            return 23
        fi
        return "$uploader_status"
    )

    create_database_parts() {
        local db_name="$1"
        local output_prefix="$2"

        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            (set -o pipefail; backup_dump_gzip "$db_name" \
                | age "${BACKUP_AGE_ARGS[@]}" \
                | stage_backup_parts "$output_prefix")
        else
            (set -o pipefail; backup_dump_gzip "$db_name" | stage_backup_parts "$output_prefix")
        fi
    }

    create_file_parts() (
        local output_prefix="$1" progress_lock="$2"
        local -a pipeline_status=() progress_opts=()
        local -a tar_command
        local tar_status
        local age_status=0
        local split_status

        if [[ "$backup_scope" != admin && -t 2 ]]; then
            local -x RISH_ARCHIVE_PROGRESS_LABEL="${MSG[archive.progress]}" RISH_BACKUP_MIB="${MSG[common.mib]}"
            # GNU tar считает записи по TAR_BLOCKING_FACTOR блоков размером 512 байт.
            # Пропускаем кадр, пока строку терминала обновляет rclone.
            # shellcheck disable=SC2016
            progress_opts=(--checkpoint="$checkpoint"
                --checkpoint-action=exec='flock -n "$RISH_BACKUP_SPOOL/progress.lock" printf "\r%s %s %s\033[K" "$RISH_ARCHIVE_PROGRESS_LABEL" "$((TAR_CHECKPOINT * TAR_BLOCKING_FACTOR / 2048))" "$RISH_BACKUP_MIB" >&2 || :')
            flock -n "$progress_lock" printf '\r\033[K%s' "${MSG[archive.creating_files]}" >&2 || true
        else
            printf '%s\n' "${MSG[archive.creating_files]}"
        fi

        if [[ "$backup_scope" == admin ]]; then
            exec {backup_lock_fd}>&- </dev/null
        fi
        tar_command=(backup_source_tar_gzip "/var/www/$USER" "$source_path" "$TARGET" "$backup_scope" ""
            --record-size="$recordsize" "${progress_opts[@]}" "${EXCLUDE_OPTS[@]}")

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
            printf '%s\n' "${MSG[backup.run.cron_temp_failed]}"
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
                printf -- "${MSG[backup.run.cron_read_failed]}\n" "$(backup_cleanup_error_summary "$cron_message")"
                return 1
            fi
        fi

        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            if ! tar -czf - -C "$cron_dir" "$cron_file" \
                | age "${BACKUP_AGE_ARGS[@]}" \
                | stage_backup_parts "$output_prefix"; then
                printf '%s\n' "${MSG[backup.run.cron_encrypt_failed]}"
                return 1
            fi
        else
            if ! tar -czf - -C "$cron_dir" "$cron_file" \
                | stage_backup_parts "$output_prefix"; then
                printf '%s\n' "${MSG[backup.run.cron_create_failed]}"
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
            backup_object_error "${MSG[backup.run.invalid_object]}"
            continue
        fi

        if ! backup_parse_archive_policy "$ARCHIVE_FLAG"; then
            backup_object_error "${MSG[archive.skipped]}" "$TARGET" "$BACKUP_ARCHIVE_POLICY_ERROR"
            continue
        fi
        if [[ "$BACKUP_ARCHIVE_MODE" == "disabled" ]]; then
            printf -- "${MSG[backup.run.disabled]}\n" "$YELLOW$TARGET$WHITE"
            continue
        fi
        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            if ! backup_validate_age_recipients; then
                backup_object_error "${MSG[archive.crypto_skipped]}" "$TARGET" "$BACKUP_ARCHIVE_POLICY_ERROR"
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
            requested_remote="$REMOTE"
            if [[ "$backup_scope" == admin ]]; then
                # Из админки разрешена отправка только в назначенное хранилище.
                if ! backup_joomla_storage_valid "$REMOTE"; then
                    backup_object_error "${MSG[common.storage_settings]}"
                    return 23
                fi
            elif [[ "$backup_scope" != auto ]] && ! is_remote_configured "$REMOTE" "$valid_remotes"; then
                REMOTE="${REMOTE%%[[:space:]]*}"
                if ! is_remote_configured "$REMOTE" "$valid_remotes"; then
                    REMOTE="$rclone_remote"
                fi
            fi
            if ! is_remote_configured "$REMOTE" "$valid_remotes"; then
                backup_object_error "${MSG[backup.run.remote_missing]}" "$requested_remote" "$TARGET"
                [[ "$backup_scope" != admin ]] || return 23
                continue
            fi
            if [[ "$REMOTE" != "$requested_remote" ]]; then
                printf -- "${MSG[backup.run.remote_fallback]}\n" "$LRED$requested_remote$WHITE" "$YELLOW$REMOTE$WHITE"
            fi
        fi

        source_path="/var/www/${USER}/www/${TARGET}"
        if [[ "$TYPE" == "cron" ]]; then
            if ! id -u -- "$USER" >/dev/null 2>&1; then
                backup_object_error "${MSG[backup.run.cron_user_missing]}" "$USER"
                continue
            fi
            if ! awk -F';' -v user="${USER//\\/\\\\}" -v target="${TARGET//\\/\\\\}" '
                ($1 "") == (user "") && (($2 "") == (target "") || $3 == "cron") { count++ }
                END { exit count != 1 }
            ' < "$backup_list_file"; then
                backup_object_error "${MSG[backup.run.cron_duplicate]}" "$USER" "$TARGET"
                continue
            fi
        elif [[ ! -d "$source_path" ]]; then
            backup_object_error "${MSG[backup.run.dir_missing]}" "$TARGET" "$source_path"
            continue
        elif [[ "$TYPE" != db ]] && ! (backup_source_enter_user "/var/www/$USER" "$source_path"); then
            backup_object_error "${MSG[backup.run.dir_open_failed]}" "$TARGET"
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
            backup_object_error "${MSG[backup.run.db_required]}" "$TARGET"
            continue
        fi
        if [[ "$BACKUP_ARCHIVE_MODE" == "crypto" ]]; then
            printf -- "${MSG[archive.encryption]}\n" "${GREEN}age$WHITE" "$YELLOW${#BACKUP_AGE_RECIPIENTS[@]}$WHITE"
        fi
        if [ "$TYPE" = "cron" ]; then
            backup_show_stage "${MSG[backup.run.cron]}" "$GREEN$USER$WHITE"
        elif [ "$TYPE" = "site" ]; then
            backup_show_stage "${MSG[backup.run.site]}" "$GREEN$TARGET$WHITE"
        elif [ "$TYPE" = "db" ]; then
            backup_show_stage "${MSG[backup.run.db]}" "$GREEN$TARGET$WHITE"
        else
            backup_show_stage "${MSG[backup.run.folder]}" "$GREEN$TARGET$WHITE"
        fi
        archive_status=0
        backup_stream_object "$archive_name" || archive_status=$?
        backup_clear_stage
        if [[ "$backup_scope" == admin && "$archive_status" -eq 25 ]]; then
            return 25
        elif ((archive_status == 0)); then
            printf -- "${MSG[backup.run.uploaded]}\n" "$GREEN$TARGET$WHITE" "$GREEN$REMOTE$WHITE"
            CLEANUP_TARGETS["$REMOTE|$USER"]=1
            CLEANUP_REMOTES["$REMOTE"]=1
        elif [[ "$TYPE" == cron && "$archive_status" -eq 2 ]]; then
            printf -- "${MSG[backup.run.cron_empty]}\n" "$YELLOW$USER$WHITE"
        elif ((archive_status == 130 || archive_status == 143)); then
            return "$archive_status"
        else
            backup_object_error "${MSG[backup.run.failed]}" "$TARGET" "$REMOTE"
            # В этом режиме список состоит из одной записи, а код нужен обработчику заявки.
            [[ "$backup_scope" != admin ]] || return "$archive_status"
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
        backup_object_error "${MSG[backup.run.invalid_retention]}" keeplast 1 "$retention_limit"
    else
        keep_last_count=$((10#$keeplast))
        if ((keep_last_count < 1 || keep_last_count > retention_limit)); then
            backup_object_error "${MSG[backup.run.invalid_retention]}" keeplast 1 "$retention_limit"
            keep_last_count=""
        fi
    fi
    if [[ ! "${keepmonthly:-}" =~ ^[0-9]+$ || ${#keepmonthly} -gt 5 ]]; then
        backup_object_error "${MSG[backup.run.invalid_retention]}" keepmonthly 0 "$retention_limit"
    else
        keep_monthly_count=$((10#$keepmonthly))
        if ((keep_monthly_count > retention_limit)); then
            backup_object_error "${MSG[backup.run.invalid_retention]}" keepmonthly 0 "$retention_limit"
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
        if [[ -z "$keep_last_count" || -z "$keep_monthly_count" ]]; then
            continue
        fi
        printf -- "${MSG[backup.run.rotating]}\n" "$USER" "$REMOTE"
        REMOTE_DIRS=()
        DATE_DIRS=()
        KEEP_DIRS=()
        MONTHLY_MONTHS=()
        DATE_DIR_HAS_FILES=()
        RETENTION_GROUPS=()
        GROUP_DATES=()
        if ! remote_dirs_output="$(rclone lsf --dirs-only "${REMOTE}:${server}/${USER}/" 2>&1)"; then
            remote_list_error="$(backup_cleanup_error_summary "$remote_dirs_output")"
            backup_cleanup_warning "${MSG[backup.run.list_failed]}" "$USER" "$REMOTE" "$remote_list_error"
            continue
        fi
        if ! remote_files_output="$(rclone lsf -R --max-depth 3 --files-only "${REMOTE}:${server}/${USER}/" 2>&1)"; then
            remote_list_error="$(backup_cleanup_error_summary "$remote_files_output")"
            backup_cleanup_warning "${MSG[backup.run.contents_failed]}" "$USER" "$REMOTE" "$remote_list_error"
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
            if [[ "$OLD_DIR" =~ ^[0-9]{4}\.(0[1-9]|1[0-2])\.(0[1-9]|[12][0-9]|3[01])$ ]]; then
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
                if ! remove_remote_backup_dir "$REMOTE" "$USER" "$OLD_DIR" "${DATE_DIR_HAS_FILES[$OLD_DIR]:-0}"; then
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
                printf -v failed_more -- "${MSG[backup.site.more]}" "$((failed_count - failed_limit))"
                failed_removals_text+=", $failed_more"
            fi
            backup_cleanup_warning "${MSG[backup.run.removal_failed]}" "$USER" "$REMOTE" "$failed_count" \
                "$failed_removals_text" "${first_remove_error:-${MSG[common.unknown_error]}}"
        fi
    done

    for REMOTE in "${!CLEANUP_REMOTES[@]}"; do
        if [ -z "$REMOTE" ]; then
            continue
        fi
        if rclone cleanup "${REMOTE}:" >/dev/null 2>&1; then
            printf -- "${MSG[backup.run.cleanup_done]}\n" "$GREEN$REMOTE$WHITE"
        else
            printf -- "${MSG[backup.run.cleanup_failed]}\n" "$YELLOW$REMOTE$WHITE"
        fi
    done

    return "$overall_status"
}

# У mv -n пропуск занятого имени тоже может вернуть 0. Проверяем, что файл перемещён.
install_new_backup_list() {
    mv -nT -- "$1" "$2" && [[ ! -e "$1" ]]
}

# Файл готовим рядом с целевым, чтобы заменить его одним переименованием.
save_backup_list() {
    local prepared="$1" target="$2"
    if [[ -f "$target" ]]; then
        chown --reference="$target" "$prepared" && chmod --reference="$target" "$prepared" || return 1
    fi
    mv -fT -- "$prepared" "$target"
}

write_backup_list_objects() {
    local tmp_list="$1" list_remote="$2" file name type db owner description database
    local maxlen=0 number=0
    local -a folders=()

    printf '%s\n' "$BACKUP_LIST_HEADER" > "$tmp_list" || return 1

    # directory содержит настраиваемый glob, например /var/www/*/www.
    shopt -s nullglob
    # shellcheck disable=SC2231
    for file in $directory/*; do
        name="${file##*/}"
        [[ -d "$file" && "$name" != 000-default ]] || continue
        if [[ "$name" == *';'* || "$name" == *[$'\r\n']* ]]; then
            printf -- "${MSG[backup.list.invalid_folder]}\n" "$YELLOW$file$WHITE" >&2
            return 1
        fi
        folders+=("$file")
        if ((${#name} > maxlen)); then
            maxlen=${#name}
        fi
    done

    for file in "${folders[@]}"; do
        name="${file##*/}"
        owner=$(basename "$(dirname "$(dirname "$file")")")
        type="$(object_type_for_target "$name")"
        db=""
        backup_object_type_label "$type" description
        if [[ "$type" == site ]]; then
            db="$(current_backup_site_database "$owner" "$name")" || return 1
            printf -v database -- "${MSG[common.database]}" "${db:-—}"
            description+=" · $database"
        fi
        number=$((number + 1))
        printf '%3d. %s%*s  %s\n' "$number" "$GREEN$name$WHITE" "$((maxlen - ${#name}))" "" "$description"
        printf '%s;%s;%s;%s;%s;yes;\n' "$owner" "$name" "$type" "$db" "$list_remote" >> "$tmp_list" || return 1
    done
    if ! add_cron_backup_objects "$tmp_list" "$list_remote"; then
        printf '%s\n' "${MSG[backup.list.cron_failed]}" >&2
        return 1
    fi
}

createlist() (
    local list_file="${1:-$backupall2}" list_remote="${2-$rclone_remote}" mode="${3:-main}" copy_source="${4:-}"
    local list_target="$list_file" tmp_list replace=0

    printf '\n%s\n\n' "${MSG[backup.list.creating]}"
    if [[ -e "$list_file" || -L "$list_file" ]]; then
        printf -- "${MSG[common.file_exists]}\n" "$YELLOW$list_file$WHITE"
        [[ "$mode" == main || "$mode" == recreate ]] || return 1
        if [[ ! -f "$list_file" ]] || ! list_target="$(realpath -e -- "$list_file")"; then
            printf -- "${MSG[common.file_unavailable]}\n" "$LRED$list_file$WHITE" >&2
            return 1
        fi
        printf '%s\n\n' "${MSG[backup.list.overwrite_warning]}"
        if ! vertical_menu current 1 0 5 default=1 "${MSG[backup.list.recreate]}" "${MSG[common.cancel]}"; then
            printf '%s\n' "${MSG[common.action_cancelled]}"
            return 1
        fi
        replace=1
    elif [[ "$mode" == recreate ]]; then
        printf -- "${MSG[common.file_unavailable]}\n" "$LRED$list_file$WHITE" >&2
        return 1
    fi

    if ! tmp_list="$(mktemp -- "$(dirname -- "$list_target")/.${list_target##*/}.rish-tmp.XXXXXX")"; then
        printf '%s\n' "${MSG[common.temp_file_failed]}" >&2
        return 1
    fi
    trap 'rm -f -- "$tmp_list"; printf "%s\n" "${MSG[backup.list.unchanged]}" >&2' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ "$mode" == copy && -z "$list_remote" ]]; then
        # В пустом списке сохраняем заголовок, комментарии и пробелы как есть.
        cat -- "$copy_source" > "$tmp_list" || return 1
    elif [[ "$mode" == copy ]]; then
        if ! backup_list_remote_data "$copy_source" "$list_remote" update > "$tmp_list"; then
            printf -- "${MSG[backup.list.invalid]}\n" "$YELLOW$copy_source$WHITE" >&2
            return 1
        fi
    else
        write_backup_list_objects "$tmp_list" "$list_remote" || return 1
    fi
    if ((replace)); then
        save_backup_list "$tmp_list" "$list_target"
    else
        install_new_backup_list "$tmp_list" "$list_target"
    fi || {
        printf -- "${MSG[backup.list.save_failed]}\n" "$LRED$list_file$WHITE" >&2
        return 1
    }
    trap - EXIT
    printf -- "${MSG[backup.list.created]}\n\n" "$GREEN$list_file$WHITE"
)

create_backup_list_from_menu() {
    local list_action target_list list_remote="" suffix mode copy_source=""

    if ((${#backup_lists[@]} == 0)); then
        createlist
        return $?
    fi
    choose_backup_menu_item list_action "${MSG[backup.list.new]}" "${MSG[backup.list.copy]}" \
        "${MSG[backup.list.rebuild]}" || return 1
    case "$list_action" in
        0) mode=new ;;
        1)
            mode=copy
            select_backup_list copy_source || return 1
            if [[ -L "$copy_source" ]]; then
                copy_source="$(realpath -e -- "$copy_source")" || return 1
            fi
            ;;
        2) mode=recreate; select_backup_list target_list || return 1 ;;
        *) return 1 ;;
    esac
    if [[ "$mode" != recreate ]]; then
        printf '%s\nbackup_list_' "${MSG[backup.list.suffix]}"
        IFS= read -r -e suffix || return 1
        [[ -n "$suffix" ]] || return 1
        if [[ "$suffix" == */* || "$suffix" == *[[:cntrl:]]* || "$suffix" != *[![:space:]]* ]]; then
            printf '%s\n' "${MSG[backup.list.invalid_suffix]}" >&2
            return 1
        fi
        target_list="$SCRIPT_DIR/backup_list_$suffix"
        if [[ -e "$target_list" || -L "$target_list" ]]; then
            printf -- "${MSG[common.file_exists]}\n" "$YELLOW$target_list$WHITE" >&2
            return 1
        fi
    fi
    if [[ "$mode" != copy ]] || grep -Evq '^[[:space:]]*(#|$)' -- "$copy_source"; then
        select_backup_remote list_remote assign "$target_list" || return 1
    elif (( $? != 1 )); then
        printf -- "${MSG[backup.list.invalid]}\n" "$YELLOW$copy_source$WHITE" >&2
        return 1
    fi
    createlist "$target_list" "$list_remote" "$mode" "$copy_source"
}

updatelist() (
    local list_file="$1"
    local new_objects_remote=""
    local list_target tmp_list remote_summary remote_color="$GREEN" db_name db_status i
    local old_type old_label new_label
    local -a database_updates=()
    local removed=0
    local added=0
    local kept=0
    local line_no=0

    echo
    printf -- "${MSG[backup.list.updating]}\n" "$YELLOW$list_file$WHITE"
    echo

    if [[ ! -f "$list_file" || ! -r "$list_file" ]] || ! list_target="$(realpath -e -- "$list_file")"; then
        printf -- "${MSG[common.file_unavailable]}\n" "$LRED$list_file$WHITE" >&2
        return 1
    fi
    if ! remote_summary="$(backup_list_remote_summary "$list_file" 2>/dev/null)"; then
        remote_summary="${MSG[backup.list.remotes_unavailable]}"
        remote_color="$YELLOW"
    fi
    printf -- "${MSG[backup.list.current_remotes]}\n\n" "$remote_color$remote_summary$WHITE"
    select_backup_remote new_objects_remote update || return 1

    if ! tmp_list="$(mktemp -- "${list_target%/*}/.${list_target##*/}.rish-tmp.XXXXXX")"; then
        printf '%s\n' "${MSG[common.temp_file_failed]}" >&2
        return 1
    fi
    trap 'rm -f -- "$tmp_list"; printf "%s\n" "${MSG[backup.list.unchanged]}" >&2' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf '%s\n' "$BACKUP_LIST_HEADER" > "$tmp_list" || return 1
    declare -A EXISTING_TARGETS

    while IFS=';' read -r USER TARGET TYPE DB REMOTE ARCHIVE_FLAG EXCLUDE_LIST || [[ -n "$USER" ]]; do
        line_no=$((line_no + 1))
        if [ -z "$USER" ] || [ -z "$TARGET" ]; then
            continue
        fi
        case "$USER" in
            \#*)
                continue
                ;;
        esac

        if [[ "$TYPE" == "cron" ]]; then
            if ! id -u -- "$USER" >/dev/null 2>&1; then
                printf -- "${MSG[backup.list.removing_cron]}\n" "$line_no" "$YELLOW$USER$WHITE"
                removed=$((removed + 1))
                continue
            fi
            # Сохраняем собственные remote, archive и имя существующего объекта.
            printf '%s;%s;%s;%s;%s;%s;%s\n' "$USER" "$TARGET" "$TYPE" "$DB" "$REMOTE" "$ARCHIVE_FLAG" "$EXCLUDE_LIST" \
                >> "$tmp_list" || return 1
            kept=$((kept + 1))
            continue
        fi
        if [ ! -d "/var/www/${USER}/www/${TARGET}" ]; then
            printf -- "${MSG[backup.list.removing_object]}\n" "$line_no" "$YELLOW$TARGET$WHITE" "$USER"
            removed=$((removed + 1))
            continue
        fi

        old_type="$TYPE"
        if [ "$old_type" != "db" ]; then
            TYPE="$(object_type_for_target "$TARGET")"
        fi
        if [[ -n "$old_type" && "$old_type" != "$TYPE" ]]; then
            backup_object_type_label "$old_type" old_label
            backup_object_type_label "$TYPE" new_label
            printf -- "${MSG[backup.list.type_change]}\n" "$GREEN$TARGET$WHITE" "$USER" "$old_label" "$new_label"
        fi

        if [[ "$TYPE" == site && -z "$DB" ]]; then
            DB="$(current_backup_site_database "$USER" "$TARGET")" || return 1
            if [[ -n "$DB" ]]; then
                database_updates+=("$USER" "$TARGET" "$DB")
            fi
        elif [ "$TYPE" = "site" ] || [ "$TYPE" = "db" ]; then
            db_name="${DB:-$TARGET}"
            db_status=0
            db_exists "$db_name" || db_status=$?
            case "$db_status" in
                0) DB="$db_name" ;;
                # База может быть создана позднее. Сохраняем заданное администратором имя.
                1) ;;
                *)
                    printf -- "${MSG[backup.list.db_preserved]}\n" "$YELLOW$db_name$WHITE" "$YELLOW$TARGET$WHITE" "$USER" >&2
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
            >> "$tmp_list" || return 1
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
        if [[ "$TYPE" == site ]]; then
            db="$(current_backup_site_database "$currentuser" "$r")" || return 1
            if [[ -n "$db" ]]; then
                database_updates+=("$currentuser" "$r" "$db")
            fi
        fi

        printf '%s;%s;%s;%s;%s;yes;\n' "$currentuser" "$r" "$TYPE" "$db" "$new_objects_remote" \
            >> "$tmp_list" || return 1
        EXISTING_TARGETS["$key"]=1
        added=$((added + 1))
        if [ "$TYPE" = "site" ]; then
            printf -- "${MSG[backup.list.adding_site]}\n" "$GREEN$r$WHITE" "$currentuser"
        else
            printf -- "${MSG[backup.list.adding_folder]}\n" "$GREEN$r$WHITE" "$currentuser"
        fi
    done
    shopt -u nullglob

    if ! add_cron_backup_objects "$tmp_list" "$new_objects_remote"; then
        printf '%s\n' "${MSG[backup.list.cron_failed]}" >&2
        return 1
    fi
    added=$((added + BACKUP_CRON_ADDED))

    if ! save_backup_list "$tmp_list" "$list_target"; then
        printf -- "${MSG[backup.list.save_failed]}\n" "$LRED$list_file$WHITE" >&2
        return 1
    fi
    trap - EXIT

    echo
    printf '%s\n' "${MSG[backup.list.updated]}"
    for ((i = 0; i < ${#database_updates[@]}; i += 3)); do
        printf -- "${MSG[backup.list.db_added]}\n" "$GREEN${database_updates[i + 1]}$WHITE" \
            "${database_updates[i]}" "$GREEN${database_updates[i + 2]}$WHITE"
    done
    printf -- "${MSG[backup.list.kept]}\n" "$kept"
    printf -- "${MSG[backup.list.removed]}\n" "$removed"
    printf -- "${MSG[backup.list.added]}\n" "$added"
    if ((added > 0)); then
        printf -- "${MSG[backup.list.remote_assigned]}\n" "$GREEN$new_objects_remote$WHITE"
    else
        printf -- "${MSG[backup.list.remote_unused]}\n" "$YELLOW$new_objects_remote$WHITE"
    fi
    echo
)

if [[ "$1" == --site-backup ]]; then
    backupall "$BACKUP_SITE_MODE" "$2" "$3"
    exit $?
elif [[ "$1" == --joomla-site ]]; then
    backupall storage "$2" "$3" "$4"
    exit $?
fi

if [[ "$1" == "auto" ]]; then
    if [[ ! -f "$backupall2" || ! -r "$backupall2" ]]; then
        printf -- "${MSG[backup.run.list_unavailable]}\n" "$LRED$backupall2$WHITE"
        exit 1
    fi
    printf '%s\n' "${MSG[backup.run.auto]}"
    backupall auto
    exit $?
fi

edit_backup_config() {
    local editor_status choice

    if ! command -v mcedit >/dev/null 2>&1; then
        printf -- "${MSG[common.command_missing]}\n" "mcedit" >&2
        return 1
    fi

    while true; do
        mcedit "$config_file"
        editor_status=$?

        if ! /bin/bash -n "$config_file"; then
            printf -- "\n${MSG[common.config_syntax]}\n" "$LRED$config_file$WHITE" >&2
            printf '%s\n\n' "${MSG[backup.config_invalid]}" >&2
            vertical_menu "current" 2 0 5 "default=0" "${MSG[common.fix_file]}" "${MSG[common.exit]}"
            choice=$?
            if [[ "$choice" -eq 0 ]]; then
                continue
            fi
            exit 1
        fi

        if [[ "$editor_status" -ne 0 ]]; then
            printf -- "${MSG[common.command_failed]}\n" "mcedit" >&2
            return 1
        fi

        # Заменяем текущий процесс, чтобы перечитать настройки без возврата в старое меню.
        # shellcheck disable=SC2093
        exec /bin/bash "${SCRIPT_DIR}/backup2.sh" "${BACKUP_MENU_ARGS[@]}"
    done
}

configcnf() {
    printf '%s\n\n' "${MSG[backup.remote.yandex]}"
    bash "$SCRIPT_DIR/scripts/ydisk_oauth_device_login.sh" ydisk
}

show_backup_remote_read() (
    local folder="$1" file listed=0 error result="$YELLOW${MSG[common.check_failed]}$WHITE"
    local -a options=(--retries 1 --low-level-retries 1)
    set -o pipefail

    # После первого непустого файла head закрывает канал, и rclone может получить SIGPIPE.
    file="$(timeout -k 1s 5s rclone lsf -R --files-only --min-size 1B "${options[@]}" \
        -- "$folder" </dev/null 2>/dev/null | head -n 1)" || listed=$?
    if ((listed == 0)) && [[ -z "$file" ]]; then
        result="${MSG[backup.remote.read_empty]}"
    elif ((listed == 0 || listed == 141)) && [[ -n "$file" && "$file" != /* && "$file" != */ &&
        "/$file/" != */../* && "/$file/" != */./* ]]; then
        # Считаем байты в потоке, чтобы корректно обработать и NUL, и перевод строки.
        if error="$({ timeout -k 1s 5s rclone cat --count 1 --max-depth 1 "${options[@]}" \
                -- "${folder%/}/$file" </dev/null | wc -c | grep -Ex '[[:space:]]*1' >/dev/null; } 2>&1)"; then
            result="$GREEN${MSG[common.available]}$WHITE"
        elif [[ "$error" == *'403 Forbidden'* ]]; then
            result="$YELLOW${MSG[backup.remote.read_denied]}$WHITE"
        fi
    fi
    printf '\n%s — %s\n' "${MSG[backup.remote.read]}" "$result"
)

remote_info() {
    local selected_remote available remote label remote_choice=0
    local -a remotes labels=()
    local remote_features about_supported about_output
    local folder_output folder_status connection_output

    mapfile -t remotes <<< "$1"
    remotes=("${remotes[@]%:}")
    if ((${#remotes[@]} > 1)); then
        for remote in "${remotes[@]}"; do
            label="$remote"
            case "$remote" in
                default=*|nomouse|--done) label="'$remote'" ;;
            esac
            [[ "$remote" != "$rclone_remote" ]] || label+=" (${MSG[backup.remote.default]})"
            labels+=("$label")
        done
        printf '%s\n' "${MSG[backup.remote.choose]}"
        choose_backup_menu_item remote_choice "${labels[@]}" || return 0
    fi
    selected_remote="${remotes[remote_choice]}"

    printf '\n%s — %s\n' "${MSG[backup.remote.info]}" "$GREEN$selected_remote$WHITE"
    printf -- "${MSG[backup.remote_folder]}\n\n" "$GREEN$server$WHITE"

    if ! available="$(rclone listremotes 2>/dev/null)"; then
        printf '%s\n\n' "${MSG[backup.list_failed]}" >&2
        return 1
    elif [[ -z "$available" ]]; then
        printf '%s\n\n' "${MSG[backup.no_remotes]}"
        return 1
    elif ! is_remote_configured "$selected_remote" "$available"; then
        printf -- "${MSG[backup.site.remote_missing]}\n\n" "$YELLOW$selected_remote$WHITE" >&2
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
            printf '%s\n' "${MSG[backup.remote.quota_unsupported]}"
            ;;
        *)
            if about_output="$(rclone about "${selected_remote}:")"; then
                if [[ "$about_output" =~ [^[:space:]] ]]; then
                    printf '%s\n%s\n' "${MSG[backup.remote.quota]}" "$about_output"
                else
                    printf '%s\n' "${MSG[backup.remote.quota_empty]}"
                fi
            else
                printf '%s\n' "${MSG[backup.remote.quota_failed]}" >&2
            fi
            ;;
    esac
    echo
    if folder_output="$(rclone lsf --dirs-only --max-depth 1 "${selected_remote}:${server}" 2>&1)"; then
        printf '%s\n' "${MSG[backup.remote.size]}"
        if ! rclone size "${selected_remote}:${server}"; then
            printf -- "${MSG[common.size_failed]}\n" "$YELLOW$server$WHITE" >&2
        fi
        show_backup_remote_read "${selected_remote}:${server}"
    else
        folder_status=$?
        if [[ "$folder_status" -eq 3 ]]; then
            # Проверяем корень, чтобы не принять недоступный путь подключения за отсутствие папки бэкапов.
            if connection_output="$(rclone lsf --dirs-only --max-depth 1 "${selected_remote}:" 2>&1)"; then
                printf -- "${MSG[backup.remote.folder_pending]}\n" "$YELLOW$server$WHITE"
            else
                printf -- "${MSG[backup.remote.unavailable]}\n" "$YELLOW$selected_remote$WHITE" >&2
                printf '%s\n' "$connection_output" >&2
            fi
        else
            printf -- "${MSG[backup.remote.folder_failed]}\n" "$YELLOW$server$WHITE" >&2
            printf '%s\n' "$folder_output" >&2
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
    local summary total changed choice list_dir list_name tmp_file assign_label

    if [[ ! -e "$list_file" && ! -L "$list_file" ]]; then
        printf -- "${MSG[common.file_missing]}\n" "$YELLOW$list_file$WHITE"
        return 0
    fi
    if [[ -L "$list_file" ]]; then
        printf -- "${MSG[backup.list.link_unavailable]}\n" "$YELLOW$list_file$WHITE" >&2
        return 1
    fi
    if ! summary="$(backup_list_remote_data "$list_file" "$new_remote" summary)"; then
        printf -- "${MSG[backup.list.invalid]}\n" "$YELLOW$list_file$WHITE" >&2
        printf '%s\n' "${MSG[backup.list.remotes_unchanged]}" >&2
        return 1
    fi
    IFS=';' read -r total changed <<< "$summary"
    if ((total == 0)); then
        printf '%s\n' "${MSG[backup.list.empty]}"
        return 0
    fi
    if ((changed == 0)); then
        printf -- "${MSG[backup.list.already_assigned]}\n" "$GREEN$new_remote$WHITE"
        return 0
    fi

    printf -- "${MSG[backup.list_found]}\n" "$YELLOW$list_file$WHITE"
    printf '%s\n' "${MSG[backup.list.confirm_remote]}"
    printf -- "${MSG[backup.list.changes]}\n" "$YELLOW$changed$WHITE"
    printf -v assign_label -- "${MSG[backup.list.assign_remote]}" "$new_remote"
    vertical_menu current 1 0 5 default=0 "${MSG[backup.list.keep_remotes]}" "$assign_label"
    choice=$?
    if ((choice != 1)); then
        printf '%s\n' "${MSG[backup.list.remotes_unchanged]}"
        return 0
    fi

    list_dir="$(dirname -- "$list_file")"
    list_name="${list_file##*/}"
    if ! tmp_file="$(mktemp "${list_dir}/.${list_name}.rish-tmp.XXXXXX")"; then
        printf '%s\n' "${MSG[common.temp_file_failed]}" "${MSG[backup.list.remotes_unchanged]}" >&2
        return 1
    fi
    if ! backup_list_remote_data "$list_file" "$new_remote" update > "$tmp_file" ||
       ! save_backup_list "$tmp_file" "$list_file"; then
        rm -f -- "$tmp_file"
        printf -- "${MSG[backup.list.save_failed]}\n" "$LRED$list_file$WHITE" >&2
        printf '%s\n' "${MSG[backup.list.remotes_unchanged]}" >&2
        return 1
    fi
    printf -- "${MSG[backup.list.assigned]}\n" "$GREEN$new_remote$WHITE" "$GREEN$changed$WHITE"
}

select_default_remote() {
    local choice selected_remote exit_index remotes_output remote_label
    local -a remotes menu_items

    while true; do
        remotes=()
        menu_items=("${MSG[backup.menu.config_yandex]}" "${MSG[backup.remote.manage]}")
        echo
        if ! remotes_output="$(rclone listremotes 2>/dev/null)"; then
            printf '%s\n' "${MSG[backup.list_failed]}" >&2
        elif [[ -z "$remotes_output" ]]; then
            printf '%s\n' "${MSG[backup.no_remotes]}"
        else
            if is_remote_configured "$rclone_remote" "$remotes_output"; then
                printf -- "${MSG[backup.remote_ready]}\n" "$GREEN$rclone_remote$WHITE"
            else
                printf -- "${MSG[backup.remote_missing]}\n" "$YELLOW$rclone_remote$WHITE"
            fi
            while IFS= read -r selected_remote; do
                selected_remote="${selected_remote%:}"
                remotes[${#menu_items[@]}]="$selected_remote"
                printf -v remote_label -- "${MSG[backup.remote.select]}" "$selected_remote"
                menu_items+=("$remote_label")
            done <<< "$remotes_output"
        fi
        exit_index=${#menu_items[@]}
        menu_items+=("${MSG[common.exit]}")

        vertical_menu current 1 0 5 default=0 "${menu_items[@]}"
        choice=$?
        if ((choice == 255 || choice == exit_index)); then
            return 0
        fi
        if ((choice == 0)); then
            configcnf
            continue
        fi
        if ((choice == 1)); then
            printf '%s\n' "${MSG[backup.remote.start]}"
            if ! rclone config; then
                printf -- "${MSG[common.command_failed]}\n" "rclone config" >&2
            fi
            continue
        fi

        selected_remote="${remotes[choice]:-}"
        if [[ -z "$selected_remote" || "$selected_remote" == *';'* ]]; then
            printf '%s\n' "${MSG[common.invalid_choice]}" >&2
            continue
        fi
        if ! set_config_var rclone_remote "$selected_remote"; then
            printf -- "${MSG[common.update_failed]}\n" "$LRED$config_file$WHITE" >&2
            continue
        fi
        rclone_remote="$selected_remote"
        printf -- "${MSG[backup.remote.changed]}\n" "$GREEN$rclone_remote$WHITE"
        printf '%s\n' "${MSG[backup.remote.inherited]}"
        if ((${#backup_lists[@]} > 1)); then
            show_overview=1
        fi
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

backup_crypto_select() {
    local result_var="$1" initial="$2" position="$3" width="$4"
    shift 4
    local selected terminal_size height columns i
    local -a items=("$@")

    terminal_size="$(stty size 2>/dev/null)" || terminal_size="29 80"
    read -r height columns <<< "$terminal_size"
    height=$((height - 9))
    ((height < 5)) && height=5
    ((columns < 12)) && columns=80
    ((width > columns - 8)) && width=$((columns - 8))
    for i in "${!items[@]}"; do
        if ((${#items[i]} > columns - 8)); then
            items[i]="${items[i]:0:columns-9}…"
        fi
    done

    if (($# > 250)); then
        choose_backup_menu_item selected "${items[@]}" || return 1
    else
        if [[ "$position" == current_noclear ]]; then
            items+=("${MSG[common.back]}")
        else
            items+=("${MSG[common.cancel]}")
        fi
        vertical_menu "$position" 2 "$height" "$width" "default=$initial" "${items[@]}"
        selected=$?
        ((selected < $#)) || return 1
    fi
    printf -v "$result_var" '%d' "$selected"
}

# printf измеряет ширину %s в байтах. Считаем отступы по числу символов.
backup_crypto_row() {
    local target="$2" target_width="$3" details="$4" details_width="$5" status="$6"
    local columns="$7" available
    # Не даём длинному имени скрыть владельца и состояние остальных объектов.
    available=$((columns - 12 - ${#status}))
    if ((target_width + details_width > available)); then
        details_width=${#details}
        if ((details_width > available - 8 && available > 12)); then
            details_width=$((available - 8))
            details="(…${details:2-details_width}"
        fi
        target_width=$((available - details_width))
        ((target_width < 8)) && target_width=8
        if ((${#target} > target_width)); then
            target="${target:0:target_width-1}…"
        fi
    fi
    printf -v "$1" '%s%*s  %s%*s  %s' \
        "$target" "$((target_width - ${#target}))" "" \
        "$details" "$((details_width - ${#details}))" "" "$status"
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
    vertical_menu "current" 2 0 5 "$@" "${MSG[common.press_enter]}"
}

backup_crypto_apply_policy() {
    local line_no="$1"
    local new_policy="$2"

    if backup_list_set_archive_policy "$line_no" "$new_policy"; then
        return 0
    fi
    clear
    printf -- "${MSG[backup.crypto.save_failed]}\n" "$YELLOW$backupall2$WHITE"
    backup_crypto_wait
    return 1
}

backup_crypto_apply_policy_scope() {
    local scope="$1"
    local user="$2"
    local new_policy="$3"
    local change_report counts changed_count replaced_count title warning changed_object type_label list_label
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
        printf -- "${MSG[backup.list.invalid]}\n" "$YELLOW$backupall2$WHITE"
        backup_crypto_wait
        return 1
    fi
    if ((changed_count == 0)); then
        clear
        printf '%s\n' "${MSG[backup.crypto.already]}" "${MSG[backup.crypto.skip_disabled]}"
        backup_crypto_wait
        return 0
    fi

    if ((replaced_count > 0)); then
        if [[ "$scope" == user ]]; then
            printf -v title -- "${MSG[backup.crypto.replace_user]}" "$GREEN$user$WHITE"
        else
            title="${MSG[backup.crypto.replace_server]}"
        fi
        printf -v list_label -- "${MSG[backup.list_found]}" "$YELLOW$backupall2$WHITE"
        title+=$'\n'"$list_label"
        printf -v warning -- "${MSG[backup.crypto.replaced]}\n${MSG[backup.crypto.total]}" \
            "$YELLOW$replaced_count$WHITE" "$YELLOW$changed_count$WHITE"
        if [[ "$scope" == server ]]; then
            warning+=$'\n'"${MSG[backup.crypto.risk]}"
        fi
        warning+=$'\n'"${MSG[backup.crypto.skip_disabled]}"$'\n'"${MSG[backup.crypto.old_keys]}"
        if ! backup_crypto_confirm "$title" "$warning" "${MSG[backup.crypto.replace]}"; then
            return 0
        fi
    fi
    if backup_list_apply_archive_policy_scope "$scope" "$user" "$new_policy"; then
        clear
        printf '%s\n\n' "${MSG[backup.crypto.assigned]}"
        for changed_object in "${changed_objects[@]}"; do
            # В отчёте тип хранится кодом в конце строки «объект (пользователь, тип)».
            type_label="${changed_object##*, }"
            backup_object_type_label "${type_label%)}" type_label
            printf '  %s%s, %s)%s\n' "$GREEN" "${changed_object%, *}" "$type_label" "$WHITE"
        done
        printf -- "\n${MSG[backup.crypto.changed]}\n" "$GREEN$changed_count$WHITE"
        backup_crypto_wait nomouse
        return 0
    fi

    clear
    printf -- "${MSG[backup.crypto.save_failed]}\n" "$YELLOW$backupall2$WHITE"
    backup_crypto_wait
    return 1
}

backup_crypto_status() {
    local mode="$1" key_type
    shift
    case "$mode" in
        plain) printf '%s' "${MSG[backup.crypto.plain]}" ;;
        disabled) printf '%s' "${MSG[backup.crypto.disabled]}" ;;
        crypto)
            if [[ "$1" == ssh-* ]]; then key_type=SSH; else key_type=age; fi
            if (($# == 1)); then
                printf -- "${MSG[backup.crypto.encrypted]}" "$key_type"
            else
                if [[ ( "$1" == ssh-* && "$2" != ssh-* ) || ( "$1" != ssh-* && "$2" == ssh-* ) ]]; then
                    key_type="age + SSH"
                fi
                printf -- "${MSG[backup.crypto.encrypted_pair]}" "$key_type"
            fi
            ;;
        *) printf '%s' "${MSG[backup.crypto.invalid]}" ;;
    esac
}

backup_crypto_show_info() {
    local user="$1" target="$2" type="$3" mode="$4"
    local recipient key_type status color="$GREEN" key_label="${MSG[backup.crypto.primary]}"
    shift 4
    status="$(backup_crypto_status "$mode" "$@")"
    case "$mode" in
        plain|disabled) color="$YELLOW" ;;
        invalid) color="$LRED" ;;
    esac

    clear
    printf '%s — %s\n' "${MSG[backup.table.object]}" "$GREEN$target$WHITE" \
        "${MSG[common.user_label]}" "$YELLOW$user$WHITE" "${MSG[common.type]}" "$YELLOW$type$WHITE" \
        "${MSG[common.status]}" "$color$status$WHITE"
    if [[ "$mode" == invalid ]]; then
        printf -- "${MSG[common.reason]}\n" "$BACKUP_ARCHIVE_POLICY_ERROR"
    elif [[ "$mode" == crypto ]]; then
        echo
        for recipient in "$@"; do
            if [[ "$recipient" == ssh-* ]]; then key_type=SSH; else key_type=age; fi
            printf -- "$key_label\n" "$key_type" "$GREEN$recipient$WHITE"
            key_label="${MSG[backup.crypto.spare]}"
        done
    fi
    echo
    backup_crypto_wait nomouse
}

backup_crypto_confirm() {
    local title="$1" warning="$2" confirm_label="$3"
    local choice

    clear
    printf '%s\n\n%s\n\n' "$title" "$warning"
    vertical_menu "current" 2 0 48 "${MSG[common.cancel]}" "$confirm_label"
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
    local export_choice export_file="" export_name safe_user timestamp verification_identity export_label
    local original_umask

    BACKUP_GENERATED_RECIPIENT=""
    if ! backup_crypto_available || ! backup_crypto_keygen_available; then
        clear
        backup_crypto_available || printf -- "${MSG[common.command_missing]}\n" age
        backup_crypto_keygen_available || printf -- "${MSG[common.command_missing]}\n" age-keygen
        backup_crypto_wait
        return 1
    fi

    original_umask="$(umask)"
    if ! temp_dir="$(mktemp -d)" || ! chmod 700 "$temp_dir"; then
        [[ -z "$temp_dir" ]] || rm -rf -- "$temp_dir"
        printf '%s\n' "${MSG[common.temp_dir_failed]}"
        backup_crypto_wait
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
    printf -- "${MSG[backup.crypto.generate]}\n\n" "$GREEN$target$WHITE"
    printf '%s\n' "${MSG[backup.crypto.protect]}" "${MSG[common.passphrase_hidden]}"
    printf -- "${MSG[backup.crypto.auto_password]}\n" Enter
    printf '%s\n\n' "${MSG[backup.crypto.store_password]}"

    umask 077
    if ! (set -o pipefail; age-keygen 2> "$recipient_log" | age -p -a -o "$identity_file"); then
        backup_crypto_cleanup_identity_temp
        printf '%s\n' "${MSG[backup.crypto.generate_failed]}"
        backup_crypto_wait
        return 1
    fi

    printf '\n%s\n' "${MSG[backup.crypto.save_password]}"
    backup_crypto_wait nomouse

    recipient="$(sed -n 's/^Public key: //p' "$recipient_log" | head -n 1)"
    if ! backup_parse_archive_policy "crypto:${recipient}" || ! backup_validate_age_recipients; then
        backup_crypto_cleanup_identity_temp
        printf '%s\n' "${MSG[backup.crypto.public_failed]}"
        backup_crypto_wait
        return 1
    fi

    clear
    printf -- "${MSG[backup.crypto.created]}\n" "$GREEN$target$WHITE"
    printf -- "${MSG[archive.public_key]}\n\n" "$GREEN$recipient$WHITE"
    safe_user="${user//[![:alnum:]._-]/_}"
    timestamp="$(date '+%Y%m%d-%H%M%S')"
    export_name="${safe_user}-age-identity-${timestamp}.age"
    printf '%s\n' "${MSG[archive.key_required]}" "${MSG[backup.crypto.choose_export]}" "${MSG[backup.crypto.verify_before]}"
    echo
    printf -v export_label -- "${MSG[backup.crypto.on_server]}" /root
    vertical_menu "current" 2 0 50 "${MSG[backup.crypto.clipboard]}" "$export_label" "${MSG[common.cancel]}"
    export_choice=$?

    case "$export_choice" in
        0)
            clear
            printf -- "${MSG[backup.crypto.protected]}\n\n" "$GREEN$target$WHITE"
            cat "$identity_file"
            printf -- "\n${MSG[backup.crypto.copy_block]}\n" "$GREEN$export_name$WHITE"
            printf '%s\n' "${MSG[backup.crypto.copy_end]}"
            printf -- "${MSG[backup.crypto.clear]}\n" Enter
            backup_crypto_wait nomouse
            clear
            verification_identity="${temp_dir}/copied-identity.age"
            printf '%s\n' "${MSG[backup.crypto.paste_back]}"
            if ! backup_crypto_read_key age "$verification_identity"; then
                backup_crypto_cleanup_identity_temp
                printf '%s\n' "${MSG[backup.crypto.unchanged]}"
                backup_crypto_wait
                return 1
            fi
            ;;
        1)
            export_file="/root/${export_name}"
            if ! install -m 600 "$identity_file" "$export_file"; then
                backup_crypto_cleanup_identity_temp
                printf -- "${MSG[archive.key_save_failed]}\n" "$LRED/root$WHITE"
                backup_crypto_wait
                return 1
            fi
            printf -- "\n${MSG[backup.crypto.saved]}\n" "$GREEN$export_file$WHITE"
            printf '%s\n' "${MSG[backup.crypto.download]}"
            backup_crypto_wait
            verification_identity="$export_file"
            ;;
        *)
            backup_crypto_cleanup_identity_temp
            return 1
            ;;
    esac

    if ! printf 'rish-age-key-check:%s:%s\n' "$target" "$RANDOM" > "$challenge_file" ||
       ! age -r "$recipient" -o "$encrypted_challenge" "$challenge_file"; then
        backup_crypto_cleanup_identity_temp
        printf '%s\n' "${MSG[backup.crypto.test_failed]}" "${MSG[backup.crypto.unchanged]}"
        backup_crypto_wait
        return 1
    fi

    clear
    printf '%s\n' "${MSG[archive.key_check]}" "${MSG[archive.password_prompt]}" "${MSG[common.passphrase_hidden]}"
    echo
    if ! age -d -i "$verification_identity" -o "$restored_challenge" "$encrypted_challenge" 2> "$verification_error"; then
        if grep -Fqi -- "incorrect passphrase" "$verification_error"; then
            verification_failure=incorrect_passphrase
        else
            verification_failure=decrypt_failed
        fi
    elif ! cmp -s "$challenge_file" "$restored_challenge"; then
        verification_failure=mismatch
    fi
    backup_crypto_cleanup_identity_temp
    if [[ -n "$verification_failure" ]]; then
        if [[ "$verification_failure" == incorrect_passphrase ]]; then
            printf '%s\n' "${MSG[archive.bad_password]}"
        else
            printf '%s\n' "${MSG[backup.crypto.verify_failed]}"
        fi
        printf '%s\n' "${MSG[backup.crypto.unchanged]}"
        backup_crypto_wait
        return 1
    fi

    BACKUP_GENERATED_RECIPIENT="$recipient"
    printf -- "${MSG[backup.crypto.verified]}\n" "$GREEN$target$WHITE"
    if [[ -n "$export_file" ]]; then
        printf '%s\n' "${MSG[backup.crypto.remove_copy]}"
    fi
    return 0
}

backup_crypto_read_recipient() {
    local result_var="$1"
    local recipient

    clear
    printf -- "${MSG[backup.crypto.enter_age]}\n" age1
    printf -- "${MSG[common.blank_cancel]}\n\n" Enter
    read -r -e recipient || return 1
    recipient="$(backup_crypto_trim "$recipient")"
    [[ -n "$recipient" ]] || return 1

    if [[ ! "$recipient" =~ ^age1[023456789acdefghjklmnpqrstuvwxyz]+$ ]]; then
        echo
        printf -- "${MSG[archive.public_key_invalid]}\n" "age"
        backup_crypto_wait
        return 1
    fi
    if ! backup_parse_archive_policy "crypto:${recipient}" || ! backup_validate_age_recipients; then
        echo
        printf -- "${MSG[archive.public_key_invalid]}\n" "age"
        printf -- "${MSG[common.reason]}\n" "$BACKUP_ARCHIVE_POLICY_ERROR"
        backup_crypto_wait
        return 1
    fi
    printf -v "$result_var" '%s' "$recipient"
}

backup_crypto_choose_ssh_recipient() {
    local result_var="$1"
    local authorized_keys_file="/root/.ssh/authorized_keys"
    local line key_type key_data comment recipient label choice
    local -a recipients=() labels=()
    local -A seen=()

    clear
    printf '%s\n%s — %s\n\n' "${MSG[backup.crypto.ssh_title]}" "${MSG[common.source]}" "$GREEN$authorized_keys_file$WHITE"

    if [[ ! -f "$authorized_keys_file" ]]; then
        printf -- "${MSG[common.file_missing]}\n" "$YELLOW$authorized_keys_file$WHITE"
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
        printf '%s\n' "${MSG[backup.crypto.no_ssh]}" "${MSG[backup.crypto.ssh_options]}"
        backup_crypto_wait
        return 1
    fi

    printf '%s\n' "${MSG[backup.crypto.choose_ssh]}"
    backup_crypto_select choice 0 current 62 "${labels[@]}" || return 1
    printf -v "$result_var" '%s' "${recipients[$choice]}"
}

backup_crypto_verify_ssh_recipient_ownership() (
    local recipient="$1"
    local temp_dir private_key_file derived_public_key derived_type derived_data

    if ! command -v ssh-keygen >/dev/null 2>&1; then
        clear
        printf -- "${MSG[common.command_missing]}\n" ssh-keygen
        backup_crypto_wait
        return 1
    fi

    if ! temp_dir="$(mktemp -d /run/rish-ssh-key-check.XXXXXX)" || ! chmod 700 "$temp_dir"; then
        [[ -z "$temp_dir" ]] || rm -rf -- "$temp_dir"
        clear
        printf -- "${MSG[archive.key_dir_failed]}\n" /run
        backup_crypto_wait
        return 1
    fi
    trap 'rm -rf -- "$temp_dir"' EXIT
    umask 077
    private_key_file="${temp_dir}/private-ssh-key"

    clear
    printf '%s\n' "${MSG[backup.crypto.ssh_verify]}"
    printf -- "${MSG[archive.public_key]}\n\n" "$GREEN$(backup_crypto_short_recipient "$recipient")$WHITE"
    printf -- "${MSG[archive.ssh_passphrase]}\n" ssh-keygen
    if ! backup_crypto_read_key ssh "$private_key_file"; then
        printf '%s\n' "${MSG[backup.crypto.unchanged]}"
        backup_crypto_wait
        return 1
    fi

    printf '\n%s\n' "${MSG[backup.crypto.ssh_check]}"
    if ! derived_public_key="$(LC_ALL=C ssh-keygen -y -f "$private_key_file")"; then
        clear
        printf '%s\n' "${MSG[archive.ssh_prepare_failed]}" "${MSG[backup.crypto.unchanged]}"
        backup_crypto_wait
        return 1
    fi
    read -r derived_type derived_data _ <<< "$derived_public_key"
    if [[ "${derived_type} ${derived_data}" != "$recipient" ]]; then
        clear
        printf '%s\n' "${MSG[backup.crypto.ssh_mismatch]}" "${MSG[backup.crypto.unchanged]}"
        backup_crypto_wait
        return 1
    fi

    clear
    printf '%s\n' "${MSG[backup.crypto.ssh_verified]}"
    return 0
)

backup_crypto_choose_recipient_index() {
    local result_var="$1" primary spare choice
    shift

    if (($# == 1)); then
        printf -v "$result_var" '0'
        return 0
    fi
    clear
    printf '%s\n\n' "${MSG[backup.crypto.choose_key]}"
    printf -v primary -- "${MSG[backup.crypto.choose_primary]}" "$(backup_crypto_short_recipient "$1")"
    printf -v spare -- "${MSG[backup.crypto.choose_spare]}" "$(backup_crypto_short_recipient "$2")"
    vertical_menu "current" 2 0 42 "$primary" "$spare" "${MSG[common.cancel]}"
    choice=$?
    ((choice < $#)) || return 1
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
    local list_file list_label user target type db _remote policy _exclude normalized_policy details key_label label
    local choice index set_number next_set_number=1
    local target_width=0 details_width=0 terminal_columns
    local -a labels=() source_names=() source_targets=() source_details=()
    local -a source_policies=() source_key_labels=()
    local -A set_number_by_policy=()

    BACKUP_COPIED_POLICY=""
    BACKUP_COPIED_SOURCE=""

    for list_file in "${backup_lists[@]}"; do
        list_label="${list_file#"$SCRIPT_DIR"/}"
        while IFS=';' read -r user target type db _remote policy _exclude || [[ -n "$user" ]]; do
            [[ -n "$user" && -n "$target" && "$user" != \#* ]] || continue
            type="$(backup_crypto_trim "$type")"
            [[ "${type,,}" == site ]] || continue
            [[ "$list_file" == "$backupall2" && "$user" == "$current_user" && "$target" == "$current_target" ]] && continue
            backup_parse_archive_policy "$policy" || continue
            [[ "$BACKUP_ARCHIVE_MODE" == crypto ]] || continue

            normalized_policy="$(backup_crypto_policy_value "${BACKUP_AGE_RECIPIENTS[@]}")"
            if [[ -z "${set_number_by_policy[$normalized_policy]+x}" ]]; then
                if backup_validate_age_recipients; then
                    set_number_by_policy["$normalized_policy"]="$next_set_number"
                    next_set_number=$((next_set_number + 1))
                else
                    set_number_by_policy["$normalized_policy"]=0
                fi
            fi
            set_number="${set_number_by_policy[$normalized_policy]}"
            ((set_number > 0)) || continue
            if ((${#BACKUP_AGE_RECIPIENTS[@]} == 1)); then
                printf -v key_label -- "${MSG[backup.crypto.one_set]}" "$set_number"
            else
                printf -v key_label -- "${MSG[backup.crypto.two_set]}" "$set_number"
            fi
            if ((${#backup_lists[@]} > 1)); then
                details="($user, $list_label)"
                source_names+=("$target $details")
            else
                details="($user, ${MSG[common.site_label]})"
                source_names+=("$target ($user)")
            fi
            source_targets+=("$target")
            source_details+=("$details")
            source_policies+=("$normalized_policy")
            source_key_labels+=("$key_label")
            ((${#target} > target_width)) && target_width=${#target}
            ((${#details} > details_width)) && details_width=${#details}
        done < "$list_file"
    done

    clear
    printf '%s\n\n' "${MSG[backup.crypto.copy]}"
    if ((${#source_targets[@]} == 0)); then
        printf '%s\n' "${MSG[backup.crypto.no_sites]}"
        backup_crypto_wait
        return 1
    fi

    terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns=80
    for index in "${!source_targets[@]}"; do
        backup_crypto_row label "${source_targets[index]}" "$target_width" \
            "${source_details[index]}" "$details_width" "${source_key_labels[index]}" "$terminal_columns"
        labels+=("$label")
    done

    printf '%s\n' "${MSG[backup.crypto.choose_site]}"
    backup_crypto_select choice 0 current 54 "${labels[@]}" || return 1
    BACKUP_COPIED_POLICY="${source_policies[$choice]}"
    BACKUP_COPIED_SOURCE="${source_names[$choice]}"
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
    local label title warning key_type terminal_columns action_width=30
    local -a recipients=() labels=() actions=()

    if backup_parse_archive_policy "$policy"; then
        mode="$BACKUP_ARCHIVE_MODE"
        if [[ "$mode" == crypto ]] && ! backup_validate_age_recipients; then
            mode=invalid
        else
            recipients=("${BACKUP_AGE_RECIPIENTS[@]}")
        fi
    else
        mode=invalid
    fi

    labels=("${MSG[common.info]}")
    actions=(info)
    case "$mode" in
        plain)
            labels+=("${MSG[backup.crypto.create]}" "${MSG[backup.crypto.add]}" \
                "${MSG[backup.crypto.add_ssh]}" "${MSG[backup.crypto.copy]}")
            actions+=(create add add_ssh copy_from_site)
            ;;
        disabled)
            labels+=("${MSG[backup.crypto.create]}" "${MSG[backup.crypto.enable_age]}" \
                "${MSG[backup.crypto.enable_ssh]}" "${MSG[backup.crypto.copy]}")
            actions+=(create add add_ssh copy_from_site)
            ;;
        crypto)
            if ((${#recipients[@]} < 2)); then
                labels+=("${MSG[backup.crypto.create_spare]}" "${MSG[backup.crypto.add_spare]}" \
                    "${MSG[backup.crypto.add_spare_ssh]}")
                actions+=(create_spare add_spare add_spare_ssh)
            fi
            printf -v label -- "${MSG[backup.crypto.apply_user]}" "$user"
            labels+=("${MSG[backup.crypto.reissue]}" "${MSG[backup.crypto.copy]}" \
                "$label" "${MSG[backup.crypto.apply_server]}")
            actions+=(reissue copy_from_site apply_user apply_server)
            if ((${#recipients[@]} > 1)); then
                labels+=("${MSG[backup.crypto.remove_one]}")
                actions+=(remove_one)
            fi
            labels+=("${MSG[backup.crypto.disable]}")
            actions+=(disable_crypto)
            ;;
        *)
            labels+=("${MSG[backup.crypto.repair_create]}" "${MSG[backup.crypto.repair_age]}" \
                "${MSG[backup.crypto.repair_ssh]}" "${MSG[backup.crypto.copy]}")
            actions+=(create add add_ssh copy_from_site)
            ;;
    esac
    labels+=("${MSG[common.back]}")
    actions+=(back)

    terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns=80
    for label in "${labels[@]}"; do
        ((${#label} > action_width)) && action_width=${#label}
    done
    # В узком окне для двух меню рядом не хватает места.
    if ((action_x > 0 && action_x + action_width + 6 <= terminal_columns)); then
        selected_row=$((selected_row - 1))
        ((selected_row < 1)) && selected_row=1
        draw_backup_action_connector "$menu_right_x" "$action_x" "$((selected_row + 1))"
        vertical_menu "$selected_row" "$action_x" 0 30 "${labels[@]}"
    else
        clear
        printf '%s — %s (%s)\n' "${MSG[backup.table.object]}" "$GREEN$target$WHITE" "$user"
        vertical_menu current 2 0 30 "${labels[@]}"
    fi
    choice=$?
    if ((choice == 255 || choice >= ${#actions[@]})); then
        return 0
    fi
    action="${actions[$choice]}"

    case "$action" in
        info)
            backup_crypto_show_info "$user" "$target" "$type" "$mode" "${recipients[@]}"
            ;;
        create|add|add_ssh|create_spare|add_spare|add_spare_ssh)
            if [[ "$mode" == disabled ]]; then
                printf -v title -- "${MSG[backup.crypto.enable_title]}" "$GREEN$target$WHITE"
                backup_crypto_confirm "$title" "${MSG[backup.crypto.enable_both]}" "${MSG[common.continue]}" || return 0
            fi
            case "$action" in
                create|create_spare)
                    backup_crypto_generate_identity "$user" "$target" || return 0
                    new_recipient="$BACKUP_GENERATED_RECIPIENT"
                    ;;
                add|add_spare)
                    backup_crypto_read_recipient new_recipient || return 0
                    ;;
                add_ssh|add_spare_ssh)
                    backup_crypto_choose_ssh_recipient new_recipient || return 0
                    ;;
            esac
            if [[ "$new_recipient" == "${recipients[0]:-}" ]]; then
                printf '%s\n' "${MSG[backup.crypto.duplicate]}"
                backup_crypto_wait
                return 1
            fi
            if [[ "$action" == *_ssh ]]; then
                backup_crypto_verify_ssh_recipient_ownership "$new_recipient" || return 0
            fi
            new_policy="$(backup_crypto_policy_value "${recipients[@]}" "$new_recipient")"
            if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                case "$action" in
                    add_ssh) printf -- "${MSG[backup.crypto.ssh_enabled]}\n" "$GREEN$target$WHITE" ;;
                    add_spare_ssh) printf -- "${MSG[backup.crypto.spare_ssh_added]}\n" "$GREEN$target$WHITE" ;;
                    create_spare|add_spare) printf -- "${MSG[backup.crypto.spare_added]}\n" "$GREEN$target$WHITE" ;;
                    *) printf -- "${MSG[backup.crypto.enabled]}\n" "$GREEN$target$WHITE" ;;
                esac
                backup_crypto_wait
            fi
            ;;
        copy_from_site)
            backup_crypto_choose_policy_from_site "$user" "$target" || return 0
            new_policy="$BACKUP_COPIED_POLICY"
            printf -v warning -- "${MSG[backup.crypto.copy_from]}" "$GREEN$BACKUP_COPIED_SOURCE$WHITE"
            if [[ "$mode" == crypto ]]; then
                current_policy="$(backup_crypto_policy_value "${recipients[@]}")"
                if [[ "$new_policy" == "$current_policy" ]]; then
                    clear
                    printf -- "${MSG[backup.crypto.same_set]}\n" "$GREEN$target$WHITE"
                    backup_crypto_wait
                    return 0
                fi
                printf -v title -- "${MSG[backup.crypto.copy_title]}" "$GREEN$target$WHITE"
                warning+=$'\n'"${MSG[backup.crypto.old_keys]}"
                backup_crypto_confirm "$title" "$warning" "${MSG[backup.crypto.replace]}" || return 0
            elif [[ "$mode" == disabled ]]; then
                printf -v title -- "${MSG[backup.crypto.enable_title]}" "$GREEN$target$WHITE"
                warning+=$'\n'"${MSG[backup.crypto.enable_both]}"
                backup_crypto_confirm "$title" "$warning" "${MSG[common.continue]}" || return 0
            fi
            if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                clear
                printf '%s\n\n%s  →  %s\n' "${MSG[backup.crypto.copied]}" "$GREEN$BACKUP_COPIED_SOURCE$WHITE" "$GREEN$target$WHITE"
                backup_crypto_wait
            fi
            ;;
        reissue)
            backup_crypto_choose_recipient_index selected_index "${recipients[@]}" || return 0
            if [[ "${recipients[selected_index]}" == ssh-* ]]; then
                key_type=SSH
                backup_crypto_choose_ssh_recipient new_recipient || return 0
                if [[ "$new_recipient" == "${recipients[0]}" || "$new_recipient" == "${recipients[1]:-}" ]]; then
                    clear
                    printf -- "${MSG[backup.crypto.ssh_assigned]}\n" "$GREEN$target$WHITE"
                    backup_crypto_wait
                    return 0
                fi
                printf -v title -- "${MSG[backup.crypto.replace_title]}" "$key_type" "$GREEN$target$WHITE"
                printf -v warning -- "${MSG[backup.crypto.replace_source]}" "$GREEN/root/.ssh/authorized_keys$WHITE"
                warning+=$'\n'"${MSG[backup.crypto.old_keys]}"
                backup_crypto_confirm "$title" "$warning" "${MSG[backup.crypto.replace_ssh]}" || return 0
                backup_crypto_verify_ssh_recipient_ownership "$new_recipient" || return 0
            else
                key_type=age
                printf -v title -- "${MSG[backup.crypto.replace_title]}" "$key_type" "$GREEN$target$WHITE"
                backup_crypto_confirm "$title" "${MSG[backup.crypto.old_keys]}" "${MSG[backup.crypto.replace_age]}" || return 0
                backup_crypto_generate_identity "$user" "$target" || return 0
                new_recipient="$BACKUP_GENERATED_RECIPIENT"
            fi
            recipients[selected_index]="$new_recipient"
            new_policy="$(backup_crypto_policy_value "${recipients[@]}")"
            if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                printf -- "${MSG[backup.crypto.new_key]}\n" "$key_type" "$GREEN$target$WHITE"
                backup_crypto_wait
            fi
            ;;
        apply_user|apply_server)
            new_policy="$(backup_crypto_policy_value "${recipients[@]}")"
            backup_crypto_apply_policy_scope "${action#apply_}" "$user" "$new_policy"
            ;;
        remove_one)
            backup_crypto_choose_recipient_index selected_index "${recipients[@]}" || return 0
            printf -v title -- "${MSG[backup.crypto.remove_title]}" "$GREEN$target$WHITE"
            backup_crypto_confirm "$title" "${MSG[backup.crypto.remove_warning]}" "${MSG[backup.crypto.remove_key]}" || return 0
            other_index=$((1 - selected_index))
            new_policy="$(backup_crypto_policy_value "${recipients[other_index]}")"
            if backup_crypto_apply_policy "$line_no" "$new_policy"; then
                printf -- "${MSG[backup.crypto.removed]}\n" "$GREEN$target$WHITE"
                backup_crypto_wait
            fi
            ;;
        disable_crypto)
            printf -v title -- "${MSG[backup.crypto.disable_title]}" "$GREEN$target$WHITE"
            backup_crypto_confirm "$title" "${MSG[backup.crypto.disable_warning]}" "${MSG[backup.crypto.remove_keys]}" || return 0
            if backup_crypto_apply_policy "$line_no" yes; then
                printf -- "${MSG[backup.crypto.turned_off]}\n" "$YELLOW$target$WHITE"
                backup_crypto_wait
            fi
            ;;
        back)
            return 0
            ;;
    esac
}

backup_crypto_management_menu() {
    local default_index=0 selected_list
    local choice line_no user target type type_label db _remote policy _exclude mode label details
    local target_width details_width index terminal_columns
    local menu_right_x action_x selected_row
    local -a labels=() line_numbers=() users=() targets=() types=() policies=() descriptions=()
    local -A status_by_policy=()

    if ! backup_crypto_available; then
        clear
        printf -- "${MSG[common.command_missing]}\n" age
        backup_crypto_wait
        return 1
    fi

    select_backup_list selected_list || return 1
    # Все операции записи используют выбранный список только до выхода из этого меню.
    local backupall2="$selected_list"

    while true; do
        labels=()
        line_numbers=()
        users=()
        targets=()
        types=()
        policies=()
        descriptions=()
        status_by_policy=()
        target_width=0
        details_width=0
        line_no=0

        while IFS=';' read -r user target type db _remote policy _exclude || [[ -n "$user" ]]; do
            line_no=$((line_no + 1))
            [[ -n "$user" && -n "$target" && "$user" != \#* ]] || continue
            # Один набор ключей может использоваться для всех объектов списка.
            if [[ -z "${status_by_policy[policy:$policy]+x}" ]]; then
                if backup_parse_archive_policy "$policy"; then
                    mode="$BACKUP_ARCHIVE_MODE"
                    if [[ "$mode" == crypto ]] && ! backup_validate_age_recipients; then
                        mode=invalid
                    fi
                else
                    mode=invalid
                fi
                status_by_policy["policy:$policy"]="$(backup_crypto_status "$mode" "${BACKUP_AGE_RECIPIENTS[@]}")"
            fi
            backup_object_type_label "${type:-object}" type_label
            details="($user, $type_label)"
            line_numbers+=("$line_no")
            users+=("$user")
            targets+=("$target")
            types+=("$type_label")
            policies+=("$policy")
            descriptions+=("$details")
            ((${#target} > target_width)) && target_width=${#target}
            ((${#details} > details_width)) && details_width=${#details}
        done < "$backupall2"

        terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns=80
        for index in "${!targets[@]}"; do
            policy="${policies[index]}"
            backup_crypto_row label "${targets[index]}" "$target_width" \
                "${descriptions[index]}" "$details_width" "${status_by_policy[policy:$policy]}" "$terminal_columns"
            labels+=("$label")
        done

        clear
        printf '%s\n' "${MSG[backup.menu.crypto]}"
        printf -- "${MSG[backup.list_found]}\n" "$GREEN$backupall2$WHITE"
        printf 'age — %s\n\n' "$GREEN${MSG[common.installed]}$WHITE"
        if ((${#labels[@]} == 0)); then
            printf '%s\n' "${MSG[backup.list.empty]}"
            backup_crypto_wait
            return 0
        fi
        backup_crypto_select choice "$default_index" current_noclear 48 "${labels[@]}" || return 0
        menu_right_x="$VERTICAL_MENU_LAST_RIGHT_X"
        action_x="$(vertical_menu_next_x 2)"
        ((${#labels[@]} > 250)) && action_x=0
        selected_row=$((VERTICAL_MENU_LAST_Y + VERTICAL_MENU_LAST_VISIBLE_SELECTED + 1))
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
    printf '%s' "${ESC}[$1;$2H" >&2
    printf -- "$3" "${@:4}" >&2
    printf '%s' "${ESC}[K" >&2
}

ensure_remote_index() {
    local remote_name="$1"
    local status_row="${2:-}"
    local status_col="${3:-1}"
    local rel_path user_name rest_path date_dir file_name archive_base site_name cache_key
    local ts_part date_part archive_kind encrypted has_sql snapshot_key
    local is_completion_part part_number archive_key part_key part_count
    local processed_files=0 progress_step=50
    local -a sorted_sites
    local -A seen_users seen_user_dates seen_sites
    local -A snapshot_user snapshot_date snapshot_site snapshot_base snapshot_ts snapshot_encrypted snapshot_has_tar snapshot_has_sql snapshot_complete
    local -A archive_part_counts seen_archive_parts

    if [ "${CACHE_READY[$remote_name]:-0}" = "1" ]; then
        return 0
    fi

    if [ -n "$status_row" ]; then
        progress_line_stderr "$status_row" "$status_col" "${MSG[backup.scanning]}" "$YELLOW$remote_name$WHITE"
    fi

    while IFS= read -r rel_path; do
        # Эти разделители используются в записях индекса и пунктах меню.
        [[ -n "$rel_path" && "$rel_path" != *[';|']* ]] || continue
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
            progress_line_stderr "$status_row" "$status_col" "${MSG[backup.progress]}" \
                "$YELLOW$remote_name$WHITE" "$processed_files" "${#seen_users[@]}" "${#seen_user_dates[@]}"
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

        # Сохраняем имя из хранилища. У старых копий дата есть только в имени каталога.
        snapshot_key="$user_name|$date_dir|$archive_base|$encrypted"
        archive_key="$snapshot_key|$archive_kind"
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

        if [[ "$is_completion_part" -eq 1 ]]; then
            snapshot_complete["$archive_key"]=1
        fi
        [[ "$part_number" == 00 || "$part_number" == 001 ]] || continue
        snapshot_user["$snapshot_key"]="$user_name"
        snapshot_date["$snapshot_key"]="$date_dir"
        snapshot_site["$snapshot_key"]="$site_name"
        snapshot_base["$snapshot_key"]="$archive_base"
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
    # Статус цикла не отражает ошибку rclone в подстановке процесса.
    # При обрыве не кэшируем даже те записи, которые успели получить.
    wait "$!" || return 1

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
        user_name="${snapshot_user[$snapshot_key]}"
        date_dir="${snapshot_date[$snapshot_key]}"
        seen_sites["$user_name|$site_name"]=1
        archive_base="${snapshot_base[$snapshot_key]}"
        part_count="${archive_part_counts["$snapshot_key|$archive_kind"]}"
        cache_key="$remote_name|$user_name|$site_name|$date_dir|$archive_base|$encrypted"
        CACHE_SNAPSHOT_META["$cache_key"]="$user_name;$date_dir;$site_name;$ts_part;$archive_kind;$encrypted;$has_sql;$part_count;$archive_base"
    done

    if [[ -n "$status_row" ]]; then
        progress_line_stderr "$status_row" "$status_col" "${MSG[backup.scanned]}" \
            "$YELLOW$remote_name$WHITE" "$processed_files" "${#seen_users[@]}" "${#seen_user_dates[@]}" "${#seen_sites[@]}"
    fi
    CACHE_SITES["$remote_name"]=""
    if [ "${#seen_sites[@]}" -eq 0 ]; then
        CACHE_READY["$remote_name"]=1
        return 0
    fi

    mapfile -t sorted_sites < <(printf '%s\n' "${!seen_sites[@]}" | LC_ALL=C sort)
    CACHE_SITES["$remote_name"]="$(printf '%s\n' "${sorted_sites[@]}")"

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
    local user_name="$3"
    local archive_kind_filter="${4:-}"
    local key metadata prefix="$remote_name|$user_name|$site_name|"
    local -a metadata_fields=()

    for key in "${!CACHE_SNAPSHOT_META[@]}"; do
        [[ "$key" == "$prefix"* ]] || continue
        metadata="${CACHE_SNAPSHOT_META[$key]}"
        if [[ -n "$archive_kind_filter" ]]; then
            IFS=';' read -r -a metadata_fields <<< "$metadata"
            [[ "${metadata_fields[4]:-}" == "$archive_kind_filter" ]] || continue
        fi
        printf '%s\n' "$metadata"
    done | LC_ALL=C sort -t ';' -k4,4r -k5,5 -k6,6r -k2,2r
}

format_backup_snapshot_label() {
    local result_var="$1" ts_part="$2" archive_kind="$3" encrypted="$4" part_count="$5"
    local date_part="${ts_part%%_*}" time_part="${ts_part##*_}" label

    time_part="${time_part:0:8}"
    label="$date_part ${time_part//-/:}"
    [[ "$archive_kind" != sql ]] || label+=" [SQL]"
    [[ "$encrypted" != 1 ]] || label+=" [${MSG[backup.encrypted]}]"
    printf -v "$result_var" -- "${MSG[backup.snapshot]}" "$label" "$part_count"
}

download_site_snapshot_archive() (
    local remote_name="$1" user_name="$2" date_dir="$3" archive_base="$4" status_row="$5"
    local archive_kind="${6:-full}" encrypted="${7:-0}" has_sql="${8:-0}"
    local tmp_dir target_dir="$PWD" archive_extension=".tar.gz" age_suffix=""
    local archive_filename sql_filename="" target_archive target_sql="" filename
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
                cmp -s -- "$part_file" "$part_file.end" || return 1
                continue
            fi
            printf -v expected_part '%s%0*d' "$part_prefix" "$suffix_width" "$suffix_number"
            [[ "${part_file%.end}" == "$expected_part" ]] || return 1
            [[ -s "$part_file" ]] || return 1
            part_files+=("$part_file")
            suffix_number=$((suffix_number + 1))
        done
        ((${#part_files[@]} > 0)) || return 1
        if ((end_count == 1)) && [[ "${part_files[$((${#part_files[@]} - 1))]}" != *.end ]]; then
            return 1
        fi
        mv -- "${part_files[0]}" "$output_file" || return 1
        for part_file in "${part_files[@]:1}"; do
            cat -- "$part_file" >> "$output_file" && rm -f -- "$part_file" || return 1
        done
        [[ -s "$output_file" ]]
    }

    [[ "$archive_kind" != sql ]] || archive_extension=".sql.gz"
    [[ "$encrypted" != 1 ]] || age_suffix=".age"
    archive_filename="$archive_base$archive_extension$age_suffix"
    target_archive="$target_dir/$archive_filename"
    include_opts=(--max-depth 1 --include "${archive_filename}-part-*")
    if [[ "$archive_kind" != sql && "$has_sql" == 1 ]]; then
        sql_filename="$archive_base.sql.gz$age_suffix"
        target_sql="$target_dir/$sql_filename"
        include_opts+=(--include "${sql_filename}-part-*")
    fi

    cursor_to "$status_row" 1
    printf '\033[K'
    for filename in "$target_archive" "$target_sql"; do
        if [[ -d "$filename" ]]; then
            printf -- "${MSG[common.path_is_directory]}\n" "$LRED$filename$WHITE" >&2
            return 1
        fi
    done

    # Собираем на том же разделе, чтобы готовые файлы переносились переименованием.
    umask 077
    tmp_dir="$(mktemp -d -- "$target_dir/.rish-download.XXXXXXXX")" || {
        printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2
        return 1
    }
    trap 'rm -rf -- "$tmp_dir"' EXIT
    trap 'exit 130' INT
    trap 'exit 129' HUP
    trap 'exit 143' TERM
    printf -- "${MSG[backup.downloading]}\n" "$GREEN$target_archive$WHITE"
    if ! rclone copy --progress --stats-one-line --stats=1s \
        "${remote_name}:${server}/${user_name}/${date_dir}/" "$tmp_dir/" \
        "${include_opts[@]}"; then
        cursor_to "$status_row" 1
        printf '\033[K'
        printf -- "${MSG[backup.download_failed]}\n" "$LRED$remote_name$WHITE" >&2
        return 1
    fi
    printf '\033[1A\r\033[K'
    cursor_to "$status_row" 1
    printf '\033[K'

    # У парной копии метка .end завершает TAR после отправки всех частей SQL.
    if ! combine_downloaded_parts "$archive_filename" "$tmp_dir/$archive_filename" 1; then
        printf -- "${MSG[backup.assemble_failed]}\n" "$LRED$archive_filename$WHITE" >&2
        return 1
    fi
    if [[ -n "$sql_filename" ]]; then
        if ! combine_downloaded_parts "$sql_filename" "$tmp_dir/$sql_filename"; then
            printf -- "${MSG[backup.assemble_failed]}\n" "$LRED$sql_filename$WHITE" >&2
            return 1
        fi
        # До публикации TAR оставляем ссылку на прежний дамп для отката.
        if [[ -e "$target_sql" || -L "$target_sql" ]] && ! ln -P -- "$target_sql" "$tmp_dir/previous.sql"; then
            printf -- "${MSG[common.backup_failed]}\n" "$LRED$target_sql$WHITE" >&2
            return 1
        fi
        if ! mv -f -- "$tmp_dir/$sql_filename" "$target_sql"; then
            printf -- "${MSG[common.write_failed]}\n" "$LRED$target_sql$WHITE" >&2
            return 1
        fi
    fi
    if ! mv -f -- "$tmp_dir/$archive_filename" "$target_archive"; then
        printf -- "${MSG[common.write_failed]}\n" "$LRED$target_archive$WHITE" >&2
        if [[ -e "$tmp_dir/previous.sql" || -L "$tmp_dir/previous.sql" ]]; then
            if ! mv -f -- "$tmp_dir/previous.sql" "$target_sql"; then
                trap - EXIT
                printf -- "${MSG[backup.rollback_failed]}\n" "$YELLOW$tmp_dir/previous.sql$WHITE" >&2
            fi
        elif [[ -n "$target_sql" ]]; then
            rm -f -- "$target_sql"
        fi
        return 1
    fi

    if [[ -n "$sql_filename" ]]; then
        printf -- "${MSG[backup.downloaded_pair]}\n" \
            "$GREEN$archive_filename$WHITE" "$GREEN$sql_filename$WHITE" "$GREEN$target_dir$WHITE"
    else
        printf -- "${MSG[backup.downloaded]}\n" "$GREEN$archive_filename$WHITE" "$GREEN$target_dir$WHITE"
    fi
)

restore_backup_menu() {
    local restore_mode="${1:-download}"
    local target_hint="${2:-}"
    local snapshot_kind_filter=""
    local menu_start_row status_header_row remote_choice remote_exit_index
    local remote_list selected_remote selected_site site_owner
    local site_line site_index
    local site_name_from_line site_user_from_line
    local snapshot_label snapshot_part_count snapshot_base
    local right_x right_y snapshot_x snapshot_y
    local snapshot_meta snapshot_user snapshot_date snapshot_site snapshot_ts snapshot_kind snapshot_encrypted snapshot_has_sql status_row
    local remote_menu_y remote_menu_h snapshot_menu_y snapshot_menu_h
    local site_menu_y site_menu_x site_menu_h site_menu_w site_menu_drawn
    local -a remotes remote_menu site_entries sites site_owners site_menu snapshot_entries snapshot_menu

    echo
    if [[ "$restore_mode" == "stream" ]]; then
        snapshot_kind_filter=full
        printf '%s\n' "${MSG[backup.stream]}"
        if [[ -n "$target_hint" ]]; then
            printf -- "${MSG[backup.target]}\n" "$GREEN$target_hint$WHITE"
        else
            printf '%s\n' "${MSG[backup.target_later]}"
        fi
    else
        printf -- "${MSG[backup.destination]}\n" "$GREEN$PWD$WHITE"
    fi
    menu_start_row=$(get_cursor_row)
    status_header_row=$((menu_start_row - 2))
    if [ "$status_header_row" -lt 1 ]; then
        status_header_row=1
    fi

    while true; do
        if ! remote_list="$(rclone listremotes 2>/dev/null)"; then
            printf '%s\n' "${MSG[backup.list_failed]}" >&2
            return 1
        fi
        if [[ -z "$remote_list" ]]; then
            printf '%s\n' "${MSG[backup.no_remotes]}" >&2
            return 1
        fi
        mapfile -t remotes < <(sort <<< "$remote_list")
        remotes=("${remotes[@]%:}")

        remote_menu=()
        for selected_remote in "${remotes[@]}"; do
            remote_menu+=("$(printf -- "${MSG[common.open]}" "$selected_remote")")
        done
        remote_menu+=("${MSG[common.exit]}")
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
                cursor_blink_off
                if ! ensure_remote_index "$selected_remote" "$status_row" 1; then
                    cursor_blink_on
                    cursor_to "$status_row" 1
                    printf '\033[K'
                    printf -- "${MSG[backup.scan_failed]}\n" "$LRED$selected_remote$WHITE" >&2
                    break
                fi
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
                    # Архивы CRON можно скачать, но они не содержат файлов сайта.
                    [[ "$site_name_from_line" != "cron_$site_user_from_line" ]] || continue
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
                    printf -- "${MSG[backup.no_sites]}\n" "$YELLOW$selected_remote$WHITE"
                else
                    printf -- "${MSG[backup.empty]}\n" "$YELLOW$selected_remote$WHITE"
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
            site_menu+=("${MSG[common.back]}")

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
                printf -- "${MSG[backup.no_owner]}\n" "$LRED$selected_site$WHITE" >&2
                continue
            fi

            mapfile -t snapshot_entries < <(collect_snapshots_for_site \
                "$selected_remote" "$selected_site" "$site_owner" "$snapshot_kind_filter")
            if [ "${#snapshot_entries[@]}" -eq 0 ]; then
                printf -- "${MSG[backup.no_dates]}\n" "$YELLOW$selected_site$WHITE"
                continue
            fi

            snapshot_menu=()
            for snapshot_meta in "${snapshot_entries[@]}"; do
                IFS=';' read -r snapshot_user snapshot_date snapshot_site snapshot_ts snapshot_kind \
                    snapshot_encrypted snapshot_has_sql snapshot_part_count snapshot_base <<< "$snapshot_meta"
                format_backup_snapshot_label snapshot_label "$snapshot_ts" "$snapshot_kind" "$snapshot_encrypted" "$snapshot_part_count"
                snapshot_menu+=("$snapshot_label")
            done
            snapshot_menu+=("${MSG[common.back]}")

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

            if [ "$remote_choice" -eq 255 ] || [ "$remote_choice" -ge "${#snapshot_entries[@]}" ]; then
                continue
            fi

            snapshot_meta="${snapshot_entries[$remote_choice]}"
            IFS=';' read -r snapshot_user snapshot_date snapshot_site snapshot_ts snapshot_kind \
                snapshot_encrypted snapshot_has_sql snapshot_part_count snapshot_base <<< "$snapshot_meta"
            if [[ -z "$snapshot_user" || -z "$snapshot_date" || -z "$snapshot_site" || -z "$snapshot_ts" || -z "$snapshot_base" ]]; then
                cursor_to "$status_row" 1
                printf '%s\n' "${MSG[backup.invalid_snapshot]}" >&2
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
            download_site_snapshot_archive "$selected_remote" "$snapshot_user" "$snapshot_date" "$snapshot_base" \
                "$status_header_row" "$snapshot_kind" "$snapshot_encrypted" "$snapshot_has_sql"
        done

        cursor_to "$menu_start_row" 1
    done
}

backup_list_remote_summary() {
    local list_file="$1" format="${2:-summary}"

    # В режиме names возвращаем имена rclone без подписей для последующего выбора.
    awk -F';' -v default_remote="${rclone_remote//\\/\\\\}" -v format="$format" \
        -v no_objects="${MSG[backup.list.no_objects]}" -v no_default="${MSG[backup.list.no_default]}" \
        -v default_label="${MSG[backup.list.default_remote]}" '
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
                print no_objects
                exit
            }
            for (i = 1; i <= count; i++) {
                remote = remotes[i]
                if (uses_default && remote == (default_remote "")) {
                    remote = (remote == "" ? no_default : sprintf(default_label, remote))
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
    local -a list_menu=() list_paths=()

    if [[ -n "${2:-}" ]]; then
        local -n records_ref="$2"
        # Сохраняем порядок списков, в том числе основной список на первом месте.
        for list_file in "${backup_lists[@]}"; do
            [[ -n "${records_ref[$list_file]+x}" ]] && list_paths+=("$list_file")
        done
    else
        list_paths=("${backup_lists[@]}")
    fi

    if ((${#list_paths[@]} > 1)); then
        first_list_name="${list_paths[0]##*/}"
        for list_file in "${list_paths[@]}"; do
            list_name="${list_file##*/}"
            # Основной список может иметь то же имя в другом каталоге.
            if [[ "$list_name" == "$first_list_name" ]] && ((${#list_menu[@]} > 0)); then
                list_menu[0]+=" (${MSG[backup.list.main]})"
            fi
            case "$list_name" in
                default=*|nomouse) list_name="'$list_name'" ;;
            esac
            if [[ -n "${2:-}" && -n "${records_ref[$list_file]:-}" ]]; then
                # У других объектов в этом же списке могут быть свои подключения.
                remote_summary="$(backup_list_remote_summary /dev/stdin <<< "${records_ref[$list_file]}")" ||
                    remote_summary="${MSG[backup.list.remotes_unavailable]}"
            elif ! remote_summary="$(backup_list_remote_summary "$list_file" 2>/dev/null)"; then
                remote_summary="${MSG[backup.list.remotes_unavailable]}"
            fi
            list_menu+=("$list_name ($remote_summary)")
        done
        printf '%s\n' "${MSG[backup.list.choose_list]}"
        choose_backup_menu_item list_choice "${list_menu[@]}" || return 1
    fi
    selected_list_ref="${list_paths[list_choice]:-}"
    if [[ ! -f "$selected_list_ref" || ! -r "$selected_list_ref" ]]; then
        printf -- "${MSG[common.file_unavailable]}\n" "$LRED${selected_list_ref:-$backupall2}$WHITE" >&2
        return 1
    fi
}

select_backup_remote() {
    local result_var="$1"
    local mode="$2" remotes_output remote remote_label remote_choice=0
    local -a remotes=() remote_menu=()

    if ! remotes_output="$(rclone listremotes 2>/dev/null)"; then
        printf '%s\n' "${MSG[backup.list_failed]}" >&2
        return 1
    elif [[ -z "$remotes_output" ]]; then
        printf '%s\n' "${MSG[backup.no_remotes]}"
        [[ "$mode" == update && -n "$rclone_remote" ]] || return 1
        remotes=("$rclone_remote")
        printf -v remote_label -- "${MSG[backup.list.use_default]}" "$rclone_remote"
        remote_menu=("$remote_label")
    else
        if [[ "$mode" == archive ]]; then
            remotes=("")
            remote_menu=("${MSG[backup.list.use_list]}")
        fi
        while IFS= read -r remote; do
            remote="${remote%:}"
            if [[ "$mode" == site && -n "${3:-}" ]] && ! grep -Fxq -- "$remote" <<< "$3"; then
                continue
            fi
            remotes+=("$remote")
            printf -v remote_label -- "${MSG[backup.list.use_remote]}" "$remote"
            remote_menu+=("$remote_label")
        done <<< "$remotes_output"
    fi
    if ((${#remote_menu[@]} == 0)); then
        printf '%s\n' "${MSG[backup.list.no_matching_remotes]}" >&2
        return 1
    fi
    # При отсутствии подключений по-прежнему спрашиваем, записывать ли значение по умолчанию.
    if ((${#remote_menu[@]} > 1)) || [[ -z "$remotes_output" ]]; then
        case "$mode" in
            assign) printf -- "${MSG[backup.list.choose_all]}\n" "$YELLOW${3##*/}$WHITE" ;;
            update) printf '%s\n' "${MSG[backup.list.choose_new_remote]}" ;;
            site) printf '%s\n' "${MSG[backup.site.choose_remote]}" ;;
            archive) printf '%s\n' "${MSG[backup.list.choose_upload]}" ;;
        esac
        choose_backup_menu_item remote_choice "${remote_menu[@]}" || return 1
    fi
    printf -v "$result_var" '%s' "${remotes[remote_choice]}"
}

select_new_site_backup_remote() {
    local result_var="$1" list_file="$2" list_remotes available

    if ! list_remotes="$(backup_list_remote_summary "$list_file" names)"; then
        printf '%s\n' "${MSG[backup.site.check_list]}" >&2
        return 1
    fi
    if [[ "${3:-}" == menu && "$local_has_remote" == 0 && "$list_remotes" != *$'\n'* &&
          -n "${list_remotes:-$rclone_remote}" ]]; then
        printf -v "$result_var" '%s' "${list_remotes:-$rclone_remote}"
        return 0
    fi
    if ! command -v rclone >/dev/null 2>&1; then
        printf -- "${MSG[common.command_missing]}\n" rclone >&2
        return 1
    fi
    if [[ -z "$list_remotes" || "$list_remotes" == *$'\n'* ]]; then
        select_backup_remote "$result_var" site "$list_remotes"
        return $?
    fi
    if ! available="$(rclone listremotes 2>/dev/null)"; then
        printf '%s\n' "${MSG[backup.list_failed]}" >&2
        return 1
    elif [[ -z "$available" ]]; then
        printf '%s\n' "${MSG[backup.no_remotes]}"
        return 1
    elif ! is_remote_configured "$list_remotes" "$available"; then
        printf -- "${MSG[backup.site.remote_missing]}\n" "$YELLOW$list_remotes$WHITE" >&2
        return 1
    fi
    printf -v "$result_var" '%s' "$list_remotes"
}

new_site_backup_list_label() {
    local list_file="$1" label_width="$2" marker="${3:-}"
    local list_name="${list_file##*/}" label excess remote_width
    local remote_output remote_text="" summary="" candidate index remaining more
    local -a remote_labels

    # Сначала помещаем имя списка. В узком окне оставляем его отличительную концовку.
    printf -v label -- "${MSG[backup.site.add_to]}" "$marker$list_name"
    if ((${#label} > label_width)); then
        printf -v label -- "${MSG[backup.site.add_short]}" "$marker$list_name"
        excess=$((${#label} - label_width))
        if ((excess > 0)); then
            printf -v label -- "${MSG[backup.site.add_short]}" "${marker}…${list_name:excess+1}"
            printf '%s\n' "${label:0:label_width}"
            return 0
        fi
    fi
    remote_width=$((label_width - ${#label} - 3))
    if ((remote_width < 2)); then
        printf '%s\n' "$label"
        return 0
    fi
    if ! remote_output="$(backup_list_remote_summary "$list_file" labels 2>/dev/null)"; then
        remote_output="${MSG[backup.list.remotes_unavailable]}"
    fi
    mapfile -t remote_labels <<< "$remote_output"

    for index in "${!remote_labels[@]}"; do
        remote_text="${remote_text:+$remote_text, }${remote_labels[index]}"
        remaining=$((${#remote_labels[@]} - index - 1))
        candidate="$remote_text"
        if ((remaining > 0)); then
            printf -v more -- "${MSG[backup.site.more]}" "$remaining"
            candidate+=", $more"
        fi
        if ((${#candidate} <= remote_width)); then
            summary="$candidate"
        fi
    done
    if [[ -z "$summary" ]]; then
        summary="${remote_labels[0]}"
        if ((${#remote_labels[@]} > 1)); then
            summary="${MSG[backup.site.several]}"
        fi
        if ((${#summary} > remote_width)); then
            summary="${summary:0:remote_width-1}…"
        fi
    fi
    printf '%s (%s)\n' "$label" "$summary"
}

select_future_backup_database() {
    local result_var="$1"
    local db_name="$2" db_status read_status

    while true; do
        printf '%s\n%s' "${MSG[backup.site.future_prompt]}" "$GREEN"
        read_status=0
        read -r -e -i "$db_name" db_name || read_status=$?
        printf '%b' "$WHITE"
        if ((read_status != 0)) || [[ -z "$db_name" ]]; then
            return 1
        fi
        if ! valid_backup_database_name "$db_name"; then
            printf -- "${MSG[common.db_name_invalid]}\n" "$YELLOW$db_name$WHITE"
            continue
        fi

        db_status=0
        rish_database_exists "$db_name" || db_status=$?
        case "$db_status" in
            0)
                printf -- "${MSG[common.db_exists]}\n" "$YELLOW$db_name$WHITE"
                ;;
            1)
                printf -v "$result_var" '%s' "$db_name"
                return 0
                ;;
            *)
                printf -- "${MSG[common.db_check_failed]}\n" "$YELLOW$db_name$WHITE" >&2
                vertical_menu current 2 0 5 "${MSG[common.done]}"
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
            list_menu[0]="$(new_site_backup_list_label "${list_paths[0]}" "$label_width" "[${MSG[backup.list.main]}] ")"
        fi
        list_paths+=("$list_file")
        list_menu+=("$(new_site_backup_list_label "$list_file" "$label_width")")
    done
    if ((${#list_menu[@]} == 0)); then
        list_menu+=("${MSG[backup.site.setup_help]}")
    fi

    choose_backup_menu_item list_choice --done "${list_menu[@]}" || return 0
    list_file="${list_paths[list_choice]:-}"
    if [[ -z "$list_file" ]]; then
        printf '%s\n' "${MSG[backup.site.setup]}"
    elif ! new_site_backup_list_ready "$list_file"; then
        printf '%s\n' "${MSG[backup.site.check_list]}"
    elif ! site_record="$(current_backup_site)" || ! backup_site_absent_from_list "$list_file" "$site_record"; then
        printf -- "${MSG[backup.site.check_site]}\n" "$YELLOW$list_file$WHITE"
    else
        IFS=';' read -r site_user site_name <<< "$site_record"
        if select_new_site_backup_remote selected_remote "$list_file" &&
           db="$(current_backup_site_database "$site_user" "$site_name")"; then
            printf -- "${MSG[backup.list_found]}\n" "$YELLOW$list_file$WHITE"
            printf -- "${MSG[backup.site.destination]}\n" "$GREEN$selected_remote:$server/$site_user$WHITE"
            if [[ -n "$db" ]]; then
                printf -- "${MSG[backup.site.with_db]}\n" "$GREEN$db$WHITE"
                vertical_menu current 2 0 5 default=0 "${MSG[common.cancel]}" "${MSG[backup.site.add]}"
                [[ "$?" == 1 ]] || return 0
            else
                printf '%s\n' "${MSG[backup.site.no_db]}"
                vertical_menu current 2 0 5 default=1 "${MSG[common.cancel]}" \
                    "${MSG[backup.site.add_future]}" "${MSG[backup.site.add_files]}"
                choice=$?
                case "$choice" in
                    1) select_future_backup_database future_db "$site_name" || return 0 ;;
                    2) ;;
                    *) return 0 ;;
                esac
            fi
            add_current_backup_site "$list_file" "$selected_remote" "$db" "$future_db"
        fi
    fi
    vertical_menu current 2 0 5 "${MSG[common.done]}"
    return 0
}

backup_all_from_menu() {
    local selected_list backup_remote=""

    select_backup_list selected_list || return 1
    printf -- "${MSG[backup.list_found]}\n" "$YELLOW$selected_list$WHITE"
    select_backup_remote backup_remote archive || return 1
    backupall all "$selected_list" "$backup_remote"
}

assign_backup_list_remote_from_menu() {
    local selected_list selected_remote=""

    select_backup_list selected_list || return 1
    select_backup_remote selected_remote assign "$selected_list" || return 1
    offer_backup_list_remote_update "$selected_list" "$selected_remote"
}

if [[ "$BACKUP_NEW_SITE_MODE" == 1 ]]; then
    if [[ $# -ne 3 || -z "$BACKUP_MC_NAME" || -z "$BACKUP_MC_DIRECTORY" ]]; then
        printf -- "${MSG[backup.site.usage]}\n" "${0##*/}" >&2
        exit 2
    fi
    offer_new_site_backup
    exit 0
fi

if [[ -n "$BACKUP_REMOTE_MENU_MODE" ]]; then
    restore_backup_menu "$BACKUP_REMOTE_MENU_MODE" "${2:-}"
    exit $?
fi

show_backup_list_summary() (
    local -n schedules="$1"
    local fallback="$2" list_file name user target remote policy objects encrypted connections job
    local column offset terminal_columns width=16 excess reduction has_encrypted=0
    local -a titles=("${MSG[backup.summary.list]}" "${MSG[backup.summary.remote]}" "${MSG[backup.summary.objects]}" "${MSG[backup.summary.encryption]}" CRON)
    local -a values=("${titles[@]}") widths=() row=()
    local -A seen=() modes=()

    for list_file in "${backup_lists[@]}"; do
        objects=0
        encrypted=0
        connections=""
        seen=()
        while IFS=';' read -r user target _ _ remote policy _ || [[ -n "$user" ]]; do
            [[ -n "$user" && -n "$target" && "$user" != \#* ]] || continue
            if [[ -z "${modes[policy:$policy]:-}" ]]; then
                backup_parse_archive_policy "$policy" || :
                modes["policy:$policy"]="$BACKUP_ARCHIVE_MODE"
            fi
            [[ "${modes[policy:$policy]}" == plain || "${modes[policy:$policy]}" == crypto ]] || continue
            ((++objects))
            if [[ "${modes[policy:$policy]}" == crypto ]]; then
                ((++encrypted))
                has_encrypted=1
            fi
            remote="${remote#"${remote%%[![:space:]]*}"}"
            remote="${remote%"${remote##*[![:space:]]}"}"
            remote="${remote:-${rclone_remote:-—}}"
            if [[ -z "${seen[$remote]:-}" ]]; then
                connections+="${connections:+, }$remote"
                seen[$remote]=1
            fi
        done < "$list_file"
        name="${list_file##*/}"
        if [[ "$list_file" == "$backupall2" && "$list_file" != "$SCRIPT_DIR/$name" ]]; then
            name+=" (${MSG[backup.list.main]})"
        fi
        row=("$name" "${connections:-—}" "$objects" "$encrypted")
        while IFS= read -r job; do
            values+=("${row[@]}" "$job")
            row=("" "" "" "")
        done <<< "${schedules[$list_file]:-$fallback}"
    done
    if ((has_encrypted)) && ! backup_crypto_available; then
        printf -- "${MSG[backup.age_missing]}\n" "${LRED}age${WHITE}"
    fi

    # По одной строке на задание. При нехватке места переносим длинные значения.
    for offset in "${!values[@]}"; do
        column=$((offset % 5))
        if ((${#values[offset]} > ${widths[column]:-0})); then
            widths[column]=${#values[offset]}
        fi
    done
    terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns=80
    [[ "$terminal_columns" =~ ^[1-9][0-9]*$ ]] || terminal_columns=80
    for column in "${!widths[@]}"; do
        width=$((width + widths[column]))
    done
    excess=$((width - terminal_columns))
    for column in 1 0 4; do
        ((excess > 0)) || break
        reduction=$((widths[column] - ${#titles[column]}))
        ((reduction <= excess)) || reduction=$excess
        widths[column]=$((widths[column] - reduction))
        excess=$((excess - reduction))
    done
    print_backup_objects_border '┌' '┬' '┐' "${widths[@]}"
    for ((offset = 0; offset < ${#values[@]}; offset += 5)); do
        row=("${values[@]:offset:5}")
        while [[ -n "${row[0]}${row[1]}${row[4]}" ]]; do
            printf '│'
            for column in "${!widths[@]}"; do
                print_backup_objects_cell "${row[column]:0:widths[column]}" "${widths[column]}"
                row[column]="${row[column]:widths[column]}"
            done
            printf '\n'
        done
        if ((offset == 0)); then
            print_backup_objects_border '├' '┼' '┤' "${widths[@]}"
        fi
    done
    print_backup_objects_border '└' '┴' '┘' "${widths[@]}"
)

show_backup_overview() {
    local cron_command="$SCRIPT_DIR/backup2.sh auto" cron job expression list_file quoted_list fallback="—"
    local list_count=${#backup_lists[@]}
    local -A schedules_by_list=()

    if ((local_remote_ready)); then
        printf -- "${MSG[backup.remote_ready]}\n" "$GREEN$rclone_remote$WHITE"
    elif ((local_has_remote)); then
        printf -- "${MSG[backup.remote_missing]}\n" "$YELLOW$rclone_remote$WHITE"
    fi
    printf -- "${MSG[backup.remote_folder]}\n" "$GREEN$server$WHITE"
    printf '\n%s\n' "${MSG[backup.retention]}"
    printf -- "${MSG[common.config_file]}\n" "$YELLOW$config_file$WHITE"
    printf -- "${MSG[backup.keep_last]}\n" keeplast "$GREEN$keeplast$WHITE"
    printf -- "${MSG[backup.keep_monthly]}\n" keepmonthly "$GREEN$keepmonthly$WHITE"

    if ((list_count == 0)); then
        printf -- "${MSG[common.file_missing]}\n" "$YELLOW$backupall2$WHITE"
        printf '\n%s\n' "${MSG[backup.setup]}"
        printf -- "${MSG[backup.setup_remote]}\n\n" "${MSG[backup.menu.select_remote]}"
        printf -- "${MSG[backup.setup_list]}\n" "${MSG[backup.menu.create_list]}"
    elif ((!local_has_list)); then
        printf -- "${MSG[backup.list_unavailable]}\n" "$YELLOW$backupall2$WHITE"
    fi

    echo
    if cron="$(backup_cron_jobs "$SCRIPT_DIR/backup2.sh")"; then
        while IFS= read -r job; do
            [[ -n "$job" ]] || continue
            expression="${job%%$'\t'*}"
            list_file="${job##*$'\t'}"
            list_file="${list_file:-$backupall2}"
            schedules_by_list[$list_file]+="${schedules_by_list[$list_file]:+$'\n'}$expression"
        done <<< "$cron"
    else
        printf '%s\n' "${MSG[backup.cron_error]}"
        fallback="?"
    fi
    if ((list_count > 0)); then
        show_backup_list_summary schedules_by_list "$fallback"
        echo
    elif [[ -n "${schedules_by_list[$backupall2]:-}" ]]; then
        while IFS= read -r expression; do
            printf -- "${MSG[backup.cron_found]}\n" "$GREEN$expression$WHITE"
        done <<< "${schedules_by_list[$backupall2]}"
        echo
    fi

    list_file="${backup_lists[0]:-$backupall2}"
    if ((list_count > 1)) || [[ "$fallback" == "?" || -n "${schedules_by_list[$list_file]:-}" ]]; then
        return 0
    fi
    if [[ "$list_file" != "$backupall2" ]]; then
        printf '%s\n' "${MSG[backup.cron_list]}"
        printf -v quoted_list '%q' "$list_file"
        printf '  %s %s\n' "$cron_command" "${quoted_list//%/\\%}"
    else
        if [[ -z "$suggested_cron_time" ]]; then
            printf -v suggested_cron_time '%02d %s' "$(shuf -i 0-59 -n 1)" "$(shuf -i 1-5 -n 1)"
        fi
        if ((list_count == 0)); then
            printf '3. '
        fi
        printf '%s\n' "${MSG[backup.cron_setup]}"
        printf '  %s * * * %s >/dev/null 2>&1\n' "$suggested_cron_time" "$cron_command"
    fi
    echo
}

backup_journal_menu() (
    local rows columns line output
    local -a filter
    set -o pipefail

    while true; do
        vertical_menu current 2 0 5 nomouse default=2 "${MSG[backup.journal.alerts]}" \
            "${MSG[backup.journal.joomla]}" "${MSG[common.back]}"
        case $? in
            0) filter=(-t rish-backup) ;;
            # Без явного шаблона journalctl считает отсутствие экземпляров службы ошибкой.
            1) filter=(-u 'rish-joomla-backup@.service' -u 'rish-joomla-backup@*.service') ;;
            *) return 0 ;;
        esac

        # Три пункта, две строки рамки и отступ между журналом и меню.
        read -r rows columns <<< "$(stty size 2>/dev/null)"
        [[ "$rows" =~ ^[1-9][0-9]*$ ]] || rows=24
        [[ "$columns" =~ ^[1-9][0-9]*$ ]] || columns=80
        rows=$((rows > 6 ? rows - 6 : 1))

        # Одна запись может занимать несколько строк, в том числе из-за ширины окна.
        if ! output="$(journalctl --quiet --no-pager --no-hostname -n "$rows" "${filter[@]}" |
            while IFS= read -r -n "$columns" line || [[ -n "$line" ]]; do
                [[ -z "$line" ]] || printf '%s\n' "${line//[[:cntrl:]]/ }"
            done | tail -n "$rows")"; then
            output="${MSG[backup.journal.failed]}"
        elif [[ -z "$output" ]]; then
            output="${MSG[backup.journal.empty]}"
        fi
        printf '\n%s\n\n' "$output"
    done
)

append_backup_remote_menu_item() {
    menu_items+=("${MSG[backup.menu.select_remote]}")
    menu_actions+=("select_remote")
}

show_overview=1
suggested_cron_time=""
site_added_message=""
current_site_record=""
while true; do
    local_has_list=0
    local_remote_ready=0
    local_has_remote=0
    menu_items=()
    menu_actions=()
    IFS=$' \t\n'

    collect_backup_lists "$SCRIPT_DIR" "$backupall2" backup_lists
    if [[ -f "$backupall2" && -r "$backupall2" ]]; then
        local_has_list=1
    fi
    if ! backup_remotes="$(rclone listremotes 2>/dev/null)"; then
        printf '%s. %s\n' "$LYELLOW${MSG[backup.remote_unavailable]}$WHITE" "${MSG[backup.list_failed]}" >&2
    elif [[ -n "$backup_remotes" ]]; then
        local_has_remote=1
        if is_remote_configured "$rclone_remote" "$backup_remotes"; then
            local_remote_ready=1
        fi
    elif ((show_overview)); then
        printf '%s. %s\n' "$LYELLOW${MSG[backup.remote_unavailable]}$WHITE" "${MSG[backup.no_remotes]}"
    fi
    if ((show_overview)); then
        show_backup_overview
        if [[ -n "$site_added_message" ]]; then
            printf '%s\n' "$site_added_message"
            site_added_message=""
        fi
        show_overview=0
    fi

    if ((${#backup_lists[@]} == 0)); then
        append_backup_remote_menu_item
        if ((local_remote_ready)); then
            menu_items+=("${MSG[backup.menu.create_list]}")
            menu_actions+=("create_list")
        fi
    fi
    # Добавление текущего сайта тоже может создать первый список.
    if ((${#backup_lists[@]} > 0 || local_remote_ready)) && collect_addable_backup_sites; then
        printf -v menu_label -- "${MSG[backup.menu.add_current_site]}" "${current_site_record#*;}"
        menu_items+=("$menu_label")
        menu_actions+=("add_current_site")
    fi
    if ((local_has_remote)) && collect_selected_backup_records; then
        printf -v menu_label -- "${MSG[backup.menu.backup_selected]}" "$BACKUP_MC_NAME"
        menu_items+=("$menu_label")
        menu_actions+=("backup_selected")
    fi
    if ((${#backup_lists[@]} > 0 && local_has_remote)); then
        menu_items+=("${MSG[backup.menu.backup_all]}")
        menu_actions+=("backup_all")
    fi
    if ((local_has_remote)); then
        menu_items+=("${MSG[archive.download]}" "${MSG[archive.restore_remote]}")
        menu_actions+=("restore" "restore_stream")
    fi
    if ((${#backup_lists[@]} > 0)) && backup_crypto_available; then
        menu_items+=("${MSG[backup.menu.crypto]}")
        menu_actions+=("crypto")
    fi
    menu_items+=("${MSG[backup.menu.joomla_backup]}")
    menu_actions+=("joomla_backup")
    if ((${#backup_lists[@]} > 0)); then
        menu_items+=("${MSG[backup.menu.show_list]}")
        menu_actions+=("show_list")
        menu_items+=("${MSG[backup.menu.update_list]}")
        menu_actions+=("update_list")
        if ((local_has_remote)); then
            menu_items+=("${MSG[backup.menu.assign_list_remote]}")
            menu_actions+=("assign_list_remote")
        fi
        menu_items+=("${MSG[backup.menu.create_list]}")
        menu_actions+=("create_list")
        append_backup_remote_menu_item
    fi
    if ((local_has_remote)); then
        menu_items+=("${MSG[backup.menu.remote_info]}")
        menu_actions+=("remote_info")
    fi
    menu_items+=("${MSG[backup.menu.edit_config]}" "${MSG[backup.menu.journal]}" "${MSG[common.exit]}")
    menu_actions+=("edit_config" "journal" "exit")

    # Оставляем место для рамки vertical_menu и отступа слева.
    menu_columns=$(tput cols 2>/dev/null) || menu_columns=80
    if [[ "$menu_columns" =~ ^[0-9]+$ ]] && ((menu_columns > 8)); then
        for index in "${!menu_items[@]}"; do
            if ((${#menu_items[index]} > menu_columns - 8)); then
                menu_items[index]="${menu_items[index]:0:menu_columns-9}…"
            fi
        done
    fi

    menu_default=$((${#menu_items[@]} - 1))
    vertical_menu "current" 2 0 5 nomouse "default=${menu_default}" "${menu_items[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#menu_actions[@]})); then
        break
    fi
    case "${menu_actions[$choice]}" in
        add_current_site)
            # Подтверждение выводим под обновлённой таблицей. Ошибки остаются в stderr.
            if add_current_site_from_menu; then
                clear
                show_overview=1
            fi
            ;;
        backup_selected) backup_selected_object ;;
        backup_all) backup_all_from_menu ;;
        restore) restore_backup_menu ;;
        restore_stream) restore_backup_menu stream ;;
        crypto) backup_crypto_management_menu && show_overview=1 ;;
        joomla_backup) backup_joomla_setup_menu ;;
        show_list)
            selected_backup_list=""
            if select_backup_list selected_backup_list; then
                printf -- "${MSG[backup.list_found]}\n" "$GREEN$selected_backup_list$WHITE"
                show_enabled_backup_objects "$selected_backup_list"
            fi
            ;;
        update_list)
            selected_backup_list=""
            select_backup_list selected_backup_list && updatelist "$selected_backup_list" && show_overview=1
            ;;
        assign_list_remote) assign_backup_list_remote_from_menu && show_overview=1 ;;
        create_list) create_backup_list_from_menu && show_overview=1 ;;
        select_remote) select_default_remote ;;
        remote_info) remote_info "$backup_remotes" ;;
        edit_config) edit_backup_config ;;
        journal) backup_journal_menu ;;
        exit) break ;;
    esac
done
