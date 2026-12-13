#!/usr/bin/env bash

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || { return 1 2>/dev/null || exit 1; }
# shellcheck source=change_php_version.sh
source "$RISH_HOME/change_php_version.sh" || { return 1 2>/dev/null || exit 1; }
# shellcheck source=scripts/site_helpers.sh
source "$RISH_HOME/scripts/site_helpers.sh" || { return 1 2>/dev/null || exit 1; }
rish_load_messages create_site || { return 1 2>/dev/null || exit 1; }

# site_name также используется восстановлением из архива при выборе существующего сайта.
function check_site() {
  local folder_name="$1" directory_path="${2%/}" choice
  local current_path expected_path conf_file punycode_input
  [[ "$folder_name" == "." || "$folder_name" == ".." || "$folder_name" == */* ]] && folder_name=""

  while true; do
    printf '\n%s\n%s' "${MSG[create_site.prompt]}" "$GREEN"
    read -r -e -i "$folder_name" site_name || site_name=""
    printf '%s' "$WHITE"
    site_name="${site_name,,}"
    [[ -n "$site_name" ]] || return 1

    if [[ "$site_name" =~ [А-Яа-яЁё] ]]; then
      if punycode_input="$(idn2 --quiet "$site_name" 2>/dev/null)" && [[ -n "$punycode_input" ]]; then
        site_name="$punycode_input"
      fi
    fi
    folder_name="$site_name"
    if ! validate_site_name "$site_name"; then
      printf "${MSG[create_site.invalid]}\n" "${RED}$site_name${WHITE}"
      continue
    fi

    choice=0
    conf_file="/etc/httpd/conf.d/$site_name.conf"
    if [[ -f "$conf_file" ]]; then
      printf "${MSG[create_site.exists]}\n" "${YELLOW}$site_name${WHITE}"
      expected_path="$directory_path/$site_name"
      current_path="$(rish_read_vhost_document_roots "$site_name" --inherit "$conf_file")" || current_path=""
      current_path="${current_path%%$'\n'*}"
      if [[ "$current_path" == "$expected_path" || "$current_path" == "$expected_path/"* ]]; then
        vertical_menu current 2 0 50 "$(printf "${MSG[create_site.use]}" "$site_name")" \
          "${MSG[create_site.another]}" "${MSG[create_site.cancel]}" || choice=$?
        case "$choice" in
          0) return 2 ;;
          1) continue ;;
          *) return 1 ;;
        esac
      fi

      if [[ -z "$current_path" ]]; then
        printf "${MSG[create_site.unknown_root]}\n" "${RED}$conf_file${WHITE}"
      else
        printf "${MSG[create_site.current_root]}\n" "${YELLOW}$current_path${WHITE}"
        printf "${MSG[create_site.expected_root]}\n" "${YELLOW}$expected_path${WHITE}"
      fi
      vertical_menu current 2 0 50 "${MSG[create_site.another]}" "${MSG[create_site.cancel]}" || return 1
      continue
    fi

    printf "${MSG[create_site.name]}\n" "${GREEN}$(format_site_name_label "$site_name")${WHITE}"
    vertical_menu current 2 0 50 "${MSG[common.yes]}" "${MSG[common.exit]}" "${MSG[create_site.another]}" || choice=$?
    case "$choice" in
      0) return 0 ;;
      2) continue ;;
      *) return 1 ;;
    esac
  done
}

# Переименовываем только выбранную папку и только после всех диалогов выбора PHP.
rename_site_directory() {
  local folder="$1" path="$2" name="$3" normalized="${1,,}"
  [[ -n "$folder" && "$folder" != */* && "$folder" != "$name" && -d "$path/$folder" ]] || return 0
  if [[ "$normalized" =~ [А-Яа-яЁё] ]]; then
    normalized="$(idn2 --quiet "$normalized" 2>/dev/null)" || return 1
  fi
  [[ "$normalized" == "$name" ]] || return 0
  if [[ -e "$path/$name" || -L "$path/$name" ]]; then
    printf "${MSG[create_site.conflict]}\n" "${YELLOW}$name${WHITE}"
    return 1
  fi
  if ! mv -- "$path/$folder" "$path/$name"; then
    printf "${MSG[create_site.rename_failed]}\n" "${RED}$folder${WHITE}" "${YELLOW}$name${WHITE}"
    return 1
  fi
  printf "${MSG[create_site.rename]}\n" "${GREEN}$folder${WHITE}" "${GREEN}$name${WHITE}"
}

function rollback_create_site_core() {
  local conf_file="$1"
  if [[ -n "$conf_file" && -f "$conf_file" ]]; then
    if ! rm -f "$conf_file"; then
      printf "${MSG[common.remove_file]}\n" "${RED}$conf_file${WHITE}"
      return 1
    fi
    printf "${MSG[create_site.vhost_removed]}\n" "${YELLOW}$conf_file${WHITE}"
  fi
  rollback_site_php_pool "$2" "${3:-}"
}

check_site_php_installation() {
  local php_fpm_bin="/opt/remi/$1/root/usr/sbin/php-fpm"
  if [[ ! "$1" =~ ^php[0-9]{2}$ ]]; then
    printf "${MSG[site_php.invalid_version]}\n" "${RED}$1${WHITE}"
    return 1
  fi
  if [[ ! -x "$php_fpm_bin" ]]; then
    printf "${MSG[create_site.fpm_missing]}\n" "${GREEN}$1${WHITE}" "${RED}$php_fpm_bin${WHITE}"
    return 1
  fi
}

function create_site_core() {
  local site_name="$1"
  local path="$2"
  local selected_php="$3"
  local DocumentRoot="$4"
  local php_mode="${5:-ondemand}"
  local restart_php_fpm="${6:-1}"
  local reload_apache="${7:-1}"
  local update_hotlist="${8:-1}"
  local apache_document_root
  local conf_file
  local created_pool_file="" disabled_www=""
  local document_root_path
  local pool_file
  local site_dir
  local username

  if [[ -z "$site_name" || -z "$path" || -z "$selected_php" ]]; then
    printf '%s\n' "${MSG[create_site.missing]}"
    return 1
  fi

  site_name="${site_name,,}"

  if ! validate_site_name "$site_name"; then
    printf "${MSG[create_site.invalid]}\n" "${RED}$site_name${WHITE}"
    return 1
  fi

  check_site_php_installation "$selected_php" || return 1

  if [[ "$php_mode" != "ondemand" && "$php_mode" != "dynamic" ]]; then
    printf "${MSG[site_php.invalid_mode]}\n" "${RED}$php_mode${WHITE}"
    return 1
  fi

  if [[ "$restart_php_fpm" != "0" && "$restart_php_fpm" != "1" ]]; then
    printf "${MSG[common.invalid_parameter]}\n" "restart_php_fpm" "${RED}$restart_php_fpm${WHITE}"
    return 1
  fi

  if [[ "$reload_apache" != "0" && "$reload_apache" != "1" && "$reload_apache" != "ask" ]]; then
    printf "${MSG[common.invalid_parameter]}\n" "reload_apache" "${RED}$reload_apache${WHITE}"
    return 1
  fi

  if [[ "$update_hotlist" != "0" && "$update_hotlist" != "1" ]]; then
    printf "${MSG[common.invalid_parameter]}\n" "update_hotlist" "${RED}$update_hotlist${WHITE}"
    return 1
  fi

  site_php_user "$path" username || return 1

  conf_file="/etc/httpd/conf.d/${site_name}.conf"
  if [[ -e "$conf_file" || -L "$conf_file" ]]; then
    printf "${MSG[create_site.config_exists]}\n" "${RED}$conf_file${WHITE}"
    return 1
  fi

  DocumentRoot="${DocumentRoot#/}"
  if [[ -n "$DocumentRoot" ]]; then
    if [[ "$DocumentRoot" == "." || "$DocumentRoot" == ".." || "$DocumentRoot" == *"/../"* || "$DocumentRoot" == "../"* || "$DocumentRoot" == *"/.." ]]; then
      printf "${MSG[create_site.invalid_root]}\n" "${RED}$DocumentRoot${WHITE}"
      return 1
    fi
    DocumentRoot="/${DocumentRoot}"
  fi

  site_dir="${path}/${site_name}"
  document_root_path="${site_dir}${DocumentRoot}"
  apache_document_root="/var/www/${username}/www/${site_name}${DocumentRoot}"
  case "$apache_document_root" in
    *[[:cntrl:]]*|*\"*|*\'*|*\\*|*'${'*|*'*'*|*'?'*|*'['*|*']'*)
      printf '%s\n' "${MSG[create_site.unsupported_root]}"
      return 1
      ;;
    *[[:space:]\<\>#]*) apache_document_root="\"$apache_document_root\"" ;;
  esac

  if [[ -d "$document_root_path" ]]; then
    printf "${MSG[create_site.use_folder]}\n" "${GREEN}$site_name${WHITE}"
  else
    printf "${MSG[create_site.create_folder]}\n" "${GREEN}$site_name${WHITE}"
  fi
  if [[ -n "$DocumentRoot" ]]; then
    printf 'DocumentRoot: %s\n' "${GREEN}${DocumentRoot#/}${WHITE}"
  fi
  if ! mkdir -p "$document_root_path"; then
    printf "${MSG[create_site.folder_failed]}\n" "${RED}$document_root_path${WHITE}"
    return 1
  fi

  printf "${MSG[create_site.owner]}\n" "${GREEN}$username:$username${WHITE}"
  if ! chown -R "${username}:${username}" "$site_dir"; then
    printf "${MSG[create_site.owner_failed]}\n" "${RED}$site_dir${WHITE}"
    return 1
  fi

  printf "${MSG[create_site.directories]}\n" "${GREEN}755${WHITE}"
  if ! find "$site_dir" -type d -exec chmod 755 {} +; then
    printf "${MSG[create_site.directories_failed]}\n" "${RED}$site_dir${WHITE}"
    return 1
  fi

  printf "${MSG[create_site.files]}\n" "${GREEN}644${WHITE}"
  if ! find "$site_dir" -type f -exec chmod 644 {} +; then
    printf "${MSG[create_site.files_failed]}\n" "${RED}$site_dir${WHITE}"
    return 1
  fi

  printf "${MSG[create_site.vhost]}\n" "${GREEN}$conf_file${WHITE}"
  echo
  if ! {
    echo "<VirtualHost *:80>"
    echo "ServerAdmin webmaster@localhost"
    echo "ServerName ${site_name}"
    echo "ServerAlias www.${site_name}"
    printf 'DocumentRoot %s\n' "$apache_document_root"
    echo ""
    echo "<FilesMatch \.php$>"
    echo "    SetHandler \"proxy:unix:/var/opt/remi/${selected_php}/run/php-fpm/${username}.sock|fcgi://localhost\""
    echo "</FilesMatch>"
    echo ""
    echo "DirectoryIndex index.php index.html"
    echo ""
    printf '<Directory %s>\n' "$apache_document_root"
    echo "    Options -Indexes +FollowSymLinks"
    echo "    AllowOverride All"
    echo "    Require all granted"
    echo "</Directory>"
    echo ""
    echo "ServerSignature Off"
    echo "ErrorLog /var/www/${username}/logs/${site_name}-error-log"
    echo "LogLevel warn"
    echo "CustomLog /var/www/${username}/logs/${site_name}-access-log combined"
    echo "</VirtualHost>"
  } >"$conf_file"; then
    printf "${MSG[create_site.vhost_failed]}\n" "${RED}$conf_file${WHITE}"
    rollback_create_site_core "$conf_file" ""
    return 1
  fi


  pool_file="/etc/opt/remi/${selected_php}/php-fpm.d/${username}.conf"
  if [[ ! -f "$pool_file" ]]; then
    if ! create_php_fpm_pool "$selected_php" "$username" "$php_mode" disabled_www; then
      rollback_create_site_core "$conf_file" ""
      return 1
    fi
    created_pool_file="$pool_file"
  elif ! disable_site_php_default "${pool_file%/*}" disabled_www; then
    rollback_create_site_core "$conf_file" ""
    return 1
  fi

  if [[ "$update_hotlist" -eq 1 ]]; then
    printf '%s\n' "${MSG[create_site.hotlist]}"
    # shellcheck source=create_hotlist.sh
    if ! source "$RISH_HOME/create_hotlist.sh"; then
      printf "${MSG[common.load_failed]}\n" "${RED}$RISH_HOME/create_hotlist.sh${WHITE}"
      rollback_create_site_core "$conf_file" "$created_pool_file" "$disabled_www"
      return 1
    fi
    if ! create_hotlist; then
      printf '%s\n' "${MSG[create_site.hotlist_failed]}"
      rollback_create_site_core "$conf_file" "$created_pool_file" "$disabled_www"
      return 1
    fi
  fi

  if [[ -n "$created_pool_file" && "$restart_php_fpm" -eq 1 ]]; then
    if ! site_php_check_fpm "$selected_php"; then
      rollback_create_site_core "$conf_file" "$created_pool_file" "$disabled_www"
      return 1
    fi
  elif [[ -n "$created_pool_file" ]]; then
    printf "${MSG[site_php.restart_later]}\n" "${YELLOW}$selected_php-php-fpm${WHITE}"
  fi

  if [[ "$reload_apache" == ask ]]; then
    if site_php_confirm_reload "$site_name"; then
      reload_apache=1
    else
      reload_apache=0
    fi
  fi

  if [[ "$reload_apache" -eq 1 ]]; then
    if ! site_php_check_apache; then
      rollback_create_site_core "$conf_file" "$created_pool_file" "$disabled_www"
      return 1
    fi
  else
    printf '%s\n' "${MSG[site_php.reload_later]}"
  fi

  if [[ -n "$created_pool_file" && "$restart_php_fpm" -eq 1 ]]; then
    if ! site_php_restart_fpm "$selected_php"; then
      rollback_create_site_core "$conf_file" "$created_pool_file" "$disabled_www"
      return 1
    fi
    # Уже активный пул оставляем даже при ошибке перечитывания Apache.
    created_pool_file=""
    disabled_www=""
  fi

  if [[ "$reload_apache" -eq 1 ]] && ! site_php_reload_apache; then
    rollback_create_site_core "$conf_file" "$created_pool_file" "$disabled_www"
    return 1
  fi

  printf "${MSG[create_site.created]}\n" "${GREEN}$(format_site_name_label "$site_name")${WHITE}"
}

function create_site() {
  local path="${2%/}" username ret=0 selected_php DocumentRoot
  local php_mode=ondemand restart_php_fpm=1

  site_php_user "$path" username || return 1
  printf "\n${MSG[create_site.title]}\n" "${GREEN}$username${WHITE}"
  check_site "$1" "$path" || ret=$?
  case "$ret" in
    0) ;;
    2) printf "${MSG[create_site.existing]}\n" "${GREEN}$site_name${WHITE}"; return 2 ;;
    *) printf '%s\n' "${MSG[create_site.cancelled]}"; return 1 ;;
  esac

  printf "${MSG[create_site.creating]}\n" "${GREEN}$(format_site_name_label "$site_name")${WHITE}"
  if ! select_site_php_version selected_php; then
    printf '%s\n' "${MSG[create_site.cancelled]}"
    return 1
  fi
  printf "${MSG[create_site.root_prompt]} " "${GREEN}Enter${WHITE}"
  read -r -e DocumentRoot || return 1

  if [[ ! -f "/etc/opt/remi/${selected_php}/php-fpm.d/${username}.conf" ]]; then
    select_site_php_mode "$username" php_mode || return 1
    site_php_confirm_restart "$selected_php" || restart_php_fpm=0
  fi

  rename_site_directory "$1" "$path" "$site_name" || return 1
  create_site_core "$site_name" "$path" "$selected_php" "$DocumentRoot" "$php_mode" "$restart_php_fpm" ask 1 || return 1
  if [[ -n "${3:-}" ]]; then
    printf -v "$3" '%s' "$site_name"
  fi
}

create_site_interactive() {
  local site_name created_site_name="" status=0
  create_site "${1:-}" "${2:-}" created_site_name || status=$?
  if ((status != 0)) || [[ -z "$created_site_name" ]] ||
     ! bash "$RISH_HOME/backup2.sh" --new-site "$created_site_name" "$2"; then
    vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  fi
  if ((status == 0)) && [[ -n "${3:-}" ]]; then
    printf -v "$3" '%s' "$created_site_name"
  fi
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  create_site_interactive "${1:-}" "${2:-}"
fi
