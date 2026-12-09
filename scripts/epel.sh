#!/usr/bin/env bash
# shellcheck disable=SC2016

_rish_epel_prepare_openh264_mirror() {
    local source_file="$1"
    local prepared_file="$2"
    local os_major="$3"
    local mirror_url='https://mirror.yandex.ru/mirrors/codecs.fedoraproject.org/openh264/epel/$releasever_major/$basearch/'

    case "$os_major" in
        9) mirror_url+='os/' ;;
        10) ;;
        *) return 1 ;;
    esac

    # Сохраняем metalink: DNF добавляет baseurl к полученным из него зеркалам.
    # Пользовательские источники и остальные секции репозиториев не меняем.
    awk -v mirror_url="$mirror_url" '
        function flush_section(    i, key, value, official_metalink, other_source) {
            official_metalink = 0
            other_source = 0
            if (repository_id == "epel-cisco-openh264") {
                for (i = 1; i <= line_count; i++) {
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
                        official_metalink = 1
                    } else {
                        other_source = 1
                    }
                }
            }

            for (i = 1; i <= line_count; i++) print lines[i]
            if (official_metalink && !other_source) {
                print "# RISH: резервное зеркало для недоступных пакетов Cisco OpenH264."
                print "baseurl=" mirror_url
                changed = 1
            }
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
            if (!changed) exit 2
        }
    ' "$source_file" >"$prepared_file"
}

rish_configure_openh264_mirror() {
    local os_major
    local repository_file
    local prepared_file
    local prepare_status
    local backup_dir=""

    if ! os_major="$(awk -F= '$1 == "VERSION_ID" { gsub(/["\047]/, "", $2); split($2, version, "."); print version[1]; exit }' /etc/os-release)"; then
        echo "Не удалось определить версию ОС для настройки зеркала OpenH264." >&2
        return 1
    fi
    # На AlmaLinux 8 репозитория Cisco в EPEL нет, отдельное зеркало не требуется.
    # Для AlmaLinux 9 и 10 добавляем резерв только к существующему репозиторию.
    [[ "$os_major" == "9" || "$os_major" == "10" ]] || return 0

    for repository_file in /etc/yum.repos.d/*.repo; do
        [[ -f "$repository_file" ]] || continue
        grep -qE '^[[:space:]]*\[epel-cisco-openh264\][[:space:]]*$' "$repository_file" || continue
        if [[ -L "$repository_file" ]]; then
            echo "Не удалось настроить зеркало OpenH264: файл является ссылкой: $repository_file" >&2
            return 1
        fi
        if ! prepared_file="$(mktemp "${repository_file}.rish-openh264.XXXXXX")"; then
            echo "Не удалось создать временный файл репозитория OpenH264." >&2
            return 1
        fi
        _rish_epel_prepare_openh264_mirror "$repository_file" "$prepared_file" "$os_major"
        prepare_status=$?
        case "$prepare_status" in
            0) ;;
            2)
                rm -f -- "$prepared_file"
                continue
                ;;
            *)
                rm -f -- "$prepared_file"
                echo "Не удалось подготовить настройки зеркала OpenH264: $repository_file" >&2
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
            echo "Не удалось сохранить настройки зеркала OpenH264: $repository_file" >&2
            return 1
        fi
        echo "Для OpenH264 добавлено резервное зеркало Яндекса."
        echo "Резервная копия конфигурации: $backup_dir"
    done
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
    local mirror_url="${mirror_root}10z${mirror_suffix}"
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
        echo "Не удалось подготовить проверку зеркала EPEL Hoztnode." >&2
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
        echo "Не удалось подготовить новый адрес EPEL в $repository_file." >&2
        return 1
    fi

    # DNF читает определения репозиториев и из основного dnf.conf.
    if ! sed -E -- 's@^[[:space:]]*\[epel\][[:space:]]*$@['"$probe_repo_id"']@' \
        "$candidate" >"$temporary_dir/probe.repo"; then
        echo "Не удалось подготовить временный репозиторий EPEL Hoztnode." >&2
        return 1
    fi

    echo "Ранее RISH привязал EPEL Hoztnode к минорной версии AlmaLinux."
    echo "После переноса старой ветки в архив прежний адрес может возвращать ошибку 404."
    echo "Проверяем зеркало EPEL Hoztnode 10z..."
    if ! dnf --noplugins --assumeno --refresh \
        --setopt=assumeyes=False \
        --setopt="reposdir=$temporary_dir" \
        --setopt="cachedir=$temporary_dir/cache" \
        --setopt="$probe_repo_id.skip_if_unavailable=False" \
        --repo="$probe_repo_id" makecache; then
        echo "Не удалось загрузить метаданные EPEL Hoztnode 10z." >&2
        return 1
    fi

    if ! backup_dir="$(mktemp -d -- "$backup_root/hoztnode-epel-10z.XXXXXX")" ||
        ! cp -a -- "$snapshot" "$backup_dir/${repository_file##*/}"; then
        echo "Не удалось сохранить резервную копию $repository_file." >&2
        return 1
    fi
    if ! prepared_file="$(mktemp -- "${repository_file}.rish-10z.XXXXXX")" ||
        ! cat -- "$candidate" >"$prepared_file" ||
        ! cp --attributes-only --preserve=all -- "$snapshot" "$prepared_file" ||
        ! touch -- "$prepared_file" ||
        [[ -L "$repository_file" ]] ||
        ! cmp -s -- "$snapshot" "$repository_file" ||
        ! mv -fT -- "$prepared_file" "$repository_file"; then
        echo "Не удалось применить адрес EPEL Hoztnode 10z в $repository_file." >&2
        return 1
    fi

    echo "Репозиторий EPEL Hoztnode переключён на 10z."
    echo "Резервная копия конфигурации сохранена в $backup_dir."
)
