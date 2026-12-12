#!/usr/bin/env bash

php_check_cli() {
  local php_version="$1"
  local php_binary="/opt/remi/${php_version}/root/usr/bin/php"

  if ! "$php_binary" --version >/dev/null; then
    printf -- "${MSG[php.install.cli.failed]}\n" "${RED}${php_version}${WHITE}"
    printf -- "${MSG[php.install.cli.check]}\n" "${YELLOW}${php_binary} --version${WHITE}"
    return 1
  fi
}

php_check_fpm_configuration() {
  local php_version="$1"
  local fpm_binary="/opt/remi/${php_version}/root/usr/sbin/php-fpm"

  if ! "$fpm_binary" -t >/dev/null; then
    printf -- "${MSG[php.install.config.fpm_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    printf -- "${MSG[php.install.config.check]}\n" "${YELLOW}${fpm_binary} -t${WHITE}"
    return 1
  fi
}

# Проверяем значения RISH только сразу после установки и настройки новой версии.
php_check_new_install_configuration() {
  local php_version="$1"
  local php_ini="/etc/opt/remi/${php_version}/php.ini"
  local pool_dir="/etc/opt/remi/${php_version}/php-fpm.d"
  local www_template="${RISH_HOME}/templates/php-fpm-www.conf.template"
  local expected_pool ini_mismatch
  local failed=0

  if [[ ! -r "$php_ini" ]]; then
    printf -- "${MSG[php.install.config.read_failed]}\n" "${RED}${php_ini}${WHITE}"
    return 1
  fi

  if [[ ! -r "$www_template" ]]; then
    printf -- "${MSG[php.install.config.template_unavailable]}\n" "${RED}${www_template}${WHITE}"
    return 1
  fi
  expected_pool="$(sed "s/{{PHP_VERSION}}/${php_version}/g" "$www_template")" || return 1
  if ! printf '%s\n' "$expected_pool" | cmp -s - "$pool_dir/www.conf"; then
    printf -- "${MSG[php.install.config.pool_mismatch]}\n" "${YELLOW}${pool_dir}/www.conf${WHITE}"
    failed=1
  fi

  if ! ini_mismatch="$(awk -v mismatch="${MSG[php.install.config.expected]}" \
    -v unset_value="${MSG[php.install.config.unset]}" '
    BEGIN {
      count = split("memory_limit upload_max_filesize post_max_size max_execution_time max_input_vars output_buffering", keys, " ")
      expected["memory_limit"] = "256m"
      expected["upload_max_filesize"] = "32m"
      expected["post_max_size"] = "32m"
      expected["max_execution_time"] = "60"
      expected["max_input_vars"] = "20000"
      expected["output_buffering"] = "off"
    }
    /^[[:space:]]*[;#]/ { next }
    /^[[:space:]]*\[/ {
      scoped = $0 ~ /^[[:space:]]*\[(PATH|HOST)[[:space:]]*=/
      next
    }
    scoped { next }
    index($0, "=") {
      key = substr($0, 1, index($0, "=") - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      if (!(key in expected)) next
      value = substr($0, index($0, "=") + 1)
      sub(/;.*/, "", value)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      gsub(/^["\047]|["\047]$/, "", value)
      value = tolower(value)
      if (key == "output_buffering" && value == "0") value = "off"
      actual[key] = value
    }
    END {
      failed = 0
      for (i = 1; i <= count; i++) {
        key = keys[i]
        if (!(key in actual) || actual[key] != expected[key]) {
          printf "  " mismatch "\n", key, (key in actual ? actual[key] : unset_value), expected[key]
          failed = 1
        }
      }
      exit failed
    }
  ' "$php_ini")"; then
    printf -- "${MSG[php.install.config.mismatch]}\n" "${YELLOW}${php_ini}${WHITE}"
    [[ -z "$ini_mismatch" ]] || printf '%s\n' "$ini_mismatch"
    failed=1
  fi
  if ((failed)); then
    printf '%s\n' "${MSG[php.install.config.retry]}"
  fi
  return "$failed"
}

php_get_installed_fpm_versions() {
  local installed_packages

  if ! installed_packages="$(rpm -qa --qf '%{NAME}\n')"; then
    printf '%s\n' "${MSG[php.install.packages.installed_failed]}" >&2
    return 1
  fi

  printf '%s\n' "$installed_packages" | sed -nE '/^php[0-9]{2}-php-fpm$/s/-php-fpm$//p' | sort -ru
}

php_fpm_needs_setup() {
  local php_version="$1"

  ! systemctl is-active --quiet "${php_version}-php-fpm" ||
    ! systemctl is-enabled --quiet "${php_version}-php-fpm" ||
    ! php_fpm_systemd_security_is_effective "$php_version"
}

php_installed_versions_need_setup() {
  local installed_versions php_version

  installed_versions="$(php_get_installed_fpm_versions)" || return 2
  while IFS= read -r php_version; do
    [[ -n "$php_version" ]] || continue
    php_fpm_needs_setup "$php_version" && return 0
  done <<< "$installed_versions"
  return 1
}

php_verify_installed_versions() {
  local installed_versions php_version

  installed_versions="$(php_get_installed_fpm_versions)" || return 1
  while IFS= read -r php_version; do
    [[ -n "$php_version" ]] || continue
    php_check_cli "$php_version" || return 1
    php_check_fpm_configuration "$php_version" || return 1
    if ! systemctl is-active --quiet "${php_version}-php-fpm"; then
      printf -- "${MSG[php.install.fpm.inactive]}\n" "${YELLOW}${php_version}${WHITE}" "${RED}${php_version}-php-fpm${WHITE}"
      printf -- "${MSG[common.check_status]}\n" "${YELLOW}systemctl status ${php_version}-php-fpm --no-pager -l${WHITE}"
      return 1
    fi
    if ! systemctl is-enabled --quiet "${php_version}-php-fpm"; then
      printf -- "${MSG[php.install.fpm.disabled]}\n" "${RED}${php_version}-php-fpm${WHITE}"
      return 1
    fi
    if ! php_fpm_systemd_security_is_effective "$php_version"; then
      printf -- "${MSG[php.install.fpm.security_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
      return 1
    fi
  done <<< "$installed_versions"
  return 0
}

php_install_packages() (
  local refresh_on_error=0
  local dnf_errors dnf_status
  local -a dnf_options=(-y --errorlevel=3 --color=never)

  if [[ "${1:-}" == "--optional" ]]; then
    refresh_on_error=1
    shift
  fi

  dnf_errors="$(mktemp)" || return 1
  trap 'rm -f -- "$dnf_errors"' EXIT

  while true; do
    # Копируем только stderr. DNF продолжает выводить ход установки в терминал.
    {
      sudo env LC_ALL=C LANGUAGE=C dnf "${dnf_options[@]}" install "$@" 2>&1 1>&3 3>&- | tee "$dnf_errors" >&2
      dnf_status=${PIPESTATUS[0]}
    } 3>&1
    ((dnf_status != 0)) || return 0

    if awk '
      /^Errors during downloading metadata for repository / {
        in_epel = $0 == "Errors during downloading metadata for repository \047epel\047:"
        if (in_epel) not_found = 0
      }
      in_epel && /Status code: 404([[:space:]]|$)/ { not_found = 1 }
      /^Error:/ {
        fatal = $0 ~ /^Error: Failed to download metadata for repo \047epel\047:/ && not_found
        in_epel = 0
      }
      /^Ignoring repositories:/ {
        for (i = 3; i <= NF; i++) {
          if ($i ~ /^epel,?$/) skipped = 1
        }
      }
      END { exit !(fatal && !skipped) }
    ' "$dnf_errors"; then
      printf '\n%s\n' \
        "${MSG[php.install.epel.not_found]}" \
        "${MSG[php.install.epel.source]}" \
        "${MSG[php.install.epel.version]}" \
        "${MSG[php.install.epel.preview]}" \
        '  sudo dnf --refresh --assumeno --setopt=epel.skip_if_unavailable=True upgrade' \
        "${MSG[php.install.epel.retry]}" >&2
      return 1
    fi

    ((refresh_on_error)) || return 1
    printf '%s\n' "${MSG[php.install.packages.refresh]}"
    dnf_options+=(--refresh)
    refresh_on_error=0
  done
)

php_install_optional_extension() {
  local package="$1"
  local choice

  # 0: установлено, 2: пользователь пропустил, 1: остановка установки.
  while true; do
    if rpm -q "$package" >/dev/null 2>&1; then
      printf -- "${MSG[php.install.extension.installed]}\n" "${GREEN}${package}${WHITE}"
      return 0
    fi
    if php_install_packages --optional "$package"; then
      return 0
    fi

    printf -- "${MSG[php.install.extension.failed]}\n" "${YELLOW}${package}${WHITE}"
    vertical_menu "current" 2 0 10 "default=2" \
      "${MSG[common.retry]}" "${MSG[php.install.extension.skip]}" "${MSG[common.stop_install]}"
    choice=$?
    case "$choice" in
      0) continue ;;
      1)
        printf -- "${MSG[php.install.extension.skipped]}\n" "${YELLOW}${package}${WHITE}"
        return 2
        ;;
      *)
        printf '%s\n' "${MSG[php.install.stopped]}"
        return 1
        ;;
    esac
  done
}

php_rollback_fpm_setup() {
  local php_version="$1"
  local disable_autostart="$2"
  # 0: службу не трогать, 1: восстановить работающую, 2: остановить.
  local restore_service="$3"
  local failed=0

  if ((restore_service == 2)); then
    systemctl stop "${php_version}-php-fpm" || failed=1
  fi
  if ((disable_autostart)); then
    systemctl disable "${php_version}-php-fpm" || failed=1
  fi
  rollback_php_fpm_systemd_conf "$php_version" || failed=1
  systemctl daemon-reload || failed=1
  if ((restore_service == 1)); then
    systemctl restart "${php_version}-php-fpm" || failed=1
    systemctl is-active --quiet "${php_version}-php-fpm" || failed=1
  fi
  if ((failed)); then
    printf -- "${MSG[php.install.fpm.rollback_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    printf -- "${MSG[common.check_status]}\n" "${YELLOW}systemctl status ${php_version}-php-fpm --no-pager -l${WHITE}"
  fi
  return "$failed"
}

php_finalize_fpm_setup() {
  local php_version="$1"
  local disable_autostart=0
  local service_action="start"
  local restore_service=2

  php_check_cli "$php_version" || return 1
  php_check_fpm_configuration "$php_version" || return 1
  if systemctl is-active --quiet "${php_version}-php-fpm"; then
    service_action="restart"
    restore_service=1
  fi

  if ! write_php_fpm_systemd_conf "$php_version" "${MSG[php.install.config.custom]}" \
    "${MSG[common.backup_file]}" "${MSG[php.install.config.review_backup]}"; then
    printf -- "${MSG[php.install.fpm.write_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    return 1
  fi
  if ! systemctl daemon-reload; then
    printf -- "${MSG[php.install.fpm.reload_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    php_rollback_fpm_setup "$php_version" 0 0 || true
    return 1
  fi
  if ! php_fpm_systemd_security_is_effective "$php_version"; then
    printf -- "${MSG[php.install.fpm.security_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    php_rollback_fpm_setup "$php_version" 0 0 || true
    return 1
  fi

  if ! systemctl is-enabled --quiet "${php_version}-php-fpm"; then
    disable_autostart=1
  fi
  if ! systemctl enable "${php_version}-php-fpm" ||
    ! systemctl is-enabled --quiet "${php_version}-php-fpm"; then
    printf -- "${MSG[php.install.fpm.enable_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    php_rollback_fpm_setup "$php_version" "$disable_autostart" 0 || true
    return 1
  fi
  if ! systemctl "$service_action" "${php_version}-php-fpm" ||
    ! systemctl is-active --quiet "${php_version}-php-fpm"; then
    printf -- "${MSG[php.install.fpm.start_failed]}\n" "${RED}${php_version}-php-fpm${WHITE}"
    printf -- "${MSG[common.check_status]}\n" "${YELLOW}systemctl status ${php_version}-php-fpm --no-pager -l${WHITE}"
    php_rollback_fpm_setup "$php_version" "$disable_autostart" "$restore_service" || true
    return 1
  fi
  commit_php_fpm_systemd_conf "$php_version" || true
  return 0
}

function php_multi_install() {
  local -a options option_versions option_actions
  local -a repository_versions repository_labels repository_releases installed_versions
  local -A installed_packages
  local max_verlen=0
  local pkg ver item line phpver shortver ver_str status index
  local max_installed_width first_stable_index
  local www_template
  local www_conf
  local repository_packages
  local installed_fpm_versions
  local optional_status

  while true; do
    repository_versions=()
    repository_labels=()
    repository_releases=()
    installed_versions=()
    installed_packages=()
    if ! repository_packages="$(dnf --repo=remi-safe repository-packages remi-safe list)"; then
      printf '%s\n' "${MSG[php.install.packages.available_failed]}"
      return 1
    fi
    while read -r pkg ver; do
      phpver="${pkg%%-*}"
      shortver="${ver%%-*}"
      ver_str="$phpver ($shortver)"
      repository_versions+=("$phpver")
      repository_labels+=("$ver_str")
      repository_releases+=("$shortver")
      (( ${#ver_str} > max_verlen )) && max_verlen=${#ver_str}
    done < <(
      printf '%s\n' "$repository_packages" | awk '/^php[0-9]{2}-php-fpm\./ {print $1, $2}' | sort -ru
    )

    max_installed_width=0
    installed_fpm_versions="$(php_get_installed_fpm_versions)" || return 1
    while IFS= read -r phpver; do
      [[ -n "$phpver" ]] || continue
      if ! ver="$(rpm -q --qf '%{VERSION}\n' "${phpver}-php-fpm")"; then
        printf -- "${MSG[php.install.packages.version_failed]}\n" "${RED}${phpver}${WHITE}"
        return 1
      fi
      installed_packages["$phpver"]=1
      item="$phpver ($ver)"
      installed_versions+=("$item")
      (( ${#item} > max_installed_width )) && max_installed_width=${#item}
    done <<< "$installed_fpm_versions"
    max_installed_width=$((max_installed_width + 2))

    options=()
    option_versions=()
    option_actions=()
    first_stable_index=-1
    for index in "${!repository_versions[@]}"; do
      phpver="${repository_versions[index]}"
      [[ -z "${installed_packages[$phpver]:-}" ]] || continue
      shortver="${repository_releases[index]}"
      if [[ "$shortver" == *~* ]]; then
        status="[${shortver#*~}]"
      else
        status="[${MSG[php.install.menu.stable]}]"
        if ((first_stable_index < 0)); then
          first_stable_index=${#options[@]}
        fi
      fi
      printf -v line "%-${max_verlen}s %s" "${repository_labels[index]}" "$status"
      options+=("$line")
      option_versions+=("$phpver")
      option_actions+=(install)
    done
    while IFS= read -r phpver; do
      [[ -n "$phpver" ]] || continue
      if php_fpm_needs_setup "$phpver"; then
        printf -v line -- "${MSG[php.install.menu.setup]}" "$phpver"
        options+=("$line")
        option_versions+=("$phpver")
        option_actions+=(setup)
      fi
    done <<< "$installed_fpm_versions"

    if [ ${#options[@]} -eq 0 ]; then
      printf '%s\n' "${MSG[php.install.menu.all_installed]}"
      return 0
    fi

    echo
    printf -- "${MSG[php.install.menu.later]}\n" "${GREEN}PHP${WHITE}"
    printf -- "${MSG[php.install.menu.sequence]}\n" "${GREEN}PHP${WHITE}"
    printf '%s\n' "${MSG[php.install.menu.advice]}"
    echo
    printf -- "${MSG[php.install.menu.select]}\n" "${GREEN}PHP${WHITE}"
    local max_width=${#MSG[php.install.menu.finish]}
    local len
    for item in "${options[@]}"; do
      len=${#item}
      (( len > max_width )) && max_width=$len
    done

    local left_block_width=$((max_width + 7))
    local right_block_x=$((left_block_width + 13))
    local arrow_x=$((left_block_width + 1))

    local current_y
    current_y=$(get_cursor_row)
    echo
    local size
    size=$(stty size)
    local lines=${size% *}
    ((skip_lines=0))
    ((need_to_skeep=${#installed_versions[@]}))
    if (((current_y + need_to_skeep + 1) > lines)); then
      ((skip_lines=${current_y} + need_to_skeep - ${lines} + 2))
      echo -en ${ESC}"[${skip_lines}S"
      ((current_y = ${current_y} - ${skip_lines}))
    fi
    if (( ${#installed_versions[@]} > 0 )); then
      cursor_to $(($current_y+2)) $arrow_x
      echo -en "───────────>"
      cursor_to $(($current_y)) $right_block_x
      printf '%s' "${MSG[php.install.menu.installed]}"
      refresh_window ${current_y}+1 $right_block_x ${#installed_versions[@]} ${max_installed_width} 0 "${installed_versions[@]}"
    fi


    # Добавляем опцию для завершения процесса
    options+=("${MSG[php.install.menu.finish]}")
    local default_index=$((${#options[@]} - 1))
    if (( ${#installed_versions[@]} == 0 && first_stable_index >= 0 )); then
      default_index=$first_stable_index
    fi
    cursor_to $(($current_y)) 0
    printf '%s\n' "${MSG[php.install.menu.available]}"
    vertical_menu "current" 1 0 10 "default=$default_index" "${options[@]}"
    local ret=$?
    echo -en "${ESC}[1A${ESC}[K"
    if (( ret == 255 )) || (( ret == ${#options[@]}-1 )); then
      return 0
    fi
    local selected_version="${option_versions[ret]}"

    if [[ "${option_actions[ret]}" == setup ]]; then
      printf -- "${MSG[php.install.fpm.setup]}\n" "${GREEN}${selected_version}-php-fpm${WHITE}"
      php_finalize_fpm_setup "$selected_version" || return 1
      printf -- "${MSG[php.install.fpm.ready]}\n" "${GREEN}${selected_version}${WHITE}"
      continue
    fi

    printf -- "${MSG[php.install.packages.installing]}\n" "$selected_version"
    if ! php_install_packages "$selected_version" \
    "${selected_version}-php-fpm" \
    "${selected_version}-php-opcache" \
    "${selected_version}-php-cli" \
    "${selected_version}-php-gd" \
    "${selected_version}-php-mbstring" \
    "${selected_version}-php-mysqlnd" \
    "${selected_version}-php-xml" \
    "${selected_version}-php-soap" \
    "${selected_version}-php-zip" \
    "${selected_version}-php-intl" \
    "${selected_version}-php-json" \
    "${selected_version}-php-gmp"; then
      printf -- "${MSG[php.install.packages.failed]}\n" "${RED}${selected_version}${WHITE}"
      return 1
    fi
    php_check_cli "$selected_version" || exit 1

    PHPINI="/etc/opt/remi/${selected_version}/php.ini"
    if ! sed -i "s/memory_limit = .*/memory_limit = 256M/" "$PHPINI" ||
      ! sed -i "s/upload_max_filesize = .*/upload_max_filesize = 32M/" "$PHPINI" ||
      ! sed -i "s/post_max_size = .*/post_max_size = 32M/" "$PHPINI" ||
      ! sed -i "s/max_execution_time = .*/max_execution_time = 60/" "$PHPINI" ||
      ! sed -i "/^;\?max_input_vars[[:space:]]*=/c\max_input_vars = 20000" "$PHPINI" ||
      ! sed -i "s/output_buffering .*/output_buffering = Off/" "$PHPINI"; then
      printf -- "${MSG[php.install.config.failed]}\n" "${RED}${PHPINI}${WHITE}"
      exit 1
    fi

    printf -- "${MSG[php.install.config.limits]}\n" "${GREEN}${selected_version}${WHITE}"
    echo -e "memory_limit = ${GREEN}256M${WHITE}"
    echo -e "upload_max_filesize = ${GREEN}32M${WHITE}"
    echo -e "post_max_size = ${GREEN}32M${WHITE}"
    echo -e "max_execution_time = ${GREEN}60${WHITE}"
    echo -e "max_input_vars = ${GREEN}20000${WHITE}"

    www_template="${RISH_HOME}/templates/php-fpm-www.conf.template"
    www_conf="/etc/opt/remi/${selected_version}/php-fpm.d/www.conf"
    if [[ -f "$www_template" ]]; then
      if ! sed "s/{{PHP_VERSION}}/${selected_version}/g" "$www_template" > "$www_conf"; then
        printf -- "${MSG[php.install.config.write_failed]}\n" "${RED}${www_conf}${WHITE}"
        exit 1
      fi
    else
      printf -- "${MSG[php.install.config.template_missing]}\n" "${RED}${www_template}${WHITE}"
      printf '%s\n' "${MSG[php.install.config.restore_template]}"
      exit 1
    fi

    echo
    printf -- "${MSG[php.install.extension.prompt]}\n" "${GREEN}imagick${WHITE}"
    if vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
    then
      php_install_optional_extension "${selected_version}-php-pecl-imagick"
      optional_status=$?
      if ((optional_status != 0 && optional_status != 2)); then
        return 1
      fi
    fi
    if ${LocalServer}; then
      printf "%b${MSG[php.install.extension.prompt]}%b\n" "$CURSORUP" "${GREEN}Xdebug${WHITE}" "$ERASEUNTILLENDOFLINE"
      if vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
        php_install_optional_extension "${selected_version}-php-xdebug"
        optional_status=$?
        if ((optional_status != 0 && optional_status != 2)); then
          return 1
        fi
        if ((optional_status == 2)); then
          : # Не записываем настройки пропущенного расширения.
        elif [[ -e "/etc/opt/remi/${selected_version}/php.d/15-xdebug.ini" ]]; then
          if ! printf '%s\n' \
            'xdebug.idekey = "PHPSTORM"' \
            'xdebug.mode = debug' \
            'xdebug.client_port = 9003' \
            'xdebug.discover_client_host=1' >>"/etc/opt/remi/${selected_version}/php.d/15-xdebug.ini"; then
            printf -- "${MSG[php.install.config.failed]}\n" "${RED}/etc/opt/remi/${selected_version}/php.d/15-xdebug.ini${WHITE}"
            exit 1
          fi
        else
          printf -- "${MSG[common.file_missing]}\n" "${RED}/etc/opt/remi/${selected_version}/php.d/15-xdebug.ini${WHITE}"
          printf '%s\n' "${MSG[php.install.extension.xdebug_error]}"
          printf '%s\n' "${MSG[common.continue_install]}"
          if vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
            printf '%s\n' "${MSG[common.continuing]}"
          else
            RemoveRim
            printf '%s\n' "${MSG[common.install_failed]}"
            exit 1
          fi
        fi
      fi
    fi

    php_check_new_install_configuration "$selected_version" || return 1
    php_finalize_fpm_setup "$selected_version" || return 1
    Up
    printf -- "${MSG[php.install.packages.success]}\n" "${GREEN}${selected_version}${WHITE}"
    Down
    echo

  done
  source /root/rish/create_hotlist.sh
  create_hotlist

}
