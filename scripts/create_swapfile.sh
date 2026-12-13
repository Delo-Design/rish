#!/usr/bin/env bash

function ensure_swapfile_configuration() {
    local SWAP_FILE="$1"
    local SWAPPINESS_VALUE="${2:-10}"

    # Добавляем swap в /etc/fstab для автоматической активации при загрузке.
    if ! awk -v swap_file="$SWAP_FILE" \
        '$1 == swap_file && $3 == "swap" { found=1 } END { exit !found }' /etc/fstab; then
        if ! printf '%s\n' "$SWAP_FILE none swap sw 0 0" | tee -a /etc/fstab > /dev/null; then
            printf -- "${MSG[swap.fstab.add_failed]}\n" "${RED}/etc/fstab${WHITE}"
            return 1
        fi
        printf -- "${MSG[swap.fstab.added]}\n" "${GREEN}/etc/fstab${WHITE}"
    else
        printf -- "${MSG[swap.fstab.present]}\n" "${GREEN}/etc/fstab${WHITE}"
    fi
    if ! awk -v swap_file="$SWAP_FILE" \
        '$1 == swap_file && $3 == "swap" { found=1 } END { exit !found }' /etc/fstab; then
        printf -- "${MSG[swap.fstab.verify_failed]}\n" "${RED}/etc/fstab${WHITE}"
        return 1
    fi

    printf -- "${MSG[swap.sysctl.setting]}\n" "${GREEN}vm.swappiness${WHITE}" "$GREEN$SWAPPINESS_VALUE$WHITE"
    if ! sysctl "vm.swappiness=$SWAPPINESS_VALUE"; then
        printf -- "${MSG[swap.sysctl.apply_failed]}\n" "${RED}vm.swappiness${WHITE}"
        return 1
    fi

    if ! grep -Eq '^[[:space:]]*vm\.swappiness[[:space:]]*=' /etc/sysctl.conf; then
        if ! printf '%s\n' "vm.swappiness=$SWAPPINESS_VALUE" | tee -a /etc/sysctl.conf > /dev/null; then
            printf -- "${MSG[common.config_add_failed]}\n" vm.swappiness "${RED}/etc/sysctl.conf${WHITE}"
            return 1
        fi
        printf -- "${MSG[swap.sysctl.added]}\n" vm.swappiness "${GREEN}/etc/sysctl.conf${WHITE}"
    else
        if ! sed -i -E \
            "s/^[[:space:]]*vm\.swappiness[[:space:]]*=.*/vm.swappiness=$SWAPPINESS_VALUE/" \
            /etc/sysctl.conf; then
            printf -- "${MSG[swap.sysctl.save_failed]}\n" vm.swappiness "${RED}/etc/sysctl.conf${WHITE}"
            return 1
        fi
        printf -- "${MSG[swap.sysctl.updated]}\n" vm.swappiness "${GREEN}/etc/sysctl.conf${WHITE}"
    fi
    if ! grep -Fxq "vm.swappiness=$SWAPPINESS_VALUE" /etc/sysctl.conf; then
        printf -- "${MSG[swap.sysctl.save_failed]}\n" vm.swappiness "${RED}/etc/sysctl.conf${WHITE}"
        return 1
    fi
}

function create_swapfile() {
    echo
    local ACTIVE_SWAP
    if ! ACTIVE_SWAP=$(swapon --show=NAME --noheadings --raw); then
        printf '%s\n' "${MSG[swap.list_failed]}"
        return 1
    fi

    if [ -n "$ACTIVE_SWAP" ]; then
        printf '%s\n' "${MSG[swap.active]}"
        swapon --show
        echo
    fi

    # Zram хранит данные в оперативной памяти и не заменяет резервный swap на диске.
    if echo "$ACTIVE_SWAP" | awk 'NF && $1 !~ "^/dev/zram[0-9]+$" { found=1 } END { exit !found }'; then
        local DISK_SWAP_SIZE
        DISK_SWAP_SIZE=$(swapon --show=NAME,SIZE --noheadings --raw --bytes | awk '$1 !~ "^/dev/zram[0-9]+$" { total += $2 } END { print total + 0 }')
        DISK_SWAP_SIZE=$(awk -v bytes="$DISK_SWAP_SIZE" 'BEGIN { printf "%.1f", bytes / 1024 / 1024 / 1024 }')
        printf -- "${MSG[swap.disk_active]}\n" "$GREEN$DISK_SWAP_SIZE ${MSG[swap.gib]}$WHITE"
        if printf '%s\n' "$ACTIVE_SWAP" | awk '$1 == "/swapfile" { found=1 } END { exit !found }'; then
            ensure_swapfile_configuration "/swapfile" 10 || return 1
        fi
    else
        if [ -n "$ACTIVE_SWAP" ]; then
            printf -- "${MSG[swap.zram]}\n" "${YELLOW}zram${WHITE}"
        else
            printf '%s\n' "${MSG[swap.missing]}"
        fi

        local total_mem_kib TOTAL_MEM
        if ! total_mem_kib=$(awk '$1 == "MemTotal:" && $3 == "kB" { print $2; exit }' /proc/meminfo) ||
           [[ ! "$total_mem_kib" =~ ^[1-9][0-9]*$ ]]; then
            printf -- "${MSG[swap.memory_failed]}\n" MemTotal /proc/meminfo >&2
            return 1
        fi
        TOTAL_MEM=$((total_mem_kib / 1024))
        local SWAP_FILE="/swapfile"
        local SWAP_SIZE
        local RECOMMENDED_SWAP_GB

        if [ "$TOTAL_MEM" -lt 2048 ]; then
            RECOMMENDED_SWAP_GB=$(( (TOTAL_MEM * 2 + 1023) / 1024 ))
        elif [ "$TOTAL_MEM" -lt 4096 ]; then
            RECOMMENDED_SWAP_GB=$(( (TOTAL_MEM + 1023) / 1024 ))
        else
            RECOMMENDED_SWAP_GB=4
        fi

        local recommended_size="${RECOMMENDED_SWAP_GB} ${MSG[swap.gib]}"
        local label size choice
        printf -v label -- "${MSG[swap.menu.recommended]}" "$recommended_size"
        local menu_items=("${MSG[swap.menu.skip]}" "$label")
        local menu_sizes=("" "${RECOMMENDED_SWAP_GB}G")

        for size in 1 2 4; do
            if [ "$size" -ne "$RECOMMENDED_SWAP_GB" ]; then
                printf -v label -- "${MSG[swap.menu.size]}" "$size ${MSG[swap.gib]}"
                menu_items+=("$label")
                menu_sizes+=("${size}G")
            fi
        done

        printf -- "${MSG[swap.memory]}\n" "$GREEN$TOTAL_MEM ${MSG[common.mib]}$WHITE"
        if [ "$TOTAL_MEM" -lt 1024 ]; then
            printf -- "${MSG[swap.low_memory]}\n" "${YELLOW}swap${WHITE}"
        else
            printf '%s\n' "${MSG[swap.recommend]}"
        fi
        printf '%s\n' "${MSG[swap.resize]}"
        printf -- "${MSG[swap.recommended_size]}\n" "$GREEN$recommended_size$WHITE"
        vertical_menu current 2 0 5 default=1 "${menu_items[@]}"
        choice=$?

        if ((choice == 255)); then
            return 255
        elif ((choice == 0)); then
            printf '%s\n' "${MSG[swap.skipped]}"
            return 0
        fi

        SWAP_SIZE="${menu_sizes[$choice]}"

        printf -- "${MSG[swap.creating]}\n" "$GREEN${SWAP_SIZE%G} ${MSG[swap.gib]}$WHITE"

        if [ -e "$SWAP_FILE" ]; then
            printf -- "${MSG[common.file_exists]}\n" "$RED$SWAP_FILE$WHITE"
            printf '%s\n' "${MSG[swap.exists_hint]}"
            return 1
        fi

        # Создаем файл для swap
        if ! fallocate -l "$SWAP_SIZE" "$SWAP_FILE"; then
            printf -- "${MSG[common.file_create_failed]}\n" "$RED$SWAP_FILE$WHITE"
            return 1
        fi

        # Назначаем правильные права доступа
        chmod 600 "$SWAP_FILE"

        # Создаем swap пространство
        mkswap "$SWAP_FILE"

        # Активируем swap
        swapon "$SWAP_FILE"

        # Проверяем статус swap
        if sudo swapon --show | grep -q "$SWAP_FILE"; then
            printf -- "${MSG[swap.activated]}\n" "$GREEN$SWAP_FILE$WHITE"
        else
            printf -- "${MSG[swap.activate_failed]}\n" "$RED$SWAP_FILE$WHITE"
            return 1
        fi
        ensure_swapfile_configuration "$SWAP_FILE" 10 || return 1

    fi
    echo
}
