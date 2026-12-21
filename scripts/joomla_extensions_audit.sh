#!/usr/bin/env bash

# Общие функции аудита и проверки перед установкой. configuration.php
# читаем как текст, принимаем только литералы из настроек Joomla.
joomla_read_db_config() {
  local config="$1" content line key literal value
  local property="^[[:blank:]]*((public|var)[[:blank:]]+)?((string|int|bool)[[:blank:]]+)?[$](db|user|password|host|dbprefix|dbencryption)[[:blank:]]*=[[:blank:]]*(.*)$"
  local scalar="^('([^'\\\\]|\\\\.)*'|\"([^\"\\\\]|\\\\.)*\"|[0-9]+|false|true)[[:blank:]]*;[[:blank:]]*((//|#).*)?$"
  local -A values=()

  [[ -f "$config" && -r "$config" && ! -L "$config" ]] || return 1
  # Отбрасываем бинарные файлы и конфигурации размером больше 1 МиБ.
  if IFS= read -r -d '' -n 1048577 content < "$config"; then return 1; fi
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" =~ $property ]] || continue
    key="${BASH_REMATCH[5]}"
    literal="${BASH_REMATCH[6]}"
    [[ ! -v "values[$key]" && "$literal" =~ $scalar ]] || return 1
    value="${BASH_REMATCH[1]}"
    case "$value" in
      \'*)
        value="${value:1:${#value}-2}"
        value="${value//\\\'/\'}"
        value="${value//\\\\/\\}"
        ;;
      \"*)
        value="${value:1:${#value}-2}"
        [[ "$value" != *\\* && "$value" != *'$'* ]] || return 1
        ;;
    esac
    [[ "$value" != *[[:cntrl:]]* ]] || return 1
    values[$key]="$value"
  done <<< "$content"
  DB_NAME="${values[db]:-}"
  DB_USER="${values[user]:-}"
  DB_PASS="${values[password]-}"
  DB_HOST="${values[host]:-}"
  DB_PREFIX="${values[dbprefix]:-}"
  DB_ENCRYPTION="${values[dbencryption]:-0}"
  [[ -v 'values[password]' ]]
}

joomla_write_db_defaults() {
  local option value
  local -A options=([host]="$DB_HOST" [user]="$DB_USER" [password]="$DB_PASS")
  if [[ "$DB_HOST" =~ ^(unix|localhost):(/.+)$ ]]; then
    options[socket]="${BASH_REMATCH[2]}"
    options[host]=localhost
  elif [[ "$DB_HOST" =~ ^([^:]+):([0-9]+)$ ]]; then
    options[host]="${BASH_REMATCH[1]}"
    options[port]="${BASH_REMATCH[2]}"
  fi
  {
    printf '[client]\n' || return 1
    for option in "${!options[@]}"; do
      value="${options[$option]//\\/\\\\}"
      printf '%s="%s"\n' "$option" "${value//\"/\\\"}" || return 1
    done
  } > "$1"
}

manifest_field() {
  local manifest="$1" field="$2" value
  value="$(jq -rs --arg field "$field" '
    select(length == 1) | .[0] | objects | .[$field] | strings
    | select(test("[[:cntrl:]]") | not)
    | if $field == "version" then gsub("^ +| +$"; "") else . end
  ' <<< "$manifest" 2>/dev/null)" || value=""
  if [[ -z "$value" || "$value" == "null" ]]; then
    printf '%s' "-"
  else
    printf '%s' "$value"
  fi
}

sql_escape_identifier() {
  local value="$1"

  value="${value//\`/\`\`}"
  printf '%s' "$value"
}

joomla_installed_extension_version() (
  local config="$1" type="$2" element="$3" folder="$4" client="$5"
  local DB_NAME DB_USER DB_PASS DB_HOST DB_PREFIX DB_ENCRYPTION
  local defaults table query rows installed LC_ALL=C
  set -o pipefail

  [[ "$type" =~ ^(module|plugin|component|package|language|template|library|file)$ &&
    "$element" =~ ^[A-Za-z0-9_./-]{1,255}$ && "$folder" =~ ^[A-Za-z0-9_.-]{0,255}$ ]] || return 1
  joomla_read_db_config "$config" || return 1
  [[ -n "$DB_NAME" && -n "$DB_USER" && -n "$DB_HOST" && "$DB_PREFIX" =~ ^[A-Za-z0-9_]+$ &&
    ( "$DB_ENCRYPTION" == 0 || "$DB_ENCRYPTION" == false ) ]] || return 1

  table="$(sql_escape_identifier "${DB_PREFIX}extensions")"
  # Количество совпадений отличает отсутствие расширения от пустого кэша
  # и дубликатов. Значение MAX используем только при единственной записи.
  query="SELECT COUNT(*), COALESCE(MAX(manifest_cache), '{}') FROM \`$table\`
    WHERE state = 0 AND type = '$type' AND element = '$element'"
  # Discover может зарегистрировать компонент для сайта, админки или API.
  if [[ "$type" != component ]]; then
    [[ "$client" =~ ^[0-4]$ ]] || return 1
    query+=" AND folder = '$folder' AND client_id = $client"
  fi

  defaults="$(mktemp /tmp/rish-joomla-audit.XXXXXX)" || return 1
  trap 'rm -f -- "$defaults"' EXIT
  joomla_write_db_defaults "$defaults" || return 1
  rows="$(timeout 10s mariadb --defaults-file="$defaults" --local-infile=0 --connect-timeout=4 \
    --batch --raw --skip-column-names --database="$DB_NAME" -e "$query" 2>/dev/null |
    head -c 65537 | LC_ALL=C tr '\000' '\015')" || return 1

  if [[ "$rows" == $'0\t{}' ]]; then
    printf '%s' missing
    return 0
  fi
  [[ "$rows" == $'1\t'* && ${#rows} -le 65536 && "$rows" != *$'\r'* ]] || return 1
  installed="$(manifest_field "${rows#*$'\t'}" version)"
  [[ "$installed" =~ ^[vV]?[0-9][a-zA-Z0-9._+-]{0,63}$ ]] || return 1
  printf '%s' "$installed"
)

# Строка для меню: название, версия и ключ из таблицы extensions.
joomla_extension_archive() (
  local zip_path="$1" depth entries entry xml field xpath fields manifest="" filename
  local type name version element package library tag group target module plugin
  local tab=$'\t' client=0 folder="" LC_ALL=C
  set -o pipefail
  [[ -f "$zip_path" && ! -L "$zip_path" ]] || return 1

  # normalize-space исключает табуляцию внутри поля. Пустые поля сохраняем
  # тем же разделителем, что и в строках аудита.
  xpath="concat(name(/*)"
  for field in @type name version element packagename libraryname tag @group @client \
    'files/*/@module[.!=""]' 'files/*/@plugin[.!=""]'; do
    xpath+=", '$tab', normalize-space(/extension/$field)"
  done
  xpath+=")"

  # Как и установщик Joomla, сначала ищем манифест в корне ZIP.
  # Вложенные расширения не должны подменять версию самого пакета.
  for depth in 1 2; do
    entries="$(timeout 5s unzip -Z1 "$zip_path" 2>/dev/null |
      awk -F / -v depth="$depth" 'NF == depth && tolower($0) ~ /[.]xml$/ {
        if (++count > 32 || length($0) > 1024) exit 1
        print
      }')" || return 1
    [[ -n "$entries" ]] || continue
    while IFS= read -r entry; do
      # unzip трактует имена как шаблоны. Нужен ровно один файл.
      [[ "$entry" != -* && "$entry" != /* && "$entry" != ../* &&
        "$entry" != *'*'* && "$entry" != *'?'* && "$entry" != *'['* && "$entry" != *']'* &&
        "$entry" != *\\* && "$entry" != *[[:cntrl:]]* ]] || return 1
      xml="$(timeout 5s unzip -p "$zip_path" "$entry" </dev/null 2>/dev/null |
        head -c 1048577 | LC_ALL=C tr '\000' '\037' && printf .)" || return 1
      xml="${xml%.}"
      [[ ${#xml} -le 1048576 && "$xml" != *$'\037'* && "$xml" != *'<!DOCTYPE'* ]] || return 1
      fields="$(timeout 5s xmllint --nonet --xpath "$xpath" - <<< "$xml" 2>/dev/null)" || return 1
      [[ "$fields" == extension$'\t'* ]] || continue
      [[ -z "$manifest" ]] || return 1
      manifest="${fields//$'\t'/$'\037'}"
      filename="${entry##*/}"
    done <<< "$entries"
    [[ -z "$manifest" ]] || break
  done
  [[ -n "$manifest" ]] || return 1
  IFS=$'\037' read -r _ type name version element package library tag group target module plugin <<< "$manifest"
  [[ "$version" =~ ^[vV]?[0-9][a-zA-Z0-9._+-]{0,63}$ ]] || version=""

  if [[ "$type" == module || "$type" == template || "$type" == language ]]; then
    case "${target,,}" in
      ""|site) client=0 ;;
      administrator) client=1 ;;
      installation) client=2 ;;
      api) client=3 ;;
      cli) client=4 ;;
      *) type="" ;;
    esac
  fi
  case "$type" in
    package)
      package="${package//[^a-zA-Z0-9_.-]/}"
      package="${package#"${package%%[!.]*}"}"
      element="${package:+pkg_$package}"
      ;;
    component|template)
      element="${element:-$name}"
      element="${element//[^a-zA-Z0-9_.-]/}"
      element="${element#"${element%%[!.]*}"}"
      element="${element,,}"
      if [[ "$type" == component ]]; then
        client=""
        if [[ -n "$element" && "$element" != com_* ]]; then element="com_$element"; fi
      fi
      ;;
    plugin)
      folder="$group"
      element="$plugin"
      [[ -n "$folder" ]] || type=""
      ;;
    module) element="${element:-${module,,}}" ;;
    library) element="$library" ;;
    file) element="${filename%.*}" ;;
    language) element="$tag" ;;
    *) type="" ;;
  esac
  if [[ -z "$type" || -z "$element" || ${#element} -gt 255 || ${#folder} -gt 255 ]]; then
    type="" element="" folder="" client=""
  fi
  if [[ -z "$name" || ${#name} -gt 256 ]]; then name="$element"; fi
  name="$(jq -Rr 'gsub("\\p{C}"; " ")' <<< "$name")" || name=""
  printf '%s\037%s\037%s\037%s\037%s\037%s' "$name" "$version" "$type" "$element" "$folder" "$client"
)

# При source из cms_install.sh меню и проверку всех расширений не запускаем.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi

RISH_HOME="${RISH_HOME:-/root/rish}"
RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  source "$RISH_HOME/rish_config.sh" || exit 1
fi
source "$RISH_HOME/windows.sh" || exit 1
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages joomla_extensions || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
WHITE=$'\033[0m'

SITE_PATH="${1:-}"
SITE_NAME="${2:-}"
JOOMLA_VERSION="${3:-}"
PHP_BIN="${4:-}"
SITE_USER="${5:-}"
CAN_CHECK_UPDATES=0

wait_for_enter() {
  LC_ALL=C.UTF-8 vertical_menu current 2 0 5 nomouse "${MSG[common.press_enter]}" || :
}

wait_for_audit_action() {
  local -a items=("${MSG[common.back]}")

  if ((CAN_CHECK_UPDATES)); then
    items+=("${MSG[joomla_extensions.check_updates]}")
  fi
  items+=("${MSG[joomla_extensions.filter]}")

  LC_ALL=C.UTF-8 vertical_menu current 2 0 35 nomouse "${items[@]}"
}

fail() {
  printf -- "$1\n" "${@:2}" >&2
  wait_for_enter
  exit 1
}

print_site_info() {
  printf -- "${MSG[common.site]}\n" "$GREEN${SITE_NAME:-$SITE_PATH}$WHITE"
  printf 'Joomla: %s\n' "$GREEN$JOOMLA_VERSION$WHITE"
}

joomla_major_to_baseline() {
  local version="$1"

  case "${version%%.*}" in
    3) printf '%s' "3.10" ;;
    4) printf '%s' "4.4" ;;
    5) printf '%s' "5.4" ;;
    6) printf '%s' "6.1" ;;
    *) return 1 ;;
  esac
}

# Для фильтра сохраняем и исходное обозначение Joomla, и видимый перевод.
extension_group() {
  local type="$1" folder="$2" client_id="$3" client label

  raw_group="$type"
  case "$type" in
    component) group="${MSG[joomla_extensions.component]}" ;;
    file) group="${MSG[joomla_extensions.file]}" ;;
    library) group="${MSG[joomla_extensions.library]}" ;;
    package) group="${MSG[joomla_extensions.package]}" ;;
    plugin)
      raw_group="plugin/$folder"
      group="${MSG[joomla_extensions.plugin]}/$folder"
      ;;
    module | template)
      if [[ "$type" == module ]]; then
        group="${MSG[joomla_extensions.module]}"
      else
        group="${MSG[joomla_extensions.template]}"
      fi
      case "$client_id" in
        0) client=site; label="${MSG[joomla_extensions.site]}" ;;
        1) client=administrator; label="${MSG[joomla_extensions.administrator]}" ;;
        2) client=installation; label="${MSG[joomla_extensions.installation]}" ;;
        3) client=api; label=API ;;
        4) client=cli; label=CLI ;;
        *) client="client-$client_id"; label="$client" ;;
      esac
      raw_group="$type/$client"
      group="$group/$label"
      ;;
    *) group="$type" ;;
  esac
}

truncate_cell() {
  local LC_ALL=C.UTF-8
  local value="$1"
  local width="$2"

  if ((${#value} > width)); then
    printf '%s' "${value:0:$((width - 3))}..."
  else
    printf '%s' "$value"
  fi
}

table_border() {
  local left="$1" separator="$2" right="$3" width line
  for width in "${table_widths[@]}"; do
    printf -v line '%*s' "$((width + 2))" ''
    printf '%s%s' "$left" "${line// /─}"
    left="$separator"
  done
  printf '%s\n' "$right"
}

print_row() {
  # Считаем символы, а не байты, даже при системной локали C.
  local LC_ALL=C.UTF-8
  local highlight="$1" column=0 width value color reset
  shift
  for value in "$@"; do
    width="${table_widths[column]}"
    color=""
    reset=""
    if ((highlight && column >= 1 && column <= 3)); then
      color="$YELLOW"
      reset="$WHITE"
    elif [[ "$value" == "✓" || "$value" == "×" ]] && ((column == 6)); then
      color="$RED"
      [[ "$value" == "✓" ]] && color="$GREEN"
      reset="$WHITE"
    fi
    if ((${#value} > width)); then
      value="${value:0:width-3}..."
    fi
    if ((column == 0)); then
      printf '│ %*s ' "$width" "$value"
    else
      printf '│ %s%s%s%*s ' "$color" "$value" "$reset" "$((width - ${#value}))" ''
    fi
    column=$((column + 1))
  done
  printf '│\n'
}

table_header() {
  local columns=127 space width
  local -a labels=("#" "${MSG[common.type]}" "${MSG[joomla_extensions.element]}" "${MSG[common.name]}")

  if [[ -t 0 ]]; then
    read -r _ columns < <(stty size 2>/dev/null)
    [[ "$columns" =~ ^[1-9][0-9]*$ ]] || columns=127
  fi
  # На узком экране сокращаем значения, но фильтр ищет по полному тексту.
  if [[ "$1" == updates ]]; then
    labels+=("${MSG[common.installed]}" "${MSG[common.available]}")
    table_widths=(3 22 0 0 11 10)
  else
    labels+=("${MSG[common.version]}" "${MSG[common.date]}" "${MSG[joomla_extensions.status_column]}")
    table_widths=(3 22 0 0 10 19 1)
    if ((columns < 100)); then
      table_widths[4]=8
      table_widths[5]=10
    fi
  fi
  if ((columns < 100)); then
    table_widths[1]=13
  fi
  space=$((columns - 1))
  for width in "${table_widths[@]}"; do
    space=$((space - width - 3))
  done
  ((space < 16)) && space=16
  ((space > 50)) && space=50
  table_widths[2]=$(((space + 1) / 2))
  table_widths[3]=$((space / 2))
  table_border '┌' '┬' '┐'
  print_row 0 "${labels[@]}"
  table_border '├' '┼' '┤'
}

print_audit_rows() {
  local LC_ALL=C.UTF-8
  local filter="${1:-}"
  local filter_lower="${filter,,}"
  local row group element name version date status highlight searchable
  local -a table_widths

  display_found=0
  display_unwanted_found=0
  table_header audit
  for row in "${AUDIT_ROWS[@]}"; do
    IFS=$'\037' read -r group element name version date status highlight searchable <<< "$row"
    if [[ -n "$filter_lower" && "${searchable,,}" != *"$filter_lower"* ]]; then
      continue
    fi
    display_found=$((display_found + 1))
    ((highlight)) && display_unwanted_found=1
    print_row "$highlight" "$display_found" "$group" "$element" "$name" "$version" "$date" "$status"
  done
  table_border '└' '┴' '┘'
}

print_audit_footer() {
  local filter="${1:-}"

  echo
  if ((display_unwanted_found)); then
    printf -- "${MSG[joomla_extensions.unwanted]}\n" "$YELLOW${MSG[joomla_extensions.yellow]}$WHITE"
  fi
  if ((display_found == 0)); then
    if [[ -n "$filter" ]]; then
      printf -- "${MSG[common.no_match]}\n" "$YELLOW$filter$WHITE"
    else
      printf '%s\n' "${MSG[joomla_extensions.empty]}"
    fi
  elif [[ -n "$filter" ]]; then
    printf -- "${MSG[common.matches]}\n" "$YELLOW$display_found$WHITE"
  else
    printf -- "${MSG[joomla_extensions.count]}\n" "$YELLOW$display_found$WHITE"
  fi
}

filter_audit_rows() {
  local LC_ALL=C.UTF-8 pattern

  printf '%s\n' "${MSG[joomla_extensions.filter_prompt]}"
  if ! IFS= read -r -e pattern || [[ -z "$pattern" ]]; then
    printf '%s\n' "${MSG[common.filter_cancelled]}"
    return 0
  fi

  printf -- "\n${MSG[joomla_extensions.filter_value]}\n\n" "$GREEN$pattern$WHITE"
  print_audit_rows "$pattern"
  print_audit_footer "$pattern"
}

show_extension_updates() {
  local cli_output
  local cli_pid=""
  local cli_running=1
  local cli_status
  local can_track_progress=1
  local check_interrupted=0
  local check_started_at
  local completed_sites=0
  local current_second
  local elapsed=0
  local lock_file
  local lock_key
  local progress_output
  local progress_row
  local site_id
  local site_checked
  local site_name
  local tracking_error=""
  local tracking_warning_shown=0
  local query_output
  local row
  local key
  local type
  local folder
  local element
  local client_id
  local name
  local manifest_cache
  local available
  local installed
  local group raw_group
  local timeout_seconds=120
  local -a table_widths
  local found=0
  local updates_table
  local update_sites_table
  local update_query
  local update_lock_fd
  local total_sites=0
  local -A known_sites=()
  local -A reported_sites=()
  local -a progress_rows=()
  local -a update_rows=()

  printf '\n%s\n\n' "${MSG[joomla_extensions.updates_title]}"
  print_site_info
  printf '%s\n\n' "${MSG[joomla_extensions.checking]}"

  if ! command -v flock > /dev/null 2>&1; then
    printf -- "${MSG[common.command_missing]}\n" "${RED}flock$WHITE"
    wait_for_enter
    return
  fi

  lock_key="$(printf '%s' "$SITE_PATH" | sha256sum)"
  lock_key="${lock_key%% *}"
  lock_file="/run/lock/rish-joomla-update-${lock_key}.lock"
  if ! exec {update_lock_fd}> "$lock_file"; then
    printf '%s\n' "${MSG[joomla_extensions.lock_failed]}"
    wait_for_enter
    return
  fi
  chmod 600 "$lock_file"
  if ! flock -n "$update_lock_fd"; then
    printf '%s\n' "${MSG[joomla_extensions.already_running]}"
    exec {update_lock_fd}>&-
    wait_for_enter
    return
  fi

  update_sites_table="$(sql_escape_identifier "${DB_PREFIX}update_sites")"
  if ! progress_output=$(
    mariadb --defaults-extra-file="$TMP_DEFAULTS" --batch --raw --skip-column-names \
      "$DB_NAME" -e "SELECT update_site_id FROM \`${update_sites_table}\` WHERE enabled = 1;" 2>&1
  ); then
    tracking_error="$progress_output"
    can_track_progress=0
  else
    if [[ -n "$progress_output" ]]; then
      mapfile -t progress_rows <<< "$progress_output"
    fi
    for site_id in "${progress_rows[@]}"; do
      if [[ ! "$site_id" =~ ^[0-9]+$ ]]; then
        printf -v tracking_error -- "${MSG[joomla_extensions.invalid_id]}" "$site_id"
        can_track_progress=0
        break
      fi
      known_sites["$site_id"]=1
    done
    total_sites="${#known_sites[@]}"
  fi

  : > "$CLI_OUTPUT_FILE"
  current_second="$(date +%s)"
  check_started_at=$((current_second + 1))
  while (($(date +%s) < check_started_at)); do
    sleep 0.05
  done
  trap 'check_interrupted=129; [[ -z "$cli_pid" ]] || kill -TERM "$cli_pid" 2>/dev/null' HUP
  trap 'check_interrupted=130; [[ -z "$cli_pid" ]] || kill -TERM "$cli_pid" 2>/dev/null' INT
  trap 'check_interrupted=131; [[ -z "$cli_pid" ]] || kill -TERM "$cli_pid" 2>/dev/null' QUIT
  trap 'check_interrupted=143; [[ -z "$cli_pid" ]] || kill -TERM "$cli_pid" 2>/dev/null' TERM
  (
    cd "$SITE_PATH" || exit 1
    exec timeout --kill-after=5s "${timeout_seconds}s" runuser -u "$SITE_USER" -- \
      "$PHP_BIN" cli/joomla.php update:extensions:check
  ) > "$CLI_OUTPUT_FILE" 2>&1 &
  cli_pid=$!
  if ((check_interrupted)); then
    kill -TERM "$cli_pid" 2>/dev/null
  fi

  while true; do
    ((check_interrupted)) && break
    if kill -0 "$cli_pid" 2>/dev/null; then
      cli_running=1
    else
      cli_running=0
    fi

    if ((can_track_progress)); then
      if ! progress_output=$(
        mariadb --defaults-extra-file="$TMP_DEFAULTS" --batch --raw --skip-column-names \
          "$DB_NAME" -e "
SELECT CONCAT(
  update_site_id,
  CHAR(31),
  COALESCE(last_check_timestamp >= ${check_started_at}, 0),
  CHAR(31),
  COALESCE(name, '-')
)
FROM \`${update_sites_table}\`
WHERE enabled = 1
  OR last_check_timestamp >= ${check_started_at}
ORDER BY last_check_timestamp, update_site_id;
" 2>&1
      ); then
        tracking_error="$progress_output"
        can_track_progress=0
      else
        progress_rows=()
        if [[ -n "$progress_output" ]]; then
          mapfile -t progress_rows <<< "$progress_output"
        fi

        # Retain known IDs while Joomla temporarily disables update sites.
        for progress_row in "${progress_rows[@]}"; do
          IFS=$'\037' read -r site_id site_checked site_name <<< "$progress_row"
          if [[ ! "$site_id" =~ ^[0-9]+$ ]]; then
            printf -v tracking_error -- "${MSG[joomla_extensions.invalid_id]}" "$site_id"
            can_track_progress=0
            break
          fi
          if [[ "$site_checked" != 0 && "$site_checked" != 1 ]]; then
            printf -v tracking_error -- "${MSG[joomla_extensions.invalid_status]}" "$site_id" "$site_checked"
            can_track_progress=0
            break
          fi
          known_sites["$site_id"]=1
        done
        total_sites="${#known_sites[@]}"
      fi

      if ((can_track_progress)); then
        for progress_row in "${progress_rows[@]}"; do
          IFS=$'\037' read -r site_id site_checked site_name <<< "$progress_row"
          [[ "$site_checked" == 1 ]] || continue
          if [[ -n "${reported_sites[$site_id]+x}" ]]; then
            continue
          fi

          site_name="$(printf '%s' "$site_name" | LC_ALL=C tr -d '\000-\037\177')"
          [[ -n "$site_name" ]] || site_name="-"
          site_name="$(truncate_cell "$site_name" 60)"
          reported_sites["$site_id"]=1
          completed_sites="${#reported_sites[@]}"
          printf -- "\033[2K\r${MSG[joomla_extensions.checked]}\n" \
            "$completed_sites" "$total_sites" "$site_name"
        done
      fi
    fi

    if ((!can_track_progress && !tracking_warning_shown)); then
      tracking_error="${tracking_error//$'\n'/ }"
      tracking_error="${tracking_error//$'\r'/ }"
      tracking_error="${tracking_error//$'\t'/ }"
      tracking_error="$(printf '%s' "$tracking_error" | LC_ALL=C tr -d '\000-\037\177')"
      tracking_error="$(truncate_cell "$tracking_error" 140)"
      printf '\033[2K\r'
      printf '%s\n' "${MSG[joomla_extensions.progress_unavailable]}"
      if [[ -n "$tracking_error" ]]; then
        printf 'MariaDB: %s\n' "$tracking_error"
      fi
      echo
      tracking_warning_shown=1
    fi
    elapsed=$(($(date +%s) - check_started_at))

    ((cli_running)) || break

    if ((can_track_progress)); then
      printf -- "\033[2K\r${MSG[joomla_extensions.progress]}" \
        "$completed_sites" "$total_sites" "$elapsed"
    else
      printf -- "\033[2K\r${MSG[joomla_extensions.running]}" "$elapsed"
    fi
    sleep 1
  done

  wait "$cli_pid"
  cli_status=$?
  if ((check_interrupted)); then
    while kill -0 "$cli_pid" 2>/dev/null; do
      wait "$cli_pid" 2>/dev/null
    done
  fi
  trap - HUP INT QUIT TERM
  exec {update_lock_fd}>&-
  cli_output="$(< "$CLI_OUTPUT_FILE")"
  elapsed=$(($(date +%s) - check_started_at))
  printf '\033[2K\r'

  if ((check_interrupted == 129 || check_interrupted == 131 || check_interrupted == 143)); then
    exit "$check_interrupted"
  elif ((check_interrupted)); then
    printf '%s\n' "${MSG[joomla_extensions.interrupted]}"
    wait_for_enter
    return
  elif ((cli_status == 0 && can_track_progress)); then
    printf -- "${MSG[joomla_extensions.progress]}\n\n" "$completed_sites" "$total_sites" "$elapsed"
  elif ((cli_status == 0)); then
    printf -- "${MSG[joomla_extensions.finished]}\n\n" "$elapsed"
  fi

  if ((cli_status != 0)); then
    if ((cli_status == 124 || cli_status == 137)); then
      printf -- "${MSG[joomla_extensions.timeout]}\n" "$RED$timeout_seconds$WHITE"
    else
      printf '%s\n' "${MSG[joomla_extensions.check_failed]}"
    fi
    if [[ -n "$cli_output" ]]; then
      echo
      printf '%s\n' "$cli_output"
    fi
    wait_for_enter
    return
  fi

  updates_table="$(sql_escape_identifier "${DB_PREFIX}updates")"
  update_query="
SELECT
  CONCAT(
    CONCAT(e.type, '|', e.folder, '|', e.element, '|', e.client_id),
    CHAR(31), e.type,
    CHAR(31), e.folder,
    CHAR(31), e.element,
    CHAR(31), e.client_id,
    CHAR(31), e.name,
    CHAR(31), e.manifest_cache,
    CHAR(31), u.version
  ) AS row_data
FROM \`${updates_table}\` AS u
INNER JOIN \`${EXTENSIONS_TABLE}\` AS e ON e.extension_id = u.extension_id
INNER JOIN \`${update_sites_table}\` AS us
  ON us.update_site_id = u.update_site_id AND us.enabled = 1
WHERE e.state = 0 AND e.type <> 'language'
  AND NOT (e.type = 'package' AND e.element REGEXP '^pkg_[a-z]{2,3}-[A-Z]{2}$')
ORDER BY e.type, e.folder, e.element, e.client_id;
"

  if ! query_output=$(
    mariadb --defaults-extra-file="$TMP_DEFAULTS" --batch --raw --skip-column-names \
      "$DB_NAME" -e "$update_query" 2>&1
  ); then
    printf '%s\n' "${MSG[joomla_extensions.read_updates_failed]}"
    if [[ -n "$query_output" ]]; then
      echo
      printf '%s\n' "$query_output"
    fi
    wait_for_enter
    return
  fi

  if [[ -n "$query_output" ]]; then
    mapfile -t update_rows <<< "$query_output"
  fi

  printf '%s\n\n%s\n\n' "${MSG[joomla_extensions.updates_complete]}" "${MSG[joomla_extensions.available_title]}"
  table_header updates

  for row in "${update_rows[@]}"; do
    IFS=$'\037' read -r key type folder element client_id name manifest_cache available <<< "$row"
    [[ -n "$key" ]] || continue
    if [[ -n "${CORE_EXTENSIONS[$key]:-}" ]]; then
      continue
    fi

    found=$((found + 1))
    extension_group "$type" "$folder" "$client_id"
    installed="$(manifest_field "$manifest_cache" "version")"
    [[ -n "$available" ]] || available="-"
    print_row 0 "$found" "$group" "$element" "$name" "$installed" "$available"
  done

  table_border '└' '┴' '┘'
  echo
  if ((found == 0)); then
    printf '%s\n' "${MSG[joomla_extensions.no_updates]}"
  else
    printf -- "${MSG[joomla_extensions.updates_count]}\n" "$YELLOW$found$WHITE"
  fi
}

audit_action_menu() {
  local choice

  while true; do
    choice=0
    wait_for_audit_action || choice=$?
    case "$choice" in
      0 | 255)
        return 0
        ;;
    esac

    if ((CAN_CHECK_UPDATES)); then
      case "$choice" in
        1) show_extension_updates ;;
        2) filter_audit_rows ;;
      esac
    elif ((choice == 1)); then
      filter_audit_rows
    fi
  done
}

[[ -n "$SITE_PATH" ]] || fail "${MSG[joomla_extensions.path_required]}"
[[ -d "$SITE_PATH" ]] || fail "${MSG[joomla_extensions.path_missing]}" "$RED$SITE_PATH$WHITE"

CONFIG_FILE="${SITE_PATH}/configuration.php"
VERSION_FILE="${SITE_PATH}/administrator/manifests/files/joomla.xml"
[[ -f "$CONFIG_FILE" ]] || fail "${MSG[common.file_missing]}" "$RED$CONFIG_FILE$WHITE"
[[ -f "$VERSION_FILE" ]] || fail "${MSG[common.file_missing]}" "$RED$VERSION_FILE$WHITE"

if [[ -z "$JOOMLA_VERSION" ]]; then
  JOOMLA_VERSION=$(
    sed -nE 's@.*<version>[[:space:]]*([0-9]+(\.[0-9]+)+)[[:space:]]*</version>.*@\1@p' "$VERSION_FILE" |
      head -n 1
  )
fi
[[ -n "$JOOMLA_VERSION" ]] || fail "${MSG[joomla_extensions.version_unknown]}"

if [[ "${JOOMLA_VERSION%%.*}" =~ ^[0-9]+$ ]] &&
  ((10#${JOOMLA_VERSION%%.*} >= 4)) &&
  [[ -x "$PHP_BIN" ]] &&
  [[ -n "$SITE_USER" ]] &&
  id -u "$SITE_USER" > /dev/null 2>&1 &&
  [[ -f "${SITE_PATH}/cli/joomla.php" ]]; then
  CAN_CHECK_UPDATES=1
fi

BASELINE_VERSION="$(joomla_major_to_baseline "$JOOMLA_VERSION")" ||
  fail "${MSG[joomla_extensions.unsupported]}" "$RED$JOOMLA_VERSION$WHITE"
BASELINE_FILE="${RISH_HOME}/templates/extensions-joomla-${BASELINE_VERSION}.json"
UNWANTED_FILE="${RISH_HOME}/templates/extensions-joomla-unwanted.json"
[[ -f "$BASELINE_FILE" ]] || fail "${MSG[common.file_missing]}" "$RED$BASELINE_FILE$WHITE"

command -v jq >/dev/null 2>&1 || fail "${MSG[common.command_missing]}" "${RED}jq$WHITE"
command -v mariadb >/dev/null 2>&1 || fail "${MSG[common.command_missing]}" "${RED}mariadb$WHITE"

joomla_read_db_config "$CONFIG_FILE" || fail "${MSG[joomla_extensions.db_unknown]}"
[[ -n "$DB_NAME" ]] || fail "${MSG[joomla_extensions.db_unknown]}"
[[ -n "$DB_USER" ]] || fail "${MSG[joomla_extensions.user_unknown]}"
[[ -n "$DB_HOST" ]] || DB_HOST=localhost
[[ "$DB_PREFIX" =~ ^[A-Za-z0-9_]+$ ]] || fail "${MSG[joomla_extensions.invalid_prefix]}" "$RED$DB_PREFIX$WHITE"

# При ошибке jq нельзя считать все штатные расширения сторонними.
core_keys="$(jq -er '
  .extensions | select(type == "array" and length > 0)
  | select(all(.[]; .key | type == "string" and test("^[^|]+[|][^|]*[|][^|]+[|][0-9]+$")))
  | .[].key
' "$BASELINE_FILE" 2>/dev/null)" || fail "${MSG[joomla_extensions.invalid_baseline]}" "$RED$BASELINE_FILE$WHITE"
declare -A CORE_EXTENSIONS=()
while IFS= read -r key; do
  CORE_EXTENSIONS["$key"]=1
done <<< "$core_keys"

UNWANTED_RULES=()
if [[ -f "$UNWANTED_FILE" ]]; then
  rules="$(jq -er '
    .extensions | select(type == "array")
    | select(all(.[]; (.match | IN("element", "element_contains", "name", "name_contains")) and
                      (.value | type == "string" and length > 0)))
    | map([.match, .value] | @tsv) | join("\n")
  ' "$UNWANTED_FILE" 2>/dev/null)" || fail "${MSG[joomla_extensions.invalid_rules]}" "$RED$UNWANTED_FILE$WHITE"
  if [[ -n "$rules" ]]; then
    mapfile -t UNWANTED_RULES <<< "$rules"
  fi
fi

is_unwanted_extension() {
  local element="$1"
  local name="$2"
  local rule
  local match
  local value
  local element_lower="${element,,}"
  local name_lower="${name,,}"

  for rule in "${UNWANTED_RULES[@]}"; do
    IFS=$'\t' read -r match value <<< "$rule"
    case "$match" in
      element)
        [[ "$element" == "$value" ]] && return 0
        ;;
      element_contains)
        [[ "$element_lower" == *"${value,,}"* ]] && return 0
        ;;
      name)
        [[ "$name" == "$value" ]] && return 0
        ;;
      name_contains)
        [[ "$name_lower" == *"${value,,}"* ]] && return 0
        ;;
    esac
  done

  return 1
}

TMP_DEFAULTS="$(mktemp /tmp/rish-joomla-audit.XXXXXX)" ||
  fail "${MSG[joomla_extensions.defaults_failed]}"
CLI_OUTPUT_FILE="$(mktemp /tmp/rish-joomla-update.XXXXXX)" || {
  rm -f "$TMP_DEFAULTS"
  fail "${MSG[joomla_extensions.output_failed]}"
}
trap 'rm -f "$TMP_DEFAULTS" "$CLI_OUTPUT_FILE"' EXIT
chmod 600 "$TMP_DEFAULTS" "$CLI_OUTPUT_FILE"
joomla_write_db_defaults "$TMP_DEFAULTS" || fail "${MSG[joomla_extensions.defaults_failed]}"

EXTENSIONS_TABLE="$(sql_escape_identifier "${DB_PREFIX}extensions")"
QUERY="
SELECT
  CONCAT(
    CONCAT(type, '|', folder, '|', element, '|', client_id),
    CHAR(31), type,
    CHAR(31), folder,
    CHAR(31), element,
    CHAR(31), client_id,
    CHAR(31), name,
    CHAR(31), enabled,
    CHAR(31), manifest_cache
  ) AS row_data
FROM \`${EXTENSIONS_TABLE}\`
WHERE state = 0 AND type <> 'language'
  AND NOT (type = 'package' AND element REGEXP '^pkg_[a-z]{2,3}-[A-Z]{2}$')
ORDER BY type, folder, element, client_id;
"

if ! extension_output=$(
  mariadb --defaults-extra-file="$TMP_DEFAULTS" --batch --raw --skip-column-names "$DB_NAME" -e "$QUERY" 2>/dev/null
) || [[ -z "$extension_output" ]]; then
  fail "${MSG[joomla_extensions.load_failed]}"
fi
mapfile -t EXTENSION_ROWS <<< "$extension_output"

printf '%s\n\n' "${MSG[joomla_extensions.title]}"
print_site_info
printf -- "${MSG[joomla_extensions.baseline]}\n" "$GREEN$BASELINE_VERSION$WHITE" "${BASELINE_FILE##*/}"
printf -- "${MSG[joomla_extensions.status]}\n\n" "${GREEN}✓$WHITE" "${RED}×$WHITE"

AUDIT_ROWS=()
for row in "${EXTENSION_ROWS[@]}"; do
  IFS=$'\037' read -r key type folder element client_id name enabled manifest_cache <<< "$row"
  [[ -n "$key" ]] || continue
  [[ "$type" == "language" ]] && continue
  [[ "$type" == "package" && "$element" =~ ^pkg_[a-z]{2,3}-[A-Z]{2}$ ]] && continue
  if [[ -n "${CORE_EXTENSIONS[$key]:-}" ]]; then
    continue
  fi

  extension_group "$type" "$folder" "$client_id"
  status="×"
  [[ "$enabled" == "1" ]] && status="✓"
  version="$(manifest_field "$manifest_cache" "version")"
  date="$(manifest_field "$manifest_cache" "creationDate")"
  highlight=0
  if is_unwanted_extension "$element" "$name"; then
    highlight=1
  fi
  searchable="$raw_group $element $name $version $date"
  [[ "$raw_group" == "$group" ]] || searchable+=" $group $element $name $version $date"
  AUDIT_ROWS+=("${group}"$'\037'"${element}"$'\037'"${name}"$'\037'"${version}"$'\037'"${date}"$'\037'"${status}"$'\037'"${highlight}"$'\037'"${searchable}")
done

print_audit_rows
print_audit_footer

audit_action_menu
