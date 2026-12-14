#!/usr/bin/env bash

# Standalone server management. Installation and updates use dns_management.sh directly.
# shellcheck disable=SC2154

# Initialized by rish_initialize_split_screen from server_common.sh.
declare -g rim columns lines

rish_server_management_print_services() {
  local installed
  local -a installed_versions

  Down
  echo
  printf -- "${MSG[server.info.apache]}\n" "${GREEN}Apache${WHITE}"
  httpd -v
  echo
  print_effective_ssh_authentication
  echo
  printf -- "${MSG[server.info.php]}\n" "${GREEN}PHP${WHITE}"
  mapfile -t installed_versions < <(get_installed_php_version_labels)
  for installed in "${installed_versions[@]}"; do
    printf '       %s\n' "$installed"
  done
  echo
  if [[ -f "${RISH_HOME}/scripts/composer_manager.sh" ]]; then
    bash "${RISH_HOME}/scripts/composer_manager.sh" status
  else
    printf -- "${MSG[server.composer_missing]}\n" "${RED}Composer${WHITE}"
  fi
}

rish_server_management_refresh() {
  rish_initialize_split_screen "${MSG[server.terminal.size_error]}" || return 1
  rish_draw_split_screen
  rish_server_management_print_info
  rish_server_management_print_services
  return 0
}

rish_server_management_open_module() {
  local module_path="${RISH_HOME}/scripts/$1"
  shift

  local pause_on_error=0
  if [[ "${1:-}" == "pause-on-error" ]]; then
    pause_on_error=1
    shift
  fi

  RemoveRim
  clear
  if [[ ! -r "$module_path" ]]; then
    printf -- "${MSG[server.module_missing]}\n" "$module_path" >&2
    vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
  elif ! bash "$module_path" "$@" && ((pause_on_error)); then
    vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
  fi
  rish_server_management_refresh
}

rish_server_load_messages() {
  rish_load_messages common || return 1
  rish_load_messages steps || return 1
  rish_load_messages server_management || return 1
  # Отсутствие каталога PHP-FPM не должно блокировать остальные разделы.
  rish_load_messages php_fpm || :
}

rish_server_translate_hotlist() (
  local previous="$1" hotlist="$HOME/.config/mc/hotlist" dir
  [[ -f "$hotlist" ]] || return 0
  source "$RISH_HOME/create_hotlist.sh" || return 1
  dir=$(mktemp -d "${hotlist%/*}/.rish-lang.XXXXXXXX") || return 1
  trap 'rm -rf -- "$dir"' EXIT

  # Обе копии строит один генератор. Меняем только точные совпадения со старыми
  # подписями, сохраняя добавленные и переименованные вручную закладки.
  RISH_LANG="$previous" create_hotlist "$dir/old" || return 1
  create_hotlist "$dir/new" || return 1
  cp -p "$hotlist" "$dir/result" || return 1
  awk '
    FILENAME == ARGV[1] { old[FNR] = $0; next }
    FILENAME == ARGV[2] { if (old[FNR] != $0) labels[old[FNR]] = $0; next }
    { print ($0 in labels) ? labels[$0] : $0 }
  ' "$dir/old" "$dir/new" "$hotlist" >"$dir/result" && mv -f "$dir/result" "$hotlist"
)

rish_server_save_language() (
  local config="$RISH_HOME/rish_config.sh" backup
  backup=$(mktemp "$config.XXXXXXXX") || return 1
  trap 'rm -f -- "$backup"' EXIT
  cp -p "$config" "$backup" || return 1
  if ! awk -v lang="$1" '
    /^RISH_LANG=/ { $0 = "RISH_LANG=" lang; found = 1 }
    { print }
    END { if (!found) print "RISH_LANG=" lang }
  ' "$backup" >"$config"; then
    mv -f "$backup" "$config"
    printf -- "${MSG[common.write_failed]}\n" "$config" >&2
    return 1
  fi
  # При ошибке F2 возвращаем исходный конфиг, даже если в нём ещё не было RISH_LANG.
  if ! bash "$RISH_HOME/scripts/mc_menu.sh"; then
    mv -f "$backup" "$config"
    return 1
  fi
)

rish_server_select_language() {
  local previous="${RISH_LANG:-ru}" selected=0 language dir name choice
  local -a codes=() names=()
  local -A seen=()

  # RU и EN всегда первые. Для списка читаем только самоназвания языков.
  for dir in "$RISH_HOME"/lang/{ru,en} "$RISH_HOME"/lang/*; do
    [[ -f "$dir/name.txt" && -r "$dir/name.txt" ]] || continue
    language=${dir##*/}
    [[ "$language" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
    [[ -z "${seen[$language]:-}" ]] || continue
    name=$(<"$dir/name.txt")
    [[ "$name" =~ [^[:space:]] && "$name" != *[[:cntrl:]]* ]] || continue
    [[ "$name" != nomouse && "$name" != default=* ]] || continue
    seen[$language]=1
    if [[ "$language" == "$previous" ]]; then
      selected=${#codes[@]}
    fi
    codes+=("$language")
    names+=("$name")
  done

  printf '%s\n\n' "${MSG[server.menu.language]}"
  vertical_menu current 2 0 20 "default=$selected" "${names[@]}"
  choice=$?
  (( choice != 255 && choice < ${#codes[@]} )) || return 0
  language=${codes[choice]}
  [[ "$language" != "$previous" ]] || return 0
  rish_server_save_language "$language" || return 1
  RISH_LANG=$language
  rish_server_load_messages || return 1
  if ! rish_server_translate_hotlist "$previous"; then
    printf -- "${MSG[common.update_failed]}\n" "$HOME/.config/mc/hotlist" >&2
    return 1
  fi
}

ServerManagementMenu() {
  local context_directory="$1"
  local choice=0
  local dns_domains dns_bak_domains dns_choice keep_current keep_backup
  local -a options

  while true; do
    options=(
      "${MSG[server.menu.apache]}"
      "${MSG[server.menu.tcp]}"
      "${MSG[php.fpm.title]:-PHP-FPM}"
      "${MSG[server.menu.mariadb]}"
      "${MSG[server.menu.tls]}"
      "${MSG[server.menu.cron]}"
      "${MSG[server.menu.php_install]}"
      "${MSG[server.menu.php_remove]}"
      "${MSG[server.menu.composer]}"
      "${MSG[server.menu.ssh]}"
      "${MSG[server.menu.dns]}"
      "${MSG[server.menu.external_dns]}"
      "${MSG[server.menu.language]}"
      "${MSG[common.exit]}")
    vertical_menu "center" "center" 0 30 "default=$choice" "${options[@]}"
    choice=$?

    case "$choice" in
    0)
      rish_server_management_open_module apache_restart.sh pause-on-error || return 1
      ;;
    1)
      rish_server_management_open_module tcp_diagnostics.sh pause-on-error || return 1
      ;;
    2)
      rish_server_management_open_module php_restart.sh pause-on-error || return 1
      ;;
    3)
      rish_server_management_open_module mariadb_restart.sh pause-on-error || return 1
      ;;
    4)
      rish_server_management_open_module https_compatibility.sh || return 1
      ;;
    5)
      rish_server_management_open_module cron_users.sh "$context_directory" || return 1
      ;;
    6)
      if ! rish_load_messages php_install; then
        vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
        continue
      fi
      printf -- "${MSG[php.install.title]}\n" "${GREEN}PHP${WHITE}"
      clear
      # Рисуем разделительную линию
      cursor_to $((${rim} + 1)) 1
      repl "─" $((${columns}))
      cursor_to $((${rim} + 2)) 1
      Up
      printf -- "${MSG[php.install.loading]}\n" "${GREEN}PHP${WHITE}"
      Down
      if ! php_multi_install; then
        Down
        printf -- "${MSG[php.install.interrupted]}\n" "${RED}PHP${WHITE}"
        vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
      fi
      clear
      # Рисуем разделительную линию
      cursor_to $((${rim} + 1)) 1
      repl "─" $((${columns}))
      cursor_to $((${rim} + 2)) 1
      ;;
    7)
      rish_server_management_open_module php_remove.sh pause-on-error || return 1
      ;;
    8)
      if [[ -f "${RISH_HOME}/scripts/composer_manager.sh" ]]; then
        bash "${RISH_HOME}/scripts/composer_manager.sh" server-menu ||
          vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
      else
        printf -- "${MSG[server.composer_missing]}\n" "${RED}Composer${WHITE}"
        vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
      fi
      ;;
    9)
      if ! rish_load_messages ssh; then
        vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
        continue
      fi
      effective_settings="$(get_effective_ssh_authentication)" || effective_settings=""
      read -r password_authentication kbd_interactive_authentication <<<"$effective_settings"

      if [[ -z "$password_authentication" || -z "$kbd_interactive_authentication" ]]; then
        printf -- "${MSG[ssh.read_failed]}\n" "${RED}SSH${WHITE}"
        echo
        continue
      fi

      if [[ "$password_authentication" == "yes" || "$kbd_interactive_authentication" == "yes" ]]; then
        target_value="no"
        printf -- "${MSG[ssh.disable_question]}\n" "$YELLOW" "$WHITE"
        result_text="${MSG[ssh.disabled]}"
        result_color="$GREEN"
      else
        target_value="yes"
        printf '%s\n' "${MSG[ssh.enable_question]}"
        result_text="${MSG[ssh.enabled]}"
        result_color="$YELLOW"
      fi

      if vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
        printf '%b' "$CURSORUP" "$ERASEUNTILLENDOFLINE"
        if configure_ssh_password_authentication "$target_value"; then
          printf -- "${result_text}\n" "$result_color" "$WHITE"
          print_effective_ssh_authentication
        fi
      else
        printf "%b${MSG[ssh.unchanged]}%b\n" "$CURSORUP" "$VIOLET" "$WHITE" "$ERASEUNTILLENDOFLINE"
        echo
      fi
      ;;
    10)
      if [[ -d "$RISH_DNS_RUNTIME_DIR" && -d "$RISH_DNS_LEGACY_DISABLED_DIR" ]]; then
        dns_domains="$(rish_dns_domain_count "$RISH_DNS_RUNTIME_DIR")"
        dns_bak_domains="$(rish_dns_domain_count "$RISH_DNS_LEGACY_DISABLED_DIR")"

        clear
        printf -- "${MSG[server.dns.both]}\n" "${GREEN}DNS${WHITE}"
        echo
        printf -- "${MSG[server.dns.current]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}"
        printf -- "${MSG[server.dns.count]}\n" "${GREEN}${dns_domains}${WHITE}"
        echo
        printf -- "${MSG[server.dns.backup]}\n" "${YELLOW}${RISH_DNS_LEGACY_DISABLED_DIR}${WHITE}"
        printf -- "${MSG[server.dns.count]}\n" "${GREEN}${dns_bak_domains}${WHITE}"
        echo
        printf '%s\n' "${MSG[server.dns.choose]}"
        printf -v keep_current -- "${MSG[server.dns.keep_current]}" "$dns_domains"
        printf -v keep_backup -- "${MSG[server.dns.keep_backup]}" "$dns_bak_domains"
        vertical_menu "current" 2 0 48 "$keep_current" "$keep_backup" "${MSG[common.cancel]}"
        dns_choice=$?

        case "$dns_choice" in
        0)
          echo
          printf -- "${MSG[server.dns.delete_backup]}\n" "${YELLOW}${RISH_DNS_LEGACY_DISABLED_DIR}${WHITE}"
          printf '%s\n' "${MSG[common.continue_question]}"
          vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
          if (($? == 1)); then
            if rm -rf -- "$RISH_DNS_LEGACY_DISABLED_DIR" &&
              rish_dns_management_disable; then
              rish_dns_management_mark_migration_completed
              printf -- "${MSG[server.dns.current_saved]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}"
            else
              printf -- "${MSG[server.dns.resolve_failed]}\n" "${RED}DNS${WHITE}" >&2
            fi
          else
            printf '%s\n' "${MSG[common.dns_unchanged]}"
          fi
          ;;
        1)
          echo
          printf -- "${MSG[server.dns.delete_current]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}"
          printf -- "${MSG[server.dns.move_backup]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}"
          printf '%s\n' "${MSG[common.continue_question]}"
          vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
          if (($? == 1)); then
            if rm -rf -- "$RISH_DNS_RUNTIME_DIR" &&
              mv -- "$RISH_DNS_LEGACY_DISABLED_DIR" "$RISH_DNS_RUNTIME_DIR" &&
              rish_dns_management_disable; then
              rish_dns_management_mark_migration_completed
              printf -- "${MSG[server.dns.backup_saved]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}"
            else
              printf -- "${MSG[server.dns.resolve_failed]}\n" "${RED}DNS${WHITE}" >&2
            fi
          else
            printf '%s\n' "${MSG[common.dns_unchanged]}"
          fi
          ;;
        *)
          printf '%s\n' "${MSG[common.dns_unchanged]}"
          ;;
        esac
      elif [[ -d "$RISH_DNS_LEGACY_DISABLED_DIR" ]]; then
        if mv -- "$RISH_DNS_LEGACY_DISABLED_DIR" "$RISH_DNS_RUNTIME_DIR"; then
          rish_dns_management_disable
          rish_dns_management_mark_migration_completed
        else
          printf -- "${MSG[server.dns.restore_failed]}\n" "${RED}${RISH_DNS_RUNTIME_DIR}${WHITE}" >&2
        fi
      fi

      if [[ -d "$RISH_DNS_LEGACY_DISABLED_DIR" ]]; then
        vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
        continue
      fi

      dns_domains="$(rish_dns_domain_count "$RISH_DNS_RUNTIME_DIR")"
      clear
      if rish_dns_management_is_enabled; then
        printf -- "${MSG[server.dns.enabled]}\n" "${GREEN}DNS${WHITE}"
        printf -- "${MSG[server.dns.count]}\n" "${GREEN}${dns_domains}${WHITE}"
        echo
        printf -- "${MSG[server.dns.disable_question]}\n" "${RED}DNS${WHITE}"
        printf '%s\n' "${MSG[server.dns.credentials]}"
        vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
        if (($? == 1)); then
          if rish_dns_management_disable; then
            printf -- "${MSG[server.dns.disabled]}\n" "${GREEN}DNS${WHITE}"
            printf -- "${MSG[server.dns.saved]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}"
          else
            printf -- "${MSG[server.dns.disable_failed]}\n" "${RED}DNS${WHITE}" >&2
          fi
        else
          printf '%s\n' "${MSG[common.dns_unchanged]}"
        fi
      else
        printf -- "${MSG[server.dns.disabled]}\n" "${GREEN}DNS${WHITE}"
        if [[ -d "$RISH_DNS_RUNTIME_DIR" ]]; then
          printf -- "${MSG[server.dns.saved_count]}\n" "${GREEN}${dns_domains}${WHITE}"
        fi
        echo
        printf -- "${MSG[server.dns.enable_question]}\n" "${GREEN}DNS${WHITE}"
        vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
        if (($? == 1)); then
          if rish_dns_management_enable; then
            rish_dns_management_mark_migration_completed
            printf -- "${MSG[server.dns.enabled]}\n" "${GREEN}DNS${WHITE}"
            printf -- "${MSG[server.dns.site_menu]}\n" "${GREEN}DNS${WHITE}"
          else
            printf -- "${MSG[server.dns.enable_failed]}\n" "${RED}DNS${WHITE}" >&2
          fi
        else
          printf '%s\n' "${MSG[common.dns_unchanged]}"
        fi
      fi
      vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
      ;;
    11)
      rish_server_management_open_module external_dns.sh pause-on-error menu || return 1
      ;;
    12)
      RemoveRim
      clear
      rish_server_select_language || vertical_menu current 2 0 5 "${MSG[common.press_enter]}"
      rish_server_management_refresh || return 1
      ;;
    *)
      RemoveRim
      clear
      break
      ;;
    esac
  done
}

rish_server_management_print_info() {
  local version=""
  local current_os cpu_model server_ip

  if [[ -s "${RISH_HOME}/version" ]]; then
    version=$(tr -d '\r' < "${RISH_HOME}/version" | awk '{$1=$1; print; exit}')
  fi
  if [[ -n "$version" ]]; then
    printf -- "${MSG[server.info.version]}\n" "${GREEN}${version}${WHITE}"
  else
    printf -- "${MSG[server.info.version]}\n" "${YELLOW}${MSG[server.info.version_unknown]}${WHITE}"
  fi
  server_ip=$(ip route get 1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }') || server_ip=""
  printf -- "${MSG[server.info.ip]}\n" "${YELLOW}${server_ip:-${MSG[server.info.unknown]}}${WHITE}"

  if [[ -r /etc/system-release ]]; then
    current_os=$(head -1 /etc/system-release)
  elif [[ -r /etc/os-release ]]; then
    current_os=$(awk -F= '$1 == "PRETTY_NAME" { sub(/^[^=]*=/, ""); gsub(/^"|"$/, ""); print; exit }' /etc/os-release)
  else
    current_os=$(uname -sr)
  fi
  printf -- "${MSG[server.info.linux]}\n" "${GREEN}${current_os}${WHITE}"

  cpu_model=$(awk '/^model name[[:space:]]*:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' /proc/cpuinfo 2>/dev/null)
  printf -- "${MSG[server.info.cpu]}\n" "${GREEN}${cpu_model:-${MSG[server.info.unknown]}}${WHITE}"
  printf -- "${MSG[server.info.arch]}\n" "${GREEN}$(uname -m)${WHITE}"
  printf '%s\n' "${GREEN}${MSG[server.info.memory]}${WHITE}"
  free -m
  echo
  printf '%s\n' "${GREEN}${MSG[server.info.disk]}${WHITE}"
  df -h -P -l -x tmpfs -x devtmpfs
  echo
}

rish_server_management_cleanup() {
  printf '%s' "${ESC}[r"
  mouse_tracking_off
  cursor_blink_on
}

rish_server_management_main() {
  local context_directory="$PWD"
  local config_file dns_migration_status
  local RISH_LANG=ru

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  export RISH_HOME
  cd "$RISH_HOME" || return 1

  GREEN=$'\033[0;32m'
  RED=$'\033[0;31m'
  VIOLET=$'\033[0;35m'
  WHITE=$'\033[0m'
  YELLOW=$'\033[0;33m'
  CURSORUP='\033[1A'
  ERASEUNTILLENDOFLINE='\033[K'

  source "${RISH_HOME}/scripts/i18n.sh" || return 1
  config_file="${RISH_HOME}/rish_config.sh"
  # shellcheck source=/dev/null
  if [[ ! -r "$config_file" ]] || ! source "$config_file"; then
    rish_load_messages server_management || return 1
    printf -- "${MSG[server.config_error]}\n" "$config_file" >&2
    return 1
  fi
  LocalServer="${LocalServer:-false}"

  rish_server_load_messages || return 1
  source "${RISH_HOME}/windows.sh" || return 1
  source "${RISH_HOME}/scripts/server_common.sh" || return 1
  source "${RISH_HOME}/php_helpers.sh" || return 1
  source "${RISH_HOME}/php_multi_install.sh" || return 1
  source "${RISH_HOME}/scripts/ssh_authentication.sh" || return 1
  source "${RISH_HOME}/scripts/steps.sh" || return 1
  source "${RISH_HOME}/scripts/dns_management.sh" || return 1

  # Управление использует существующее состояние и не начинает новую установку.
  initialize_completed_steps || return 1
  if ! check_step "$RISH_DNS_MANAGEMENT_MIGRATION_STEP"; then
    rish_dns_management_migrate_legacy_state
    dns_migration_status=$?
    case "$dns_migration_status" in
      0)
        mark_step_completed "$RISH_DNS_MANAGEMENT_MIGRATION_STEP"
        ;;
      2)
        printf -- "${MSG[server.dns_conflict]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}" \
          "${YELLOW}${RISH_DNS_LEGACY_DISABLED_DIR}${WHITE}"
        printf '%s\n' "${MSG[server.dns_choose]}"
        ;;
      *)
        printf '%s\n' "${MSG[server.dns_migration_error]}" >&2
        return 1
        ;;
    esac
  fi

  rish_initialize_split_screen "${MSG[server.terminal.size_error]}" || return 1
  if ((lines < 40 || columns < 140)); then
    echo
    printf '%s\n' "${MSG[server.terminal.small]}"
    printf -- "${MSG[server.terminal.recommended]}\n" "${YELLOW}140x40${WHITE}"
    printf '%s\n' "${MSG[server.terminal.warning]}"
    echo
    if vertical_menu "current" 2 0 5 "${MSG[common.exit]}" "${MSG[server.terminal.continue]}"; then
      return 0
    fi
  fi

  trap rish_server_management_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  rish_server_management_refresh || return 1
  ServerManagementMenu "$context_directory"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rish_server_management_main "$@"
fi
