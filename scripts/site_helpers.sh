#!/usr/bin/env bash

GREEN="${GREEN:-$'\033[0;32m'}"
RED="${RED:-$'\033[0;31m'}"
WHITE="${WHITE:-$'\033[0m'}"
YELLOW="${YELLOW:-$'\033[0;33m'}"

RISH_HOME="${RISH_HOME:-/root/rish}"
source "${RISH_HOME}/scripts/user_credentials.sh"

function normalize_relative_document_root() {
  local document_root="$1"

  document_root="${document_root#/}"
  if [[ -n "$document_root" ]]; then
    if [[ "$document_root" == "." || "$document_root" == ".." || "$document_root" == *"/../"* || "$document_root" == "../"* || "$document_root" == *"/.." ]]; then
      printf -- "${MSG[create_site.invalid_root]}\n" "$RED$document_root$WHITE" >&2
      return 1
    fi
  fi

  printf '%s' "$document_root"
}

function validate_site_name() {
  local name="$1"

  echo "$name" | grep -Eq '^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$' || return 1

  if [[ "$name" =~ (^|\.)xn-- ]]; then
    idn2 -d "$name" > /dev/null 2>&1 || return 1
  fi

  return 0
}

# --strict requires one explicit DocumentRoot in each matching vhost.
# --inherit also matches www and exact aliases and uses the main DocumentRoot
# from the same file for a matching vhost without an explicit root.
# Roots of an exact ServerName are returned before alias roots.
function rish_read_vhost_document_roots() {
  local site_name="$1" strict=0 inherit=0
  shift
  case "${1:-}" in
    --strict) strict=1; shift ;;
    --inherit) inherit=1; shift; (($# == 1)) || return 1 ;;
  esac
  (($#)) || return 1

  awk -v site="$site_name" -v strict="$strict" -v inherit="$inherit" '
    function directive_value(line, quote, length_to_quote) {
      sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "", line)
      quote = substr(line, 1, 1)
      if (quote == "\"" || quote == "\047") {
        line = substr(line, 2)
        length_to_quote = index(line, quote)
        return length_to_quote ? substr(line, 1, length_to_quote - 1) : ""
      }
      sub(/[[:space:]].*$/, "", line)
      return line
    }
    BEGIN {site = tolower(site)}
    FNR == 1 {in_vhost = 0}
    tolower($1) == "<virtualhost" {
      in_vhost = 1; name = ""; root = ""; root_count = 0; alias_matches = 0; next
    }
    tolower($0) ~ /^[[:space:]]*<\/virtualhost[[:space:]]*>/ {
      if (in_vhost && (name == site || ((strict || inherit) && (name == "www." site || alias_matches)))) {
        found = 1
        if (name == site) found_exact = 1
        if (strict && (root_count != 1 || root == "")) invalid = 1
        roots[++count] = root
        priority[count] = name == site ? 1 : 2
        uses_main_root[count] = inherit && root_count == 0
      }
      in_vhost = 0
      next
    }
    in_vhost && tolower($1) == "servername" && NF >= 2 {
      name = tolower(directive_value($0))
      sub(/^[^:]+:\/\//, "", name)
      sub(/:[0-9]+$/, "", name)
      sub(/\.$/, "", name)
    }
    in_vhost && (strict || inherit) && tolower($1) == "serveralias" {
      for (i = 2; i <= NF && $i !~ /^#/; i++) {
        alias = tolower($i)
        gsub(/^["\047]|["\047]$/, "", alias)
        sub(/\.$/, "", alias)
        if (alias == site || alias == "www." site) alias_matches = 1
      }
    }
    tolower($1) == "documentroot" {
      if (in_vhost) {
        root_count++
        if (NF >= 2) root = directive_value($0)
      } else if (inherit && NF >= 2) {
        main_root = directive_value($0)
      }
    }
    END {
      if (invalid) exit 2
      if (!found) exit 1
      for (rank = 1; rank <= 2; rank++) {
        # An alias is not a fallback for an exact vhost with an unknown root.
        if (inherit && rank == 2 && found_exact && !printed_exact) break
        for (i = 1; i <= count; i++) {
          if (priority[i] != rank) continue
          root = uses_main_root[i] ? main_root : roots[i]
          if (root == "" || (root in printed)) continue
          printed[root] = 1
          if (rank == 1) printed_exact = 1
          print root
        }
      }
    }
  ' "$@"
}

function rish_get_site_document_root() {
  local site_name="$1"
  local vhost_file="/etc/httpd/conf.d/${site_name}.conf"
  local document_root

  validate_site_name "$site_name" || return 1
  [[ -f "$vhost_file" ]] || return 1

  document_root="$(rish_read_vhost_document_roots "$site_name" --inherit "$vhost_file")" || return 1
  document_root="${document_root%%$'\n'*}"
  document_root="$(realpath -e -- "$document_root" 2>/dev/null)" || return 1
  [[ -d "$document_root" ]] || return 1
  [[ "$document_root" == /var/www/* ]] || return 1

  printf '%s\n' "$document_root"
}

function rish_get_site_user() {
  local site_path="$1"
  local user
  local user_id
  local user_home
  local credentials_file

  if [[ "$site_path" =~ ^/var/www/([^/]+)/www(/.*)?$ ]]; then
    user="${BASH_REMATCH[1]}"
  else
    return 1
  fi

  user_id="$(id -u "$user" 2>/dev/null)" || return 1
  [[ "$user_id" =~ ^[0-9]+$ ]] || return 1
  ((user_id > 0)) || return 1

  if ! id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -Fxq sftp; then
    return 1
  fi

  user_home="$(getent passwd "$user" | awk -F: '{ print $6; exit }')"
  [[ "$user_home" == "/home/${user}" && -d "$user_home" && ! -L "$user_home" ]] || return 1

  credentials_file="$(rish_credentials_file "$user")" || return 1
  rish_credentials_file_is_secure "$credentials_file" || return 1

  printf '%s\n' "$user"
}

function db_exists() {
  local dbname="$1"
  local found

  found="$(mariadb -N -e "SHOW DATABASES LIKE '${dbname}'" 2>/dev/null)" || return 2
  [[ "$found" == "$dbname" ]]
}

function create_database_for_user() {
  local dbname="$1"
  local user="$2"

  if db_exists "$dbname"; then
    printf -- "${MSG[common.db_exists]}\n" "$GREEN$dbname$WHITE"
  elif [[ $? == 1 ]]; then
    printf -- "${MSG[common.db_creating]}\n" "$GREEN$dbname$WHITE"
    if ! mariadb -e "CREATE DATABASE \`${dbname}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
      printf -- "${MSG[common.db_create_failed]}\n" "$RED$dbname$WHITE"
      return 1
    fi
  else
    printf -- "${MSG[common.db_check_failed]}\n" "$RED$dbname$WHITE" >&2
    return 1
  fi

  printf -- "${MSG[common.db_grant]}\n" "$GREEN$dbname$WHITE" "$GREEN$user$WHITE"
  if ! mariadb -e "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '${user}'@'localhost';"; then
    printf -- "${MSG[common.db_grant_failed]}\n" "$RED$dbname$WHITE" "$RED$user$WHITE"
    return 1
  fi
  mariadb -e "FLUSH PRIVILEGES;" || {
    printf -- "${MSG[common.command_failed]}\n" "${RED}FLUSH PRIVILEGES$WHITE" >&2
    return 1
  }
}

function import_database_file() {
  local file="$1"
  local dbname="$2" rc=0
  local -a import_cmd=(mariadb)

  if [[ ! -f "$file" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$RED$file$WHITE"
    return 1
  fi

  if mariadb --help | grep -q -- "--sandbox"; then
    import_cmd+=(--sandbox)
  fi
  import_cmd+=("$dbname")

  printf -- "${MSG[common.db_importing]}\n" "$GREEN$dbname$WHITE" "$GREEN$(basename "$file")$WHITE"

  if [[ "$file" == *.gz ]]; then
    (set -o pipefail; gunzip -c "$file" | "${import_cmd[@]}") || rc=$?
  else
    "${import_cmd[@]}" < "$file" || rc=$?
  fi
  if ((rc)); then
    printf -- "${MSG[common.db_import_failed]}\n" "$RED$dbname$WHITE" >&2
    return 1
  fi

  printf -- "${MSG[common.db_imported]}\n" "$GREEN$dbname$WHITE"
}

# Читаем configuration.php как текст. Пароль не попадает в аргументы процесса.
function write_joomla_configuration() (
  local config_file="$1" user="$2" db_name="$3" database_pass="$4"
  local root="${config_file%/*}" work temporary live_state rc=0

  [[ ! -L "$config_file" ]] || return 2
  [[ -r "$config_file" ]] || return 1
  [[ -f "$config_file" && -n "$database_pass" ]] || return 2
  work="$(mktemp -d -- "$root/.rish-config-XXXXXXXX")" || return 1
  trap 'rm -rf -- "$work"' EXIT
  temporary="$work/configuration.php"
  set -o pipefail -o noclobber

  # Дополнительный LF позволяет выводить разделитель между строками и сохранить
  # исходные CRLF и отсутствие перевода строки в конце файла.
  live_state="$(
    { iconv -f UTF-8 -t UTF-8 <"$config_file" 2>/dev/null || exit 3; printf '\n'; } |
      LC_ALL=C awk '
        # iconv может пропустить коды выше U+10FFFF.
        function check_range(text) {
          if (text ~ /[\365-\377]|\364[\220-\277]/) exit 3
        }
        function quoted(text) {
          check_range(text)
          gsub(/[\\\047]/, "\\\\&", text)
          return "\047" text "\047"
        }
        BEGIN {
          value["user"] = ARGV[1]
          value["db"] = ARGV[2]
          value["host"] = "localhost"
          value["log_path"] = ARGV[3] "/administrator/logs"
          value["tmp_path"] = ARGV[3] "/tmp"
          value["live_site"] = ""
          ARGC = 1
          if ((getline password < "/dev/fd/3") != 1 || !length(password)) exit 3
          value["password"] = password
          live = "missing"
        }
        { check_range($0) }
        match($0, /^[ \t]*((public|var)[ \t]+)?\$[a-z_]+[ \t]*=[ \t]*/) {
          prefix = substr($0, 1, RLENGTH)
          rest = substr($0, RLENGTH + 1)
          key = substr(prefix, index(prefix, "$") + 1)
          sub(/[ \t]*=.*/, "", key)
          if (key in value && match(rest, /^(\047([^\\\047\r]|\\.)*\047|"([^\\"\r]|\\.)*")/) &&
              substr(rest, RLENGTH + 1) ~ /^[ \t]*;/) {
            if (seen[key]++) exit 3
            if (key == "live_site") live = (RLENGTH == 2 ? "empty" : "reset")
            $0 = prefix quoted(value[key]) substr(rest, RLENGTH + 1)
          }
        }
        { printf "%s%s", (NR > 1 ? "\n" : ""), $0 }
        END {
          for (key in value) if (key != "live_site" && !seen[key]) exit 3
          # Дескриптор 4 возвращает состояние live_site отдельно от содержимого файла.
          print live > "/dev/fd/4"
        }
      ' "$user" "$db_name" "$root" 3<<<"$database_pass" 4>&1 >"$temporary"
  )" || rc=$?
  # Код 3 отличает некорректную конфигурацию от ошибок самого awk.
  if ((rc == 3)); then return 2; fi
  if ((rc != 0)); then return 1; fi

  # Проверяем готовый файл вместе с подставленными паролем и путями.
  iconv -f UTF-8 -t UTF-8 <"$temporary" >/dev/null 2>&1 || return 2
  chown --reference="$config_file" -- "$temporary" &&
    chmod --reference="$config_file" -- "$temporary" &&
    mv -fT -- "$temporary" "$config_file" || return 1
  printf '%s\n' "$live_state"
)

function fix_joomla_configuration() {
  local site_path="$1" site_name="$2" db_name="${3:-$2}"
  local site_full_path="$site_path/$site_name"
  local config_file="$site_full_path/configuration.php"
  local user="${site_path#/var/www/}" database_pass credentials_file live_state rc=0

  user="${user%%/*}"
  printf -- "${MSG[joomla_configuration.configuring]}\n" "${GREEN}configuration.php$WHITE"
  if ! credentials_file="$(rish_credentials_file "$user")" ||
    ! database_pass="$(read_user_credential "$user" MariaDB Password)" || [[ -z "$database_pass" ]]; then
    printf -- "${MSG[joomla_configuration.credentials_failed]}\n" "$RED${credentials_file:-$user}$WHITE" >&2
    return 1
  fi

  live_state="$(write_joomla_configuration "$config_file" "$user" "$db_name" "$database_pass")" || rc=$?
  if ((rc == 2)); then
    printf -- "${MSG[joomla_configuration.invalid]}\n" "$RED$config_file$WHITE" >&2
    return 1
  elif ((rc != 0)); then
    printf -- "${MSG[common.write_failed]}\n" "$RED$config_file$WHITE" >&2
    return 1
  fi

  printf '%s\n' "${MSG[joomla_configuration.password_updated]}"
  printf -- "${MSG[joomla_configuration.db_user]}\n" "$GREEN$user$WHITE"
  printf -- "${MSG[joomla_configuration.db_name]}\n" "$GREEN$db_name$WHITE"
  printf -- "${MSG[joomla_configuration.db_host]}\n" "${GREEN}localhost$WHITE"
  printf -- "${MSG[joomla_configuration.logs]}\n" "$GREEN$site_full_path/administrator/logs$WHITE"
  printf -- "${MSG[joomla_configuration.tmp]}\n" "$GREEN$site_full_path/tmp$WHITE"
  case "$live_state" in
    missing) printf '%s\n' "${MSG[joomla_configuration.live_missing]}" ;;
    empty) printf '%s\n' "${MSG[joomla_configuration.live_empty]}" ;;
    reset) printf '%s\n' "${MSG[joomla_configuration.live_reset]}" ;;
  esac
  printf -- "${MSG[joomla_configuration.updated]}\n" "$GREEN$config_file$WHITE"
}

function rish_joomla_root_from_public_directory() {
  local joomla_root="$1" public_path="$2"
  local index_file="$public_path/index.php" defines_file="$public_path/defines.php"
  local relative_path line root_expression="" public_expression="" public_base=""
  local bound_root bound_public resolved_root resolved_public
  local define_pattern="^[[:space:]]*\\\\?define[[:space:]]*\([[:space:]]*('JPATH_ROOT'|\"JPATH_ROOT\"|'JPATH_PUBLIC'|\"JPATH_PUBLIC\")[[:space:]]*,[[:space:]]*(.*[^[:space:]])[[:space:]]*\)[[:space:]]*;[[:space:]]*$"
  local relative_root_pattern='^\\?dirname[[:space:]]*\([[:space:]]*__DIR__[[:space:]]*\)$'
  local relative_public_pattern='^JPATH_ROOT[[:space:]]*\.[[:space:]]*(.+)$'
  local path_pattern="^('(/[^']*)'|\"(/[^\"\$]*)\")$"

  [[ "$public_path" == "$joomla_root/"* ]] || return 1
  relative_path="${public_path#"$joomla_root/"}"
  [[ "$relative_path" != */* && "$public_path" != *[[:cntrl:]]* &&
    -f "$index_file" && ! -L "$index_file" && -f "$defines_file" && ! -L "$defines_file" ]] || return 1
  grep -Eq -- "^[[:space:]]*require_once[[:space:]]+__DIR__[[:space:]]*\.[[:space:]]*('/defines\.php'|\"/defines\.php\")[[:space:]]*;" "$index_file" &&
    grep -Eq -- "^[[:space:]]*require_once[[:space:]]+JPATH_BASE[[:space:]]*\.[[:space:]]*('/index\.php'|\"/index\.php\")[[:space:]]*;" "$index_file" || return 1

  # Читаем только стандартные объявления Joomla, без выполнения PHP.
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ $define_pattern ]] || continue
    case "${BASH_REMATCH[1]}" in
      *JPATH_ROOT*)
        [[ -z "$root_expression" ]] || return 1
        root_expression="${BASH_REMATCH[2]}"
        ;;
      *JPATH_PUBLIC*)
        [[ -z "$public_expression" ]] || return 1
        public_expression="${BASH_REMATCH[2]}"
        ;;
    esac
  done < "$defines_file"

  if [[ "$root_expression" =~ $relative_root_pattern && "$public_expression" =~ $relative_public_pattern ]]; then
    public_expression="${BASH_REMATCH[1]}"
    bound_root="$joomla_root"
    public_base="$joomla_root"
  elif [[ "$root_expression" =~ $path_pattern ]]; then
    bound_root="${BASH_REMATCH[2]:-${BASH_REMATCH[3]}}"
  else
    return 1
  fi
  [[ "$public_expression" =~ $path_pattern ]] || return 1
  bound_public="${public_base}${BASH_REMATCH[2]:-${BASH_REMATCH[3]}}"
  [[ "$bound_root$bound_public" != *\\* && "$bound_root$bound_public" != *[[:cntrl:]]* ]] || return 1

  if resolved_root="$(realpath -e -- "$bound_root" 2>/dev/null)" &&
    resolved_public="$(realpath -e -- "$bound_public" 2>/dev/null)" &&
    [[ "$resolved_root" == "$joomla_root" && "$resolved_public" == "$public_path" ]]; then
    printf '%s\n' "$joomla_root"
    return 0
  fi

  # При абсолютной установке обе декларации могут указывать на исходное размещение сайта.
  [[ -z "$public_base" && "$resolved_root" != "$joomla_root" ]] || return 1
  bound_root="$(realpath -ms -- "$bound_root")" || return 1
  bound_public="$(realpath -ms -- "$bound_public")" || return 1
  [[ "$bound_root" != "$joomla_root" && "$bound_public" == "${bound_root%/}/$relative_path" ]] || return 1
  printf '%s\n' "$bound_root"
}

function fix_site_configuration() {
  local site_path="$1"
  local site_name="$2"
  local public_folder_result="${3:-}"
  local full_path="${site_path}/${site_name}"
  local joomla_root document_root resolved_root vhost_file vhost_paths defines_file public_path bound_root
  local candidate public_path_color="$GREEN" document_root_mismatch=0
  local -a vhost_files=() public_paths=() active_paths=()
  local -a vhost_options=()
  local -A bound_roots=() apache_roots=()

  rish_load_messages joomla_configuration || return 1
  if [[ ! -f "$full_path/configuration.php" ]]; then
    printf -- "${MSG[joomla_configuration.not_found]}\n" "$YELLOW$full_path$WHITE"
    return 0
  fi
  # У других CMS тоже встречается configuration.php. У старых Joomla может не быть манифеста.
  if [[ ! -f "$full_path/administrator/manifests/files/joomla.xml" ]] &&
    ! grep -Eq '^[[:space:]]*class[[:space:]]+JConfig([[:space:]{]|$)' "$full_path/configuration.php"; then
    return 0
  fi

  if [[ -f "$full_path/administrator/manifests/files/joomla.xml" ]] &&
    joomla_root="$(realpath -e -- "$full_path" 2>/dev/null)"; then
    while IFS= read -r -d '' defines_file; do
      public_path="${defines_file%/*}"
      if bound_root="$(rish_joomla_root_from_public_directory "$joomla_root" "$public_path")"; then
        public_paths+=("$public_path")
        bound_roots["$public_path"]="$bound_root"
      fi
    done < <(find -P "$joomla_root" -mindepth 2 -maxdepth 2 -name defines.php -type f -print0)
  fi

  echo
  if ((${#public_paths[@]})); then
    printf '%s\n' "${MSG[joomla_configuration.separate]}"
  else
    printf '%s\n' "${MSG[joomla_configuration.detected]}"
  fi
  fix_joomla_configuration "$site_path" "$site_name" || return 1
  ((${#public_paths[@]})) || return 0

  for vhost_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$vhost_file" && -r "$vhost_file" ]] && vhost_files+=("$vhost_file")
  done
  [[ -z "$public_folder_result" ]] || vhost_options=(--strict)
  if vhost_paths="$(rish_read_vhost_document_roots "$site_name" "${vhost_options[@]}" "${vhost_files[@]}")"; then
    while IFS= read -r document_root; do
      [[ -n "$document_root" ]] || continue
      resolved_root="$document_root"
      if [[ "$document_root" == /* ]]; then
        resolved_root="$(realpath -e -- "$document_root" 2>/dev/null)" || resolved_root="$document_root"
      fi
      apache_roots["$resolved_root"]="$document_root"
    done <<< "$vhost_paths"
  fi

  for public_path in "${public_paths[@]}"; do
    if [[ "${bound_roots[$public_path]}" == "$joomla_root" && -n "${apache_roots[$public_path]:-}" ]]; then
      active_paths+=("$public_path")
    fi
  done
  if ((${#active_paths[@]} == 1)); then
    public_paths=("${active_paths[0]}")
  fi

  candidate="${public_paths[0]}"
  if ((${#public_paths[@]} > 1 || ${#apache_roots[@]} != 1)) || [[ -z "${apache_roots[$candidate]:-}" ]]; then
    document_root_mismatch=1
    public_path_color="$YELLOW"
    printf '\n'
  fi
  for public_path in "${public_paths[@]}"; do
    printf -- "${MSG[joomla_configuration.public_folder]}\n" "$public_path_color$public_path$WHITE"
    if [[ "${bound_roots[$public_path]}" != "$joomla_root" ]]; then
      printf -- "${MSG[joomla_configuration.original_paths]}\n" "$YELLOW$public_path/defines.php$WHITE"
    fi
  done

  if ((document_root_mismatch)); then
    if [[ -n "$public_folder_result" && "${#public_paths[@]}" == 1 && "${bound_roots[$candidate]}" == "$joomla_root" ]]; then
      printf -v "$public_folder_result" '%s' "$candidate"
      printf '\n'
      return 0
    fi
    if ((${#apache_roots[@]})); then
      for document_root in "${apache_roots[@]}"; do
        printf -- "${MSG[joomla_configuration.current_root]}\n" "$YELLOW$document_root$WHITE"
      done
    else
      printf '%s\n' "${MSG[joomla_configuration.unknown_root]}"
    fi
    printf '%s\n' "${MSG[joomla_configuration.choose_root]}"
  fi
}
