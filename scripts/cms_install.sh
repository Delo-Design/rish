#!/usr/bin/env bash

# Sourcing defines the API and legacy handlers without loading dependencies or
# opening menus. Operational handlers run in their own CLI process.

wait_for_enter() {
  vertical_menu "current" 2 0 5 "Нажмите Enter"
}

get_site_php_bin() {
  local conf_file
  local php_version

  for conf_file in \
    "/etc/httpd/conf.d/${site_name}.conf" \
    "/etc/httpd/conf.d/${site_name}-ssl.conf" \
    "/etc/httpd/conf.d/${site_name}-le-ssl.conf"; do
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
    package_version=$( echo "$url" | sed -n 's@.*/ru-RU_joomla_lang_full_\([0-9]\+\.[0-9]\+\.[0-9]\+\)v[0-9]\+\.zip$@\1@p' )
    [[ -n "$package_version" ]] || continue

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
    echo "Не удалось создать временную папку для пакета локализации."
    exit 1
  fi
  trap 'rm -rf -- "$package_dir"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  # Joomla может удалить одноимённый файл в своём tmp_path.
  package_path="$package_dir/${package_dir##*/}.zip"
  printf 'Скачиваем пакет локализации %b%s%b...\n' "$GREEN" "$package_name" "$WHITE"
  if ! curl -fsSL --connect-timeout 10 --max-time 60 --output "$package_path" -- "$package_url" ||
    [[ ! -s "$package_path" ]]; then
    printf 'Не удалось скачать пакет локализации %b%s%b.\n' "$RED" "$package_name" "$WHITE"
    exit 1
  fi

  # Joomla распаковывает архив рядом с ним. Владелец временной папки остаётся root.
  if ! chgrp -- "$site_user" "$package_path" "$package_dir" ||
    ! chmod 0640 -- "$package_path" || ! chmod 0770 -- "$package_dir"; then
    echo "Не удалось подготовить скачанный пакет локализации для Joomla."
    exit 1
  fi

  printf 'Устанавливаем скачанный пакет %b%s%b...\n' "$GREEN" "$package_name" "$WHITE"
  if ! runuser -u "$site_user" -- "$php_bin" "$install_path/cli/joomla.php" extension:install \
    --path="$package_path"; then
    printf 'Не удалось установить %bрусскую локализацию%b.\n' "$RED" "$WHITE"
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
    echo "Папка сайта или DocumentRoot изменились. Запустите установку заново." >&2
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
    echo "Не удалось подготовить закрытую папку для отката на той же файловой системе." >&2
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
      printf 'Исходная папка сохранена в %b%s%b.\n' "$YELLOW" "$joomla_rollback_dir" "$WHITE" >&2
    fi
    return 0
  fi

  if [[ -d "$original" ]]; then
    if [[ -e "$install_path" || -L "$install_path" ]]; then
      if [[ -L "$install_path" || "$(stat -c '%d:%i' -- "$install_path")" != "$joomla_staging_id" ]] ||
        ! mv -T -- "$install_path" "$failed_package"; then
        printf 'Не удалось изолировать файлы установки. Исходная папка сохранена в %b%s%b.\n' \
          "$YELLOW" "$original" "$WHITE" >&2
        return 1
      fi
      printf 'Файлы незавершённой установки сохранены в %b%s%b.\n' "$YELLOW" "$failed_package" "$WHITE" >&2
    fi
    if ! mv -nT -- "$original" "$install_path" || [[ -e "$original" ]]; then
      printf 'Не удалось вернуть исходную папку сайта из %b%s%b.\n' "$YELLOW" "$original" "$WHITE" >&2
      return 1
    fi
  fi
  if [[ ! -d "$failed_package" ]]; then
    rmdir -- "$joomla_rollback_dir" ||
      printf 'Временная папка сохранена в %b%s%b.\n' "$YELLOW" "$joomla_rollback_dir" "$WHITE" >&2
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

# Параметры установки доступны из install_joomla через область видимости Bash.
# shellcheck disable=SC2154
joomla_install_prepared_package() {
  # Менеджер сайтов использует свои локальные переменные с теми же именами.
  local folder="$1" site_path="$2" site_root_path="$install_path"

  if [[ -n "$public_folder" ]]; then
    if ! cms_prepare_context "$directory" "$folder" ||
      [[ "$site_path" != "$install_path/$public_folder" ]] || ! joomla_public_install_available; then
      printf 'DocumentRoot должен указывать на %b%s%b.\n' "$GREEN" "$install_path/$public_folder" "$WHITE"
      printf 'В папке сайта должен быть только пустой каталог %b%s%b.\n' "$GREEN" "$public_folder" "$WHITE"
      return 1
    fi
    joomla_check_public_document_roots /etc/httpd/conf.d "$folder" "$site_path" "$site_root_path" || return 1
  fi

  if [[ -n "$db_exists" ]]; then
    if ! mariadb-admin -f -u root drop "${folder}"; then
      echo -e "При удалении базы данных ${RED}${folder}${WHITE} произошли ${RED}ошибки${WHITE}"
      return 1
    fi
    echo -e "База данных ${GREEN}${folder}${WHITE} удалена"
  fi
  if ! mariadb -u root -e "CREATE DATABASE \`${folder}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
    echo -e "Не удалось создать базу данных ${RED}${folder}${WHITE}."
    return 1
  fi
  echo -e "База mysql с именем ${GREEN}${folder}${WHITE} создана"
  if ! mariadb -uroot -e "GRANT ALL PRIVILEGES ON \`${folder}\`.* TO '${user}'@'localhost'; FLUSH PRIVILEGES;"; then
    echo -e "Не удалось выдать права на базу данных пользователю ${RED}${user}${WHITE}."
    return 1
  fi
  echo -e "Права на базу выданы пользователю ${GREEN}${user}${WHITE}"

  if ! place_joomla_package "$staging_path" "$install_path" "$user"; then
    echo -e "Не удалось заменить ${RED}файлы сайта${WHITE}."
    echo "База данных уже была пересоздана."
    return 1
  fi

  echo -e "Будет использована учетная запись ${GREEN}${admin_email}${WHITE}"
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
    echo -e "Установка Joomla завершилась с ${RED}ошибкой${WHITE}."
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

  if ! releases_json=$(curl -fsSL https://api.github.com/repos/joomla/joomla-cms/releases); then
    echo -e "Не удалось получить список версий ${RED}Joomla${WHITE}."
    wait_for_enter
    exit 1
  fi
  mapfile -t downloads < <(
    printf '%s\n' "$releases_json" |
      grep 'browser_download.*Stable-Full.*tar.gz' |
      grep -Eo 'https?://[^ ]+Stable-Full_Package.tar.gz'
  )
  if (( ${#downloads[@]} == 0 )); then
    echo -e "Не найдены доступные для скачивания версии ${RED}Joomla${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo "Выберите версию Joomla для скачивания:"
  mapfile -t joomlas < <(
    printf '%s\n' "${downloads[@]}" |
      awk -F"/" '{print $NF}'
  )
  vertical_menu "current" 2 0 30 "${joomlas[@]}"
  choice=$?
  if (( choice == 255 )); then
    echo "Выход. Каталог не тронут. Никаких действий произведено не было."
    wait_for_enter
    exit
  fi
  joomla_full_version=$( echo "${joomlas[${choice}]}" | sed -n 's@^[^0-9]*\([0-9]\+\.[0-9]\+\.[0-9]\+\).*@\1@p' )
  if [[ -z "$joomla_full_version" ]]; then
    echo -e "Не удалось определить версию выбранного архива ${RED}Joomla${WHITE}."
    wait_for_enter
    exit 1
  fi
  joomla_version=${joomla_full_version%%.*}
  joomla_minor_version=${joomla_full_version%.*}
  archive_name="${joomlas[${choice}]}"

  if ((joomla_version >= 5)); then
    if ! canonical_site_root="$(realpath -e -- "$site_root_path" 2>/dev/null)"; then
      printf 'Не удалось определить корень сайта %b%s%b.\n' "$YELLOW" "$site_root_path" "$WHITE"
      wait_for_enter
      return 1
    fi

    if [[ "$site_path" != "$canonical_site_root" ]]; then
      if [[ "${site_path%/*}" != "$canonical_site_root" ]]; then
        printf 'Для установки Joomla DocumentRoot %b%s%b должен быть папкой первого уровня внутри сайта.\n' \
          "$YELLOW" "$site_path" "$WHITE"
        wait_for_enter
        return 1
      fi
      if ! joomla_public_install_available; then
        printf 'Для установки Joomla в корне сайта должен быть только пустой каталог DocumentRoot %b%s%b.\n' \
          "$YELLOW" "$site_path" "$WHITE"
        echo "Установка Joomla с отдельной публичной папкой не поддерживается, если корень сайта — симлинк."
        wait_for_enter
        return 1
      fi
      public_folder="${site_path##*/}"
    elif joomla_public_install_available; then
      echo "Выберите способ установки Joomla:"
      vertical_menu "current" 2 0 40 "Обычная установка" "Установка с отдельной публичной папкой"
      case $? in
        0) ;;
        1)
          cr=0
          IFS= read -r -e -i "public" \
            -p $'\001\033[0m\002Имя публичной папки: \001\033[0;32m\002' public_folder || cr=$?
          printf '%b' "$WHITE"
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
      printf 'Имя %b%q%b нельзя использовать для публичной папки Joomla.\n' "$RED" "$public_folder" "$WHITE"
      wait_for_enter
      return 1
    fi
    install_path="$site_root_path"
    printf 'Публичная папка Joomla: %b%s%b\n' "$GREEN" "$install_path/$public_folder" "$WHITE"
    public_option=(--public-folder="$public_folder")
    # PHP считает строку «0» пустой, а Joomla допускает завершающий слеш.
    [[ "$public_folder" != 0 ]] || public_option=(--public-folder=0/)
  fi

  if [[ -z "$php_bin" ]]; then
    echo -e "Установка ${RED}Joomla${WHITE} невозможна: не определен PHP сайта."
    wait_for_enter
    exit 1
  fi

  if ! user=$(get_site_user "$directory"); then
    echo -e "Выбран ${RED}неверный${WHITE} каталог для сайта."
    wait_for_enter
    exit 1
  fi

  db_password="$(read_user_credential "$user" "MariaDB" "Password")"
  admin_email="$(read_user_credential "$user" "Default site administrator" "Login")"
  admin_password="$(read_user_credential "$user" "Default site administrator" "Password")"
  if [[ -z "$db_password" || -z "$admin_email" || -z "$admin_password" ]]; then
    echo -e "Не удалось прочитать учетные данные из ${RED}${RISH_CREDENTIALS_DIR}/${user}${WHITE}."
    wait_for_enter
    exit 1
  fi

  if ! cd "${directory}"; then
    echo -e "Не удалось перейти в каталог ${RED}${directory}${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo -e "Установка Joomla version ${GREEN}${joomla_full_version}${WHITE}"
  if [ -n "$(ls -A "${site_path}")" ]; then
    echo -e "Удалить содержимое папки ${GREEN}${site_path}${WHITE}?"
    vertical_menu "current" 2 0 5 "Да" "Нет"
    cr=$?
    if (( cr != 0 )); then
      echo "Установка отменена. Каталог не был изменен."
      wait_for_enter
      exit
    fi
  fi

  if ! db_exists=$(mariadb -uroot -NBe "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${folder}'"); then
    echo -e "Не удалось проверить наличие базы данных ${RED}${folder}${WHITE}."
    wait_for_enter
    exit 1
  fi
  if [[ -z "$db_exists" ]]; then
    echo -e "Базы данных с именем ${GREEN}${folder}${WHITE} не существует. Создать?"
    vertical_menu "current" 2 0 5 "Да" "Нет"
    cr=$?
    if (( cr != 0 )); then
      echo "Установка отменена. База данных не была создана."
      wait_for_enter
      exit
    fi
  else
    echo -e "База данных с именем ${GREEN}${folder}${WHITE} уже существует. Хотите очистить ее?"
    vertical_menu "current" 2 0 5 "Да" "Нет"
    cr=$?
    if (( cr != 0 )); then
      echo "Установка отменена. База данных не была изменена."
      wait_for_enter
      exit
    fi
  fi

  echo -e "Скачиваем Joomla ${GREEN}${joomla_full_version}${WHITE}..."
  if ! archive_path=$(mktemp "/tmp/rish-${archive_name}.XXXXXX"); then
    echo -e "Не удалось создать временный файл для архива ${RED}Joomla${WHITE}."
    wait_for_enter
    exit 1
  fi
  if ! wget -q --show-progress --progress=bar:force:noscroll \
    -O "$archive_path" "${downloads[${choice}]}"; then
    rm -f -- "$archive_path"
    echo -e "Не удалось скачать Joomla ${RED}${joomla_full_version}${WHITE}."
    wait_for_enter
    exit 1
  fi

  if compgen -G "${install_path}.rish-install.*" > /dev/null; then
    rm -f -- "$archive_path"
    echo -e "Найдены ${RED}временные папки${WHITE} предыдущей установки."
    echo "Удалите их вручную после проверки содержимого:"
    echo "${install_path}.rish-install.*"
    wait_for_enter
    exit 1
  fi
  if ! staging_path=$(mktemp -d "${install_path}.rish-install.XXXXXX") ||
    ! chmod 755 "$staging_path" ||
    ! tar xzf "$archive_path" -C "$staging_path"; then
    rm -f -- "$archive_path"
    rm -rf -- "$staging_path"
    echo -e "Не удалось распаковать архив ${RED}Joomla${WHITE}."
    wait_for_enter
    exit 1
  fi
  rm -f -- "$archive_path"

  # Учитываем пути, которые Joomla и RISH создают после распаковки.
  if [[ -n "$public_folder" &&
    ( -e "$staging_path/$public_folder" || -L "$staging_path/$public_folder" ||
      "$public_folder" == .htaccess || "$public_folder" == configuration.php || "$public_folder" == files ) ]]; then
    rm -rf -- "$staging_path"
    printf 'Имя %b%s%b уже используется Joomla. Выберите другое имя публичной папки.\n' "$RED" "$public_folder" "$WHITE"
    wait_for_enter
    return 1
  fi
  if [[ ! -f "${staging_path}/htaccess.txt" ]] ||
    { [[ -n "$public_folder" ]] && ! mkdir -m 755 -- "$staging_path/$public_folder"; } ||
    ! mv -- "$staging_path/htaccess.txt" "$staging_path${public_folder:+/$public_folder}/.htaccess" ||
    ! chown -R "${user}:${user}" "$staging_path"; then
    rm -rf -- "$staging_path"
    echo -e "Не удалось подготовить файлы ${RED}Joomla${WHITE}."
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
        echo "Не удалось получить блокировку конфигурации Apache."
        exit 1
      fi
      joomla_install_prepared_package "$folder" "$site_path"
    ) || cr=$?
  fi
  if ((cr != 0)); then
    rm -rf -- "$staging_path"
    if ((cr == 2)); then
      echo "Установка Joomla отменена."
      wait_for_enter
      return 0
    fi
    wait_for_enter
    exit 1
  fi

  echo
  echo -e "Установка Joomla ${GREEN}завершена${WHITE}."
  echo
  echo "Установить русскую локализацию?"
  vertical_menu "current" 2 0 5 "Да" "Нет"
  cr=$?
  if (( cr == 0 )); then
    if ! localisation_json=$(curl -fsSL https://api.github.com/repos/JPathRu/localisation/releases); then
      echo -e "Не удалось получить список пакетов ${RED}русской локализации${WHITE}."
      echo "Основная установка Joomla завершена успешно."
      wait_for_enter
      return
    fi
    mapfile -t language_packages < <(
      printf '%s\n' "$localisation_json" |
        grep browser_download_url |
        grep -Eo 'https?://[^ "]+/ru-RU_joomla_lang_full_[^ "]+\.zip'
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
        echo "Основная установка Joomla завершена успешно."
        wait_for_enter
        return
      fi
      echo -e "Русская локализация ${GREEN}установлена${WHITE}."
    else
      echo -e "Не найден пакет русской локализации для Joomla ${RED}${joomla_version}${WHITE}."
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
  local user
  local cr
  local check_output

  if ! user=$(get_site_user "$directory"); then
    echo -e "Выбран ${RED}неверный${WHITE} каталог для сайта."
    wait_for_enter
    exit 1
  fi

  echo -e "Перед обновлением рекомендуется создать резервную копию файлов сайта и базы данных."
  echo -e "Продолжить обновление Joomla для сайта ${YELLOW}${site_name}${WHITE}?"
  vertical_menu "current" 2 0 5 "Продолжить" "Отмена"
  cr=$?
  if (( cr != 0 )); then
    echo "Обновление Joomla отменено."
    return 1
  fi

  echo "Проверяем наличие обновлений Joomla..."
  check_output=$(
    cd "$joomla_path" &&
      timeout 30s runuser -u "$user" -- "$php_bin" cli/joomla.php core:check-updates --no-ansi 2>&1
  )
  cr=$?
  printf '%s\n' "$check_output"
  if (( cr == 124 )); then
    echo -e "Проверка обновлений Joomla ${RED}не завершилась за 30 секунд${WHITE}."
    echo "Проверьте доступ к серверу обновлений."
    return 1
  elif (( cr != 0 )); then
    echo -e "Не удалось ${RED}проверить наличие обновлений Joomla${WHITE}."
    return 1
  fi

  if [[ "$check_output" == *"You already have the latest Joomla version "* ]]; then
    echo "Обновления Joomla не требуются: установлена актуальная версия."
    return 0
  fi

  echo "Обновляем Joomla..."
  if ! (
    cd "$joomla_path" &&
      runuser -u "$user" -- "$php_bin" cli/joomla.php core:update
  ); then
    echo -e "Обновление Joomla ${RED}завершилось с ошибкой${WHITE}."
    return 1
  fi

  echo -e "Обновление Joomla ${GREEN}завершено${WHITE}."
}

update_joomla() {
  local next_site

  while update_joomla_site; do
    if ! next_site="$(cms_next_joomla_site)"; then
      vertical_menu "current" 2 0 5 "Завершить"
      return 0
    fi

    vertical_menu "current" 2 0 5 "Завершить" "Перейти к следующему сайту: ${next_site##*/}"
    (($? == 1)) || return 0

    if ! cms_prepare_joomla_update_context "$next_site" 2>/dev/null; then
      printf 'Сайт %b%s%b больше недоступен для обновления Joomla.\n' "$YELLOW" "${next_site##*/}" "$WHITE"
      break
    fi
    echo
  done
  wait_for_enter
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

run_joomla_user_command() {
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

show_joomla_users() {
  local user="$1"
  local user_count="$2"
  local cr

  if [[ ! "$user_count" =~ ^[0-9]+$ || "$user_count" -gt "$joomla_users_full_list_limit" ]]; then
    if [[ "$user_count" =~ ^[0-9]+$ ]]; then
      echo -e "На сайте ${YELLOW}${user_count}${WHITE} пользователей."
    else
      echo -e "Количество пользователей ${YELLOW}не удалось определить${WHITE}."
    fi
    echo -e "Полный вывод может быть очень большим. Показать весь список?"
    vertical_menu "current" 2 0 5 "Нет" "Да"
    cr=$?
    if (( cr != 1 )); then
      echo "Вывод полного списка отменен."
      wait_for_enter
      return
    fi
  fi

  run_joomla_user_command "$user" user:list
  wait_for_enter
}

show_joomla_users_head() {
  local user="$1"
  local label="$2"
  local line_limit="$3"
  local cr

  (
    cd "$joomla_path" &&
      runuser -u "$user" -- "$php_bin" cli/joomla.php user:list | head -n "$line_limit"
  )
  cr=$?
  if (( cr != 0 )); then
    echo -e "Команда ${RED}user:list${WHITE} завершилась с ошибкой."
  else
    echo -e "Показано начало списка: ${GREEN}${label}${WHITE}."
  fi
  wait_for_enter
}

show_joomla_super_users() {
  local user="$1"
  local cr

  (
    set -o pipefail
    cd "$joomla_path" &&
      runuser -u "$user" -- "$php_bin" cli/joomla.php user:list |
        awk '
          function print_header() {
            if (header_printed) {
              return
            }
            for (i = 1; i <= header_count; i++) {
              print header[i]
            }
            header_printed = 1
          }

          /^[[:space:]]*[0-9]+[[:space:]]/ {
            in_data = 1
            if (tolower($0) ~ /super users/) {
              print_header()
              print
              found = 1
            }
            next
          }

          !in_data {
            header[++header_count] = $0
            next
          }

          found && $0 ~ /^[[:space:]-]+$/ {
            footer = $0
          }

          END {
            if (found && footer) {
              print footer
            }
            exit found ? 0 : 1
          }
        '
  )
  cr=$?
  if (( cr == 1 )); then
    echo -e "Пользователи группы ${YELLOW}Super Users${WHITE} не найдены в выводе user:list."
  elif (( cr != 0 )); then
    echo -e "Команда ${RED}user:list${WHITE} завершилась с ошибкой."
  fi
  wait_for_enter
}

filter_joomla_users() {
  local user="$1"
  local pattern
  local cr

  echo -e "Введите строку для фильтра user:list через ${GREEN}grep -i${WHITE} (пустая строка для выхода): ${GREEN}"
  read -r -e pattern
  echo -e -n "${WHITE}"
  if [[ -z "$pattern" ]]; then
    echo "Фильтр отменен."
    wait_for_enter
    return
  fi

  (
    set -o pipefail
    cd "$joomla_path" &&
      runuser -u "$user" -- "$php_bin" cli/joomla.php user:list | grep -i -- "$pattern"
  )
  cr=$?
  if (( cr == 1 )); then
    echo -e "Совпадений по строке ${YELLOW}${pattern}${WHITE} не найдено."
  elif (( cr != 0 )); then
    echo -e "Команда ${RED}user:list${WHITE} завершилась с ошибкой."
  fi
  wait_for_enter
}

manage_joomla_users() {
  local user
  local user_count
  local choice
  local -a menu_items
  local -a menu_actions

  if ! user=$(get_site_user "$directory"); then
    echo -e "Выбран ${RED}неверный${WHITE} каталог для сайта."
    wait_for_enter
    return
  fi

  while true; do
    clear
    echo -e "Управление пользователями Joomla для сайта: ${GREEN}${site_name}${WHITE}"
    echo -e "DocumentRoot сайта: ${GREEN}${site_path}${WHITE}"
    if user_count=$(joomla_user_count); then
      echo -e "Пользователей Joomla: ${GREEN}${user_count}${WHITE}"
      if [[ "$user_count" =~ ^[0-9]+$ && "$user_count" -gt "$joomla_users_full_list_limit" ]]; then
        echo -e "Полный список больше ${YELLOW}${joomla_users_full_list_limit}${WHITE}; перед выводом будет запрошено подтверждение."
      fi
    else
      user_count=""
      echo -e "Пользователей Joomla: ${YELLOW}не удалось определить${WHITE}"
    fi
    echo
    echo "Выберите действие:"

    menu_items=("Показать всех пользователей (user:list)")
    menu_actions=("show_users")
    if [[ "$user_count" =~ ^[0-9]+$ && "$user_count" -gt 500 ]]; then
      menu_items+=("Показать первые 200 пользователей" "Показать первые 1000 пользователей")
      menu_actions+=("show_head_200" "show_head_1000")
    fi
    menu_items+=(
      "Показать Super User пользователей (user:list)"
      "Показать отфильтрованный список пользователей"
      "Добавить пользователя (user:add)"
      "Сбросить пароль (user:reset-password)"
      "Удалить пользователя (user:delete)"
      "Добавить пользователя в группу (user:addtogroup)"
      "Удалить пользователя из группы (user:removefromgroup)"
      "Выйти"
    )
    menu_actions+=(
      "show_super_users"
      "filter_users"
      "user:add"
      "user:reset-password"
      "user:delete"
      "user:addtogroup"
      "user:removefromgroup"
      "back"
    )

    vertical_menu "current" 2 0 45 "${menu_items[@]}"
    choice=$?
    if (( choice == 255 )) || [[ "${menu_actions[${choice}]}" == "back" ]]; then
      return
    fi

    case "${menu_actions[${choice}]}" in
      show_users)
        show_joomla_users "$user" "$user_count"
        ;;
      show_head_200)
        show_joomla_users_head "$user" "первые 200 пользователей" 220
        ;;
      show_head_1000)
        show_joomla_users_head "$user" "первые 1000 пользователей" 1020
        ;;
      show_super_users)
        show_joomla_super_users "$user"
        ;;
      filter_users)
        filter_joomla_users "$user"
        ;;
      user:*)
        run_joomla_user_command "$user" "${menu_actions[${choice}]}"
        wait_for_enter
        ;;
    esac
  done
}

cms_install_site_url() {
  local domain="$1" scheme=http

  if [[ -f "/etc/httpd/conf.d/${domain}-ssl.conf" ||
    -f "/etc/httpd/conf.d/${domain}-le-ssl.conf" ]]; then
    scheme=https
  fi

  printf '%s://%s\n' "$scheme" "$domain"
}

install_opencart() {
  local -a downloads
  local -a opencarts
  local choice
  local opencart_version
  local archive_name
  local archive_path
  local package_path
  local staging_path
  local upload_path
  local releases_json
  local livestore_tags_json
  local livestore_tag
  local livestore_version
  local livestore_url
  local site_url
  local user
  local cr
  local db_password
  local db_exists
  local admin_email
  local admin_password

  if releases_json=$(curl -fsSL https://api.github.com/repos/opencart/opencart/releases); then
    mapfile -t downloads < <(
      printf '%s\n' "$releases_json" |
        grep browser_download_url |
        grep -Eo 'https?://[^ "]+/opencart-[34](\.[0-9]+)+\.zip'
    )
  else
    echo -e "Не удалось получить список версий ${YELLOW}OpenCart${WHITE}."
  fi
  mapfile -t opencarts < <(
    printf '%s\n' "${downloads[@]}" |
      awk -F"/" 'NF {print $NF}'
  )
  if livestore_tags_json=$(curl -fsSL https://api.github.com/repos/19th19th/LiveStore/tags); then
    while IFS=$'\t' read -r livestore_tag livestore_url; do
      livestore_version="${livestore_tag#v}"
      [[ "$livestore_version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || continue
      [[ -n "$livestore_url" ]] || continue

      downloads=("$livestore_url" "${downloads[@]}")
      opencarts=("livestore-${livestore_version}.zip" "${opencarts[@]}")
      break
    done < <(
      printf '%s\n' "$livestore_tags_json" |
        awk '
          /"name":/ {
            name = $0
            sub(/^.*"name": *"/, "", name)
            sub(/".*$/, "", name)
          }
          /"zipball_url":/ {
            url = $0
            sub(/^.*"zipball_url": *"/, "", url)
            sub(/".*$/, "", url)
            if (name != "" && url != "") {
              print name "\t" url
            }
          }
        '
    )
  else
    echo -e "Не удалось получить список версий ${YELLOW}LiveStore${WHITE}."
  fi
  if (( ${#downloads[@]} == 0 )); then
    echo -e "Не найдены доступные для скачивания версии ${RED}OpenCart${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo "Выберите версию OpenCart для скачивания:"
  vertical_menu "current" 2 0 30 "${opencarts[@]}"
  choice=$?
  if (( choice == 255 )); then
    echo "Выход. Каталог не тронут. Никаких действий произведено не было."
    wait_for_enter
    exit
  fi
  archive_name="${opencarts[${choice}]}"
  opencart_version=$( echo "$archive_name" | sed -n 's/^\(opencart\|livestore\)-\([0-9.]\+\)\.zip$/\2/p' )
  if [[ -z "$opencart_version" ]]; then
    echo -e "Не удалось определить версию выбранного архива ${RED}OpenCart${WHITE}."
    wait_for_enter
    exit 1
  fi

  site_url="$(cms_install_site_url "$site_name")"

  if ! user=$(get_site_user "$directory"); then
    echo -e "Выбран ${RED}неверный${WHITE} каталог для сайта."
    wait_for_enter
    exit 1
  fi

  db_password="$(read_user_credential "$user" "MariaDB" "Password")"
  admin_email="$(read_user_credential "$user" "Default site administrator" "Login")"
  admin_password="$(read_user_credential "$user" "Default site administrator" "Password")"
  if [[ -z "$db_password" || -z "$admin_email" || -z "$admin_password" ]]; then
    echo -e "Не удалось прочитать учетные данные из ${RED}${RISH_CREDENTIALS_DIR}/${user}${WHITE}."
    wait_for_enter
    exit 1
  fi

  echo -e "Установка OpenCart version ${GREEN}${opencart_version}${WHITE}"
  if [ -n "$(ls -A "${site_path}")" ]; then
    echo -e "Удалить содержимое папки ${GREEN}${site_path}${WHITE}?"
    vertical_menu "current" 2 0 5 "Да" "Нет"
    cr=$?
    if (( cr != 0 )); then
      echo "Установка отменена. Каталог не был изменен."
      wait_for_enter
      exit
    fi
  fi

  if ! db_exists=$(mariadb -uroot -NBe "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${folder}'"); then
    echo -e "Не удалось проверить наличие базы данных ${RED}${folder}${WHITE}."
    wait_for_enter
    exit 1
  fi
  if [[ -z "$db_exists" ]]; then
    echo -e "Базы данных с именем ${GREEN}${folder}${WHITE} не существует. Создать?"
  else
    echo -e "База данных с именем ${GREEN}${folder}${WHITE} уже существует. Хотите очистить ее?"
  fi
  vertical_menu "current" 2 0 5 "Да" "Нет"
  cr=$?
  if (( cr != 0 )); then
    echo "Установка отменена. База данных не была изменена."
    wait_for_enter
    exit
  fi

  echo -e "Скачиваем OpenCart ${GREEN}${opencart_version}${WHITE}..."
  if ! archive_path=$(mktemp "/tmp/rish-${archive_name}.XXXXXX"); then
    echo -e "Не удалось создать временный файл для архива ${RED}OpenCart${WHITE}."
    wait_for_enter
    exit 1
  fi
  if ! wget -q --show-progress --progress=bar:force:noscroll \
    --timeout=20 \
    --tries=2 \
    --waitretry=2 \
    -O "$archive_path" "${downloads[${choice}]}"; then
    rm -f -- "$archive_path"
    echo -e "Не удалось скачать OpenCart ${RED}${opencart_version}${WHITE}."
    wait_for_enter
    exit 1
  fi

  if compgen -G "${site_path}.rish-install.*" > /dev/null ||
    compgen -G "${site_path}.rish-package.*" > /dev/null; then
    rm -f -- "$archive_path"
    echo -e "Найдены ${RED}временные папки${WHITE} предыдущей установки."
    echo "Удалите их вручную после проверки содержимого:"
    echo "${site_path}.rish-install.*"
    echo "${site_path}.rish-package.*"
    wait_for_enter
    exit 1
  fi
  if ! package_path=$(mktemp -d "${site_path}.rish-package.XXXXXX") ||
    ! staging_path=$(mktemp -d "${site_path}.rish-install.XXXXXX") ||
    ! chmod 755 "$package_path" "$staging_path" ||
    ! unzip -q "$archive_path" -d "$package_path"; then
    rm -f -- "$archive_path"
    rm -rf -- "$package_path" "$staging_path"
    echo -e "Не удалось распаковать архив ${RED}OpenCart${WHITE}."
    wait_for_enter
    exit 1
  fi
  rm -f -- "$archive_path"

  upload_path="${package_path}/upload"
  if [[ ! -d "$upload_path" ]]; then
    upload_path=$(find "$package_path" -mindepth 1 -maxdepth 3 -type d -name upload -print -quit)
  fi
  if [[ -z "$upload_path" || ! -f "${upload_path}/install/cli_install.php" ]] ||
    ! cp -a "${upload_path}/." "$staging_path"; then
    rm -rf -- "$package_path" "$staging_path"
    echo -e "Не удалось подготовить файлы ${RED}OpenCart${WHITE}."
    wait_for_enter
    exit 1
  fi
  if [[ -f "${staging_path}/config-dist.php" ]]; then
    if ! cp "${staging_path}/config-dist.php" "${staging_path}/config.php"; then
      rm -rf -- "$package_path" "$staging_path"
      echo -e "Не удалось подготовить ${RED}config.php${WHITE} для OpenCart."
      wait_for_enter
      exit 1
    fi
  elif [[ ! -f "${staging_path}/config.php" ]]; then
    rm -rf -- "$package_path" "$staging_path"
    echo -e "Не найден ${RED}config.php${WHITE} для OpenCart."
    wait_for_enter
    exit 1
  fi
  if [[ -f "${staging_path}/admin/config-dist.php" ]]; then
    if ! cp "${staging_path}/admin/config-dist.php" "${staging_path}/admin/config.php"; then
      rm -rf -- "$package_path" "$staging_path"
      echo -e "Не удалось подготовить ${RED}admin/config.php${WHITE} для OpenCart."
      wait_for_enter
      exit 1
    fi
  elif [[ ! -f "${staging_path}/admin/config.php" ]]; then
    rm -rf -- "$package_path" "$staging_path"
    echo -e "Не найден ${RED}admin/config.php${WHITE} для OpenCart."
    wait_for_enter
    exit 1
  fi
  if ! chown -R "${user}:${user}" "$staging_path"; then
    rm -rf -- "$package_path" "$staging_path"
    echo -e "Не удалось подготовить файлы ${RED}OpenCart${WHITE}."
    wait_for_enter
    exit 1
  fi
  rm -rf -- "$package_path"

  if [[ -n "$db_exists" ]]; then
    if ! mariadb-admin -f -u root drop "${folder}"; then
      rm -rf -- "$staging_path"
      echo -e "При удалении базы данных ${RED}${folder}${WHITE} произошли ${RED}ошибки${WHITE}"
      wait_for_enter
      exit 1
    fi
    echo -e "База данных ${GREEN}${folder}${WHITE} удалена"
  fi
  if ! mariadb -u root -e "CREATE DATABASE \`${folder}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
    rm -rf -- "$staging_path"
    echo -e "Не удалось создать базу данных ${RED}${folder}${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo -e "База mysql с именем ${GREEN}${folder}${WHITE} создана"
  if ! mariadb -uroot -e "GRANT ALL PRIVILEGES ON \`${folder}\`.* TO '${user}'@'localhost'; FLUSH PRIVILEGES;"; then
    rm -rf -- "$staging_path"
    echo -e "Не удалось выдать права на базу данных пользователю ${RED}${user}${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo -e "Права на базу выданы пользователю ${GREEN}${user}${WHITE}"

  if ! rm -rf -- "$site_path" ||
    ! mv -- "$staging_path" "$site_path"; then
    rm -rf -- "$staging_path"
    echo -e "Не удалось заменить ${RED}файлы сайта${WHITE}."
    echo "База данных уже была пересоздана."
    wait_for_enter
    exit 1
  fi

  echo -e "Будет использована учетная запись ${GREEN}${admin_email}${WHITE}"
  if ! (
    cd "${site_path}" &&
      runuser -u "$user" -- "$php_bin" install/cli_install.php install \
        --username admin \
        --email "$admin_email" \
        --password "$admin_password" \
        --http_server "$site_url/" \
        --db_hostname localhost \
        --db_username "$user" \
        --db_password "$db_password" \
        --db_database "$folder"
  ); then
    echo -e "Установка OpenCart завершилась с ${RED}ошибкой${WHITE}."
    wait_for_enter
    exit 1
  fi
  if ! rm -rf -- "${site_path}/install"; then
    echo -e "OpenCart установлен, но не удалось удалить папку ${RED}install${WHITE}."
    wait_for_enter
    exit 1
  fi

  echo
  echo -e "Установка OpenCart ${GREEN}завершена${WHITE}."
  wait_for_enter
}

install_wordpress() {
  local wp_cli="/usr/local/bin/wp"
  local wp_cli_tmp
  local wordpress_download_path
  local site_url
  local user
  local cr
  local db_password
  local db_exists
  local admin_email
  local admin_password

  if [[ ! -f "$wp_cli" ]]; then
    echo "WP-CLI не найден. Скачиваем официальный установщик..."
    if ! wp_cli_tmp=$(mktemp /tmp/rish-wp-cli.XXXXXX); then
      echo -e "Не удалось создать временный файл для ${RED}WP-CLI${WHITE}."
      wait_for_enter
      exit 1
    fi
    if ! curl -fsSL \
      https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
      -o "$wp_cli_tmp"; then
      rm -f -- "$wp_cli_tmp"
      echo -e "Не удалось скачать ${RED}WP-CLI${WHITE}."
      wait_for_enter
      exit 1
    fi
    if ! "$php_bin" "$wp_cli_tmp" --info > /dev/null; then
      rm -f -- "$wp_cli_tmp"
      echo -e "Скачанный ${RED}WP-CLI${WHITE} не прошел проверку."
      wait_for_enter
      exit 1
    fi
    if ! install -m 755 "$wp_cli_tmp" "$wp_cli"; then
      rm -f -- "$wp_cli_tmp"
      echo -e "Не удалось установить WP-CLI в ${RED}${wp_cli}${WHITE}."
      wait_for_enter
      exit 1
    fi
    rm -f -- "$wp_cli_tmp"
    echo -e "WP-CLI ${GREEN}установлен${WHITE}."
  elif ! "$php_bin" "$wp_cli" --info > /dev/null; then
    echo -e "Установленный WP-CLI не работает с ${RED}${php_bin}${WHITE}."
    wait_for_enter
    exit 1
  fi

  site_url="$(cms_install_site_url "$site_name")"

  if ! user=$(get_site_user "$directory"); then
    echo -e "Выбран ${RED}неверный${WHITE} каталог для сайта."
    wait_for_enter
    exit 1
  fi

  db_password="$(read_user_credential "$user" "MariaDB" "Password")"
  admin_email="$(read_user_credential "$user" "Default site administrator" "Login")"
  admin_password="$(read_user_credential "$user" "Default site administrator" "Password")"
  if [[ -z "$db_password" || -z "$admin_email" || -z "$admin_password" ]]; then
    echo -e "Не удалось прочитать учетные данные из ${RED}${RISH_CREDENTIALS_DIR}/${user}${WHITE}."
    wait_for_enter
    exit 1
  fi

  if [ -n "$(ls -A "${site_path}")" ]; then
    echo -e "Удалить содержимое папки ${GREEN}${site_path}${WHITE}?"
    vertical_menu "current" 2 0 5 "Да" "Нет"
    cr=$?
    if (( cr != 0 )); then
      echo "Установка отменена. Каталог не был изменен."
      wait_for_enter
      exit
    fi
  fi

  if ! db_exists=$(mariadb -uroot -NBe "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${folder}'"); then
    echo -e "Не удалось проверить наличие базы данных ${RED}${folder}${WHITE}."
    wait_for_enter
    exit 1
  fi
  if [[ -z "$db_exists" ]]; then
    echo -e "Базы данных с именем ${GREEN}${folder}${WHITE} не существует. Создать?"
  else
    echo -e "База данных с именем ${GREEN}${folder}${WHITE} уже существует. Хотите очистить ее?"
  fi
  vertical_menu "current" 2 0 5 "Да" "Нет"
  cr=$?
  if (( cr != 0 )); then
    echo "Установка отменена. База данных не была изменена."
    wait_for_enter
    exit
  fi

  if compgen -G "${site_path}.rish-install.*" > /dev/null; then
    echo -e "Найдены ${RED}временные папки${WHITE} предыдущей установки."
    echo "Удалите их вручную после проверки содержимого:"
    echo "${site_path}.rish-install.*"
    wait_for_enter
    exit 1
  fi
  if ! wordpress_download_path=$(mktemp -d "${site_path}.rish-install.XXXXXX") ||
    ! chmod 755 "$wordpress_download_path" ||
    ! chown "${user}:${user}" "$wordpress_download_path"; then
    rm -rf -- "$wordpress_download_path"
    echo -e "Не удалось подготовить временную папку для ${RED}WordPress${WHITE}."
    wait_for_enter
    exit 1
  fi

  echo "Скачиваем WordPress..."
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" core download \
    --path="$wordpress_download_path"; then
    rm -rf -- "$wordpress_download_path"
    echo -e "Не удалось скачать ${RED}WordPress${WHITE}."
    wait_for_enter
    exit 1
  fi

  if [[ -n "$db_exists" ]]; then
    if ! mariadb-admin -f -u root drop "${folder}"; then
      rm -rf -- "$wordpress_download_path"
      echo -e "При удалении базы данных ${RED}${folder}${WHITE} произошли ${RED}ошибки${WHITE}"
      wait_for_enter
      exit 1
    fi
    echo -e "База данных ${GREEN}${folder}${WHITE} удалена"
  fi
  if ! mariadb -u root -e "CREATE DATABASE \`${folder}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
    rm -rf -- "$wordpress_download_path"
    echo -e "Не удалось создать базу данных ${RED}${folder}${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo -e "База mysql с именем ${GREEN}${folder}${WHITE} создана"
  if ! mariadb -uroot -e "GRANT ALL PRIVILEGES ON \`${folder}\`.* TO '${user}'@'localhost'; FLUSH PRIVILEGES;"; then
    rm -rf -- "$wordpress_download_path"
    echo -e "Не удалось выдать права на базу данных пользователю ${RED}${user}${WHITE}."
    wait_for_enter
    exit 1
  fi
  echo -e "Права на базу выданы пользователю ${GREEN}${user}${WHITE}"

  if ! rm -rf -- "$site_path" ||
    ! mv -- "$wordpress_download_path" "$site_path"; then
    rm -rf -- "$wordpress_download_path"
    echo -e "Не удалось заменить ${RED}файлы сайта${WHITE}."
    echo "База данных уже была пересоздана."
    wait_for_enter
    exit 1
  fi

  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" config create \
    --path="$site_path" \
    --dbname="$folder" \
    --dbuser="$user" \
    --dbpass="$db_password" \
    --dbhost=localhost; then
    echo -e "Не удалось создать ${RED}wp-config.php${WHITE}."
    wait_for_enter
    exit 1
  fi
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" core install \
    --path="$site_path" \
    --url="$site_url" \
    --title="$site_name" \
    --admin_user="$admin_email" \
    --admin_password="$admin_password" \
    --admin_email="$admin_email" \
    --skip-email; then
    echo -e "Установка WordPress завершилась с ${RED}ошибкой${WHITE}."
    wait_for_enter
    exit 1
  fi
  if ! runuser -u "$user" -- "$php_bin" "$wp_cli" language core install ru_RU \
    --path="$site_path" \
    --activate; then
    echo -e "Не удалось включить русский язык ${RED}WordPress${WHITE}."
    echo "Основная установка WordPress завершена успешно."
    wait_for_enter
    return
  fi

  echo
  echo -e "Установка WordPress ${GREEN}завершена${WHITE}."
  echo -e "Будет использована учетная запись ${GREEN}${admin_email}${WHITE}"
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
  local user
  local command_line
  local full_command
  local cron_command
  local -a command_args

  if ! user=$(get_site_user "$directory"); then
    echo -e "Выбран ${RED}неверный${WHITE} каталог для сайта."
    wait_for_enter
    return
  fi

  run_joomla_user_command "$user" list

  while true; do
    echo
    echo 'Введите CLI команду Joomla без "php cli/joomla.php".'
    echo -e "Например, для вывода списка пользователей введите: ${GREEN}user:list${WHITE}"
    echo "Аргументы с пробелами в кавычках не поддерживаются."
    echo
    echo -e "Пустая строка - выход. Команда: ${GREEN}"
    read -r -e command_line
    echo -e -n "${WHITE}"
    if [[ -z "$command_line" ]]; then
      return
    fi

    read -r -a command_args <<< "$command_line"
    full_command="cd $(shell_quote_command "$joomla_path") && $(shell_quote_command runuser -u "$user" -- "$php_bin" cli/joomla.php "${command_args[@]}")"
    cron_command="cd $(shell_quote_command "$joomla_path") && $(shell_quote_command "$php_bin" cli/joomla.php "${command_args[@]}")"
    # CRON обрабатывает проценты до передачи команды оболочке.
    cron_command="${cron_command//%/\\%}"
    echo
    run_joomla_user_command "$user" "${command_args[@]}"
    echo
    echo "Команда для запуска от root:"
    echo "$full_command"
    echo
    echo "Команда для CRON пользователя ${user}:"
    echo "$cron_command"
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
      relative_path="${MSG[site.phpmyadmin_root]}"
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
  local config_path="${joomla_path:-$site_path}"
  local config_parent="${config_path%/*}"
  local config_name="${config_path##*/}"

  if [[ ! -f "${config_path}/configuration.php" ]]; then
    echo
    echo -e "В выбранной папке нет файла ${GREEN}configuration.php${WHITE}."
    echo "Папка не выглядит как сайт Joomla."
    wait_for_enter
    return
  fi

  echo
  echo -e "Сайт распознан как созданный на основе ${GREEN}Joomla${WHITE}."
  echo -e "Вы хотите внести изменения в файл ${GREEN}configuration.php${WHITE}, чтобы сайт работал корректно?"
  if vertical_menu "current" 2 0 5 "Да" "Нет"; then
    fix_joomla_configuration "$config_parent" "$config_name" "$folder"
    echo
  else
    echo -e "Никаких изменений в файл ${GREEN}configuration.php${WHITE} не вносилось."
  fi
  wait_for_enter
}

cms_initialize_runtime() {
  if [[ -z "${RISH_HOME:-}" ]]; then
    RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  fi
  export RISH_HOME
  GREEN='\033[0;32m'
  RED='\033[0;31m'
  YELLOW='\033[0;33m'
  WHITE='\033[0m'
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
    printf 'Установите курсор на папку сайта.\n' >&2
    return 1
  fi
  if ! validate_site_name "$site_name"; then
    printf 'Имя выбранной папки не похоже на домен: %s.\n' "$site_name" >&2
    return 1
  fi
  if [[ ! -f "/etc/httpd/conf.d/${site_name}.conf" ]]; then
    printf 'Не найден Apache vhost для сайта %s. Вначале создайте сайт (vhost).\n' "$site_name" >&2
    return 1
  fi
  canonical_directory="$(realpath -e -- "$directory" 2>/dev/null)" || return 1
  canonical_root="$(realpath -e -- "$site_root_path" 2>/dev/null)" || return 1
  if [[ "$canonical_root" != "$canonical_directory/"* ]]; then
    printf 'Фактический путь сайта выходит за пределы выбранного каталога.\n' >&2
    return 1
  fi
  document_root="$(rish_read_vhost_document_roots "$site_name" --inherit "/etc/httpd/conf.d/${site_name}.conf")" || document_root=""
  document_root="${document_root%%$'\n'*}"
  if [[ "$document_root" != /* ]] ||
    ! site_path="$(realpath -e -- "$document_root" 2>/dev/null)" || [[ ! -d "$site_path" ]]; then
    printf 'Не удалось определить DocumentRoot сайта %s.\n' "$site_name" >&2
    return 1
  fi
  if [[ "$site_path" != "$canonical_root" && "$site_path" != "$canonical_root/"* ]]; then
    printf 'DocumentRoot сайта не относится к выбранной папке.\n' >&2
    return 1
  fi
  php_bin="$(get_site_php_bin)" || php_bin=""
  if [[ -z "$php_bin" ]]; then
    printf 'Не удалось определить PHP сайта. Проверьте vhost и наличие /bin/phpXX.\n' >&2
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
      CMS_ACTION_TOKENS+=(update_joomla)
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
    printf 'Действие CMS недоступно для текущего состояния сайта: %s.\n' "$action" >&2
    return 1
  fi
  case "$action" in
    audit_joomla_extensions) audit_joomla_extensions ;;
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
  echo -e "Установка/управление CMS/phpMyAdmin для сайта: ${GREEN}${site_name}${WHITE}"
  echo
  echo -e "DocumentRoot сайта: ${GREEN}${site_path}${WHITE}"
  echo -e "PHP сайта: ${GREEN}${php_bin}${WHITE}"
  if [[ -n "$site_cms" ]]; then
    echo -e "CMS сайта: ${GREEN}${site_cms}${WHITE}"
  fi
  if [[ -n "$site_phpmyadmin_version" ]]; then
    echo -e "phpMyAdmin: ${GREEN}${site_phpmyadmin_version}${WHITE} (установлен в ${site_phpmyadmin_path})"
  fi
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

  case "${1:-}" in
    --describe)
      (($# == 3)) || return 2
      cms_describe "$2" "$3"
      return $?
      ;;
    --action)
      (($# == 4)) || return 2
      cms_dispatch_action "$2" "$3" "$4"
      return $?
      ;;
  esac
  if (($# != 2)); then
    printf 'Использование: bash %s <каталог> <сайт> | --describe <каталог> <сайт> | --action <действие> <каталог> <сайт>\n' "${BASH_SOURCE[0]}" >&2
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
    echo "Выход. Никаких действий произведено не было."
    wait_for_enter
    return 0
  fi
  action="${CMS_ACTION_TOKENS[$choice]}"
  cms_dispatch_action "$action" "$selected_directory" "$selected_name"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cms_main "$@"
fi
