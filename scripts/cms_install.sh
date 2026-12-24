#!/usr/bin/env bash

# Sourcing defines the API and legacy handlers without loading dependencies or
# opening menus. Operational handlers run in their own CLI process.

wait_for_enter() {
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
}

get_site_php_bin() {
  local conf_file
  local php_version

  for conf_file in \
    "/etc/httpd/conf.d/${site_name}.conf" \
    "/etc/httpd/conf.d/${site_name}-ssl.conf" \
    "/etc/httpd/conf.d/${site_name}-le-ssl.conf" \
    "/etc/httpd/conf.d/${site_name}-selectel-ssl.conf"; do
    [[ -f "$conf_file" ]] || continue

    php_version=$(grep -oE '/var/opt/remi/php[0-9]{2}/run/php-fpm/' "$conf_file" \
      | grep -oE 'php[0-9]{2}' \
      | head -n 1)
    if [[ -n "$php_version" && -x "/bin/${php_version}" ]]; then
      echo "/bin/${php_version}"
      return 0
    fi
  done

  return 1
}

get_site_user() {
  local path="$1"
  local user
  local credentials_file

  if [[ "$path" =~ ^/var/www/([^/]+)/www(/.*)?$ ]]; then
    user="${BASH_REMATCH[1]}"
  else
    return 1
  fi

  credentials_file="$(rish_credentials_file "$user")" || return 1
  if id -u "$user" > /dev/null 2>&1 && [[ -f "$credentials_file" && ! -L "$credentials_file" ]]; then
    echo "$user"
    return 0
  fi

  return 1
}

select_compatible_language_package() {
  local joomla_full_version="$1"
  local package_pattern="$2"
  local url
  local package_version
  shift 2

  while IFS= read -r url; do
    [[ "$url" =~ /ru-RU_joomla_lang_full_([0-9]+\.[0-9]+\.[0-9]+)v[0-9]+\.zip$ ]] || continue
    package_version="${BASH_REMATCH[1]}"

    if [[ "$(printf '%s\n%s\n' "$package_version" "$joomla_full_version" | sort -V | head -n 1)" == "$package_version" ]]; then
      echo "$url"
      return 0
    fi
  done < <(
    printf '%s\n' "$@" |
      grep -E "$package_pattern" |
      sort -Vr
  )

  return 1
}

install_joomla_language_package() (
  local package_url="$1" install_path="$2" site_user="$3" php_bin="$4"
  local package_name="${package_url##*/}" package_dir package_path

  if ! package_dir="$(mktemp -d -- /tmp/rish-joomla-lang.XXXXXX)"; then
    printf '%s\n' "${MSG[common.temp_dir_failed]}"
    exit 1
  fi
  trap 'rm -rf -- "$package_dir"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  # Joomla может удалить одноимённый файл в своём tmp_path.
  package_path="$package_dir/${package_dir##*/}.zip"
  printf -- "${MSG[cms_joomla.language_download]}\n" "$GREEN$package_name$WHITE"
  if ! curl -fsSL --connect-timeout 10 --max-time 60 --output "$package_path" -- "$package_url" ||
    [[ ! -s "$package_path" ]]; then
    printf -- "${MSG[cms_joomla.language_download_failed]}\n" "$RED$package_name$WHITE"
    exit 1
  fi

  # Joomla распаковывает архив рядом с ним. Владелец временной папки остаётся root.
  if ! chgrp -- "$site_user" "$package_path" "$package_dir" ||
    ! chmod 0640 -- "$package_path" || ! chmod 0770 -- "$package_dir"; then
    printf '%s\n' "${MSG[cms_joomla.language_prepare_failed]}"
    exit 1
  fi

  printf -- "${MSG[cms_joomla.language_install]}\n" "$GREEN$package_name$WHITE"
  if ! runuser -u "$site_user" -- "$php_bin" "$install_path/cli/joomla.php" extension:install \
    --path="$package_path"; then
    printf '%s\n' "${MSG[cms_joomla.language_failed]}"
    exit 1
  fi
)

joomla_public_install_available() {
  local root="${1:-$site_root_path}" public_path="${2:-$site_path}"
  local entry

  [[ ( "$public_path" == "$root" || "${public_path%/*}" == "$root" ) &&
    -d "$public_path" && ! -L "$root" && ! -L "$public_path" ]] || return 1
  entry="$(find "$root" -mindepth 1 ! -samefile "$public_path" -printf x -quit 2>/dev/null)" || return 1
  [[ -z "$entry" ]]
}

joomla_check_public_document_roots() {
  local conf_dir="$1" domain="$2" expected_root="$3" site_root="$4" config

  [[ -f "$conf_dir/$domain.conf" ]] || return 1
  for config in "$conf_dir"/*.conf; do
    [[ -f "$config" ]] || continue
    site_manager_render_document_root "$config" "$domain" "$expected_root" "$site_root" check || return 1
  done
}

joomla_switch_document_root_to_public() (
  # Контекст читается функциями менеджера сайтов.
  # shellcheck disable=SC2034
  local SM_DIRECTORY="$directory" SM_FILE_NAME="$folder"
  # Состояние установки передаётся между функциями установки и отката.
  # shellcheck disable=SC2034
  local joomla_rollback_dir="" joomla_staging_id=""

  if ! site_manager_resolve_context || ((!SM_SITE_AVAILABLE)) ||
    [[ "$SM_SITE_PATH" != "$site_root_path" ||
      "$(realpath -e -- "$SM_DOCUMENT_ROOT" 2>/dev/null)" != "$site_path" ]] ||
    ! joomla_public_install_available; then
    printf '%s\n' "${MSG[site.root.install_changed]}" >&2
    return 1
  fi
  site_manager_commit_document_root /etc/httpd/conf.d "$1" create \
    joomla_install_after_document_root_change joomla_finish_public_install
)

joomla_install_after_document_root_change() {
  local account_root="/var/www/$user"

  if [[ -L "$account_root" || "$(stat -c '%u' -- "$account_root")" != 0 ]] ||
    ! joomla_staging_id="$(stat -c '%d:%i' -- "$staging_path")" ||
    ! joomla_rollback_dir="$(mktemp -d -- "$account_root/.rish-joomla.XXXXXX")" ||
    [[ "$(stat -c '%d' -- "$joomla_rollback_dir")" != "${joomla_staging_id%%:*}" ||
      "$(stat -c '%d' -- "$install_path")" != "${joomla_staging_id%%:*}" ]]; then
    printf '%s\n' "${MSG[cms_joomla.rollback_failed]}" >&2
    return 1
  fi
  joomla_install_prepared_package "$@"
}

# Переменные установки доступны из install_joomla через область видимости Bash.
# shellcheck disable=SC2154
joomla_finish_public_install() {
  local status="$1" original="$joomla_rollback_dir/original" failed_package="$joomla_rollback_dir/joomla"

  [[ -n "$joomla_rollback_dir" ]] || return 0
  if ((status == 0)); then
    if ! rmdir -- "$original/$public_folder" "$original" "$joomla_rollback_dir"; then
      printf -- "${MSG[cms_joomla.original_kept]}\n" "$YELLOW$joomla_rollback_dir$WHITE" >&2
    fi
    return 0
  fi

  if [[ -d "$original" ]]; then
    if [[ -e "$install_path" || -L "$install_path" ]]; then
      if [[ -L "$install_path" || "$(stat -c '%d:%i' -- "$install_path")" != "$joomla_staging_id" ]] ||
        ! mv -T -- "$install_path" "$failed_package"; then
        printf -- "${MSG[cms_joomla.isolate_failed]}\n" "$YELLOW$original$WHITE" >&2
        return 1
      fi
      printf -- "${MSG[cms_joomla.incomplete_kept]}\n" "$YELLOW$failed_package$WHITE" >&2
    fi
    if ! mv -nT -- "$original" "$install_path" || [[ -e "$original" ]]; then
      printf -- "${MSG[cms_joomla.restore_failed]}\n" "$YELLOW$original$WHITE" >&2
      return 1
    fi
  fi
  if [[ ! -d "$failed_package" ]]; then
    rmdir -- "$joomla_rollback_dir" ||
      printf -- "${MSG[cms_joomla.temp_kept]}\n" "$YELLOW$joomla_rollback_dir$WHITE" >&2
  fi
}

# public_folder передаётся через область видимости install_joomla.
# shellcheck disable=SC2154
place_joomla_package() {
  local staging_path="$1" install_path="$2" user="$3"

  if [[ "$install_path" == "$site_path" ]]; then
    rm -rf -- "$site_path" && mv -- "$staging_path" "$site_path"
    return
  fi

  if [[ -n "${joomla_rollback_dir:-}" ]]; then
    local original="$joomla_rollback_dir/original"
    joomla_public_install_available && mv -T -- "$install_path" "$original" || return 1
    joomla_public_install_available "$original" "$original/$public_folder" || return 1
    mv -nT -- "$staging_path" "$install_path" &&
      [[ "$(stat -c '%d:%i' -- "$install_path")" == "$joomla_staging_id" ]]
    return
  fi

  # Replace only an empty site directory. mv -T refuses a non-empty destination.
  joomla_public_install_available && rmdir -- "$site_path" || return 1
  if mv -T -- "$staging_path" "$install_path"; then
    return 0
  fi
  runuser -u "$user" -- mkdir -m 755 -- "$site_path"
  return 1
}

cms_create_install_database() {
  local folder="$1" user="$2" db_exists="$3"

  if [[ -n "$db_exists" ]]; then
    if ! mariadb-admin -f -u root drop "${folder}"; then
      printf -- "${MSG[cms.drop_failed]}\n" "$RED$folder$WHITE"
      return 1
    fi
    printf -- "${MSG[cms.dropped]}\n" "$GREEN$folder$WHITE"
  fi
  if ! mariadb -u root -e "CREATE DATABASE \`${folder}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
    printf -- "${MSG[cms.create_failed]}\n" "$RED$folder$WHITE"
    return 1
  fi
  printf -- "${MSG[cms.created]}\n" "$GREEN$folder$WHITE"
  if ! mariadb -uroot -e "GRANT ALL PRIVILEGES ON \`${folder}\`.* TO '${user}'@'localhost'; FLUSH PRIVILEGES;"; then
    printf -- "${MSG[cms.grant_failed]}\n" "$RED$user$WHITE"
    return 1
  fi
  printf -- "${MSG[cms.granted]}\n" "$GREEN$user$WHITE"
}

# Параметры установки доступны из install_joomla через область видимости Bash.
# shellcheck disable=SC2154
joomla_install_prepared_package() {
  # Менеджер сайтов использует свои локальные переменные с теми же именами.
  local folder="$1" site_path="$2" site_root_path="$install_path"

  if [[ -n "$public_folder" ]]; then
    if ! cms_prepare_context "$directory" "$folder" ||
      [[ "$site_path" != "$install_path/$public_folder" ]] || ! joomla_public_install_available; then
      printf -- "${MSG[cms_joomla.expected_root]}\n" "$GREEN$install_path/$public_folder$WHITE"
      printf -- "${MSG[cms_joomla.only_empty]}\n" "$GREEN$public_folder$WHITE"
      return 1
    fi
    joomla_check_public_document_roots /etc/httpd/conf.d "$folder" "$site_path" "$site_root_path" || return 1
  fi

  cms_create_install_database "$folder" "$user" "$db_exists" || return 1

  if ! place_joomla_package "$staging_path" "$install_path" "$user"; then
    printf '%s\n' "${MSG[cms.replace_failed]}"
    return 1
  fi

  printf -- "${MSG[cms.admin]}\n" "$GREEN$admin_email$WHITE"
  if ! (
    cd "$install_path" &&
      runuser -u "$user" -- "$php_bin" installation/joomla.php install \
        --no-interaction \
        "${public_option[@]}" \
        --site-name="$site_name" \
        --admin-user="$admin_email" \
        --admin-username="$admin_email" \
        --admin-password="$admin_password" \
        --admin-email="$admin_email" \
        --db-type="mysqli" \
        --db-host="localhost" \
        --db-user="$user" \
        --db-pass="$db_password" \
        --db-name="$folder" \
        --db-encryption="0"
  ); then
    printf -- "${MSG[cms.install_failed]}\n" "${RED}Joomla$WHITE"
    return 1
  fi
}

install_joomla() {
  local install_path="$site_path"
  local canonical_site_root
  local -a downloads
  local -a joomlas
  local -a public_option=()
  local public_folder=""
  local choice
  local joomla_version
  local joomla_full_version
  local joomla_minor_version
  local user
  local cr
  local document_root_lock
  local admin_email
  local admin_password
  local db_password
  local db_exists
  local archive_name
  local archive_path
  local staging_path
  local releases_json
  local language_package_url
  local localisation_json
  local -a language_packages

  rish_load_messages cms_joomla || return 1

  if ! releases_json=$(curl -fsSL https://api.github.com/repos/joomla/joomla-cms/releases); then
    printf '%s\n' "${MSG[cms_joomla.releases_failed]}"
    wait_for_enter
    exit 1
  fi
  mapfile -t downloads < <(
    jq -r '.[].assets[]?.browser_download_url | strings | select(endswith("-Stable-Full_Package.tar.gz"))' <<< "$releases_json"
  )
  if (( ${#downloads[@]} == 0 )); then
    printf '%s\n' "${MSG[cms_joomla.no_releases]}"
    wait_for_enter
    exit 1
  fi
  printf '%s\n' "${MSG[cms_joomla.choose_version]}"
  joomlas=("${downloads[@]##*/}")
  vertical_menu "current" 2 0 30 "${joomlas[@]}"
  choice=$?
  if ((choice == 255 || choice >= ${#downloads[@]})); then
    printf '%s\n' "${MSG[common.no_changes]}"
    wait_for_enter
    return 0
  fi
  archive_name="${joomlas[choice]}"
  if [[ ! "$archive_name" =~ ^Joomla_([0-9]+\.[0-9]+\.[0-9]+)-Stable-Full_Package\.tar\.gz$ ]]; then
    printf '%s\n' "${MSG[cms_joomla.version_unknown]}"
    wait_for_enter
    exit 1
  fi
  joomla_full_version="${BASH_REMATCH[1]}"
  joomla_version=${joomla_full_version%%.*}
  joomla_minor_version=${joomla_full_version%.*}

  if ((joomla_version >= 5)); then
    if ! canonical_site_root="$(realpath -e -- "$site_root_path" 2>/dev/null)"; then
      printf -- "${MSG[cms_joomla.root_unknown]}\n" "$YELLOW$site_root_path$WHITE"
      wait_for_enter
      return 1
    fi

    if [[ "$site_path" != "$canonical_site_root" ]]; then
      if [[ "${site_path%/*}" != "$canonical_site_root" ]]; then
        printf -- "${MSG[cms_joomla.direct_child]}\n" "$YELLOW$site_path$WHITE"
        wait_for_enter
        return 1
      fi
      if ! joomla_public_install_available; then
        printf -- "${MSG[cms_joomla.only_empty]}\n" "$YELLOW$site_path$WHITE"
        printf '%s\n' "${MSG[cms_joomla.symlink]}"
        wait_for_enter
        return 1
      fi
      public_folder="${site_path##*/}"
    elif joomla_public_install_available; then
      printf '%s\n' "${MSG[cms_joomla.choose_method]}"
      vertical_menu current 2 0 40 "${MSG[cms_joomla.standard]}" "${MSG[cms_joomla.separate]}"
      case $? in
        0) ;;
        1)
          cr=0
          IFS= read -r -e -i "public" -p "${MSG[cms_joomla.folder_prompt]} " public_folder || cr=$?
          [[ "$cr" == 0 && -n "$public_folder" ]] || return 0
          ;;
        *) return 0 ;;
      esac
    fi
  fi

  if [[ -n "$public_folder" ]]; then
    source "${RISH_HOME}/scripts/site_manager.sh" || return 1
    # Joomla фильтрует значение --public-folder как HTML-строку.
    if ! site_manager_document_root_name_ok "$public_folder" || [[ "$public_folder" == *[\&\<\>]* ]]; then
      local invalid_folder
      printf -v invalid_folder '%q' "$public_folder"
      printf -- "${MSG[cms_joomla.invalid_folder]}\n" "$RED$invalid_folder$WHITE"
      wait_for_enter
      return 1
    fi
    install_path="$site_root_path"
    printf -- "${MSG[cms_joomla.public_folder]}\n" "$GREEN$install_path/$public_folder$WHITE"
    public_option=(--public-folder="$public_folder")
    # PHP считает строку «0» пустой, а Joomla допускает завершающий слеш.
    [[ "$public_folder" != 0 ]] || public_option=(--public-folder=0/)
  fi

  if [[ -z "$php_bin" ]]; then
    printf '%s\n' "${MSG[cms.php_unknown]}"
    wait_for_enter
    exit 1
  fi

  if ! user=$(get_site_user "$directory"); then
    printf '%s\n' "${MSG[cms.invalid_directory]}"
    wait_for_enter
    exit 1
  fi

  db_password="$(read_user_credential "$user" "MariaDB" "Password")"
  admin_email="$(read_user_credential "$user" "Default site administrator" "Login")"
  admin_password="$(read_user_credential "$user" "Default site administrator" "Password")"
  if [[ -z "$db_password" || -z "$admin_email" || -z "$admin_password" ]]; then
    printf -- "${MSG[cms.credentials_failed]}\n" "$RED$RISH_CREDENTIALS_DIR/$user$WHITE"
    wait_for_enter
    exit 1
  fi

  if ! cd "${directory}"; then
    printf -- "${MSG[cms.cd_failed]}\n" "$RED$directory$WHITE"
    wait_for_enter
    exit 1
  fi
  printf -- "${MSG[cms_joomla.installing]}\n" "$GREEN$joomla_full_version$WHITE"
  if [ -n "$(ls -A "${site_path}")" ]; then
    printf -- "${MSG[cms.remove_question]}\n" "$GREEN$site_path$WHITE"
    vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
    cr=$?
    if (( cr != 0 )); then
      printf '%s\n' "${MSG[cms.directory_unchanged]}"
      wait_for_enter
      exit
    fi
  fi

  if ! db_exists=$(mariadb -uroot -NBe "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${folder}'"); then
    printf -- "${MSG[cms.check_database]}\n" "$RED$folder$WHITE"
    wait_for_enter
    exit 1
  fi
  if [[ -z "$db_exists" ]]; then
    printf -- "${MSG[cms.create_question]}\n" "$GREEN$folder$WHITE"
    vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
    cr=$?
    if (( cr != 0 )); then
      printf '%s\n' "${MSG[cms.database_cancelled]}"
      wait_for_enter
      exit
    fi
  else
    printf -- "${MSG[cms.clear_question]}\n" "$GREEN$folder$WHITE"
    vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
    cr=$?
    if (( cr != 0 )); then
      printf '%s\n' "${MSG[cms.database_unchanged]}"
      wait_for_enter
      exit
    fi
  fi

  printf -- "${MSG[cms_joomla.download]}\n" "$GREEN$joomla_full_version$WHITE"
  if ! archive_path=$(mktemp "/tmp/rish-${archive_name}.XXXXXX"); then
    printf '%s\n' "${MSG[cms_joomla.temp_failed]}"
    wait_for_enter
    exit 1
  fi
  if ! wget -q --show-progress --progress=bar:force:noscroll \
    -O "$archive_path" "${downloads[${choice}]}"; then
    rm -f -- "$archive_path"
    printf -- "${MSG[cms_joomla.download_failed]}\n" "$RED$joomla_full_version$WHITE"
    wait_for_enter
    exit 1
  fi

  if compgen -G "${install_path}.rish-install.*" > /dev/null; then
    rm -f -- "$archive_path"
    printf '%s\n' "${MSG[cms.staging_found]}"
    printf '%s\n' "$install_path.rish-install.*"
    wait_for_enter
    exit 1
  fi
  if ! staging_path=$(mktemp -d "${install_path}.rish-install.XXXXXX") ||
    ! chmod 755 "$staging_path" ||
    ! tar xzf "$archive_path" -C "$staging_path"; then
    rm -f -- "$archive_path"
    rm -rf -- "$staging_path"
    printf '%s\n' "${MSG[cms_joomla.unpack_failed]}"
    wait_for_enter
    exit 1
  fi
  rm -f -- "$archive_path"

  # Учитываем пути, которые Joomla и RISH создают после распаковки.
  if [[ -n "$public_folder" &&
    ( -e "$staging_path/$public_folder" || -L "$staging_path/$public_folder" ||
      "$public_folder" == .htaccess || "$public_folder" == configuration.php || "$public_folder" == files ) ]]; then
    rm -rf -- "$staging_path"
    printf -- "${MSG[cms_joomla.folder_in_use]}\n" "$RED$public_folder$WHITE"
    wait_for_enter
    return 1
  fi
  if [[ ! -f "$staging_path/htaccess.txt" || ! -f "$staging_path/installation/joomla.php" ]] ||
    { [[ -n "$public_folder" ]] && ! mkdir -m 755 -- "$staging_path/$public_folder"; } ||
    ! mv -- "$staging_path/htaccess.txt" "$staging_path${public_folder:+/$public_folder}/.htaccess" ||
    ! chown -R "${user}:${user}" "$staging_path"; then
    rm -rf -- "$staging_path"
    printf '%s\n' "${MSG[cms_joomla.prepare_failed]}"
    wait_for_enter
    exit 1
  fi
  cr=0
  if [[ -n "$public_folder" && "$site_path" == "$install_path" ]]; then
    joomla_switch_document_root_to_public "$install_path/$public_folder" || cr=$?
  else
    (
      # Менеджер сайтов удерживает ту же блокировку, когда сам меняет DocumentRoot.
      if [[ -n "$public_folder" ]] &&
        ! { exec {document_root_lock}</etc/httpd/conf.d && flock -n "$document_root_lock"; }; then
        printf '%s\n' "${MSG[cms_joomla.lock_failed]}"
        exit 1
      fi
      joomla_install_prepared_package "$folder" "$site_path"
    ) || cr=$?
  fi
  if ((cr != 0)); then
    rm -rf -- "$staging_path"
    if ((cr == 2)); then
      printf '%s\n' "${MSG[cms_joomla.cancelled]}"
      wait_for_enter
      return 0
    fi
    wait_for_enter
    exit 1
  fi

  echo
  printf -- "${MSG[cms.installed]}\n" "${GREEN}Joomla$WHITE"
  echo
  printf '%s\n' "${MSG[cms_joomla.language_question]}"
  vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
  cr=$?
  if (( cr == 0 )); then
    if ! localisation_json=$(curl -fsSL https://api.github.com/repos/JPathRu/localisation/releases); then
      printf '%s\n' "${MSG[cms_joomla.language_list_failed]}"
      printf -- "${MSG[cms.main_success]}\n" "${GREEN}Joomla$WHITE"
      wait_for_enter
      return
    fi
    mapfile -t language_packages < <(
      jq -r '.[].assets[]?.browser_download_url | strings | select(contains("/ru-RU_joomla_lang_full_"))' <<< "$localisation_json"
    )
    language_package_url=$(select_compatible_language_package \
      "$joomla_full_version" \
      "ru-RU_joomla_lang_full_${joomla_full_version//./\\.}v[0-9]+\\.zip$" \
      "${language_packages[@]}")
    if [[ -z "$language_package_url" ]]; then
      language_package_url=$(select_compatible_language_package \
        "$joomla_full_version" \
        "ru-RU_joomla_lang_full_${joomla_minor_version//./\\.}\\.[0-9]+v[0-9]+\\.zip$" \
        "${language_packages[@]}")
    fi
    if [[ -z "$language_package_url" ]]; then
      language_package_url=$(select_compatible_language_package \
        "$joomla_full_version" \
        "ru-RU_joomla_lang_full_${joomla_version}\\.[0-9]+\\.[0-9]+v[0-9]+\\.zip$" \
        "${language_packages[@]}")
    fi
    if [[ -n "$language_package_url" ]]; then
      if ! install_joomla_language_package "$language_package_url" "$install_path" "$user" "$php_bin"; then
        printf -- "${MSG[cms.main_success]}\n" "${GREEN}Joomla$WHITE"
        wait_for_enter
        return
      fi
      printf '%s\n' "${MSG[cms_joomla.language_installed]}"
    else
      printf -- "${MSG[cms_joomla.language_missing]}\n" "$YELLOW$joomla_full_version$WHITE"
    fi
  fi
  wait_for_enter
}

cms_hotlist_sites_after() {
  local current_site="$1" config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
  local hotlist_file

  if [[ -n "${MC_PROFILE_ROOT:-}" && "$MC_PROFILE_ROOT" != "$HOME" ]]; then
    config_dir="${MC_PROFILE_ROOT%/}/.config"
  fi
  hotlist_file="$config_dir/mc/hotlist"
  [[ -f "$hotlist_file" && -r "$hotlist_file" ]] || return 1

  # Генератор hotlist записывает сайты в первую корневую группу.
  # Используем URL в порядке файла. MC экранирует кавычки в подписях.
  awk -v current_site="$current_site" '
    /^[[:space:]]*GROUP[[:space:]]/ {
      depth++
      next
    }
    /^[[:space:]]*ENDGROUP([[:space:]]|$)/ {
      if (depth == 1) {
        for (i = 1; i <= count; i++) print sites[i]
        exit
      }
      if (depth > 0) depth--
      next
    }
    depth == 1 {
      if (!sub(/^[[:space:]]*ENTRY[[:space:]]+"([^"\\]|\\.)*"[[:space:]]+URL[[:space:]]+"/, "") ||
          !sub(/".*$/, "") || $0 !~ /^\/var\/www\/[a-zA-Z_][a-zA-Z0-9_-]*\/www\/[a-z0-9.-]+\/*$/) next
      sub(/\/+$/, "")
      if (seen[$0]++) next
      if (found_current) sites[++count] = $0
      else if ($0 == current_site) found_current = 1
    }
  ' "$hotlist_file" 2>/dev/null
}

cms_prepare_joomla_update_context() {
  local path="$1" site_user

  [[ "$(realpath -e -- "$path" 2>/dev/null)" == "$path" ]] &&
    cms_prepare_context "${path%/*}" "${path##*/}" joomla_update &&
    ((site_has_joomla_cli)) &&
    site_user="$(get_site_user "$directory")" &&
    [[ "$(id -u "$site_user")" =~ ^[1-9][0-9]*$ ]]
}

cms_next_joomla_site() (
  local path

  while IFS= read -r path; do
    if cms_prepare_joomla_update_context "$path" >/dev/null 2>&1; then
      printf '%s\n' "$path"
      return 0
    fi
  done < <(cms_hotlist_sites_after "$directory/$folder")
  return 1
)

update_joomla_site() {
  local user="$1" check_output cr=0 timeout_seconds=30

  printf '%s\n' "${MSG[cms_joomla.check_updates]}"
  check_output=$(
    cd "$joomla_path" &&
      timeout "${timeout_seconds}s" runuser -u "$user" -- "$php_bin" cli/joomla.php core:check-updates --no-ansi 2>&1
  ) || cr=$?
  printf '%s\n' "$check_output"
  if ((cr == 124)); then
    printf -- "${MSG[cms_joomla.check_timeout]}\n" "$RED$timeout_seconds$WHITE"
    return 1
  elif ((cr != 0)); then
    printf '%s\n' "${MSG[cms_joomla.check_failed]}"
    return 1
  fi

  # Joomla CLI возвращает 0 и при отсутствии обновлений, и при отсутствии ссылки.
  # Ответы CLI не зависят от языка интерфейса RISH.
  case "$check_output" in
    *"You already have the latest Joomla version "*)
      printf '%s\n' "${MSG[cms_joomla.up_to_date]}"
      return 0
      ;;
    *"We cannot find an update URL"*)
      printf '%s\n' "${MSG[cms_joomla.no_update_url]}"
      return 1
      ;;
    *"New Joomla Version "*) ;;
    *)
      printf '%s\n' "${MSG[cms_joomla.check_failed]}"
      return 1
      ;;
  esac

  printf '%s\n' "${MSG[cms_joomla.updating]}"
  if ! run_joomla_cli "$user" core:update; then
    printf -- "${MSG[common.update_failed]}\n" "${RED}Joomla$WHITE"
    return 1
  fi
  printf '%s\n' "${MSG[cms_joomla.updated]}"
}

update_joomla() {
  local user next_site next_label choice

  rish_load_messages cms_joomla || return 1
  while true; do
    if ! user=$(get_site_user "$directory"); then
      printf '%s\n' "${MSG[cms.invalid_directory]}"
      break
    fi
    printf '%s\n' "${MSG[cms.backup_before_update]}"
    printf -- "${MSG[cms_joomla.update_confirm]}\n" "$YELLOW$site_name$WHITE"
    if ! vertical_menu current 2 0 5 "${MSG[common.continue]}" "${MSG[common.cancel]}"; then
      printf '%s\n' "${MSG[common.action_cancelled]}"
      wait_for_enter
      return 0
    fi

    update_joomla_site "$user" || break
    if ! next_site="$(cms_next_joomla_site)"; then
      vertical_menu current 2 0 5 "${MSG[common.finish]}" || :
      return 0
    fi

    printf -v next_label -- "${MSG[cms_joomla.next_site]}" "${next_site##*/}"
    choice=0
    vertical_menu current 2 0 5 "${MSG[common.finish]}" "$next_label" || choice=$?
    ((choice == 1)) || return 0
    if ! cms_prepare_joomla_update_context "$next_site" 2>/dev/null; then
      printf -- "${MSG[cms_joomla.next_unavailable]}\n" "$YELLOW${next_site##*/}$WHITE"
      break
    fi
    echo
  done
  wait_for_enter
  return 1
}

choose_joomla_extension_archive() {
  local dir="$RISH_HOME/joomla/extensions" item path label rows columns height width
  local offset=0 page_size=250 count choice scan_complete=0
  local -a files=() labels=() items

  printf -- "${MSG[cms_joomla.extensions_folder]}\n\n" "$YELLOW$dir$WHITE"
  if [[ -L "$RISH_HOME/joomla" || -L "$dir" ]] || ! (umask 077 && mkdir -p -- "$dir"); then
    printf -- "${MSG[common.directory_unavailable]}\n" "$RED$dir$WHITE"
    return 1
  fi

  read -r rows columns < <(stty size 2>/dev/null) || :
  [[ "$rows" =~ ^[1-9][0-9]*$ ]] || rows=24
  [[ "$columns" =~ ^[1-9][0-9]*$ ]] || columns=80
  height=$((rows > 10 ? rows - 10 : 1))
  width=$((columns > 20 ? columns - 10 : 10))
  while IFS= read -r -d '' item; do
    # Пустая запись завершает только успешно отсортированный список, в том числе пустой.
    if [[ -z "$item" ]]; then
      scan_complete=1
      break
    fi
    path="${item#* }"
    label="${path##*/}"
    label="${label//[[:cntrl:]]/ }"
    # vertical_menu распознаёт default= даже среди имён файлов.
    if [[ "$label" == default=* ]]; then label=" $label"; fi
    if ((${#label} > width)); then label="${label:0:width-1}…"; fi
    files+=("$path")
    labels+=("$label")
  done < <(
    set -o pipefail
    find "$dir" -maxdepth 1 -type f -iname '*.zip' -printf '%T@ %p\0' | LC_ALL=C sort -z -nr &&
      printf '\0'
  )

  if ((!scan_complete)); then
    printf -- "${MSG[cms_joomla.extensions_scan_failed]}\n" "$YELLOW$dir$WHITE"
    return 1
  fi
  if ((${#files[@]} == 0)); then
    printf '%s\n' "${MSG[cms_joomla.extensions_empty]}"
    wait_for_enter
    return 0
  fi
  printf '%s\n' "${MSG[cms_joomla.extensions_choose]}"
  # Индекс 255 зарезервирован для Esc. Остальные архивы доступны на следующих страницах.
  while true; do
    items=("${labels[@]:offset:page_size}")
    count=${#items[@]}
    if ((offset > 0)); then items+=("${MSG[common.previous_page]}"); fi
    if ((offset + count < ${#files[@]})); then items+=("${MSG[common.next_page]}"); fi
    choice=0
    vertical_menu current 2 "$height" 32 "${items[@]}" "${MSG[common.back]}" || choice=$?
    if ((choice < count)); then
      printf -v "$1" '%s' "${files[offset + choice]}"
      return 0
    elif ((choice >= ${#items[@]})); then
      return 0
    elif ((offset > 0 && choice == count)); then
      ((offset -= page_size))
    else
      ((offset += page_size))
    fi
  done
}

joomla_extension_version_key() {
  local version="${1,,}" rank
  local pattern='^v?([0-9]+([.][0-9]+)*)([._-]?(dev|alpha|a|beta|b|rc|pl|p)[._-]?([0-9]*))?$'
  [[ "$version" =~ $pattern ]] || return 1
  # У sort -V релиз без суффикса предшествует RC. Указываем стадию явно.
  case "${BASH_REMATCH[4]}" in
    dev) rank=0 ;;
    a|alpha) rank=1 ;;
    b|beta) rank=2 ;;
    rc) rank=3 ;;
    "") rank=4 ;;
    p|pl) rank=5 ;;
  esac
  # Убираем ведущие нули только в ключе сравнения, оставляя хотя бы одну цифру.
  printf '%s %s.%s\n' "${BASH_REMATCH[1]}" "$rank" "${BASH_REMATCH[5]:-0}" |
    sed -E 's/(^|\.)0+([0-9])/\1\2/g'
}

show_joomla_extension_info() (
  local archive="$1" audit="$RISH_HOME/scripts/joomla_extensions_audit.sh"
  local metadata type element folder client result message current candidate first
  local title="" version="" installed="" status=unknown color="$WHITE"
  local number='[vV]?[0-9][a-zA-Z0-9._+-]{0,63}'

  # shellcheck source=scripts/joomla_extensions_audit.sh
  if [[ -f "$audit" && ! -L "$RISH_HOME/joomla" && ! -L "${archive%/*}" && ! -L "$archive" && -f "$archive" ]] &&
    source "$audit" && metadata="$(joomla_extension_archive "$archive" 2>/dev/null)"; then
    IFS=$'\037' read -r title version type element folder client <<< "$metadata"
    # До подстановки заменяем NUL и LF на недопустимый CR, иначе Bash может их отбросить.
    if [[ -n "$type" ]] && result="$(
      set -o pipefail
      joomla_installed_extension_version "$joomla_path/configuration.php" "$type" "$element" "$folder" "$client" 2>/dev/null |
        head -c 128 | LC_ALL=C tr '\000\012' '\015'
    )"; then
      if [[ "$result" == missing ]]; then
        status=missing
      elif [[ "$result" =~ ^$number$ ]]; then
        installed="$result"
        if [[ "$installed" == "$version" ]]; then
          status=same
        elif current="$(joomla_extension_version_key "$installed")" &&
          candidate="$(joomla_extension_version_key "$version")" &&
          first="$(printf '%s\n' "$current" "$candidate" | LC_ALL=C sort -k1,1V -k2,2V | head -n 1)"; then
          case "$first" in
            "$current") [[ "$candidate" == "$current" ]] && status=same || status=update ;;
            "$candidate") status=downgrade ;;
          esac
        fi
      fi
    fi
  fi

  case "$status" in
    update) color="$GREEN"; message="${MSG[cms_joomla.extension_version_update]}" ;;
    same) color="$YELLOW"; message="${MSG[cms_joomla.extension_version_same]}" ;;
    downgrade) color="$RED"; message="${MSG[cms_joomla.extension_version_downgrade]}" ;;
    missing) message="${MSG[cms_joomla.extension_version_missing]}" ;;
    *) message="${MSG[cms_joomla.extension_version_unknown]}" ;;
  esac

  if [[ -n "$title" ]]; then
    printf -- "${MSG[cms_joomla.extension_name]}\n" "$GREEN$title$WHITE"
  fi
  if [[ -n "$installed" ]]; then
    printf -- "${MSG[cms_joomla.extension_current]}\n" "$installed"
  fi
  if [[ -n "$version" ]]; then
    printf -- "${MSG[cms_joomla.extension_archive]}\n" "$color$version$WHITE"
  fi
  printf '%s\n\n' "$message"
  # Код 2 означает, что версия в архиве уже установлена на сайте.
  if [[ "$status" == same ]]; then return 2; fi
  return 0
)

install_joomla_extension_package() (
  local user="$1" archive="$2" name="$3" checksum="$4" package_dir package_path copy_checksum
  local cli_output cli_status=0
  local success_pattern='\[OK\][[:space:]]+Extension[[:space:]]+installed[[:space:]]+successfully\.'

  if ! package_dir="$(mktemp -d -- /tmp/rish-joomla-ext.XXXXXX)"; then
    printf '%s\n' "${MSG[common.temp_dir_failed]}"
    exit 1
  fi
  trap 'rm -rf -- "$package_dir"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  # Joomla распаковывает ZIP рядом с ним и может удалить архив. Для каждого сайта своя копия.
  package_path="$package_dir/${package_dir##*/}.zip"
  if [[ -L "$RISH_HOME/joomla" || -L "${archive%/*}" || -L "$archive" || ! -f "$archive" ]]; then
    printf -- "${MSG[cms_joomla.extension_changed]}\n" "$YELLOW$name$WHITE"
    exit 1
  fi
  if ! install -m 0600 -o "$user" -- "$archive" "$package_path" ||
    ! copy_checksum="$(sha256sum < "$package_path")"; then
    printf -- "${MSG[cms_joomla.extension_prepare_failed]}\n" "$RED$name$WHITE"
    exit 1
  fi
  if [[ "$copy_checksum" != "$checksum" ]]; then
    printf -- "${MSG[cms_joomla.extension_changed]}\n" "$YELLOW$name$WHITE"
    exit 1
  fi
  # В группу сайта входит и apache. Оставляем доступ к каталогу 0700 только владельцу.
  if ! chown -- "$user" "$package_dir"; then
    printf -- "${MSG[cms_joomla.extension_prepare_failed]}\n" "$RED$name$WHITE"
    exit 1
  fi
  printf -- "${MSG[cms.installing]}\n" "$GREEN$name$WHITE"
  cli_output="$(run_joomla_cli "$user" extension:install --path="$package_path" --no-ansi 2>&1)" || cli_status=$?
  if [[ -n "$cli_output" ]]; then printf '%s\n' "$cli_output"; fi
  if ((cli_status != 0)); then
    printf -- "${MSG[cms.install_failed]}\n" "$RED$name$WHITE"
    exit 1
  fi
  # Joomla CLI может завершиться с кодом 0 до запуска команды, например при несовместимой версии PHP.
  if [[ ! "$cli_output" =~ $success_pattern ]]; then
    printf -- "${MSG[cms_joomla.extension_unconfirmed]}\n" "$YELLOW$name$WHITE"
    exit 1
  fi
)

install_joomla_extensions() {
  local archive="" name checksum user php_branch next_site next_label choice default_index version_status
  local -a actions

  rish_load_messages cms_joomla || return 1
  while true; do
    if ! user="$(get_site_user "$directory")" || [[ ! "$(id -u "$user")" =~ ^[1-9][0-9]*$ ]]; then
      printf '%s\n' "${MSG[cms.invalid_directory]}"
      break
    fi
    clear
    php_branch="${php_bin##*/php}"
    printf -- "${MSG[cms_joomla.extensions_title]}\n" "$GREEN$site_name$WHITE"
    printf -- "${MSG[cms_joomla.joomla_version]}\n" "$GREEN${joomla_version:-${MSG[site.unknown_version]}}$WHITE"
    printf -- "${MSG[cms_joomla.php_version]}\n\n" "$GREEN${php_branch:0:1}.${php_branch:1}$WHITE"
    if [[ -z "$archive" ]]; then
      choose_joomla_extension_archive archive || break
      [[ -n "$archive" ]] || return 0
      name="${archive##*/}"
      name="${name//[[:cntrl:]]/ }"
      if [[ -L "$archive" || ! -f "$archive" ]] || ! checksum="$(sha256sum < "$archive")"; then
        printf -- "${MSG[cms_joomla.extension_changed]}\n" "$YELLOW$name$WHITE"
        break
      fi
      echo
    fi

    version_status=0
    show_joomla_extension_info "$archive" || version_status=$?
    printf -- "${MSG[cms_joomla.extension_confirm]}\n" "$GREEN$name$WHITE" "$YELLOW$site_name$WHITE"
    actions=("${MSG[common.continue]}" "${MSG[common.cancel]}")
    default_index=0
    if ((version_status == 2)); then
      actions=("${MSG[common.continue]}" "${MSG[common.skip]}" "${MSG[common.cancel]}")
      default_index=1
    fi
    choice=0
    vertical_menu current 2 0 5 "default=$default_index" "${actions[@]}" || choice=$?
    if ((choice == 0)); then
      install_joomla_extension_package "$user" "$archive" "$name" "$checksum" || break
      printf -- "\n${MSG[cms_joomla.extension_installed]}\n" "$GREEN$name$WHITE" "$GREEN$site_name$WHITE"
    elif ((version_status != 2 || choice != 1)); then
      printf '%s\n' "${MSG[common.action_cancelled]}"
      wait_for_enter
      return 0
    fi

    actions=("${MSG[common.finish]}" "${MSG[cms_joomla.extension_another]}")
    default_index=0
    if next_site="$(cms_next_joomla_site)"; then
      printf -v next_label -- "${MSG[cms_joomla.next_site]}" "${next_site##*/}"
      actions+=("$next_label")
      default_index=2
    fi
    if ((choice == 1)); then
      # При пропуске сразу переходим к следующему сайту или завершаем.
      choice=$default_index
    else
      choice=0
      vertical_menu current 2 0 5 "default=$default_index" "${actions[@]}" || choice=$?
    fi
    case "$choice" in
      1) archive="" ;;
      2)
        if ! cms_prepare_joomla_update_context "$next_site" 2>/dev/null; then
          printf -- "${MSG[cms_joomla.extension_unavailable]}\n" "$YELLOW${next_site##*/}$WHITE"
          break
        fi
        ;;
      *) return 0 ;;
    esac
  done
  wait_for_enter
  return 1
}

joomla_config_value() {
  local name="$1"
  local config_file="${joomla_path}/configuration.php"

  sed -nE "s/^[[:space:]]*(public[[:space:]]+)?\\\$${name}[[:space:]]*=[[:space:]]*'([^']*)'.*/\\2/p" "$config_file" | head -n 1
}

joomla_user_count() {
  local db_name
  local db_prefix

  db_name=$(joomla_config_value "db")
  db_prefix=$(joomla_config_value "dbprefix")

  if [[ -z "$db_name" || -z "$db_prefix" ]]; then
    return 1
  fi
  if ! [[ "$db_prefix" =~ ^[A-Za-z0-9_]+$ ]]; then
    return 1
  fi

  mariadb "$db_name" -NBe "SELECT COUNT(*) FROM \`${db_prefix}users\`;" 2>/dev/null
}

run_joomla_cli() {
  local user="$1"
  shift

  (
    cd "$joomla_path" &&
      runuser -u "$user" -- "$php_bin" cli/joomla.php "$@"
  )
}

shell_quote_command() {
  local quoted=()
  local arg

  for arg in "$@"; do
    printf -v arg '%q' "$arg"
    quoted+=("$arg")
  done
  printf '%s' "${quoted[*]}"
}

joomla_command_failed() {
  printf -- "${MSG[common.command_failed]}\n" "$RED$1$WHITE"
}

show_joomla_users() {
  local user="$1" user_count="$2" choice=0

  if [[ ! "$user_count" =~ ^[0-9]+$ || "$user_count" -gt "$joomla_users_full_list_limit" ]]; then
    printf '%s\n' "${MSG[cms_joomla.all_confirm]}"
    vertical_menu current 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}" || choice=$?
    if ((choice != 1)); then
      printf '%s\n' "${MSG[cms_joomla.all_cancelled]}"
      return 0
    fi
  fi
  run_joomla_cli "$user" user:list || joomla_command_failed user:list
}

# В таблице Joomla одна запись начинается с ID. Заголовок и рамку не считаем.
# Без ограничения выводим только членов группы Super Users.
show_joomla_users_subset() {
  local user="$1" limit="${2:-0}"
  local -a status

  run_joomla_cli "$user" user:list |
    awk -v limit="$limit" '
      function is_super_user(groups) {
        # Groups — последний столбец. Имя пользователя может содержать Super Users.
        sub(/[[:space:]]+$/, "", groups)
        sub(/^.*[[:space:]][[:space:]]+/, "", groups)
        return tolower(groups) ~ /(^|, *)super users(,|$)/
      }
      /^[[:space:]]*[0-9]+[[:space:]]/ {
        rows++
        if (limit ? rows <= limit : is_super_user($0)) {
          if (!shown++) printf "%s", header
          print
        }
        next
      }
      !rows { header = header $0 ORS; next }
      /^[[:space:]-]+$/ && /-/ { footer = $0 }
      END {
        if (!shown) exit 1
        if (footer) print footer
      }
    '
  status=("${PIPESTATUS[@]}")
  if ((status[0] != 0 || status[1] > 1)); then
    joomla_command_failed user:list
  elif ((limit)); then
    printf -- "${MSG[cms_joomla.first_shown]}\n" "$GREEN$limit$WHITE"
  elif ((status[1] == 1)); then
    printf '%s\n' "${MSG[cms_joomla.no_super]}"
  fi
}

filter_joomla_users() {
  local user="$1" pattern
  local -a status

  printf -- "${MSG[cms_joomla.filter_prompt]}\n" "${GREEN}grep -i$WHITE"
  if ! read -r -e pattern || [[ -z "$pattern" ]]; then
    printf '%s\n' "${MSG[cms_joomla.filter_cancelled]}"
    return 0
  fi

  run_joomla_cli "$user" user:list | grep -i -- "$pattern"
  status=("${PIPESTATUS[@]}")
  if ((status[1] > 1)); then
    printf -- "${MSG[cms_joomla.filter_failed]}\n" "$YELLOW$pattern$WHITE"
  elif ((status[0] != 0)); then
    joomla_command_failed user:list
  elif ((status[1] == 1)); then
    printf -- "${MSG[cms_joomla.no_match]}\n" "$YELLOW$pattern$WHITE"
  fi
}

manage_joomla_users() {
  local user user_count choice action limit label
  local -a menu_items menu_actions

  rish_load_messages cms_joomla || return 1
  if ! user=$(get_site_user "$directory"); then
    printf '%s\n' "${MSG[cms.invalid_directory]}"
    wait_for_enter
    return 1
  fi

  while true; do
    clear
    printf -- "${MSG[cms_joomla.users_title]}\n" "$GREEN$site_name$WHITE"
    printf '%s %s\n' "${MSG[site.public_folder]}" "$GREEN$site_path$WHITE"
    if user_count=$(joomla_user_count) && [[ "$user_count" =~ ^[0-9]+$ ]]; then
      printf -- "${MSG[cms_joomla.users_count]}\n" "$GREEN$user_count$WHITE"
      if ((user_count > joomla_users_full_list_limit)); then
        printf -- "${MSG[cms_joomla.users_limit]}\n" "$YELLOW$joomla_users_full_list_limit$WHITE"
      fi
    else
      user_count=""
      printf '%s\n' "${MSG[cms_joomla.count_unknown]}"
    fi
    printf '\n%s\n' "${MSG[common.choose_action]}"

    menu_items=("${MSG[cms_joomla.show_all]}")
    menu_actions=(show_users)
    if ((user_count > 500)); then
      for limit in 200 1000; do
        printf -v label -- "${MSG[cms_joomla.show_first]}" "$limit"
        menu_items+=("$label")
        menu_actions+=("show_head_$limit")
      done
    fi
    menu_items+=(
      "${MSG[cms_joomla.show_super]}"
      "${MSG[cms_joomla.filter]}"
      "${MSG[cms_joomla.add_user]}"
      "${MSG[cms_joomla.reset_password]}"
      "${MSG[cms_joomla.delete_user]}"
      "${MSG[cms_joomla.add_to_group]}"
      "${MSG[cms_joomla.remove_from_group]}"
      "${MSG[common.exit]}"
    )
    menu_actions+=(
      show_super_users filter_users user:add user:reset-password user:delete
      user:addtogroup user:removefromgroup back
    )

    choice=0
    vertical_menu current 2 0 45 "${menu_items[@]}" || choice=$?
    action="${menu_actions[choice]:-back}"
    case "$action" in
      show_users) show_joomla_users "$user" "$user_count" ;;
      show_head_*) show_joomla_users_subset "$user" "${action#show_head_}" ;;
      show_super_users) show_joomla_users_subset "$user" ;;
      filter_users) filter_joomla_users "$user" ;;
      user:*) run_joomla_cli "$user" "$action" || joomla_command_failed "$action" ;;
      *) return 0 ;;
    esac
    wait_for_enter
  done
}

cms_install_site_url() {
  local domain="$1" scheme=http

  if [[ -f "/etc/httpd/conf.d/${domain}-ssl.conf" ||
    -f "/etc/httpd/conf.d/${domain}-le-ssl.conf" ||
    -f "/etc/httpd/conf.d/${domain}-selectel-ssl.conf" ]]; then
    scheme=https
  fi

  printf '%s://%s\n' "$scheme" "$domain"
}

# Установщики WordPress и OpenCart вызываются в отдельном процессе CMS.
# Учётные данные и результат проверки БД остаются в локальных переменных установщика.
cms_confirm_install() {
  local cancelled

  if ! user=$(get_site_user "$directory"); then
    printf '%s\n' "${MSG[cms.invalid_directory]}"
    wait_for_enter
    exit 1
  fi
  db_password="$(read_user_credential "$user" "MariaDB" "Password")"
  admin_email="$(read_user_credential "$user" "Default site administrator" "Login")"
  admin_password="$(read_user_credential "$user" "Default site administrator" "Password")"
  if [[ -z "$db_password" || -z "$admin_email" || -z "$admin_password" ]]; then
    printf -- "${MSG[cms.credentials_failed]}\n" "$RED$RISH_CREDENTIALS_DIR/$user$WHITE"
    wait_for_enter
    exit 1
  fi

  # При запуске через F2 текущей может быть сама заменяемая папка сайта.
  if ! cd -- "$directory"; then
    printf -- "${MSG[cms.cd_failed]}\n" "$RED$directory$WHITE"
    wait_for_enter
    exit 1
  fi
  if [[ -n "$(ls -A -- "$site_path")" ]]; then
    printf -- "${MSG[cms.remove_question]}\n" "$GREEN$site_path$WHITE"
    if ! vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
      printf '%s\n' "${MSG[cms.directory_unchanged]}"
      wait_for_enter
      exit 0
    fi
  fi

  if ! db_exists=$(mariadb -uroot -NBe "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${folder}'"); then
    printf -- "${MSG[cms.check_database]}\n" "$RED$folder$WHITE"
    wait_for_enter
    exit 1
  fi
  if [[ -z "$db_exists" ]]; then
    printf -- "${MSG[cms.create_question]}\n" "$GREEN$folder$WHITE"
    cancelled="${MSG[cms.database_cancelled]}"
  else
    printf -- "${MSG[cms.clear_question]}\n" "$GREEN$folder$WHITE"
    cancelled="${MSG[cms.database_unchanged]}"
  fi
  if ! vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    printf '%s\n' "$cancelled"
    wait_for_enter
    exit 0
  fi
}

cms_install_staged_files() {
  local staging_path="$1"

  if ! cms_create_install_database "$folder" "$user" "$db_exists"; then
    rm -rf -- "$staging_path"
    wait_for_enter
    exit 1
  fi
  if ! rm -rf -- "$site_path" || ! mv -- "$staging_path" "$site_path"; then
    rm -rf -- "$staging_path"
    printf '%s\n' "${MSG[cms.replace_failed]}"
    wait_for_enter
    exit 1
  fi
}

install_opencart() {
  local -a downloads=() opencarts=()
  local choice=0 archive_name archive_path package_path staging_path upload_path
  local releases_json tags_json tag url product version config template
  local site_url user db_password db_exists admin_email admin_password
  local admin_login=admin

  rish_load_messages cms_opencart || return 1
  if releases_json=$(curl -fsSL https://api.github.com/repos/opencart/opencart/releases); then
    mapfile -t downloads < <(
      jq -r '.[].assets[]?.browser_download_url | strings | select(test("/opencart-[34](\\.[0-9]+)+\\.zip$"))' <<< "$releases_json"
    )
    opencarts=("${downloads[@]##*/}")
  else
    printf -- "${MSG[cms_opencart.releases_failed]}\n" "${YELLOW}OpenCart$WHITE"
  fi
  if tags_json=$(curl -fsSL https://api.github.com/repos/19th19th/LiveStore/tags); then
    while IFS=$'\t' read -r tag url; do
      version="${tag#v}"
      [[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ && -n "$url" ]] || continue
      downloads=("$url" "${downloads[@]}")
      opencarts=("livestore-$version.zip" "${opencarts[@]}")
      break
    done < <(jq -r '.[] | [.name, .zipball_url] | @tsv' <<< "$tags_json")
  else
    printf -- "${MSG[cms_opencart.releases_failed]}\n" "${YELLOW}LiveStore$WHITE"
  fi
  if ((${#downloads[@]} == 0)); then
    printf '%s\n' "${MSG[cms_opencart.no_releases]}"
    wait_for_enter
    return 1
  fi

  printf '%s\n' "${MSG[cms_opencart.choose_version]}"
  vertical_menu current 2 0 30 "${opencarts[@]}" || choice=$?
  if ((choice == 255 || choice >= ${#downloads[@]})); then
    printf '%s\n' "${MSG[common.no_changes]}"
    wait_for_enter
    return 0
  fi
  archive_name="${opencarts[choice]}"
  product=OpenCart
  if [[ "$archive_name" == livestore-* ]]; then product=LiveStore; fi
  version="${archive_name#*-}"
  version="${version%.zip}"
  printf -- "${MSG[cms.installing]}\n" "$GREEN$product $version$WHITE"
  site_url="$(cms_install_site_url "$site_name")"
  cms_confirm_install

  if compgen -G "$site_path.rish-install.*" > /dev/null ||
    compgen -G "$site_path.rish-package.*" > /dev/null; then
    printf '%s\n' "${MSG[cms.staging_found]}" "$site_path.rish-install.*" "$site_path.rish-package.*"
    wait_for_enter
    return 1
  fi
  printf -- "${MSG[cms.download]}\n" "$GREEN$product $version$WHITE"
  if ! archive_path=$(mktemp "/tmp/rish-$archive_name.XXXXXX"); then
    printf -- "${MSG[cms.temp_failed]}\n" "$RED$product$WHITE"
    wait_for_enter
    return 1
  fi
  if ! wget -q --show-progress --progress=bar:force:noscroll \
    --timeout=20 --tries=2 --waitretry=2 \
    -O "$archive_path" "${downloads[choice]}"; then
    rm -f -- "$archive_path"
    printf -- "${MSG[cms.download_failed]}\n" "$RED$product $version$WHITE"
    wait_for_enter
    return 1
  fi
  if ! package_path=$(mktemp -d "$site_path.rish-package.XXXXXX") ||
    ! staging_path=$(mktemp -d "$site_path.rish-install.XXXXXX") ||
    ! chmod 755 "$package_path" "$staging_path" ||
    ! unzip -q "$archive_path" -d "$package_path"; then
    rm -f -- "$archive_path"
    rm -rf -- "$package_path" "$staging_path"
    printf -- "${MSG[cms_opencart.unpack_failed]}\n" "$RED$product$WHITE"
    wait_for_enter
    return 1
  fi
  rm -f -- "$archive_path"

  upload_path="$package_path/upload"
  if [[ ! -d "$upload_path" ]]; then
    upload_path=$(find "$package_path" -mindepth 1 -maxdepth 3 -type d -name upload -print -quit)
  fi
  # В OpenCart 3 и LiveStore отсутствие SQL-файла может завершить CLI с кодом 0.
  if [[ -z "$upload_path" || ! -s "$upload_path/index.php" || ! -s "$upload_path/install/cli_install.php" ||
    ( ! -s "$upload_path/install/opencart.sql" && ! -s "$upload_path/install/opencart-en-gb.sql" ) ]] ||
    ! cp -a "$upload_path/." "$staging_path"; then
    rm -rf -- "$package_path" "$staging_path"
    printf -- "${MSG[cms_opencart.prepare_failed]}\n" "$RED$product$WHITE"
    wait_for_enter
    return 1
  fi
  rm -rf -- "$package_path"
  for config in config.php admin/config.php; do
    template="$staging_path/${config%.php}-dist.php"
    if [[ -f "$template" ]]; then
      if ! cp -- "$template" "$staging_path/$config"; then
        rm -rf -- "$staging_path"
        printf -- "${MSG[cms_opencart.config_failed]}\n" "$RED$config$WHITE"
        wait_for_enter
        return 1
      fi
    elif [[ ! -f "$staging_path/$config" ]]; then
      rm -rf -- "$staging_path"
      printf -- "${MSG[cms_opencart.config_missing]}\n" "$RED$config$WHITE"
      wait_for_enter
      return 1
    fi
  done
  if ! chown -R "$user:$user" "$staging_path"; then
    rm -rf -- "$staging_path"
    printf -- "${MSG[cms_opencart.prepare_failed]}\n" "$RED$product$WHITE"
    wait_for_enter
    return 1
  fi

  cms_install_staged_files "$staging_path"
  if ! (
    cd "$site_path" &&
      runuser -u "$user" -- "$php_bin" install/cli_install.php install \
        --username "$admin_login" \
        --email "$admin_email" \
        --password "$admin_password" \
        --http_server "$site_url/" \
        --db_hostname localhost \
        --db_username "$user" \
        --db_password "$db_password" \
        --db_database "$folder"
  ) || ! grep -q DB_DATABASE "$site_path/config.php" || ! grep -q DB_DATABASE "$site_path/admin/config.php"; then
    printf -- "${MSG[cms.install_failed]}\n" "$RED$product$WHITE"
    wait_for_enter
    return 1
  fi
  if ! rm -rf -- "$site_path/install"; then
    printf '%s\n' "${MSG[cms_opencart.cleanup_failed]}"
    wait_for_enter
    return 1
  fi

  echo
  printf -- "${MSG[cms.installed]}\n" "$GREEN$product$WHITE"
  printf -- "${MSG[cms.admin]}\n" "$GREEN$admin_login$WHITE"
  wait_for_enter
}

install_wordpress() {
  local wp_cli="/usr/local/bin/wp" wp_cli_tmp staging_path
  local site_url user db_password db_exists admin_email admin_password

  rish_load_messages cms_wordpress || return 1
  site_url="$(cms_install_site_url "$site_name")"
  printf -- "${MSG[cms.installing]}\n" "${GREEN}WordPress$WHITE"
  cms_confirm_install

  if compgen -G "$site_path.rish-install.*" > /dev/null; then
    printf '%s\n' "${MSG[cms.staging_found]}" "$site_path.rish-install.*"
    wait_for_enter
    return 1
  fi
  if [[ ! -f "$wp_cli" ]]; then
    printf '%s\n' "${MSG[cms_wordpress.cli_download]}"
    if ! wp_cli_tmp=$(mktemp /tmp/rish-wp-cli.XXXXXX); then
      printf -- "${MSG[cms.temp_failed]}\n" "${RED}WP-CLI$WHITE"
      wait_for_enter
      return 1
    fi
    if ! curl -fsSL \
      https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
      -o "$wp_cli_tmp"; then
      rm -f -- "$wp_cli_tmp"
      printf -- "${MSG[cms.download_failed]}\n" "${RED}WP-CLI$WHITE"
      wait_for_enter
      return 1
    fi
    if [[ ! -s "$wp_cli_tmp" ]] || ! "$php_bin" "$wp_cli_tmp" --info > /dev/null; then
      rm -f -- "$wp_cli_tmp"
      printf '%s\n' "${MSG[cms_wordpress.cli_invalid]}"
      wait_for_enter
      return 1
    fi
    if ! install -m 755 "$wp_cli_tmp" "$wp_cli"; then
      rm -f -- "$wp_cli_tmp"
      printf -- "${MSG[cms_wordpress.cli_install_failed]}\n" "$RED$wp_cli$WHITE"
      wait_for_enter
      return 1
    fi
    rm -f -- "$wp_cli_tmp"
    printf '%s\n' "${MSG[cms_wordpress.cli_installed]}"
  elif ! "$php_bin" "$wp_cli" --info > /dev/null; then
    printf -- "${MSG[cms_wordpress.cli_incompatible]}\n" "$RED$php_bin$WHITE"
    wait_for_enter
    return 1
  fi

  if ! staging_path=$(mktemp -d "$site_path.rish-install.XXXXXX") ||
    ! chmod 755 "$staging_path" ||
    ! chown "$user:$user" "$staging_path"; then
    rm -rf -- "$staging_path"
    printf '%s\n' "${MSG[cms_wordpress.prepare_failed]}"
    wait_for_enter
    return 1
  fi
  printf -- "${MSG[cms.download]}\n" "${GREEN}WordPress$WHITE"
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" core download \
    --path="$staging_path"; then
    rm -rf -- "$staging_path"
    printf -- "${MSG[cms.download_failed]}\n" "${RED}WordPress$WHITE"
    wait_for_enter
    return 1
  fi
  if [[ ! -s "$staging_path/wp-load.php" || ! -s "$staging_path/wp-config-sample.php" ||
    ! -s "$staging_path/wp-admin/install.php" || ! -s "$staging_path/wp-includes/version.php" ]]; then
    rm -rf -- "$staging_path"
    printf '%s\n' "${MSG[cms_wordpress.incomplete]}"
    wait_for_enter
    return 1
  fi

  cms_install_staged_files "$staging_path"
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" config create \
    --path="$site_path" \
    --dbname="$folder" \
    --dbuser="$user" \
    --dbpass="$db_password" \
    --dbhost=localhost; then
    printf '%s\n' "${MSG[cms_wordpress.config_failed]}"
    wait_for_enter
    return 1
  fi
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" core install \
    --path="$site_path" \
    --url="$site_url" \
    --title="$site_name" \
    --admin_user="$admin_email" \
    --admin_password="$admin_password" \
    --admin_email="$admin_email" \
    --skip-email; then
    printf -- "${MSG[cms.install_failed]}\n" "${RED}WordPress$WHITE"
    wait_for_enter
    return 1
  fi
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" language core install ru_RU \
    --path="$site_path" \
    --activate; then
    printf '%s\n' "${MSG[cms_wordpress.language_failed]}"
    printf -- "${MSG[cms.main_success]}\n" "${GREEN}WordPress$WHITE"
  else
    printf -- "\n${MSG[cms.installed]}\n" "${GREEN}WordPress$WHITE"
  fi
  printf -- "${MSG[cms.admin]}\n" "$GREEN$admin_email$WHITE"
  wait_for_enter
}

install_phpmyadmin() {
  bash /root/rish/scripts/phpmyadmin_install.sh "$folder" "$directory" "$site_path"
}

audit_joomla_extensions() {
  local site_user=""

  if ! site_user=$(get_site_user "$directory"); then
    site_user=""
  fi

  bash /root/rish/scripts/joomla_extensions_audit.sh \
    "$joomla_path" "$site_name" "$joomla_version" "$php_bin" "$site_user"
}

run_manual_joomla_cli_command() {
  local user command_line full_command cron_command
  local -a command_args

  rish_load_messages cms_joomla || return 1
  if ! user=$(get_site_user "$directory"); then
    printf '%s\n' "${MSG[cms.invalid_directory]}"
    wait_for_enter
    return 1
  fi

  run_joomla_cli "$user" list || joomla_command_failed list
  while true; do
    printf -- "\n${MSG[cms_joomla.cli_help]}\n" "${GREEN}php cli/joomla.php$WHITE"
    printf -- "${MSG[cms_joomla.cli_example]}\n" "${GREEN}user:list$WHITE"
    printf '%s\n\n%s\n' "${MSG[cms_joomla.cli_quotes]}" "${MSG[cms_joomla.cli_prompt]}"
    read -r -e command_line || return 0
    read -r -a command_args <<< "$command_line"
    ((${#command_args[@]})) || return 0

    full_command="cd $(shell_quote_command "$joomla_path") && $(shell_quote_command runuser -u "$user" -- "$php_bin" cli/joomla.php "${command_args[@]}")"
    cron_command="cd $(shell_quote_command "$joomla_path") && $(shell_quote_command "$php_bin" cli/joomla.php "${command_args[@]}")"
    # CRON обрабатывает проценты до передачи команды оболочке.
    cron_command="${cron_command//%/\\%}"
    echo
    run_joomla_cli "$user" "${command_args[@]}" || joomla_command_failed "${command_args[0]}"
    printf '\n%s\n%s\n\n' "${MSG[cms_joomla.cli_root]}" "$full_command"
    printf -- "${MSG[cms_joomla.cli_cron]}\n" "$GREEN$user$WHITE"
    printf '%s\n' "$cron_command"
  done
}

dir_is_phpmyadmin() {
  local target="$1"

  [[ -f "${target}/README" && -f "${target}/config.sample.inc.php" ]]
}

phpmyadmin_version() {
  local target="$1"
  local version

  version="$(sed -n 's/^Version \(.*\)$/\1/p' "${target}/README" | head -n 1)"
  if [[ -n "$version" ]]; then
    printf '%s' "$version"
  else
    printf '%s' "${MSG[site.unknown_version]}"
  fi
}

detect_phpmyadmin_installations() {
  local candidate
  local relative_path
  local version

  while IFS= read -r candidate; do
    candidate="${candidate%/config.sample.inc.php}"
    dir_is_phpmyadmin "$candidate" || continue

    if [[ "$candidate" == "$site_path" ]]; then
      relative_path="${MSG[common.site_root]}"
    else
      relative_path="${candidate#"$site_path"/}"
    fi

    version="$(phpmyadmin_version "$candidate")"
    site_phpmyadmin_version="$version"
    site_phpmyadmin_path="$relative_path"
    return 0
  done < <(
    find "$site_path" \
      -maxdepth 4 \
      \( -path "${site_path}/cache" -o \
         -path "${site_path}/tmp" -o \
         -path "${site_path}/administrator/cache" -o \
         -path "${site_path}/vendor" -o \
         -path "${site_path}/node_modules" -o \
         -path "${site_path}/wp-content/uploads" \) -prune -o \
      -type f -name config.sample.inc.php -print 2>/dev/null
  )
  return 1
}

fix_joomla_site_configuration() {
  local config_path="${joomla_path:-$site_path}" rc=0

  rish_load_messages joomla_configuration || return 1
  if [[ ! -f "$config_path/configuration.php" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$RED$config_path/configuration.php$WHITE"
    wait_for_enter
    return 1
  fi

  printf '\n%s\n' "${MSG[joomla_configuration.detected]}"
  printf -- "${MSG[joomla_configuration.confirm]}\n" "${GREEN}configuration.php$WHITE"
  if vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    fix_joomla_configuration "${config_path%/*}" "${config_path##*/}" "$folder" || rc=$?
  else
    printf -- "${MSG[joomla_configuration.unchanged]}\n" "${GREEN}configuration.php$WHITE"
  fi
  wait_for_enter
  return "$rc"
}

cms_initialize_runtime() {
  if [[ -z "${RISH_HOME:-}" ]]; then
    RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  fi
  export RISH_HOME
  GREEN=$'\033[0;32m'
  RED=$'\033[0;31m'
  YELLOW=$'\033[0;33m'
  WHITE=$'\033[0m'
  source "${RISH_HOME}/windows.sh" || return 1
  source "${RISH_HOME}/scripts/site_helpers.sh" || return 1
}

cms_prepare_context() {
  local canonical_directory document_root canonical_root
  local manifest="administrator/manifests/files/joomla.xml"

  directory="${1:-}"
  directory="${directory%/}"
  folder="${2:-}"
  site_root_path="${directory}/${folder}"
  site_path=""
  joomla_path=""
  site_name="$folder"
  site_cms=""
  joomla_version=""
  site_is_joomla=0
  site_has_joomla_cli=0
  site_supports_joomla_user_cli=0
  site_phpmyadmin_path=""
  site_phpmyadmin_version=""
  joomla_users_full_list_limit=200
  php_bin=""

  if [[ -z "$directory" || -z "$folder" || "$folder" == "." || "$folder" == ".." || ! -d "$site_root_path" ]]; then
    printf '%s\n' "${MSG[cms.choose_site]}" >&2
    return 1
  fi
  if ! validate_site_name "$site_name"; then
    printf -- "${MSG[cms.invalid_domain]}\n" "$RED$site_name$WHITE" >&2
    return 1
  fi
  if [[ ! -f "/etc/httpd/conf.d/${site_name}.conf" ]]; then
    printf -- "${MSG[cms.no_vhost]}\n" "$YELLOW$site_name$WHITE" >&2
    return 1
  fi
  if ! canonical_directory="$(realpath -e -- "$directory" 2>/dev/null)" ||
    ! canonical_root="$(realpath -e -- "$site_root_path" 2>/dev/null)"; then
    printf '%s\n' "${MSG[site.context.selected]}" >&2
    return 1
  fi
  if [[ "$canonical_root" != "$canonical_directory/"* ]]; then
    printf '%s\n' "${MSG[cms.outside]}" >&2
    return 1
  fi
  document_root="$(rish_read_vhost_document_roots "$site_name" --inherit "/etc/httpd/conf.d/${site_name}.conf")" || document_root=""
  document_root="${document_root%%$'\n'*}"
  if [[ "$document_root" != /* ]] ||
    ! site_path="$(realpath -e -- "$document_root" 2>/dev/null)" || [[ ! -d "$site_path" ]]; then
    printf -- "${MSG[cms.root_unknown]}\n" "$YELLOW$site_name$WHITE" >&2
    return 1
  fi
  if [[ "$site_path" != "$canonical_root" && "$site_path" != "$canonical_root/"* ]]; then
    printf '%s\n' "${MSG[site.context.document_root]}" >&2
    return 1
  fi
  php_bin="$(get_site_php_bin)" || php_bin=""
  if [[ -z "$php_bin" ]]; then
    printf '%s\n' "${MSG[cms.php_unknown]}" >&2
    return 1
  fi

  if [[ -f "$site_path/configuration.php" && -f "$site_path/$manifest" ]]; then
    joomla_path="$site_path"
  elif [[ "$site_path" != "$canonical_root" &&
    -f "$site_path/index.php" && -f "$site_path/defines.php" &&
    -f "$canonical_root/configuration.php" && -f "$canonical_root/$manifest" ]]; then
    joomla_path="$canonical_root"
  fi

  if [[ -n "$joomla_path" ]]; then
    site_is_joomla=1
    joomla_version=$(
      sed -nE 's@.*<version>[[:space:]]*([0-9]+(\.[0-9]+)+)[[:space:]]*</version>.*@\1@p' \
        "$joomla_path/$manifest" |
        head -n 1
    )
    if [[ -n "$joomla_version" ]]; then
      site_cms="Joomla ${joomla_version}"
    else
      site_cms="Joomla"
    fi
    if [[ -f "${joomla_path}/cli/joomla.php" ]]; then
      site_has_joomla_cli=1
    fi
    if [[ "$joomla_version" =~ ^[56]\. ]]; then
      site_supports_joomla_user_cli=1
    fi
  fi
  if [[ "${3:-}" != joomla_update ]]; then
    detect_phpmyadmin_installations || true
  fi
  return 0
}

cms_build_actions() {
  local first_entry token

  CMS_ACTION_TOKENS=()
  if ((site_is_joomla == 1)); then
    CMS_ACTION_TOKENS+=(audit_joomla_extensions)
    if ((site_has_joomla_cli == 1)); then
      CMS_ACTION_TOKENS+=(install_joomla_extensions update_joomla)
      if ((site_supports_joomla_user_cli == 1)); then
        CMS_ACTION_TOKENS+=(manage_joomla_users)
      fi
      CMS_ACTION_TOKENS+=(run_manual_joomla_cli_command)
    fi
  fi
  if [[ -f "${joomla_path:-$site_path}/configuration.php" ]]; then
    CMS_ACTION_TOKENS+=(fix_joomla_site_configuration)
  fi
  if first_entry="$(find "$site_path" -mindepth 1 -maxdepth 1 -printf x -quit 2>/dev/null)" &&
    [[ -z "$first_entry" ]]; then
    CMS_ACTION_TOKENS+=(install_joomla install_wordpress install_opencart)
  fi
  CMS_ACTION_TOKENS+=(install_phpmyadmin)

  CMS_ACTION_LABELS=()
  for token in "${CMS_ACTION_TOKENS[@]}"; do
    CMS_ACTION_LABELS+=("${MSG[site.cms.$token]}")
  done
}

cms_describe() {
  local index

  cms_prepare_context "${1:-}" "${2:-}" || return 1
  cms_build_actions
  printf '%s\0' rish-cms-v1 "$site_path" "$php_bin" "$site_cms" \
    "$site_phpmyadmin_version" "$site_phpmyadmin_path"
  for index in "${!CMS_ACTION_TOKENS[@]}"; do
    printf '%s\0%s\0' "${CMS_ACTION_TOKENS[$index]}" "${CMS_ACTION_LABELS[$index]}"
  done
}

cms_dispatch_action() {
  local action="${1:-}" token allowed=0

  cms_prepare_context "${2:-}" "${3:-}" || return 1
  cms_build_actions
  for token in "${CMS_ACTION_TOKENS[@]}"; do
    if [[ "$action" == "$token" ]]; then
      allowed=1
      break
    fi
  done
  if ((allowed == 0)); then
    printf -- "${MSG[cms.unavailable]}\n" "$YELLOW$action$WHITE" >&2
    return 1
  fi
  case "$action" in
    audit_joomla_extensions) audit_joomla_extensions ;;
    install_joomla_extensions) install_joomla_extensions ;;
    update_joomla) update_joomla ;;
    manage_joomla_users) manage_joomla_users ;;
    run_manual_joomla_cli_command) run_manual_joomla_cli_command ;;
    fix_joomla_site_configuration) fix_joomla_site_configuration ;;
    install_joomla) install_joomla ;;
    install_wordpress) install_wordpress ;;
    install_opencart) install_opencart ;;
    install_phpmyadmin) install_phpmyadmin ;;
    *) return 1 ;;
  esac
}

cms_print_info() {
  printf -- "${MSG[cms.title]}\n" "$GREEN$site_name$WHITE"
  echo
  printf '%s %s\n' "${MSG[site.public_folder]}" "$GREEN$site_path$WHITE"
  printf '%s %s\n' "${MSG[site.php]}" "$GREEN$php_bin$WHITE"
  if [[ -n "$site_cms" ]]; then
    printf '%s %s\n' "${MSG[site.cms]}" "$GREEN$site_cms$WHITE"
  fi
  if [[ -n "$site_phpmyadmin_version" ]]; then
    printf -- "${MSG[site.phpmyadmin]}\n" "$GREEN$site_phpmyadmin_version$WHITE" "$site_phpmyadmin_path"
  fi
}

cms_usage() {
  printf -- "${MSG[cms.usage]}\n" "${BASH_SOURCE[0]}" >&2
}

cms_main() {
  local choice action selected_directory selected_name RISH_LANG=ru

  cms_initialize_runtime || return 1
  # Keep stdout reserved for the NUL-delimited records in --describe mode.
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" >/dev/null || return 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" >/dev/null || return 1
  rish_load_messages common >/dev/null || return 1
  rish_load_messages site_manager >/dev/null || return 1
  rish_load_messages cms >/dev/null || return 1

  case "${1:-}" in
    --describe)
      (($# == 3)) || { cms_usage; return 2; }
      cms_describe "$2" "$3"
      return $?
      ;;
    --action)
      (($# == 4)) || { cms_usage; return 2; }
      cms_dispatch_action "$2" "$3" "$4"
      return $?
      ;;
  esac
  if (($# != 2)); then
    cms_usage
    return 2
  fi
  selected_directory="$1"
  selected_name="$2"
  if ! cms_prepare_context "$selected_directory" "$selected_name"; then
    if declare -F vertical_menu >/dev/null 2>&1; then
      wait_for_enter
    fi
    return 1
  fi
  clear
  cms_print_info
  echo
  printf '%s\n' "${MSG[common.choose_action]}"
  cms_build_actions
  vertical_menu "current" 2 0 30 "${CMS_ACTION_LABELS[@]}" "${MSG[common.exit]}"
  choice=$?
  if ((choice == 255 || choice >= ${#CMS_ACTION_TOKENS[@]})); then
    printf '%s\n' "${MSG[common.no_changes]}"
    wait_for_enter
    return 0
  fi
  action="${CMS_ACTION_TOKENS[$choice]}"
  cms_dispatch_action "$action" "$selected_directory" "$selected_name"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cms_main "$@"
fi
