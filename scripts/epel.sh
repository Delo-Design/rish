#!/usr/bin/env bash
# shellcheck disable=SC2016

_rish_epel_prepare_openh264_mirror() {
    local source_file="$1"
    local prepared_file="$2"
    local os_major="$3"
    local mode="${4:-configure}"
    local mirror_root='https://mirror.yandex.ru/mirrors/codecs.fedoraproject.org/openh264/epel/'
    local mirror_path='$basearch/'

    case "$os_major" in
        9) mirror_path+='os/' ;;
        10) ;;
        *) return 1 ;;
    esac

    # Старые версии DNF на EL9 не подставляют $releasever_major.
    # При обновлении заменяем только прежний адрес с комментарием RISH.
    awk -v mode="$mode" -v mirror_url="${mirror_root}${os_major}/${mirror_path}" \
        -v legacy_url="${mirror_root}\$releasever_major/${mirror_path}" '
        BEGIN { marker = "# RISH: резервное зеркало для недоступных пакетов Cisco OpenH264." }

        function flush_section(    i, key, value, official_metalink, other_source, legacy_line) {
            official_metalink = 0
            other_source = 0
            if (repository_id == "epel-cisco-openh264") {
                for (i = 2; i <= line_count; i++) {
                    if (lines[i] == marker) {
                        if (legacy_line || lines[i + 1] != ("baseurl=" legacy_url)) {
                            other_source = 1
                            break
                        }
                        legacy_line = ++i
                        continue
                    }
                    if (lines[i] ~ /^[[:space:]]*([#;]|$)/) continue
                    # Не меняем секции с многострочными списками адресов.
                    if (lines[i] !~ /^[[:space:]]*[[:alnum:]_-]+[[:space:]]*=/) {
                        other_source = 1
                        break
                    }
                    if (lines[i] !~ /^[[:space:]]*(baseurl|metalink|mirrorlist)[[:space:]]*=/) continue
                    key = lines[i]
                    sub(/=.*/, "", key)
                    gsub(/[[:space:]]/, "", key)
                    value = lines[i]
                    sub(/^[^=]*=[[:space:]]*/, "", value)
                    sub(/[[:space:]]*$/, "", value)
                    if (key == "metalink" &&
                        value ~ /^https?:\/\/mirrors\.fedoraproject\.org\/metalink\?/ &&
                        value ~ /[?&]repo=epel-cisco-openh264-/) {
                        official_metalink++
                    } else {
                        other_source = 1
                        break
                    }
                }
            }

            if (official_metalink == 1 && !other_source) {
                if (legacy_line) {
                    lines[legacy_line] = "baseurl=" mirror_url
                    changed = 1
                } else if (mode == "configure") {
                    lines[++line_count] = marker
                    lines[++line_count] = "baseurl=" mirror_url
                    changed = 1
                }
            }
            for (i = 1; i <= line_count; i++) print lines[i]
        }

        /^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
            flush_section()
            delete lines
            line_count = 0
            repository_id = $0
            sub(/^[[:space:]]*\[/, "", repository_id)
            sub(/\][[:space:]]*$/, "", repository_id)
        }
        { lines[++line_count] = $0 }
        END {
            flush_section()
            # Код 2 у gawk означает фатальную ошибку.
            if (!changed) exit 10
        }
    ' "$source_file" >"$prepared_file"
}

rish_configure_openh264_mirror() {
    local mode="${1:-configure}"
    local os_major
    local repository_file
    local prepared_file
    local prepare_status
    local backup_dir=""

    if ! os_major="$(awk -F= '$1 == "VERSION_ID" { gsub(/["\047]/, "", $2); split($2, version, "."); print version[1]; exit }' /etc/os-release)" ||
        [[ ! "$os_major" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "${MSG[epel.openh264.os_failed]}" >&2
        return 1
    fi
    # На AlmaLinux 8 репозитория Cisco в EPEL нет, отдельное зеркало не требуется.
    # Для AlmaLinux 9 и 10 добавляем резерв только к существующему репозиторию.
    [[ "$os_major" == "9" || "$os_major" == "10" ]] || return 0

    for repository_file in /etc/yum.repos.d/*.repo; do
        [[ -f "$repository_file" ]] || continue
        grep -E '^[[:space:]]*\[epel-cisco-openh264\][[:space:]]*$' "$repository_file" >/dev/null || {
            [[ $? -eq 1 ]] && continue
            printf -- "${MSG[common.file_read_failed]}\n" "$repository_file" >&2
            return 1
        }
        if [[ -L "$repository_file" ]]; then
            printf -- "${MSG[common.symlink_forbidden]}\n" "$repository_file" >&2
            return 1
        fi
        if ! prepared_file="$(mktemp "${repository_file}.rish-openh264.XXXXXX")"; then
            printf '%s\n' "${MSG[common.temp_file_failed]}" >&2
            return 1
        fi
        prepare_status=0
        _rish_epel_prepare_openh264_mirror "$repository_file" "$prepared_file" "$os_major" "$mode" || prepare_status=$?
        case "$prepare_status" in
            0) ;;
            10)
                rm -f -- "$prepared_file"
                continue
                ;;
            *)
                rm -f -- "$prepared_file"
                printf -- "${MSG[epel.openh264.prepare_failed]}\n" "$repository_file" >&2
                return 1
                ;;
        esac
        if cmp -s -- "$repository_file" "$prepared_file"; then
            rm -f -- "$prepared_file"
            continue
        fi

        if [[ -z "$backup_dir" ]]; then
            backup_dir="${RISH_HOME:-/root/rish}/backups/repositories/openh264-$(date +%Y%m%d-%H%M%S)-$$"
        fi
        if ! install -d -m 700 "$backup_dir" ||
            ! cp -a -- "$repository_file" "$backup_dir/" ||
            ! cp --attributes-only --preserve=all -- "$repository_file" "$prepared_file" ||
            ! touch -- "$prepared_file" ||
            ! mv -f -- "$prepared_file" "$repository_file"; then
            rm -f -- "$prepared_file"
            printf -- "${MSG[epel.openh264.save_failed]}\n" "$repository_file" >&2
            return 1
        fi
        printf '%s\n' "${MSG[epel.openh264.configured]}"
        printf -- "${MSG[common.backup_file]}\n" "$backup_dir/${repository_file##*/}"
    done
}

rish_run_openh264_steps() {
    local mode=configure

    if check_step 975; then
        if check_step 980; then
            return 0
        fi
        # Не восстанавливаем зеркало, если администратор его удалил.
        mode=repair
    fi

    rish_configure_openh264_mirror "$mode" || return 1
    mark_step_completed 975
    mark_step_completed 980
}

_rish_epel_read_single_baseurl() {
    awk '
        FNR == 1 { in_epel = 0; after_baseurl = 0 }

        /^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
            in_epel = $0 ~ /^[[:space:]]*\[epel\][[:space:]]*$/
            if (in_epel) sections++
            after_baseurl = 0
            next
        }

        !in_epel || /^[[:space:]]*([#;]|$)/ { next }

        {
            if (after_baseurl && $0 !~ /^[[:space:]]*[[:alnum:]_-]+[[:space:]]*=/) ambiguous = 1
            after_baseurl = 0
        }

        /^[[:space:]]*(metalink|mirrorlist)[[:space:]]*=/ { ambiguous = 1 }
        /^[[:space:]]*enabled[[:space:]]*=/ {
            if (tolower($0) !~ /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*(1|yes|true|on)[[:space:]]*$/) ambiguous = 1
        }
        /^[[:space:]]*baseurl[[:space:]]*=/ {
            urls++
            repo_file = FILENAME
            line_number = FNR
            url = $0
            sub(/^[^=]*=[[:space:]]*/, "", url)
            sub(/[[:space:]]*$/, "", url)
            after_baseurl = 1
        }

        END {
            if (sections != 1 || urls != 1 || ambiguous) exit 2
            printf "%s\t%d\t%s\n", repo_file, line_number, url
        }
    ' "$@"
}

rish_recover_hoztnode_epel() (
    local repository_dir="$1"
    local backup_root="$2"
    local mirror_root='https://mirror.hoztnode.net/epel/'
    local mirror_suffix='/Everything/$basearch/'
    local pinned_branch='${releasever_major}.${releasever_minor}'
    local mirror_branch="10z"
    local mirror_url="${mirror_root}${mirror_branch}${mirror_suffix}"
    local -a repository_files=()
    local repository_file current_entry line_number current_url
    local legacy_backup_dir backup_file backup_entry backup_url backup_branch matched_backup=""
    local temporary_dir snapshot snapshot_entry candidate candidate_entry replacement probe_repo_id
    local backup_dir prepared_file=""

    [[ -d "$backup_root" ]] || return 0
    [[ "$(rpm -E '%{?rhel}')" == 10 ]] || return 0
    for repository_file in "$repository_dir"/*.repo; do
        [[ -f "$repository_file" ]] && repository_files+=("$repository_file")
    done
    ((${#repository_files[@]})) || return 0
    current_entry="$(_rish_epel_read_single_baseurl "${repository_files[@]}")" || return 0
    IFS=$'\t' read -r repository_file line_number current_url <<< "$current_entry"
    [[ "$current_url" == "$mirror_root$pinned_branch$mirror_suffix" && ! -L "$repository_file" ]] || return 0

    # Шаг 950 сохранял исходный файл под тем же именем в каталоге epel-ДАТА-ВРЕМЯ-PID.
    # Сопоставляем старый адрес Hoztnode с точным результатом перезаписи RISH.
    for legacy_backup_dir in "$backup_root"/epel-*-*-*; do
        [[ ! -L "$legacy_backup_dir" && "${legacy_backup_dir##*/}" =~ ^epel-[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || continue
        backup_file="$legacy_backup_dir/${repository_file##*/}"
        [[ -f "$backup_file" && ! -L "$backup_file" ]] || continue
        backup_entry="$(_rish_epel_read_single_baseurl "$backup_file")" || continue
        backup_url="${backup_entry##*$'\t'}"
        [[ "$backup_url" == "$mirror_root"*"$mirror_suffix" ]] || continue
        backup_branch="${backup_url#"$mirror_root"}"
        backup_branch="${backup_branch%"$mirror_suffix"}"
        case "$backup_branch" in
            '$releasever${stream:+s}'|'$releasever${releasever_minor:+z}'|10|10s) ;;
            *) [[ "$backup_branch" =~ ^10\.[0-9]+$ ]] || continue ;;
        esac
        matched_backup="$backup_file"
        break
    done
    [[ -n "$matched_backup" ]] || return 0

    if ! temporary_dir="$(mktemp -d -- "${TMPDIR:-/tmp}/rish-epel-10z-XXXXXXXXXX")"; then
        printf '%s\n' "${MSG[epel.hoztnode.probe_failed]}" >&2
        return 1
    fi
    trap '[[ -z "$prepared_file" ]] || rm -f -- "$prepared_file"; rm -rf -- "$temporary_dir"' EXIT
    snapshot="$temporary_dir/original"
    candidate="$temporary_dir/candidate"
    probe_repo_id="${temporary_dir##*/}"
    replacement="${line_number}s@^([[:space:]]*baseurl[[:space:]]*=[[:space:]]*)[^[:space:]]+([[:space:]]*)\$@\1${mirror_url}\2@"

    if ! cp -a -- "$repository_file" "$snapshot" ||
        [[ ! -f "$snapshot" || -L "$snapshot" ]] ||
        ! snapshot_entry="$(_rish_epel_read_single_baseurl "$snapshot")" ||
        [[ "${snapshot_entry#*$'\t'}" != "$line_number"$'\t'"$current_url" ]] ||
        ! sed -E -- "$replacement" "$snapshot" >"$candidate" ||
        ! candidate_entry="$(_rish_epel_read_single_baseurl "$candidate")" ||
        [[ "${candidate_entry#*$'\t'}" != "$line_number"$'\t'"$mirror_url" ]]; then
        printf -- "${MSG[epel.hoztnode.url_failed]}\n" "$repository_file" >&2
        return 1
    fi

    # DNF читает определения репозиториев и из основного dnf.conf.
    if ! sed -E -- 's@^[[:space:]]*\[epel\][[:space:]]*$@['"$probe_repo_id"']@' \
        "$candidate" >"$temporary_dir/probe.repo"; then
        printf '%s\n' "${MSG[epel.hoztnode.repo_failed]}" >&2
        return 1
    fi

    printf '%s\n' "${MSG[epel.hoztnode.pinned]}" "${MSG[epel.hoztnode.archived]}"
    printf -- "${MSG[epel.hoztnode.checking]}\n" "$mirror_branch"
    if ! dnf --noplugins --assumeno --refresh \
        --setopt=assumeyes=False \
        --setopt="reposdir=$temporary_dir" \
        --setopt="cachedir=$temporary_dir/cache" \
        --setopt="$probe_repo_id.skip_if_unavailable=False" \
        --repo="$probe_repo_id" makecache; then
        printf -- "${MSG[epel.hoztnode.metadata_failed]}\n" "$mirror_branch" >&2
        return 1
    fi

    if ! backup_dir="$(mktemp -d -- "$backup_root/hoztnode-epel-10z.XXXXXX")" ||
        ! cp -a -- "$snapshot" "$backup_dir/${repository_file##*/}"; then
        printf -- "${MSG[common.backup_failed]}\n" "$repository_file" >&2
        return 1
    fi
    if ! prepared_file="$(mktemp -- "${repository_file}.rish-10z.XXXXXX")" ||
        ! cat -- "$candidate" >"$prepared_file" ||
        ! cp --attributes-only --preserve=all -- "$snapshot" "$prepared_file" ||
        ! touch -- "$prepared_file" ||
        [[ -L "$repository_file" ]] ||
        ! cmp -s -- "$snapshot" "$repository_file" ||
        ! mv -fT -- "$prepared_file" "$repository_file"; then
        printf -- "${MSG[epel.hoztnode.save_failed]}\n" "$mirror_branch" "$repository_file" >&2
        return 1
    fi

    printf -- "${MSG[epel.hoztnode.switched]}\n" "$mirror_branch"
    printf -- "${MSG[common.backup_file]}\n" "$backup_dir/${repository_file##*/}"
)
