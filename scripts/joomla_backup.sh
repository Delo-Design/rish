#!/bin/bash

umask 077
export LC_ALL=C

RISH_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
# Обработчику systemd и команде отключения нужен только язык панели.
# Остальные настройки сервера не должны влиять на приём и отмену заявок.
RISH_LANG=ru
if [[ -r "$RISH_DIR/rish_config.sh" ]]; then
    RISH_LANG="$(sed -nE "s/^[[:space:]]*RISH_LANG=['\"]?([a-zA-Z0-9_-]+)['\"]?[[:space:]]*(#.*)?$/\1/p" \
        "$RISH_DIR/rish_config.sh" | tail -n 1)"
fi
# shellcheck source=scripts/i18n.sh
source "$RISH_DIR/scripts/i18n.sh" || exit 1
RISH_HOME="$RISH_DIR" rish_load_messages common || exit 1
RISH_HOME="$RISH_DIR" rish_load_messages joomla_backup || exit 1
# shellcheck source=scripts/backup_source.sh
source "$RISH_DIR/scripts/backup_source.sh" || exit 1
# shellcheck source=scripts/joomla_backup_config.sh
source "$RISH_DIR/scripts/joomla_backup_config.sh" || exit 1
SITE_ROOT=/var/www
SYSTEMD_DIR=/etc/systemd/system
BACKUP_LOCK=/run/lock/rish-backup.lock
DISK_RESERVE=536870912
REQUEST_COOLDOWN=60

fail() {
    # shellcheck disable=SC2059
    printf -- "$1\n" "${@:2}" >&2
    exit 1
}

site_paths() {
    SITE_USER="$1"
    SITE_NAME="$2"
    backup_joomla_site_name_valid "$SITE_USER" "$SITE_NAME" ||
        fail "${MSG[joomla_backup.site_invalid]}"
    if ! SITE_UID="$(id -u -- "$SITE_USER")" || [[ "$SITE_UID" == 0 ]]; then
        fail "${MSG[joomla_backup.user_required]}"
    fi
    SITE_GID="$(id -g -- "$SITE_USER")" || fail "${MSG[joomla_backup.group_unknown]}"
    SITE_PARENT="$SITE_ROOT/$SITE_USER/www"
    USER_BACKUPS="$SITE_ROOT/$SITE_USER/backups"
    JOB_DIR="$USER_BACKUPS/$SITE_NAME"
    INBOX="$JOB_DIR/inbox"
    STATUS_DIR="$JOB_DIR/status"
    DOWNLOADS="$JOB_DIR/downloads"
    WORK_DIR="$JOB_DIR/.work"
}

trusted_directory() {
    [[ -d "$1" && "$(realpath -e -- "$1")" == "$1" &&
       "$(stat -c '%u:%g:%a' -- "$1")" == "0:$2:$3" ]]
}

prepare_directory() {
    local path="$1" gid="$2" mode="$3"
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        if ! mkdir -m 0700 -- "$path" || ! chgrp -- "$gid" "$path" || ! chmod -- "$mode" "$path"; then
            fail "${MSG[common.folder_create_failed]}" "$path"
        fi
    fi
    trusted_directory "$path" "$gid" "$mode" || fail "${MSG[common.folder_permissions]}" "$path"
}

check_user_directory() {
    if ! trusted_directory "$SITE_ROOT" 0 751 ||
       ! trusted_directory "$SITE_ROOT/$SITE_USER" "$SITE_GID" 750; then
        fail "${MSG[joomla_backup.user_permissions]}"
    fi
}

php_fpm_workers_need_backup_group() {
    local master_pid="$1" backup_gid="$2"
    ps --ppid "$master_pid" -o euid=,supgid= |
        awk -v uid="$SITE_UID" -v gid="$backup_gid" '
            $1 == uid && ("," $2 ",") !~ ("," gid ",") { stale = 1 }
            END { exit !stale }
        '
}

refresh_backup_php_fpm_groups() {
    local backup_gid="$1" pool_config version service master_pid deadline
    local -A reload_masters=()

    for pool_config in /etc/opt/remi/php[0-9][0-9]/php-fpm.d/"$SITE_USER.conf"; do
        [[ -f "$pool_config" ]] || continue
        version="${pool_config%/php-fpm.d/*}"
        version="${version##*/}"
        service="$version-php-fpm.service"
        systemctl is-active --quiet "$service" || continue
        master_pid="$(systemctl show --property=MainPID --value "$service")" ||
            fail "${MSG[joomla_backup.master_unknown]}" "$service"
        [[ "$master_pid" =~ ^[1-9][0-9]*$ ]] || fail "${MSG[joomla_backup.master_stopped]}" "$service"
        php_fpm_workers_need_backup_group "$master_pid" "$backup_gid" || continue
        /opt/remi/"$version"/root/usr/sbin/php-fpm -t ||
            fail "${MSG[joomla_backup.fpm_config]}" "$service"
        reload_masters["$service"]="$master_pid"
    done

    for service in "${!reload_masters[@]}"; do
        systemctl reload "$service" || fail "${MSG[joomla_backup.fpm_reload]}" "$service"
    done

    # Remi отправляет сигнал асинхронно. Ждём ухода воркеров без новой группы.
    deadline=$((SECONDS + 30))
    for service in "${!reload_masters[@]}"; do
        while php_fpm_workers_need_backup_group "${reload_masters[$service]}" "$backup_gid"; do
            ((SECONDS < deadline)) || fail "${MSG[joomla_backup.fpm_wait]}" "$service"
            sleep 1
        done
        systemctl is-active --quiet "$service" || fail "${MSG[joomla_backup.fpm_stopped]}" "$service"
    done
}

prepare_user_backups() {
    local group="rish-backup-$SITE_UID" backup_gid
    if [[ -e "$USER_BACKUPS" || -L "$USER_BACKUPS" ]]; then
        backup_gid="$(site_backup_group_gid "$SITE_USER" "$SITE_UID" "$SITE_GID")" ||
            fail "${MSG[joomla_backup.group_invalid]}"
    else
        groupadd --system --force -- "$group" || fail "${MSG[joomla_backup.group_create_failed]}"
        backup_gid="$(site_backup_group_gid "$SITE_USER" "$SITE_UID" "$SITE_GID" 1)" ||
            fail "${MSG[joomla_backup.group_in_use]}"
        if ! (set -o pipefail; getent passwd | awk -F: -v gid="$backup_gid" '$4 == gid { used = 1 } END { exit used }'); then
            fail "${MSG[joomla_backup.group_primary]}"
        fi
        if ! backup_gid="$(site_backup_group_gid "$SITE_USER" "$SITE_UID" "$SITE_GID")"; then
            usermod --append --groups "$group" -- "$SITE_USER" || fail "${MSG[joomla_backup.group_add_failed]}"
            backup_gid="$(site_backup_group_gid "$SITE_USER" "$SITE_UID" "$SITE_GID")" ||
                fail "${MSG[joomla_backup.group_check_failed]}"
        fi

        refresh_backup_php_fpm_groups "$backup_gid"
    fi
    prepare_directory "$USER_BACKUPS" "$backup_gid" 750
}

open_site_source() {
    backup_source_enter_user "$SITE_ROOT/$SITE_USER" "$SITE_PARENT/$SITE_NAME"
}

stop_legacy_timer() {
    if [[ -e "$SYSTEMD_DIR/rish-joomla-backup@.timer" ]]; then
        systemctl disable --now "rish-joomla-backup@$1.timer"
    fi
}

publish_schedule() {
    local cron state=not_configured temporary checked_at localtime server_timezone
    if ! cron="$(crontab -l -u root 2>&1)"; then
        [[ "$cron" == 'no crontab for root' ]] || state=unknown
        cron=
    fi

    checked_at="$(date +%s)" || return 1
    if localtime="$(readlink -f -- /etc/localtime)" && [[ "$localtime" == /usr/share/zoneinfo/* ]]; then
        server_timezone="${localtime#/usr/share/zoneinfo/}"
    else
        server_timezone="$(timedatectl show -p Timezone --value 2>/dev/null)" || server_timezone=""
    fi
    if [[ ! "$server_timezone" =~ ^[A-Za-z0-9_.+/-]{1,100}$ ]]; then
        server_timezone=""
    fi
    temporary="$(mktemp -- "$STATUS_DIR/.schedule.XXXXXXXX")" || return 1
    if ! (
        set -o pipefail
        awk '
            function unquote(value) {
                if (value ~ /^"[^"]*"$/ || value ~ /^\047[^\047]*\047$/)
                    return substr(value, 2, length(value) - 2)
                return value
            }
            /^[[:space:]]*($|#)/ { next }
            /^[[:space:]]*CRON_TZ[[:space:]]*=/ {
                zone = $0
                sub(/^[^=]*=[[:space:]]*/, "", zone)
                sub(/[[:space:]]*$/, "", zone)
                zone = unquote(zone)
                if (zone !~ /^[[:alnum:]_.+\/-]+$/) zone = ""
                next
            }
            /^[[:space:]]*[[:alpha:]_][[:alnum:]_]*[[:space:]]*=/ { next }
            {
                if ($1 ~ /^@(reboot|yearly|annually|monthly|weekly|daily|midnight|hourly)$/) {
                    expression = $1
                    field = 2
                } else if (NF >= 6) {
                    expression = $1 " " $2 " " $3 " " $4 " " $5
                    field = 6
                } else next
                if (unquote($field) ~ /^(\/(usr\/)?bin\/)?(ba)?sh$/) {
                    field++
                    if ($field == "--") field++
                }
                command = $field
                sub(/[<>].*$/, "", command)
                if (unquote(command) == "/root/rish/backup2.sh") print expression "\t" zone
            }
        ' <<< "$cron" | jq -Rn --arg state "$state" --argjson checked_at "$checked_at" --arg server_timezone "$server_timezone" '
            [inputs | split("\t") | .[0] as $expression |
                (if .[1] == "" then $server_timezone else .[1] end) as $timezone |
                {expression: $expression} + (if $timezone == "" then {} else {timezone: $timezone} end)] as $jobs |
            {state: (if $jobs == [] then $state else "configured" end), jobs: $jobs, checked_at: $checked_at}
        ' > "$temporary"
    ) || ! chgrp -- "$SITE_GID" "$temporary" || ! chmod 0640 -- "$temporary" ||
       ! mv -fT -- "$temporary" "$STATUS_DIR/schedule.json"; then
        rm -f -- "$temporary"
        return 1
    fi
}

# Отдельный экземпляр .path на файл. При нескольких PathChanged в одном юните
# после переименования файла systemd может пропустить следующую атомарную замену.
storage_watch_paths() (
    local backupall2="" server="" rclone_remote=""
    printf '%s\n' "$RISH_DIR/rish_config.sh" "$RISH_DIR/site_databases" \
        /root/.config/rclone/rclone.conf /root/.rclone.conf
    if backup_joomla_read_config "$RISH_DIR" && [[ "$backupall2" == /* && "$backupall2" != *[$'\r\n']* ]]; then
        printf '%s\n' "$backupall2"
    else
        printf '%s\n' "$RISH_DIR/backup_list_all"
    fi
)

configure_storage_watch() (
    local name=rish-joomla-storage path unit file link changed=0
    local -a start=() stop=()
    local -A needed=()
    if [[ "$1" == install ]]; then
        for file in "$name@.path" "$name.service"; do
            if ! cmp -s -- "$RISH_DIR/templates/systemd/$file" "$SYSTEMD_DIR/$file"; then
                install -o root -g root -m 0644 -- "$RISH_DIR/templates/systemd/$file" "$SYSTEMD_DIR/$file" || return 1
                changed=1
            fi
        done
        if ((changed)); then
            systemctl daemon-reload || return 1
        fi
        systemctl enable "$name.service" || return 1
    fi

    while IFS= read -r path; do
        unit="$(systemd-escape --path --template="$name@.path" -- "$path")" || return 1
        needed["$unit"]=1
        if [[ "$1" == install || ! -L "$SYSTEMD_DIR/paths.target.wants/$unit" ]]; then
            start+=("$unit")
        fi
    done < <(storage_watch_paths)
    for link in "$SYSTEMD_DIR/paths.target.wants/$name@"*.path; do
        [[ -L "$link" ]] || continue
        unit=${link##*/}
        [[ -n "${needed[$unit]:-}" ]] || stop+=("$unit")
    done
    # При смене backupall2 не ждём запуска .path из активированной им службы.
    if ((${#start[@]})); then
        systemctl --no-block enable --now "${start[@]}" || return 1
    fi
    if ((${#stop[@]})); then
        systemctl --no-block disable --now "${stop[@]}" || return 1
    fi
)

cloud_access_enabled() {
    local path="$JOB_DIR/cloud-enabled"
    [[ -f "$path" && ! -L "$path" && ! -s "$path" &&
        "$(stat -c '%u:%g:%a' -- "$path")" == "0:$SITE_GID:640" ]]
}

publish_cloud_access() {
    local enabled="$1" path="$JOB_DIR/cloud-enabled" temporary
    if [[ "$enabled" == 0 ]]; then
        rm -f -- "$path"
        return $?
    fi
    cloud_access_enabled && return 0
    temporary="$(mktemp -- "$WORK_DIR/cloud-enabled.XXXXXXXX")" || return 1
    if ! chgrp -- "$SITE_GID" "$temporary" || ! chmod 0640 -- "$temporary" ||
       ! mv -fT -- "$temporary" "$path"; then
        rm -f -- "$temporary"
        return 1
    fi
}

sync_site_storage() (
    local DATABASE access_lock enabled=0
    site_paths "$1" "$2"
    exec {access_lock}>>"/run/lock/rish-backup-access-$SITE_UID.lock" || return 1
    flock -x "$access_lock" || return 1
    trusted_directory "$JOB_DIR" "$SITE_GID" 750 && trusted_directory "$WORK_DIR" 0 700 || return 1
    trusted_directory "$INBOX" "$SITE_GID" 730 || return 0
    if [[ -n "$3" ]]; then
        if read_site_database; then
            [[ "$DATABASE" != "$3" ]] || enabled=1
        elif [[ $? == 2 ]]; then
            publish_cloud_access 0 || return 1
            return 2
        fi
    fi
    publish_cloud_access "$enabled"
)

sync_storage_once() {
    local user site status=0
    local -A cloud=()
    configure_storage_watch refresh || return 1
    backup_joomla_cloud_index cloud "$RISH_DIR" || status=$?
    while IFS=';' read -r user site _; do
        if sync_site_storage "$user" "$site" "${cloud[$user/$site]:-}"; then
            continue
        elif [[ $? == 2 ]]; then
            status=2
        else
            printf '%s (%s/%s)\n' "${MSG[joomla_backup.cloud_save]}" "$user" "$site" >&2
            ((status != 0)) || status=1
        fi
    done < <(backup_joomla_connected_sites open)
    return "$status"
}

storage_settings_stamp() {
    local -a paths=()
    mapfile -t paths < <(storage_watch_paths)
    stat -c '%n:%d:%i:%z' -- "${paths[@]}" 2>/dev/null || :
}

# Во время обхода всех сайтов systemd может объединить несколько изменений.
# Повторяем сверку, если настройки успели поменяться или база временно недоступна.
sync_storage() {
    local before status attempt
    for attempt in 1 2 3; do
        before="$(storage_settings_stamp)"
        status=0
        sync_storage_once || status=$?
        if [[ "$status" != 2 && "$before" == "$(storage_settings_stamp)" ]]; then
            return "$status"
        fi
        if ((status == 2 && attempt < 3)); then
            sleep "$((attempt * 2))"
        fi
    done
    return "$status"
}

prepare_cloud_fetch_lock() {
    local path="$JOB_DIR/cloud-fetch.lock" temporary
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        temporary="$(mktemp -- "$WORK_DIR/cloud-fetch-lock.XXXXXXXX")" || return 1
        if ! chgrp -- "$SITE_GID" "$temporary" || ! chmod 0640 -- "$temporary" ||
           ! mv -nT -- "$temporary" "$path"; then
            rm -f -- "$temporary"
            return 1
        fi
        rm -f -- "$temporary"
    fi
    [[ -f "$path" && ! -L "$path" && "$(stat -c '%u:%g:%a' -- "$path")" == "0:$SITE_GID:640" ]]
}

rollback_activation() {
    local unit="$1" active="$2" enabled="$3" activation_started="$4" inbox_was_open="$5"
    local path_unit="rish-joomla-backup@$unit.path" previous_db="$6" previous_cloud="$7"

    # Восстанавливаем привязку БД до возобновления приёма заявок.
    if [[ -n "$previous_db" ]]; then
        if [[ -f "$previous_db" ]]; then
            mv -fT -- "$previous_db" "$JOB_DIR/database"
        else
            rm -f -- "$JOB_DIR/database"
        fi || {
            printf '%s\n' "${MSG[joomla_backup.db_restore]}" >&2
            return 1
        }
        publish_cloud_access "$previous_cloud" || return 1
    fi

    if ((activation_started)); then
        if ((!active)); then
            systemctl stop "$path_unit" "rish-joomla-backup@$unit.service" || :
        fi
        if ((!enabled)); then
            systemctl disable "$path_unit" || :
        fi
        if ((active)) && ! systemctl is-active --quiet "$path_unit"; then
            if ! systemctl start "$path_unit" || ! systemctl is-active --quiet "$path_unit"; then
                printf '%s\n' "${MSG[joomla_backup.watcher_restore]}" >&2
                return 1
            fi
        fi
    fi

    if ((inbox_was_open)) && ! chmod 0730 -- "$INBOX"; then
        printf '%s\n' "${MSG[joomla_backup.inbox_restore]}" >&2
        return 1
    fi
}

enable_site() (
    local database="$3" unit template temporary access_lock active=0 enabled=0 cloud_row cloud_enabled=0
    local activation_started=0 inbox_was_open=0 previous_db="" previous_cloud=0
    site_paths "$1" "$2"
    valid_backup_database_name "$database" || fail "${MSG[common.db_name_invalid]}" "$database"
    check_user_directory
    backup_joomla_check_site "$SITE_USER" "$SITE_NAME" "$database" || fail "${MSG[common.db_check_failed]}" "$database"
    (open_site_source) || exit 1
    unit="$(systemd-escape --path -- "$JOB_DIR")" || fail "${MSG[joomla_backup.unit_name]}"

    exec {access_lock}>>"/run/lock/rish-backup-access-$SITE_UID.lock" || fail "${MSG[joomla_backup.lock_open]}"
    flock -x "$access_lock" || fail "${MSG[joomla_backup.lock_failed]}"
    prepare_user_backups
    prepare_directory "$JOB_DIR" "$SITE_GID" 750
    prepare_directory "$STATUS_DIR" "$SITE_GID" 750
    prepare_directory "$DOWNLOADS" "$SITE_GID" 750
    prepare_directory "$WORK_DIR" 0 700
    systemctl is-active --quiet "rish-joomla-backup@$unit.path" && active=1
    systemctl is-enabled --quiet "rish-joomla-backup@$unit.path" && enabled=1
    cloud_access_enabled && previous_cloud=1
    trap 'rollback_activation "$unit" "$active" "$enabled" "$activation_started" "$inbox_was_open" "$previous_db" "$previous_cloud"' EXIT
    trap 'exit 1' HUP INT TERM
    if trusted_directory "$INBOX" "$SITE_GID" 730; then
        inbox_was_open=1
        chmod 0710 -- "$INBOX" || fail "${MSG[joomla_backup.inbox_pause]}"
    fi
    prepare_directory "$INBOX" "$SITE_GID" 710
    if [[ -L "$JOB_DIR/database" || ( -e "$JOB_DIR/database" && ! -f "$JOB_DIR/database" ) ]]; then
        fail "${MSG[joomla_backup.db_prepare]}"
    fi
    publish_schedule || fail "${MSG[joomla_backup.schedule_failed]}"
    prepare_cloud_fetch_lock || fail "${MSG[joomla_backup.download_lock]}"
    configure_storage_watch install || fail "${MSG[joomla_backup.cloud_prepare]}"
    for template in path service; do
        install -o root -g root -m 0644 -- \
            "$RISH_DIR/templates/systemd/rish-joomla-backup@.$template" \
            "$SYSTEMD_DIR/rish-joomla-backup@.$template" || fail "${MSG[joomla_backup.install_units]}"
    done
    if ! stop_legacy_timer "$unit" || ! systemctl daemon-reload; then
        fail "${MSG[joomla_backup.load_units]}"
    fi
    activation_started=1
    if ! systemctl enable "rish-joomla-backup@$unit.path" ||
       ! systemctl restart "rish-joomla-backup@$unit.path" ||
       ! systemctl is-active --quiet "rish-joomla-backup@$unit.path"; then
        fail "${MSG[joomla_backup.enable_failed]}"
    fi

    # Меняем привязку БД только после запуска обработчика. Пока приём заявок
    # не открыт, прежний файл доступен для отката через жёсткую ссылку.
    temporary="$(mktemp -- "$WORK_DIR/database.XXXXXXXX")" || fail "${MSG[joomla_backup.db_prepare]}"
    if ! printf '%s\n' "$database" > "$temporary" ||
       { [[ -f "$JOB_DIR/database" ]] && ! ln -T -- "$JOB_DIR/database" "$temporary.old"; } ||
       ! mv -fT -- "$temporary" "$JOB_DIR/database"; then
        rm -f -- "$temporary" "$temporary.old"
        fail "${MSG[joomla_backup.db_save]}"
    fi
    previous_db="$temporary.old"
    if cloud_row="$(backup_joomla_cloud_sites "$RISH_DIR" "$SITE_USER" "$SITE_NAME" "$database")" &&
       [[ -n "$cloud_row" ]]; then
        cloud_enabled=1
    fi
    publish_cloud_access "$cloud_enabled" || fail "${MSG[joomla_backup.cloud_save]}"
    chmod 0730 -- "$INBOX" || fail "${MSG[joomla_backup.enable_failed]}"
    trap - EXIT HUP INT TERM
    rm -f -- "$previous_db"
    printf -- "${MSG[joomla_backup.job_dir]}\n" "$JOB_DIR"
)

disable_site() {
    local unit path_unit service_unit load_state backup_gid access_lock
    site_paths "$1" "$2"
    check_user_directory
    exec {access_lock}>>"/run/lock/rish-backup-access-$SITE_UID.lock" || fail "${MSG[joomla_backup.lock_open]}"
    flock -x "$access_lock" || fail "${MSG[joomla_backup.lock_failed]}"
    if ! backup_gid="$(site_backup_group_gid "$SITE_USER" "$SITE_UID" "$SITE_GID")" ||
       ! trusted_directory "$USER_BACKUPS" "$backup_gid" 750 ||
       ! trusted_directory "$JOB_DIR" "$SITE_GID" 750; then
        fail "${MSG[joomla_backup.job_unavailable]}"
    fi
    unit="$(systemd-escape --path -- "$JOB_DIR")" || fail "${MSG[joomla_backup.unit_name]}"
    if trusted_directory "$INBOX" "$SITE_GID" 730; then
        chmod 0710 -- "$INBOX" || fail "${MSG[joomla_backup.inbox_close]}"
    fi
    publish_cloud_access 0 || fail "${MSG[joomla_backup.cloud_save]}"
    stop_legacy_timer "$unit" || fail "${MSG[joomla_backup.timer_stop]}"
    path_unit="rish-joomla-backup@$unit.path"
    service_unit="rish-joomla-backup@$unit.service"
    load_state="$(systemctl show -p LoadState --value "$path_unit")" || [[ "$load_state" == not-found ]] ||
        fail "${MSG[joomla_backup.watcher_check]}"
    if [[ "$load_state" != not-found ]]; then
        systemctl disable --now "$path_unit" || fail "${MSG[joomla_backup.watcher_stop]}"
    fi
    load_state="$(systemctl show -p LoadState --value "$service_unit")" || [[ "$load_state" == not-found ]] ||
        fail "${MSG[joomla_backup.service_check]}"
    if [[ "$load_state" != not-found ]]; then
        systemctl stop "$service_unit" || fail "${MSG[joomla_backup.service_stop]}"
    fi
    cancel_pending_requests || fail "${MSG[joomla_backup.queue_failed]}"
}

write_status() {
    local action="$1" state="$2" message="$3" archive="${4:-}" snapshot_id="${5:-}" next_at="${6:-}"
    local now temporary size=""
    now="$(date +%s)" || return 1
    if [[ -n "$archive" ]]; then
        size="$(stat -c '%s' -- "$DOWNLOADS/$archive")" || return 1
    fi
    [[ -z "$snapshot_id" || "$snapshot_id" =~ ^[a-f0-9]{64}$ ]] || return 1
    [[ -z "$next_at" || "$next_at" =~ ^[1-9][0-9]*$ ]] || return 1
    temporary="$(mktemp -- "$STATUS_DIR/.$action.XXXXXXXX")" || return 1
    if ! jq -cn --arg state "$state" --argjson updated_at "$now" --arg message "$message" \
            --arg archive "$archive" --arg size "$size" --arg snapshot_id "$snapshot_id" --arg next_at "$next_at" '
                {state: $state, updated_at: $updated_at, message: $message}
                + (if $archive != "" then {archive: $archive, size: ($size | tonumber)} else {} end)
                + (if $snapshot_id != "" then {snapshot_id: $snapshot_id} else {} end)
                + (if $next_at != "" then {next_at: ($next_at | tonumber)} else {} end)
            ' > "$temporary" ||
       ! chgrp -- "$SITE_GID" "$temporary" || ! chmod 0640 -- "$temporary" ||
       ! mv -fT -- "$temporary" "$STATUS_DIR/$action.json"; then
        rm -f -- "$temporary"
        return 1
    fi
}

status_is_running() {
    local action="$1" snapshot_id="${2:-}"
    jq -e --arg snapshot_id "$snapshot_id" \
        '.state == "running" and ($snapshot_id == "" or .snapshot_id == $snapshot_id)' \
        "$STATUS_DIR/$action.json" >/dev/null 2>&1
}

discard_claim() {
    local claim="$1" quarantine
    if [[ -d "$claim" && ! -L "$claim" ]]; then
        quarantine="$(mktemp -d -- "$WORK_DIR/rejected.XXXXXXXX")" || return 1
        mv -T -- "$claim" "$quarantine/request" || return 1
        printf -- "${MSG[joomla_backup.quarantined]}\n" "$quarantine" >&2
    else
        rm -f -- "$claim"
    fi
}

cancel_pending_requests() (
    shopt -s nullglob
    local directory claim action
    if [[ -e "$WORK_DIR" || -L "$WORK_DIR" ]]; then
        trusted_directory "$WORK_DIR" 0 700 || return 1
    fi
    if [[ -e "$INBOX" || -L "$INBOX" ]]; then
        trusted_directory "$INBOX" "$SITE_GID" 710 || return 1
    fi
    if [[ -e "$STATUS_DIR" || -L "$STATUS_DIR" ]]; then
        trusted_directory "$STATUS_DIR" "$SITE_GID" 750 || return 1
        for action in backup export cloud-list cloud-fetch delete; do
            if status_is_running "$action"; then
                write_status "$action" failed 'Задание прервано при отключении бэкапов.' || return 1
            fi
        done
    fi
    for directory in "$INBOX" "$WORK_DIR"; do
        for claim in "$directory"/{backup.request,export.request,cloud-list.request,cloud-fetch.*.request,delete.*.request,backup.request.duplicate,export.request.duplicate}; do
            if [[ -e "$claim" || -L "$claim" ]]; then
                discard_claim "$claim" || return 1
            fi
        done
    done
)

valid_claim() {
    [[ ! -L "$1" && -f "$1" && ! -s "$1" && "$(stat -c %u -- "$1")" == "$SITE_UID" ]]
}

read_site_database() {
    DATABASE="$(backup_joomla_saved_database "$SITE_USER" "$SITE_NAME")" &&
        backup_joomla_check_site "$SITE_USER" "$SITE_NAME" "$DATABASE"
}

valid_archive_id() {
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{9})?$ ]]
}

free_export_blocks() {
    local available
    available="$(df -B1 --output=avail -- "$DOWNLOADS" | awk 'NR == 2 {print $1}')" || return 1
    if [[ ! "$available" =~ ^[0-9]+$ ]] || ((available <= DISK_RESERVE)); then
        printf -- "${MSG[joomla_backup.reserve]}\n" "$((DISK_RESERVE / 1024 / 1024))" >&2
        return 1
    fi
    printf '%s\n' "$(((available - DISK_RESERVE) / 1024))"
}

make_export() (
    set -o pipefail
    local temporary archive_id archive blocks lock_fd
    [[ ! -L "$BACKUP_LOCK" && ( ! -e "$BACKUP_LOCK" || -f "$BACKUP_LOCK" ) ]] || return 1
    exec {lock_fd}>>"$BACKUP_LOCK" || return 1
    flock -w 300 -E 75 "$lock_fd" || return "$?"
    (open_site_source) || return 1
    temporary="$(mktemp -d -- "$DOWNLOADS/.export.XXXXXXXX")" || return 1
    trap 'rm -rf -- "$temporary"' EXIT
    trap 'exit 1' HUP INT TERM
    archive_id="$(date +%Y-%m-%d_%H-%M-%S)" && valid_archive_id "$archive_id" || return 1
    archive="${SITE_NAME}_$archive_id.tar.gz"

    blocks="$(free_export_blocks)" || return 1
    if ! (ulimit -f "$blocks" && mariadb-dump --single-transaction --quick --routines \
            --events --triggers --hex-blob "$DATABASE" | gzip -c) > "$temporary/$SITE_NAME.sql.gz"; then
        return 1
    fi
    blocks="$(free_export_blocks)" || return 1
    if ! (
        ulimit -f "$blocks" || exit 1
        open_site_source || exit 1
        # Преобразуем имена файлов и жёстких ссылок, сохраняя цели симлинков.
        /usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C /usr/bin/tar -cf - \
            --transform="flags=rh;s|^\\./|$SITE_NAME/|;s|^\\.$|$SITE_NAME/|" \
            . -C "$temporary" -- "$SITE_NAME.sql.gz" {worker_lock}>&- {lock_fd}>&- |
            /usr/bin/gzip -c
    ) > "$temporary/archive"; then
        return 1
    fi
    if ! chgrp -- "$SITE_GID" "$temporary/archive" || ! chmod 0640 -- "$temporary/archive" ||
       ! mv -nT -- "$temporary/archive" "$DOWNLOADS/$archive" || [[ -e "$temporary/archive" ]]; then
        return 1
    fi
    printf '%s\n' "$archive"
)

report_joomla_backup_progress() {
    write_status backup running "$1"
}

backup_to_storage() (
    local attempt result
    export STATUS_DIR SITE_GID
    export -f write_status report_joomla_backup_progress
    for ((attempt = 0; attempt < 20; attempt++)); do
        result=0
        /bin/bash "$RISH_DIR/backup2.sh" --joomla-site "$SITE_USER" "$SITE_NAME" "$DATABASE" \
            {worker_lock}>&- || result=$?
        [[ "$result" == 75 ]] || return "$result"
        sleep 15
    done
    return 75
)

process_request() {
    local action="$1" archive="" result=0 now last=0 next_at message DATABASE
    local marker="$INBOX/$1.request" claim="$WORK_DIR/$1.request" stamp="$WORK_DIR/$1.stamp"
    if [[ -e "$claim" || -L "$claim" ]]; then
        if status_is_running "$action"; then
            write_status "$action" failed 'Задание прервано. Запустите его заново.' || return 1
        fi
        discard_claim "$claim" || return 1
    fi
    [[ -e "$marker" || -L "$marker" ]] || return 0
    mv -T -- "$marker" "$claim" || return 0
    if ! valid_claim "$claim"; then
        write_status "$action" failed 'Получен недопустимый файл запроса.' || return 1
        discard_claim "$claim"
        return "$?"
    fi
    if ! trusted_directory "$INBOX" "$SITE_GID" 730 ||
       { [[ "$action" == backup ]] && ! cloud_access_enabled; }; then
        write_status "$action" failed 'Копирование отключено в RISH.' || return 1
        discard_claim "$claim"
        return "$?"
    fi
    if ! read_site_database; then
        write_status "$action" failed 'Нужна действующая настройка базы данных.' || return 1
        discard_claim "$claim"
        return "$?"
    fi

    now="$(date +%s)" || return 1
    if [[ -f "$stamp" ]]; then
        last="$(stat -c %Y -- "$stamp")" || return 1
    fi
    if ((now - last < REQUEST_COOLDOWN)); then
        next_at=$((last + REQUEST_COOLDOWN))
        write_status "$action" failed 'Повторите запрос после окончания паузы.' "" "" "$next_at" || return 1
        discard_claim "$claim"
        return "$?"
    fi
    write_status "$action" running 'Задание выполняется.' || return 1
    if [[ "$action" == backup ]]; then
        backup_to_storage || result=$?
    else
        archive="$(make_export)" || result=$?
    fi
    if [[ -e "$marker" || -L "$marker" ]]; then
        mv -T -- "$marker" "$claim.duplicate" && discard_claim "$claim.duplicate"
    fi
    now="$(date +%s)" || return 1
    next_at=$((now + REQUEST_COOLDOWN))
    touch -d "@$now" -- "$stamp" || return 1
    if [[ "$result" == 75 ]]; then
        write_status "$action" failed 'Система занята другим бэкапом. Повторите позже.' "" "" "$next_at" || return 1
    elif ((result != 0)); then
        message='Не удалось завершить копирование. Подробности в журнале RISH.'
        if [[ "$action" == backup ]]; then
            # Коды этапов возвращает backup2.sh в режиме --joomla-site.
            case "$result" in
                20) message='Не удалось подготовить дамп базы данных. Подробности в журнале RISH.' ;;
                21) message='Не удалось создать архив файлов сайта. Подробности в журнале RISH.' ;;
                22) message='Файлы сайта изменились во время архивации. Повторите бэкап.' ;;
                23) message='Не удалось выгрузить или подтвердить копию в хранилище. Подробности в журнале RISH.' ;;
                24) message='База данных сайта недоступна. Проверьте её настройки в RISH.' ;;
                130|143) message='Задание прервано. Запустите его заново.' ;;
            esac
        fi
        write_status "$action" failed "$message" "" "" "$next_at" || return 1
    elif [[ "$action" == backup ]]; then
        write_status "$action" ready 'Копия сайта и базы сохранена в хранилище.' "" "" "$next_at" || return 1
    else
        write_status "$action" ready 'Архив создан.' "$archive" "" "$next_at" || return 1
    fi
    discard_claim "$claim"
}

process_delete_claim() {
    local claim="$1" name archive_id archive
    name="${claim##*/}"
    archive_id="${name#delete.}"
    archive_id="${archive_id%.request}"
    if ! valid_archive_id "$archive_id" || ! valid_claim "$claim"; then
        write_status delete failed 'Получен недопустимый запрос на удаление.' || return 1
    else
        archive="$DOWNLOADS/${SITE_NAME}_$archive_id.tar.gz"
        write_status delete running 'Архив удаляется.' || return 1
        if [[ -L "$archive" || ( -e "$archive" && ( ! -f "$archive" || ! -O "$archive" ) ) ]] ||
           ! rm -f -- "$archive"; then
            printf -- "${MSG[joomla_backup.archive_remove]}\n" "$archive" >&2
            write_status delete failed 'Не удалось удалить архив. Подробности в журнале RISH.' || return 1
        else
            write_status delete ready 'Архив удалён.' || return 1
        fi
    fi
    discard_claim "$claim"
}

process_delete_requests() (
    shopt -s nullglob
    local marker claim
    # Оставшаяся после сбоя заявка безопасно повторяется под блокировкой сайта.
    for claim in "$WORK_DIR"/delete.*.request; do
        process_delete_claim "$claim" || return 1
    done
    for marker in "$INBOX"/delete.*.request; do
        claim="$WORK_DIR/${marker##*/}"
        if mv -T -- "$marker" "$claim"; then
            process_delete_claim "$claim" || return 1
        fi
    done
)

process_cloud_claim() (
    local marker="$1" action="$2" snapshot_id="${3:-}" claim archive archive_id stamp now last=0 next_at message DATABASE
    local fetch_lock result=0
    claim="$WORK_DIR/${marker##*/}"
    stamp="$WORK_DIR/$action.stamp"

    if [[ "$action" == cloud-fetch ]]; then
        prepare_cloud_fetch_lock || return 1
        exec {fetch_lock}<"$JOB_DIR/cloud-fetch.lock" || return 1
        flock -w 3 -- "$fetch_lock" || return 1
    fi
    mv -T -- "$marker" "$claim" || return 0
    if ! valid_claim "$claim" ||
       [[ "$action" == cloud-fetch && ! "$snapshot_id" =~ ^[a-f0-9]{64}$ ]]; then
        discard_claim "$claim"
        return "$?"
    fi

    if ! trusted_directory "$INBOX" "$SITE_GID" 730 || ! cloud_access_enabled; then
        discard_claim "$claim"
        return "$?"
    fi

    now="$(date +%s)" || return 1
    if [[ -f "$stamp" ]]; then
        last="$(stat -c %Y -- "$stamp")" || return 1
    fi
    if ((now - last < REQUEST_COOLDOWN)); then
        next_at=$((last + REQUEST_COOLDOWN))
        write_status "$action" failed 'Повторите запрос после окончания паузы.' "" "$snapshot_id" "$next_at" || return 1
        discard_claim "$claim"
        return "$?"
    fi

    next_at=$((now + REQUEST_COOLDOWN))
    message='Получаем список бэкапов из хранилища.'
    if [[ "$action" == cloud-fetch ]]; then
        message='Скачиваем бэкап на сервер.'
    fi
    touch -d "@$now" -- "$stamp" || return 1
    write_status "$action" running "$message" "" "$snapshot_id" "$next_at" || return 1
    if [[ "$action" == cloud-fetch ]]; then
        exec {fetch_lock}<&-
    fi
    if ! read_site_database; then
        write_status "$action" failed 'Нужна действующая настройка базы данных.' "" "$snapshot_id" "$next_at" || return 1
        discard_claim "$claim"
        return "$?"
    fi

    # shellcheck source=scripts/site_backup_cloud.sh
    if ! source "$RISH_DIR/scripts/site_backup_cloud.sh"; then
        write_status "$action" failed 'Не удалось загрузить обработчик хранилища RISH.' "" "$snapshot_id" "$next_at" || return 1
        discard_claim "$claim"
        return "$?"
    fi
    if [[ "$action" == cloud-list ]]; then
        if cloud_refresh; then
            write_status "$action" ready 'Список бэкапов обновлён.' "" "" "$next_at" || return 1
        else
            write_status "$action" failed 'Не удалось обновить список бэкапов. Подробности в журнале RISH.' "" "" "$next_at" || return 1
        fi
    else
        archive="$(cloud_import "$snapshot_id")" || result=$?
        if ((result == 0)) && [[ "$archive" == "$SITE_NAME"_*.tar.gz ]]; then
            archive_id="${archive#"$SITE_NAME"_}"
            if valid_archive_id "${archive_id%.tar.gz}"; then
                write_status "$action" ready 'Копия сохранена в локальных бэкапах.' "$archive" "$snapshot_id" "$next_at" || return 1
                discard_claim "$claim"
                return "$?"
            fi
        fi
        message='Не удалось скачать бэкап на сервер. Обновите список и проверьте журнал RISH.'
        if ((result == 75)); then
            message='Система занята другим бэкапом. Повторите позже.'
        fi
        write_status "$action" failed "$message" "" "$snapshot_id" "$next_at" || return 1
    fi
    discard_claim "$claim"
)

process_cloud_requests() (
    shopt -s nullglob
    local claim marker name id

    for claim in "$WORK_DIR"/cloud-list.request "$WORK_DIR"/cloud-fetch.*.request; do
        [[ -e "$claim" || -L "$claim" ]] || continue
        name="${claim##*/}"
        if [[ "$name" == cloud-list.request ]]; then
            if status_is_running cloud-list; then
                write_status cloud-list failed 'Обновление списка было прервано. Повторите запрос.' || return 1
            fi
        else
            id="${name#cloud-fetch.}"
            id="${id%.request}"
            if [[ "$id" =~ ^[a-f0-9]{64}$ ]] && status_is_running cloud-fetch "$id"; then
                write_status cloud-fetch failed 'Скачивание было прервано. Повторите запрос.' "" "$id" || return 1
            fi
        fi
        discard_claim "$claim" || return 1
    done

    marker="$INBOX/cloud-list.request"
    if [[ -e "$marker" || -L "$marker" ]]; then
        process_cloud_claim "$marker" cloud-list || return 1
    fi
    for marker in "$INBOX"/cloud-fetch.*.request; do
        name="${marker##*/}"
        id="${name#cloud-fetch.}"
        id="${id%.request}"
        process_cloud_claim "$marker" cloud-fetch "$id" || return 1
    done
)

run_site() {
    local path="$1" worker_lock backup_gid status=0
    [[ "$path" == "$SITE_ROOT/"* ]] || fail "${MSG[joomla_backup.job_invalid]}"
    local relative="${path#"$SITE_ROOT/"}"
    site_paths "${relative%%/*}" "${relative##*/}"
    [[ "$path" == "$JOB_DIR" ]] || fail "${MSG[joomla_backup.job_invalid]}"
    check_user_directory
    if ! backup_gid="$(site_backup_group_gid "$SITE_USER" "$SITE_UID" "$SITE_GID")" ||
       ! trusted_directory "$USER_BACKUPS" "$backup_gid" 750 ||
       ! trusted_directory "$JOB_DIR" "$SITE_GID" 750 ||
       { ! trusted_directory "$INBOX" "$SITE_GID" 730 && ! trusted_directory "$INBOX" "$SITE_GID" 710; } ||
       ! trusted_directory "$STATUS_DIR" "$SITE_GID" 750 ||
       ! trusted_directory "$DOWNLOADS" "$SITE_GID" 750 ||
       ! trusted_directory "$WORK_DIR" 0 700; then
        fail "${MSG[joomla_backup.job_permissions]}"
    fi
    [[ "$(stat -c %d -- "$INBOX")" == "$(stat -c %d -- "$WORK_DIR")" ]] ||
        fail "${MSG[joomla_backup.different_fs]}"
    exec {worker_lock}>>"$WORK_DIR/worker.lock" || return 1
    flock -n -E 75 "$worker_lock" || return "$?"
    if ! publish_schedule; then
        printf '%s\n' "${MSG[joomla_backup.schedule_failed]}" >&2
        status=1
    fi
    find "$JOB_DIR" "$DOWNLOADS" -mindepth 1 -maxdepth 1 -type d -uid 0 -name '.export.????????' \
        -exec rm -rf -- {} + || status=1
    process_delete_requests || status=1
    process_request backup || status=1
    process_request export || status=1
    process_cloud_requests || status=1
    return "$status"
}

((EUID == 0)) || fail "${MSG[common.root_required]}"
case "${1:-}:$#" in
    install-storage:1)
        configure_storage_watch install && systemctl --no-block start rish-joomla-storage.service
        ;;
    sync-storage:1) sync_storage ;;
    enable:4) enable_site "$2" "$3" "$4" ;;
    disable:3) disable_site "$2" "$3" ;;
    run:2) run_site "$2" ;;
    *)
        printf -- "${MSG[joomla_backup.usage_enable]}\n" "${0##*/}" >&2
        printf -- "${MSG[joomla_backup.usage_disable]}\n" "${0##*/}" >&2
        exit 2
        ;;
esac
