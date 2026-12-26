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

publish_schedule() (
    local cron="" state=not_configured temporary checked_at localtime server_timezone
    local backupall2="" selected="" rclone_remote server
    if cloud_access_enabled; then
        if ! backup_joomla_read_config "$RISH_DIR" ||
           ! selected="$(backup_joomla_bound_list "$RISH_DIR" "$SITE_USER" "$SITE_NAME")" ||
           ! cron="$(backup_cron_jobs "$RISH_DIR/backup2.sh")"; then
            state=unknown
            cron=
        fi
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
    if ! jq -Rn --arg state "$state" --argjson checked_at "$checked_at" --arg server_timezone "$server_timezone" \
            --arg main "$backupall2" --arg selected "$selected" '
            [inputs | split("\t") | select(length == 3) |
                select((if .[2] == "" then $main else .[2] end) == $selected) |
                .[0] as $expression |
                (if .[1] == "" then $server_timezone else .[1] end) as $timezone |
                {expression: $expression} + (if $timezone == "" then {} else {timezone: $timezone} end)] as $jobs |
            {state: (if $jobs == [] then $state else "configured" end), jobs: $jobs, checked_at: $checked_at}
        ' <<< "$cron" > "$temporary" || ! chgrp -- "$SITE_GID" "$temporary" || ! chmod 0640 -- "$temporary" ||
       ! mv -fT -- "$temporary" "$STATUS_DIR/schedule.json"; then
        rm -f -- "$temporary"
        return 1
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

refresh_cloud_access() {
    local expected_remote="$1" row path enabled=0
    shift
    if row="$(backup_joomla_cloud_sites "$RISH_DIR" "$SITE_USER" "$SITE_NAME" "$@")" &&
       [[ -n "$row" ]]; then
        IFS=';' read -r _ _ _ path <<< "$row"
        [[ -z "$expected_remote" || "${path%%:*}" == "$expected_remote" ]] || return 1
        enabled=1
        # Список мог сохранить имя, но изменить подключение, каталог или БД.
        if [[ -f "$STATUS_DIR/cloud-catalog.json" ]] &&
           { [[ ! -f "$WORK_DIR/cloud-target" || -L "$WORK_DIR/cloud-target" ]] ||
             [[ "$(<"$WORK_DIR/cloud-target")" != "$row" ]]; }; then
            rm -f -- "$STATUS_DIR/cloud-catalog.json" || return 1
        fi
    fi
    publish_cloud_access "$enabled"
}

process_cloud_check() (
    local marker="$INBOX/cloud-check.request" access_lock DATABASE result=0
    [[ -e "$marker" || -L "$marker" ]] || return 0
    exec {access_lock}>>"/run/lock/rish-backup-access-$SITE_UID.lock" || return 1
    flock -x "$access_lock" || return 1

    # Пока заявка видна в inbox, Joomla скрывает прежний результат проверки.
    if valid_claim "$marker" && trusted_directory "$INBOX" "$SITE_GID" 730; then
        read_site_database || DATABASE=""
        if ! refresh_cloud_access "" "$DATABASE"; then
            printf '%s\n' "${MSG[joomla_backup.cloud_save]}" >&2
            result=1
        elif ! publish_schedule; then
            printf '%s\n' "${MSG[joomla_backup.schedule_failed]}" >&2
            result=1
        fi
    fi
    discard_claim "$marker" || return 1
    return "$result"
)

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

publish_backup_list() {
    local path="$WORK_DIR/backup-list" temporary
    if [[ -z "$1" ]]; then
        rm -f -- "$path"
        return $?
    fi
    temporary="$(mktemp -- "$WORK_DIR/backup-list.XXXXXXXX")" || return 1
    if ! printf '%s\n' "$1" > "$temporary" || ! chgrp -- 0 "$temporary" ||
       ! chmod 0600 -- "$temporary" || ! mv -fT -- "$temporary" "$path"; then
        rm -f -- "$temporary"
        return 1
    fi
}

rollback_activation() {
    local unit="$1" active="$2" enabled="$3" activation_started="$4" inbox_was_open="$5"
    local path_unit="rish-joomla-backup@$unit.path" previous_cloud="$6"

    if [[ "$7" == 1 ]]; then
        publish_backup_list "$8" || return 1
    fi
    if [[ -n "$previous_cloud" ]]; then
        publish_cloud_access "$previous_cloud" || return 1
        publish_schedule || printf '%s\n' "${MSG[joomla_backup.schedule_failed]}" >&2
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
    local unit template access_lock worker_lock active=0 enabled=0
    local activation_started=0 inbox_was_open=0 previous_cloud=""
    local action="$1" previous_list selected="${4:-}" remote="${5:-}" choices list_changed=0
    shift
    site_paths "$1" "$2"
    check_user_directory
    backup_joomla_check_site "$SITE_USER" "$SITE_NAME" || fail "${MSG[joomla_backup.site_invalid]}"
    (open_site_source) || exit 1
    unit="$(systemd-escape --path -- "$JOB_DIR")" || fail "${MSG[joomla_backup.unit_name]}"

    exec {access_lock}>>"/run/lock/rish-backup-access-$SITE_UID.lock" || fail "${MSG[joomla_backup.lock_open]}"
    flock -x "$access_lock" || fail "${MSG[joomla_backup.lock_failed]}"
    prepare_user_backups
    prepare_directory "$JOB_DIR" "$SITE_GID" 750
    prepare_directory "$STATUS_DIR" "$SITE_GID" 750
    prepare_directory "$DOWNLOADS" "$SITE_GID" 750
    prepare_directory "$WORK_DIR" 0 700
    previous_list="$(backup_joomla_saved_list "$SITE_USER" "$SITE_NAME")" || fail "${MSG[joomla_backup.list_invalid]}"
    if (($# == 4)); then
        # Под блокировкой повторно сверяем путь, подключение и запись именно этого сайта.
        [[ -n "$selected" && -n "$remote" && "$selected$remote" != *[[:cntrl:]]* ]] &&
            choices="$(backup_joomla_cloud_sites "$RISH_DIR" --choices "$SITE_USER" "$SITE_NAME")" &&
            grep -Fxq -- "$remote"$'\t'"$selected" <<< "$choices" || fail "${MSG[joomla_backup.list_invalid]}"
    elif [[ -n "$previous_list" ]]; then
        selected="$previous_list"
    else
        choices="$(backup_joomla_cloud_sites "$RISH_DIR" --choices "$SITE_USER" "$SITE_NAME")" || choices=""
        [[ "$choices" != *$'\n'* ]] || fail "${MSG[joomla_backup.choose_list]}" "$SITE_NAME"
        selected="${choices#*$'\t'}"
    fi
    systemctl is-active --quiet "rish-joomla-backup@$unit.path" && active=1
    if [[ "$action" == set-list ]] && { ((!active)) || ! trusted_directory "$INBOX" "$SITE_GID" 730; }; then
        fail "${MSG[joomla_backup.job_unavailable]}"
    fi
    # Обработчик уже может ждать access_lock, поэтому здесь не ждём его завершения.
    exec {worker_lock}>>"$WORK_DIR/worker.lock" || fail "${MSG[joomla_backup.lock_open]}"
    flock -n -E 75 "$worker_lock" || fail "${MSG[joomla_backup.list_busy]}"
    trap 'rollback_activation "$unit" "$active" "$enabled" "$activation_started" "$inbox_was_open" "$previous_cloud" "$list_changed" "$previous_list"' EXIT
    trap 'exit 1' HUP INT TERM
    if trusted_directory "$INBOX" "$SITE_GID" 730; then
        inbox_was_open=1
        chmod 0710 -- "$INBOX" || fail "${MSG[joomla_backup.inbox_pause]}"
    fi
    prepare_directory "$INBOX" "$SITE_GID" 710
    if [[ "$selected" != "$previous_list" && -e "$INBOX/backup.request" ]]; then
        fail "${MSG[joomla_backup.list_busy]}"
    fi
    prepare_cloud_fetch_lock || fail "${MSG[joomla_backup.download_lock]}"
    if [[ "$action" == enable ]]; then
        for template in path service; do
            install -o root -g root -m 0644 -- \
                "$RISH_DIR/templates/systemd/rish-joomla-backup@.$template" \
                "$SYSTEMD_DIR/rish-joomla-backup@.$template" || fail "${MSG[joomla_backup.install_units]}"
        done
        if ! stop_legacy_timer "$unit" || ! systemctl daemon-reload; then
            fail "${MSG[joomla_backup.load_units]}"
        fi
        systemctl is-enabled --quiet "rish-joomla-backup@$unit.path" && enabled=1
        activation_started=1
        if ! systemctl enable "rish-joomla-backup@$unit.path" ||
           ! systemctl restart "rish-joomla-backup@$unit.path" ||
           ! systemctl is-active --quiet "rish-joomla-backup@$unit.path"; then
            fail "${MSG[joomla_backup.enable_failed]}"
        fi
    fi

    if cloud_access_enabled; then previous_cloud=1; else previous_cloud=0; fi
    if [[ "$selected" != "$previous_list" ]]; then
        list_changed=1
        publish_backup_list "$selected" || fail "${MSG[joomla_backup.cloud_save]}"
        rm -f -- "$STATUS_DIR/cloud-catalog.json" || fail "${MSG[joomla_backup.cloud_save]}"
    fi
    refresh_cloud_access "$remote" || fail "${MSG[joomla_backup.cloud_prepare]}"
    if [[ -n "$remote" ]] && ! cloud_access_enabled; then
        fail "${MSG[joomla_backup.list_invalid]}"
    fi
    publish_schedule || fail "${MSG[joomla_backup.schedule_failed]}"
    chmod 0730 -- "$INBOX" || fail "${MSG[joomla_backup.enable_failed]}"
    trap - EXIT HUP INT TERM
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
        for claim in "$directory"/{backup.request,export.request,cloud-check.request,cloud-list.request,cloud-fetch.*.request,delete.*.request,backup.request.duplicate,export.request.duplicate}; do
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
    backup_joomla_check_site "$SITE_USER" "$SITE_NAME" &&
        DATABASE="$(current_backup_site_database "$SITE_USER" "$SITE_NAME")" &&
        valid_backup_database_name "$DATABASE"
}

valid_archive_id() {
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{9})?$ ]]
}

report_joomla_backup_progress() {
    write_status backup running "$1"
}

# В журнал передаём весь stderr. В статус Joomla могут попасть только
# заранее заданные сообщения, даже если хранилище вернуло HTML или URL с ключом.
joomla_job_diagnostics() {
    local line reason="" reserve part_space="${MSG[common.parts.no_space]%%\%s*}"
    # shellcheck disable=SC2059
    printf -v reserve -- "${MSG[joomla_backup.reserve]}" "$((BACKUP_EXPORT_RESERVE_BYTES / 1048576))"
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$line" >&2
        # После повторных попыток rclone учитываем последнюю известную причину.
        case "$line" in
            "$reserve"|"${MSG[common.part_space]}"|"${MSG[common.archive_db_space]}"|*"$part_space"*|*'No space left on device'*)
                reason=26 ;;
            *'401 Unauthorized'*) reason=27 ;;
            *'403 Forbidden'*) reason=28 ;;
            *'i/o timeout'*|*'context deadline exceeded'*|*'TLS handshake timeout'*|*'connection timed out'*)
                reason=124 ;;
            *'connection refused'*|*'no such host'*|*'network is unreachable'*|*'no route to host'*|*'503 Service Unavailable'*)
                reason=29 ;;
        esac
    done
    printf '%s' "$reason"
}

run_joomla_job() (
    local output reason result=0
    # В stdout при скачивании и экспорте должно остаться только имя архива.
    exec {output}>&1
    set -o pipefail
    reason="$("$@" 2>&1 >&"$output" {output}>&- | joomla_job_diagnostics)" || result=$?
    # Не подменяем успех, предупреждение и коды локальных операций ошибками сети.
    case "$result" in
        23)
            # При выгрузке «No space left on device» может вернуть само хранилище.
            [[ "$reason" != 26 ]] || return 23
            return "${reason:-23}" ;;
        31)
            # Отказ в выдаче списка не означает запрет на чтение файлов.
            [[ "$reason" != 28 ]] || return 31
            return "${reason:-1}" ;;
        1|20|21)
            if [[ "$reason" == 26 || "$1" == cloud_refresh || "$1" == cloud_import ]]; then
                return "${reason:-$result}"
            fi ;;
    esac
    return "$result"
)

joomla_failure_message() {
    local action="$1" result="$2" fallback="$3" message
    case "$result" in
        20) message='Не удалось подготовить дамп базы данных. Обратитесь к администратору сервера.' ;;
        21) message='Не удалось создать архив файлов сайта. Обратитесь к администратору сервера.' ;;
        22) message='Файлы сайта изменились во время архивации. Повторите бэкап.' ;;
        23) message='Не удалось выгрузить или подтвердить копию в хранилище. Обратитесь к администратору сервера.' ;;
        24) message='База данных сайта недоступна. Проверьте её настройки в RISH.' ;;
        26) message='Недостаточно свободного места на сервере.' ;;
        27) message='Ошибка авторизации в хранилище (401 Unauthorized).' ;;
        28)
            if [[ "$action" == backup ]]; then
                message='Хранилище отказало в доступе (403 Forbidden).'
            else
                message='Хранилище запрещает чтение файлов (403 Forbidden).'
            fi ;;
        29) message='Хранилище недоступно.' ;;
        30) message='Копия изменилась или больше недоступна. Обновите список бэкапов.' ;;
        31) message='Хранилище запрещает получение списка файлов (403 Forbidden).' ;;
        75) message='Система занята другим бэкапом. Повторите позже.' ;;
        124) message='Превышено время ожидания ответа хранилища.' ;;
        130|143) message='Задание прервано. Запустите его заново.' ;;
        *) message="$fallback Обратитесь к администратору сервера." ;;
    esac
    printf '%s' "$message"
}

run_site_backup() (
    local destination="$1" attempt result
    export RISH_LANG
    if [[ "$destination" == storage ]]; then
        export STATUS_DIR SITE_GID
        export -f write_status report_joomla_backup_progress
    fi
    for ((attempt = 0; attempt < 20; attempt++)); do
        result=0
        /bin/bash "$RISH_DIR/backup2.sh" --site-backup "$SITE_USER" "$SITE_NAME" "$destination" \
            {worker_lock}>&- || result=$?
        # Локальный экспорт сам ожидает освобождения общей блокировки.
        [[ "$result" == 75 && "$destination" == storage ]] || return "$result"
        sleep 15
    done
    return 75
)

process_request() {
    local action="$1" archive="" archive_id result=0 now last=0 next_at="" message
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
        run_joomla_job run_site_backup storage || result=$?
    else
        archive="$(run_joomla_job run_site_backup local)" || result=$?
        # Код 25 выдаётся после сохранения копии, старый код 22 — до него.
        if ((result == 0 || result == 25)); then
            archive_id="${archive#"$SITE_NAME"_}"
            archive_id="${archive_id%.tar.gz}"
            if ! valid_archive_id "$archive_id" ||
               [[ "$archive" != "${SITE_NAME}_$archive_id.tar.gz" || -L "$DOWNLOADS/$archive" ||
                  ! -f "$DOWNLOADS/$archive" || ! -s "$DOWNLOADS/$archive" ]]; then
                result=21
            fi
        fi
    fi
    if [[ -e "$marker" || -L "$marker" ]]; then
        mv -T -- "$marker" "$claim.duplicate" && discard_claim "$claim.duplicate"
    fi
    # При недоступной БД копирование не начиналось, допускаем повтор сразу.
    if ((result != 24)); then
        now="$(date +%s)" || return 1
        next_at=$((now + REQUEST_COOLDOWN))
        touch -d "@$now" -- "$stamp" || return 1
    fi
    if ((result == 25)); then
        message='Резервная копия создана. Некоторые файлы изменились во время архивации. Их содержимое в копии может быть неточным.'
        write_status "$action" ready "$message" "$archive" "" "$next_at" || return 1
    elif ((result != 0)); then
        message="$(joomla_failure_message "$action" "$result" 'Не удалось завершить копирование.')"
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
            write_status delete failed 'Не удалось удалить архив. Обратитесь к администратору сервера.' || return 1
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
        if run_joomla_job cloud_refresh; then
            write_status "$action" ready 'Список бэкапов обновлён.' "" "" "$next_at" || return 1
        else
            message="$(joomla_failure_message "$action" "$?" 'Не удалось обновить список бэкапов.')"
            write_status "$action" failed "$message" "" "" "$next_at" || return 1
        fi
    else
        archive="$(run_joomla_job cloud_import "$snapshot_id")" || result=$?
        if ((result == 0)) && [[ "$archive" == "$SITE_NAME"_*.tar.gz ]]; then
            archive_id="${archive#"$SITE_NAME"_}"
            if valid_archive_id "${archive_id%.tar.gz}"; then
                write_status "$action" ready 'Копия сохранена в локальных бэкапах.' "$archive" "$snapshot_id" "$next_at" || return 1
                discard_claim "$claim"
                return "$?"
            fi
        fi
        message="$(joomla_failure_message "$action" "$result" 'Не удалось скачать бэкап на сервер.')"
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
    process_delete_requests || status=1
    process_cloud_check || status=1
    process_request backup || status=1
    process_request export || status=1
    process_cloud_requests || status=1
    return "$status"
}

((EUID == 0)) || fail "${MSG[common.root_required]}"
case "${1:-}:$#" in
    enable:3|enable:5|set-list:5) enable_site "$@" ;;
    disable:3) disable_site "$2" "$3" ;;
    run:2) run_site "$2" ;;
    *)
        printf -- "${MSG[joomla_backup.usage_enable]}\n" "${0##*/}" >&2
        printf -- "${MSG[joomla_backup.usage_disable]}\n" "${0##*/}" >&2
        exit 2
        ;;
esac
