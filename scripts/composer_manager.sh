#!/usr/bin/env bash

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
WHITE=$'\033[0m'

RISH_HOME="${RISH_HOME:-/root/rish}"
RISH_COMPOSER_RUNTIME_DIR="${RISH_HOME}/composer"
RISH_COMPOSER_MARKER="${RISH_COMPOSER_RUNTIME_DIR}/.enabled"
RISH_COMPOSER_BIN="/usr/local/bin/composer"

source "${RISH_HOME}/windows.sh"
source "${RISH_HOME}/php_helpers.sh"
source "${RISH_HOME}/scripts/site_helpers.sh"

RISH_LANG=ru
if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
  # shellcheck disable=SC1091
  source "${RISH_HOME}/rish_config.sh"
fi
LocalServer="${LocalServer:-false}"

if ! source "${RISH_HOME}/scripts/i18n.sh" ||
  ! rish_load_messages common || ! rish_load_messages composer; then
  if [[ "${1:-}" == site-menu ]]; then
    # Меню сайта сразу очищает экран, а общий каталог может быть недоступен.
    vertical_menu "current" 2 0 5 "Enter"
  fi
  exit 1
fi

wait_for_enter() {
  vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
}

composer_is_local_server() {
  [[ "$LocalServer" == "true" ]]
}

composer_management_is_enabled() {
  [[ -x "$RISH_COMPOSER_MARKER" ]]
}

composer_binary_exists() {
  [[ -e "$RISH_COMPOSER_BIN" || -L "$RISH_COMPOSER_BIN" ]]
}

composer_binary_is_trusted() {
  local owner
  local mode

  [[ -f "$RISH_COMPOSER_BIN" && ! -L "$RISH_COMPOSER_BIN" && -x "$RISH_COMPOSER_BIN" ]] || return 1

  owner="$(stat -c '%u' "$RISH_COMPOSER_BIN" 2>/dev/null)" || return 1
  mode="$(stat -c '%a' "$RISH_COMPOSER_BIN" 2>/dev/null)" || return 1
  [[ "$owner" == "0" && "$mode" =~ ^[0-7]{3}$ ]] || return 1

  (( (8#$mode & 18) == 0 && (8#$mode & 5) == 5 ))
}

get_php_version_id_for_bin() {
  local php_bin="$1"
  local php_version_id

  [[ -x "$php_bin" ]] || return 1
  php_version_id="$("$php_bin" -r 'echo PHP_VERSION_ID;' 2>/dev/null)" || return 1
  [[ "$php_version_id" =~ ^[0-9]+$ ]] || return 1

  printf '%s\n' "$php_version_id"
}

composer_php_bin_is_supported() {
  local php_version_id

  php_version_id="$(get_php_version_id_for_bin "$1")" || return 1
  ((php_version_id >= 70205))
}

get_preferred_composer_php_bin() {
  local php_version
  local php_bin
  local seen=" "
  local -a candidates=()

  while IFS= read -r php_version; do
    [[ -n "$php_version" ]] || continue
    candidates+=(
      "/bin/${php_version}"
      "/usr/bin/${php_version}"
      "/opt/remi/${php_version}/root/usr/bin/php"
    )
  done < <(get_installed_php_versions)

  if command -v php > /dev/null 2>&1; then
    candidates+=("$(command -v php)")
  fi

  for php_bin in "${candidates[@]}"; do
    [[ -x "$php_bin" ]] || continue
    [[ "$seen" != *" ${php_bin} "* ]] || continue
    seen+="${php_bin} "

    if composer_php_bin_is_supported "$php_bin"; then
      printf '%s\n' "$php_bin"
      return 0
    fi
  done

  return 1
}

get_composer_version_for_file() {
  local php_bin="$1"
  local composer_file="$2"
  local version_output
  local version_line

  version_output="$("$php_bin" "$composer_file" --version --no-ansi 2>&1)" || return 1
  version_line="$(
    printf '%s\n' "$version_output" |
      grep -m 1 -E '^Composer version [0-9]+(\.[0-9]+)+([[:space:]]|$)'
  )" || return 1
  printf '%s\n' "$version_line"
}

get_composer_version() {
  get_composer_version_for_file "$1" "$RISH_COMPOSER_BIN"
}

composer_version_is_supported() {
  [[ "$1" =~ ^Composer[[:space:]]version[[:space:]]2\. ]]
}

print_composer_status() {
  local php_bin
  local composer_version

  if composer_management_is_enabled; then
    printf -- "${MSG[composer.management_enabled]}\n" "${GREEN}Composer${WHITE}" "$GREEN" "$WHITE"
  else
    printf -- "${MSG[composer.management_disabled]}\n" "${GREEN}Composer${WHITE}" "$YELLOW" "$WHITE"
  fi

  if ! composer_binary_exists; then
    printf -- "${MSG[composer.not_installed]}\n" "$YELLOW" "$WHITE"
    return 0
  fi
  if ! composer_binary_is_trusted; then
    printf -- "${MSG[composer.unsafe_file]}\n" "$RED" "$WHITE"
    printf -- "${MSG[composer.path]}\n" "${YELLOW}${RISH_COMPOSER_BIN}${WHITE}"
    return 1
  fi
  if ! php_bin="$(get_preferred_composer_php_bin)"; then
    printf -- "${MSG[composer.php_missing]}\n" "${RED}PHP CLI${WHITE}"
    return 1
  fi
  if ! composer_version="$(get_composer_version "$php_bin")"; then
    printf -- "${MSG[composer.check_failed]}\n" "$RED" "$WHITE"
    return 1
  fi
  if ! composer_version_is_supported "$composer_version"; then
    printf -- "${MSG[composer.unsupported_version]}\n" "$RED" "$WHITE" "$composer_version"
    printf '%s\n' "${MSG[composer.requires_v2]}"
    return 1
  fi

  printf 'Composer: %s\n' "${GREEN}${composer_version}${WHITE}"
  printf -- "${MSG[composer.path]}\n" "${YELLOW}${RISH_COMPOSER_BIN}${WHITE}"
}

cleanup_composer_install_files() {
  local temp_dir="$1"
  local target_temp="$2"

  if [[ -n "$target_temp" ]]; then
    rm -f -- "$target_temp"
  fi
  if [[ -n "$temp_dir" && -d "$temp_dir" ]]; then
    rm -f -- "${temp_dir}/composer-setup.php" "${temp_dir}/composer"
    rmdir -- "$temp_dir" 2>/dev/null || true
  fi
}

install_composer() {
  local php_bin
  local temp_dir=""
  local installer
  local downloaded_composer
  local expected_checksum
  local actual_checksum
  local target_temp=""
  local installed_version

  if composer_binary_exists && ! composer_binary_is_trusted; then
    printf -- "${MSG[composer.install.unsafe]}\n" "${YELLOW}${RISH_COMPOSER_BIN}${WHITE}"
    printf '%s\n' "${MSG[composer.install.no_replace]}"
    return 1
  fi
  if ! php_bin="$(get_preferred_composer_php_bin)"; then
    printf -- "${MSG[composer.install.php_required]}\n" "$RED" "$WHITE"
    return 1
  fi
  if ! command -v curl > /dev/null 2>&1 || ! command -v sha384sum > /dev/null 2>&1; then
    printf -- "${MSG[composer.install.tools]}\n" "${RED}curl${WHITE}" "${RED}sha384sum${WHITE}"
    return 1
  fi
  if ! temp_dir="$(mktemp -d /tmp/rish-composer.XXXXXX)"; then
    printf -- "${MSG[composer.install.temp_failed]}\n" "${RED}Composer${WHITE}"
    return 1
  fi

  installer="${temp_dir}/composer-setup.php"
  downloaded_composer="${temp_dir}/composer"

  printf '%s\n' "${MSG[composer.install.fetch_checksum]}"
  if ! expected_checksum="$(curl -fsSL --connect-timeout 15 --max-time 60 https://composer.github.io/installer.sig)"; then
    printf -- "${MSG[composer.install.checksum_failed]}\n" "${RED}Composer${WHITE}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi
  expected_checksum="$(printf '%s' "$expected_checksum" | tr -d '[:space:]')"
  if [[ ! "$expected_checksum" =~ ^[a-fA-F0-9]{96}$ ]]; then
    printf -- "${MSG[composer.install.invalid_checksum]}\n" "$RED" "$WHITE"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi

  printf '%s\n' "${MSG[composer.install.download]}"
  if ! curl -fsSL --connect-timeout 15 --max-time 120 https://getcomposer.org/installer -o "$installer"; then
    printf -- "${MSG[composer.install.download_failed]}\n" "${RED}Composer${WHITE}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi

  actual_checksum="$(sha384sum "$installer")" || {
    printf -- "${MSG[composer.install.calculate_failed]}\n" "${RED}Composer${WHITE}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  }
  actual_checksum="${actual_checksum%% *}"
  if [[ "${actual_checksum,,}" != "${expected_checksum,,}" ]]; then
    printf -- "${MSG[composer.install.mismatch]}\n" "$RED" "$WHITE"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi

  printf -- "${MSG[composer.install.start]}\n" "${GREEN}Composer${WHITE}" "${GREEN}${php_bin}${WHITE}"
  if ! "$php_bin" "$installer" --2 --install-dir="$temp_dir" --filename=composer; then
    printf -- "${MSG[composer.install.failed]}\n" "${RED}Composer${WHITE}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi
  if ! installed_version="$(get_composer_version_for_file "$php_bin" "$downloaded_composer")"; then
    printf -- "${MSG[composer.install.run_failed]}\n" "$RED" "$WHITE"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi
  if ! composer_version_is_supported "$installed_version"; then
    printf -- "${MSG[composer.install.unsupported]}\n" "$RED" "$WHITE" "${installed_version}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi

  if ! target_temp="$(mktemp /usr/local/bin/.composer.rish.XXXXXX)"; then
    printf -- "${MSG[composer.install.prepare_failed]}\n" "${RED}/usr/local/bin${WHITE}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi
  if ! install -m 755 -o root -g root "$downloaded_composer" "$target_temp" ||
    ! mv -f -- "$target_temp" "$RISH_COMPOSER_BIN"; then
    printf -- "${MSG[composer.install.write_failed]}\n" "${RED}${RISH_COMPOSER_BIN}${WHITE}"
    cleanup_composer_install_files "$temp_dir" "$target_temp"
    return 1
  fi
  target_temp=""
  cleanup_composer_install_files "$temp_dir" "$target_temp"

  printf -- "${MSG[composer.install.success]}\n" "$GREEN" "$WHITE" "${installed_version%%$'\n'*}"
}

ensure_composer_is_ready() {
  local php_bin
  local composer_version

  if composer_binary_exists; then
    if ! composer_binary_is_trusted; then
      printf -- "${MSG[composer.file_unsafe]}\n" "${RED}${RISH_COMPOSER_BIN}${WHITE}"
      return 1
    fi
    if php_bin="$(get_preferred_composer_php_bin)" &&
      composer_version="$(get_composer_version "$php_bin")" &&
      composer_version_is_supported "$composer_version"; then
      return 0
    fi
    printf '%s\n' "${MSG[composer.install.unusable]}"
    printf -- "${MSG[composer.install.reinstall]}\n" "${YELLOW}Composer 2${WHITE}"
  fi

  install_composer
}

enable_composer_management() {
  if ! ensure_composer_is_ready; then
    return 1
  fi
  if ! install -d -m 700 -o root -g root "$RISH_COMPOSER_RUNTIME_DIR" ||
    ! install -m 700 -o root -g root /dev/null "$RISH_COMPOSER_MARKER"; then
    printf -- "${MSG[composer.enable_failed]}\n" "${RED}Composer${WHITE}"
    return 1
  fi

  printf -- "${MSG[composer.enabled]}\n" "$GREEN" "$WHITE"
  printf '%s\n' "${MSG[composer.site_menu_available]}"
}

disable_composer_management() {
  if ! rm -f -- "$RISH_COMPOSER_MARKER"; then
    printf -- "${MSG[composer.disable_failed]}\n" "${RED}Composer${WHITE}"
    return 1
  fi

  printf -- "${MSG[composer.disabled]}\n" "$GREEN" "$WHITE"
  printf '%s\n' "${MSG[composer.files_kept]}"
}

check_composer() {
  local php_bin
  local composer_version

  if ! composer_binary_is_trusted; then
    printf -- "${MSG[composer.file_unavailable]}\n" "${RED}${RISH_COMPOSER_BIN}${WHITE}"
    return 1
  fi
  if ! php_bin="$(get_preferred_composer_php_bin)"; then
    printf -- "${MSG[composer.cli_missing]}\n" "${RED}PHP CLI${WHITE}"
    return 1
  fi
  if ! composer_version="$(get_composer_version "$php_bin")"; then
    printf -- "${MSG[composer.run_failed]}\n" "${RED}${php_bin}${WHITE}"
    return 1
  fi
  if ! composer_version_is_supported "$composer_version"; then
    printf -- "${MSG[composer.unsupported_version]}\n" "$RED" "$WHITE" "${composer_version}"
    printf '%s\n' "${MSG[composer.requires_v2]}"
    return 1
  fi

  printf -- "${MSG[composer.check_success]}\n" "${GREEN}Composer${WHITE}"
  printf 'PHP CLI: %s\n' "${GREEN}${php_bin}${WHITE}"
  printf -- "${MSG[composer.version]}\n" "${GREEN}${composer_version}${WHITE}"
}

remove_composer() {
  printf -- "${MSG[composer.remove.scope]}\n" "${YELLOW}${RISH_COMPOSER_BIN}${WHITE}"
  printf '%s\n' "${MSG[composer.remove.keep]}"
  printf '%s\n' "${MSG[common.continue_question]}"
  vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
  if (( $? != 1 )); then
    printf '%s\n' "${MSG[composer.remove.cancelled]}"
    return 0
  fi

  if ! rm -f -- "$RISH_COMPOSER_MARKER" "$RISH_COMPOSER_BIN"; then
    printf -- "${MSG[composer.remove.failed]}\n" "${RED}Composer${WHITE}"
    return 1
  fi

  printf -- "${MSG[composer.remove.success]}\n" "$GREEN" "$WHITE"
}

server_menu() {
  local choice
  local action
  local -a menu_items
  local -a menu_actions

  while true; do
    clear
    printf '%s\n' "${MSG[composer.title]}"
    echo
    print_composer_status
    echo

    menu_items=()
    menu_actions=()
    if composer_management_is_enabled; then
      menu_items+=("${MSG[composer.menu.check]}" "${MSG[composer.menu.install]}" "${MSG[composer.menu.disable]}")
      menu_actions+=("check" "install" "disable")
    else
      menu_items+=("${MSG[composer.menu.enable]}")
      menu_actions+=("enable")
      if composer_binary_exists; then
        menu_items+=("${MSG[composer.menu.install]}")
        menu_actions+=("install")
      fi
    fi
    if composer_binary_exists; then
      menu_items+=("${MSG[composer.menu.remove]}")
      menu_actions+=("remove")
    fi
    menu_items+=("${MSG[common.exit]}")
    menu_actions+=("exit")

    vertical_menu "current" 2 0 38 "${menu_items[@]}"
    choice=$?
    if (( choice == 255 )); then
      return 0
    fi
    action="${menu_actions[${choice}]}"

    echo
    case "$action" in
      check)
        check_composer
        ;;
      install)
        install_composer
        ;;
      enable)
        enable_composer_management
        ;;
      disable)
        disable_composer_management
        ;;
      remove)
        remove_composer
        ;;
      *)
        return 0
        ;;
    esac
    echo
    wait_for_enter
  done
}

run_command_for_site() {
  local site_user="$1"
  local site_home="$2"
  local php_bin="$3"
  local project_path="$4"
  local php_command_name
  local php_runtime_dir
  local -a clean_environment
  shift 4

  php_command_name="${php_bin##*/}"
  if [[ "$php_command_name" =~ ^php[0-9]{2}$ ]] &&
    [[ -x "/opt/remi/${php_command_name}/root/usr/bin/php" ]]; then
    php_runtime_dir="/opt/remi/${php_command_name}/root/usr/bin"
  else
    php_runtime_dir="${php_bin%/*}"
  fi

  clean_environment=(
    "HOME=${site_home}"
    "USER=${site_user}"
    "LOGNAME=${site_user}"
    "PATH=${php_runtime_dir}:/usr/local/bin:/usr/bin:/bin"
    "LANG=${LANG:-C.UTF-8}"
  )
  if [[ -n "${TERM:-}" ]]; then
    clean_environment+=("TERM=${TERM}")
  fi

  (
    cd "$project_path" || exit 1
    runuser -u "$site_user" -- \
      env -i "${clean_environment[@]}" \
      "$@"
  )
}

run_composer_for_site() {
  local site_user="$1"
  local site_home="$2"
  local php_bin="$3"
  local project_path="$4"
  shift 4

  run_command_for_site "$site_user" "$site_home" "$php_bin" "$project_path" \
    "$php_bin" "$RISH_COMPOSER_BIN" "$@"
}

confirm_site_command() {
  local site_user="$1"
  local site_home="$2"
  local php_bin="$3"
  local project_path="$4"
  local action_description="$5"
  local risk_description="$6"
  shift 6

  printf '%s\n' "$action_description" "$risk_description"
  printf '%s\n' "${MSG[common.continue_question]}"
  vertical_menu "current" 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}"
  if (( $? != 1 )); then
    printf '%s\n' "${MSG[common.action_cancelled]}"
    return 0
  fi

  run_command_for_site "$site_user" "$site_home" "$php_bin" "$project_path" "$@"
}

confirm_composer_project_action() {
  local site_user="$1"
  local site_home="$2"
  local php_bin="$3"
  local project_path="$4"
  local action_description="$5"
  shift 5

  confirm_site_command \
    "$site_user" "$site_home" "$php_bin" "$project_path" \
    "$action_description" \
    "${MSG[composer.site.risk]}" \
    "$php_bin" "$RISH_COMPOSER_BIN" "$@"
}

get_laravel_app_key_state() {
  local env_file="$1"

  [[ -f "$env_file" && ! -L "$env_file" ]] || return 1

  awk '
    function trim(value) {
      sub(/^[[:space:]]+/, "", value)
      sub(/[[:space:]]+$/, "", value)
      return value
    }

    /^[[:space:]]*APP_KEY[[:space:]]*=/ {
      count++
      line = $0
      sub(/\r$/, "", line)

      if (line == "APP_KEY=") {
        line_state = "empty"
      } else if (line ~ /^APP_KEY=/) {
        value = trim(substr(line, 9))
        normalized = tolower(value)
        if (value == "" ||
          value == "\"\"" ||
          value == "\047\047" ||
          normalized == "null" ||
          normalized == "(null)" ||
          normalized == "empty" ||
          normalized == "(empty)" ||
          value ~ /^#/) {
          line_state = "invalid"
        } else {
          line_state = "set"
        }
      } else {
        line_state = "invalid"
      }
    }

    END {
      if (count == 0) {
        print "missing"
      } else if (count > 1) {
        print "invalid"
      } else {
        print line_state
      }
    }
  ' "$env_file"
}

site_menu() {
  local directory="${1%/}"
  local site_name="$2"
  local selected_site_path="${directory}/${site_name}"
  local canonical_directory
  local site_root_path
  local document_root
  local project_path
  local php_bin
  local site_user
  local site_home
  local composer_version
  local laravel_artisan
  local laravel_autoload
  local laravel_env
  local laravel_key_state
  local choice
  local action
  local -a menu_items
  local -a menu_actions

  clear

  if ! composer_management_is_enabled; then
    printf -- "${MSG[composer.disabled]}\n" "$YELLOW" "$WHITE"
    printf '%s\n' "${MSG[composer.site.enable]}"
    wait_for_enter
    return 1
  fi
  if [[ ! "$directory" =~ ^/var/www/[^/]+/www$ ]] ||
    ! validate_site_name "$site_name" ||
    [[ ! -d "$selected_site_path" ]]; then
    printf -- "${MSG[composer.site.select]}\n" "$RED" "$WHITE"
    wait_for_enter
    return 1
  fi
  if ! canonical_directory="$(realpath -e -- "$directory" 2>/dev/null)" ||
    ! site_root_path="$(realpath -e -- "$selected_site_path" 2>/dev/null)"; then
    printf -- "${MSG[composer.site.path_failed]}\n" "${RED}${site_name}${WHITE}"
    wait_for_enter
    return 1
  fi
  if [[ ! "$canonical_directory" =~ ^/var/www/[^/]+/www$ ]] ||
    [[ "$site_root_path" != "$canonical_directory/"* ]]; then
    printf -- "${MSG[composer.site.outside]}\n" "$RED" "$WHITE"
    printf -- "${MSG[composer.site.user_directory]}\n" "${GREEN}${canonical_directory}${WHITE}"
    printf -- "${MSG[composer.site.path]}\n" "${GREEN}${site_root_path}${WHITE}"
    wait_for_enter
    return 1
  fi
  if ! document_root="$(rish_get_site_document_root "$site_name")"; then
    printf -- "${MSG[composer.site.root_failed]}\n" "${RED}${site_name}${WHITE}"
    wait_for_enter
    return 1
  fi
  if [[ "$document_root" != "$site_root_path" && "$document_root" != "$site_root_path/"* ]]; then
    printf -- "${MSG[composer.site.wrong_root]}\n" "$RED" "$WHITE"
    printf -- "${MSG[composer.site.selected]}\n" "${GREEN}${site_root_path}${WHITE}"
    printf 'DocumentRoot: %s\n' "${GREEN}${document_root}${WHITE}"
    wait_for_enter
    return 1
  fi
  if ! php_bin="$(get_site_php_bin "$site_name")"; then
    printf -- "${MSG[composer.site.php_failed]}\n" "${RED}${site_name}${WHITE}"
    wait_for_enter
    return 1
  fi
  if ! composer_php_bin_is_supported "$php_bin"; then
    printf -- "${MSG[composer.site.unavailable]}\n" "${RED}${site_name}${WHITE}"
    printf -- "${MSG[composer.site.php]}\n" "${YELLOW}${php_bin}${WHITE}"
    printf '%s\n' "${MSG[composer.site.php_required]}"
    printf '%s\n' "${MSG[composer.site.switch_php]}"
    wait_for_enter
    return 1
  fi
  if ! site_user="$(rish_get_site_user "$site_root_path")"; then
    printf -- "${MSG[composer.site.owner_failed]}\n" "${RED}${site_name}${WHITE}"
    wait_for_enter
    return 1
  fi
  site_home="$(getent passwd "$site_user" | awk -F: '{ print $6; exit }')"
  if [[ -z "$site_home" || ! -d "$site_home" ]]; then
    printf -- "${MSG[composer.site.home_failed]}\n" "${RED}${site_user}${WHITE}"
    wait_for_enter
    return 1
  fi
  if ! composer_binary_is_trusted; then
    printf -- "${MSG[composer.file_unavailable]}\n" "${RED}${RISH_COMPOSER_BIN}${WHITE}"
    printf '%s\n' "${MSG[composer.site.reinstall]}"
    wait_for_enter
    return 1
  fi

  if [[ -f "${site_root_path}/composer.json" ]]; then
    project_path="$site_root_path"
  elif [[ -f "${document_root}/composer.json" ]]; then
    project_path="$document_root"
  else
    printf -- "${MSG[composer.site.json_missing]}\n" "${YELLOW}composer.json${WHITE}"
    if [[ "$document_root" == "$site_root_path" ]]; then
      printf -- "${MSG[composer.site.checked]}\n" "${YELLOW}${site_root_path}${WHITE}"
    else
      printf -- "${MSG[composer.site.checked_both]}\n" "${YELLOW}${site_root_path}${WHITE}" "${YELLOW}${document_root}${WHITE}"
    fi
    wait_for_enter
    return 1
  fi
  if ! project_path="$(realpath -e -- "$project_path" 2>/dev/null)" ||
    [[ "$project_path" != "$site_root_path" && "$project_path" != "$site_root_path/"* ]]; then
    printf -- "${MSG[composer.site.project_outside]}\n" "$RED" "$WHITE"
    wait_for_enter
    return 1
  fi
  laravel_artisan="${project_path}/artisan"
  laravel_autoload="${project_path}/vendor/autoload.php"
  laravel_env="${project_path}/.env"
  if ! composer_version="$(get_composer_version "$php_bin")"; then
    printf -- "${MSG[composer.site.run_failed]}\n" "${RED}${php_bin}${WHITE}"
    wait_for_enter
    return 1
  fi
  if ! composer_version_is_supported "$composer_version"; then
    printf -- "${MSG[composer.unsupported_version]}\n" "$RED" "$WHITE" "${composer_version}"
    printf '%s\n' "${MSG[composer.site.reinstall]}"
    wait_for_enter
    return 1
  fi

  while true; do
    clear
    printf -- "${MSG[composer.site.title]}\n" "${GREEN}${site_name}${WHITE}"
    echo
    printf -- "${MSG[composer.site.project]}\n" "${GREEN}${project_path}${WHITE}"
    printf -- "${MSG[composer.site.owner]}\n" "${GREEN}${site_user}${WHITE}"
    printf -- "${MSG[composer.site.php]}\n" "${GREEN}${php_bin}${WHITE}"
    printf 'Composer: %s\n' "${GREEN}${composer_version}${WHITE}"
    if composer_is_local_server; then
      printf -- "${MSG[composer.site.local]}\n" "$YELLOW" "$WHITE"
    else
      printf -- "${MSG[composer.site.production]}\n" "$GREEN" "$WHITE"
    fi
    if [[ -f "$laravel_artisan" && ! -L "$laravel_artisan" ]]; then
      printf -- "${MSG[composer.laravel.detected]}\n" "$GREEN" "$WHITE"
      if [[ ! -f "$laravel_autoload" || -L "$laravel_autoload" ]]; then
        printf -- "${MSG[composer.laravel.no_dependencies]}\n" "$YELLOW" "$WHITE"
        printf '%s\n' "${MSG[composer.laravel.install_first]}"
      fi

      laravel_key_state=""
      if [[ ! -e "$laravel_env" && ! -L "$laravel_env" ]]; then
        printf -- "${MSG[composer.laravel.env_missing]}\n" "$YELLOW" "$WHITE"
      elif [[ ! -f "$laravel_env" || -L "$laravel_env" ]]; then
        printf -- "${MSG[composer.laravel.env_unsafe]}\n" "$RED" "$WHITE"
      elif ! laravel_key_state="$(get_laravel_app_key_state "$laravel_env")"; then
        printf -- "${MSG[composer.laravel.key_failed]}\n" "$RED" "$WHITE"
      elif [[ "$laravel_key_state" == "set" ]]; then
        printf -- "${MSG[composer.laravel.key_set]}\n" "$GREEN" "$WHITE"
      elif [[ "$laravel_key_state" == "empty" ]]; then
        printf -- "${MSG[composer.laravel.key_empty]}\n" "$YELLOW" "$WHITE"
      elif [[ "$laravel_key_state" == "missing" ]]; then
        printf -- "${MSG[composer.laravel.key_missing]}\n" "$YELLOW" "$WHITE"
      else
        printf -- "${MSG[composer.laravel.key_invalid]}\n" "$RED" "$WHITE"
      fi
    fi
    if [[ ! -f "${project_path}/composer.lock" ]]; then
      echo
      printf -- "${MSG[common.file_missing]}\n" "${YELLOW}composer.lock${WHITE}"
      if composer_is_local_server; then
        printf '%s\n' "${MSG[composer.site.create_lock]}"
      else
        printf '%s\n' "${MSG[composer.site.lock_required]}"
      fi
    fi
    echo

    menu_items=("${MSG[composer.menu.diagnose]}" "${MSG[composer.menu.validate]}")
    menu_actions=("diagnose" "validate")
    if composer_is_local_server; then
      if [[ -f "${project_path}/composer.lock" ]]; then
        menu_items+=("${MSG[composer.menu.install_dev]}")
      else
        menu_items+=("${MSG[composer.menu.install_create]}")
      fi
      menu_actions+=("install")
      menu_items+=("${MSG[composer.menu.update]}")
      menu_actions+=("update")
    elif [[ -f "${project_path}/composer.lock" ]]; then
      menu_items+=("${MSG[composer.menu.install_prod]}")
      menu_actions+=("install")
    fi
    menu_items+=("${MSG[composer.menu.autoload]}" "${MSG[composer.menu.outdated]}")
    menu_actions+=("dump-autoload" "outdated")
    if [[ -f "$laravel_artisan" && ! -L "$laravel_artisan" &&
      -f "$laravel_autoload" && ! -L "$laravel_autoload" ]]; then
      if [[ "$laravel_key_state" == "empty" ]]; then
        menu_items+=("${MSG[composer.menu.key_generate]}")
        menu_actions+=("laravel-key-generate")
      fi
      menu_items+=("${MSG[composer.menu.migrate]}")
      menu_actions+=("laravel-migrate")
    fi
    menu_items+=("${MSG[common.exit]}")
    menu_actions+=("exit")

    vertical_menu "current" 2 0 54 "${menu_items[@]}"
    choice=$?
    if (( choice == 255 )); then
      return 0
    fi
    action="${menu_actions[${choice}]}"

    echo
    case "$action" in
      diagnose)
        run_composer_for_site "$site_user" "$site_home" "$php_bin" "$project_path" \
          --no-interaction --no-plugins --no-scripts --version --no-ansi
        echo
        run_composer_for_site "$site_user" "$site_home" "$php_bin" "$project_path" \
          --no-interaction --no-plugins --no-scripts diagnose
        ;;
      validate)
        run_composer_for_site "$site_user" "$site_home" "$php_bin" "$project_path" \
          --no-interaction --no-plugins --no-scripts validate
        ;;
      install)
        if composer_is_local_server; then
          if [[ -f "${project_path}/composer.lock" ]]; then
            confirm_composer_project_action \
              "$site_user" "$site_home" "$php_bin" "$project_path" \
              "${MSG[composer.site.install_dev]}" \
              install --prefer-dist
          else
            confirm_composer_project_action \
              "$site_user" "$site_home" "$php_bin" "$project_path" \
              "${MSG[composer.site.create_lock]}" \
              install --prefer-dist
          fi
        else
          confirm_composer_project_action \
            "$site_user" "$site_home" "$php_bin" "$project_path" \
            "${MSG[composer.site.install_prod]}" \
            --no-interaction install --no-dev --prefer-dist --optimize-autoloader
        fi
        ;;
      update)
        if ! composer_is_local_server; then
          printf -- "${MSG[composer.site.update_forbidden]}\n" "$RED" "$WHITE"
        else
          confirm_composer_project_action \
            "$site_user" "$site_home" "$php_bin" "$project_path" \
            "${MSG[composer.site.update]}" \
            update --prefer-dist
        fi
        ;;
      dump-autoload)
        if composer_is_local_server; then
          confirm_composer_project_action \
            "$site_user" "$site_home" "$php_bin" "$project_path" \
            "${MSG[composer.site.autoload_dev]}" \
            dump-autoload
        else
          confirm_composer_project_action \
            "$site_user" "$site_home" "$php_bin" "$project_path" \
            "${MSG[composer.site.autoload_prod]}" \
            --no-interaction dump-autoload --no-dev --optimize
        fi
        ;;
      outdated)
        run_composer_for_site "$site_user" "$site_home" "$php_bin" "$project_path" \
          --no-interaction --no-plugins --no-scripts outdated --direct
        ;;
      laravel-key-generate)
        if [[ ! -f "$laravel_artisan" || -L "$laravel_artisan" ]]; then
          printf -- "${MSG[composer.laravel.artisan_unsafe]}\n" "$RED" "$WHITE"
        elif [[ ! -f "$laravel_autoload" || -L "$laravel_autoload" ]]; then
          printf -- "${MSG[composer.laravel.no_dependencies]}\n" "$RED" "$WHITE"
          printf '%s\n' "${MSG[composer.laravel.install_first]}"
        elif [[ ! -f "$laravel_env" || -L "$laravel_env" ]]; then
          printf -- "${MSG[composer.laravel.env_required]}\n" "${RED}${laravel_env}${WHITE}"
          printf '%s\n' "${MSG[composer.laravel.create_env]}"
        elif ! laravel_key_state="$(get_laravel_app_key_state "$laravel_env")"; then
          printf -- "${MSG[composer.laravel.key_read_failed]}\n" "${RED}${laravel_env}${WHITE}"
        elif [[ "$laravel_key_state" == "set" ]]; then
          printf -- "${MSG[composer.laravel.key_exists]}\n" "$YELLOW" "$WHITE"
          printf '%s\n' "${MSG[composer.laravel.no_overwrite]}"
        elif [[ "$laravel_key_state" == "missing" ]]; then
          printf -- "${MSG[composer.laravel.entry_missing]}\n" "${RED}${laravel_env}${WHITE}"
          printf '%s\n' "${MSG[composer.laravel.add_entry]}"
        elif [[ "$laravel_key_state" != "empty" ]]; then
          printf -- "${MSG[composer.laravel.entry_invalid]}\n" "${RED}${laravel_env}${WHITE}"
          printf '%s\n' "${MSG[composer.laravel.exact_entry]}"
        else
          confirm_site_command \
            "$site_user" "$site_home" "$php_bin" "$project_path" \
            "${MSG[composer.laravel.generate]}" \
            "${MSG[composer.laravel.generate_risk]}" \
            "$php_bin" "$laravel_artisan" key:generate
        fi
        ;;
      laravel-migrate)
        if [[ ! -f "$laravel_artisan" || -L "$laravel_artisan" ]]; then
          printf -- "${MSG[composer.laravel.artisan_unsafe]}\n" "$RED" "$WHITE"
        elif [[ ! -f "$laravel_autoload" || -L "$laravel_autoload" ]]; then
          printf -- "${MSG[composer.laravel.no_dependencies]}\n" "$RED" "$WHITE"
          printf '%s\n' "${MSG[composer.laravel.install_first]}"
        else
          confirm_site_command \
            "$site_user" "$site_home" "$php_bin" "$project_path" \
            "${MSG[composer.laravel.migrate]}" \
            "${MSG[composer.laravel.migrate_risk]}" \
            "$php_bin" "$laravel_artisan" migrate
        fi
        ;;
      *)
        return 0
        ;;
    esac
    echo
    wait_for_enter
  done
}

case "${1:-}" in
  status)
    print_composer_status
    ;;
  server-menu)
    server_menu
    ;;
  site-menu)
    shift
    site_menu "$@"
    ;;
  *)
    printf -- "${MSG[composer.usage]}\n" "$0" >&2
    exit 1
    ;;
esac
