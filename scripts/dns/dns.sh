#!/usr/bin/env bash

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
WHITE=$'\033[0m'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || { return 1 2>/dev/null || exit 1; }
RISH_HOME="${RISH_HOME:-${SCRIPT_DIR%/scripts/dns}}"
DNS_RUNTIME_DIR="${DNS_RUNTIME_DIR:-$RISH_HOME/dns}"
DNS_PROVIDER_ERROR=""
DNS_RECORD_CACHE_LOADED=0
DNS_PROVIDER_LIST_LIMIT=1000
DNS_RECORD_MENU_LIMIT=247
DNS_RECORD_MENU_TOTAL_ROWS=0
DNS_RECORD_MENU_TRUNCATED=0
DNS_MENU_DEFAULT_INDEX=0
LAST_DNS_MENU_Y=0
LAST_DNS_MENU_ACTION_X=0
LAST_DNS_MENU_RIGHT_X=0
LAST_DNS_SELECTED_ROW=0
DNS_RECORD_INFO_RESULT_DIR=""
DNS_RECORD_INFO_QUERY_PIDS=()
DNS_RECORD_INFO_PREVIOUS_INT_TRAP=""
DNS_RECORD_INFO_PREVIOUS_TERM_TRAP=""
DNS_RECORD_INFO_PREVIOUS_HUP_TRAP=""
DNS_RECORD_INFO_LEFT_WIDTH=50
DNS_RECORD_INFO_RIGHT_WIDTH=70

# При вызове из скриптов сертификатов сохраняем уже загруженный словарь.
if [[ "${DNS_SKIP_MAIN:-0}" != 1 ]]; then
  RISH_LANG=ru
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    # shellcheck source=/dev/null
    source "$RISH_HOME/rish_config.sh" >/dev/null || exit 1
  fi
  # shellcheck source=scripts/i18n.sh
  source "$RISH_HOME/scripts/i18n.sh" || exit 1
  rish_load_messages common && rish_load_messages dns && rish_load_messages selectel_auth &&
    rish_load_messages dns_selectel && rish_load_messages dns_cloudns || exit 1
fi

if [[ -f "$RISH_HOME/windows.sh" ]]; then
  # shellcheck source=windows.sh
  source "$RISH_HOME/windows.sh" || { return 1 2>/dev/null || exit 1; }
else
  # shellcheck source=windows.sh
  source "$SCRIPT_DIR/../../windows.sh" || { return 1 2>/dev/null || exit 1; }
fi

# shellcheck source=scripts/dns/zonefile.sh
source "$SCRIPT_DIR/zonefile.sh" || { return 1 2>/dev/null || exit 1; }

rish_read_input() {
  local result_var="$1"
  local prompt="$2"
  local default_value="${3-}"
  local read_value=""
  local readline_prompt

  readline_prompt=$'\001\033[0m\002'"${prompt}"$'\001\033[0;32m\002'
  if (($# >= 3)); then
    read -r -e -p "$readline_prompt" -i "$default_value" read_value
  else
    read -r -e -p "$readline_prompt" read_value
  fi
  echo -en "${WHITE}"
  printf -v "$result_var" '%s' "$read_value"
}

rish_read_visible_secret() {
  local result_var="$1"
  local prompt="$2"
  local read_value=""
  local readline_prompt

  readline_prompt=$'\001\033[0m\002'"${prompt}"$'\001\033[0;32m\002'
  read -r -e -p "$readline_prompt" read_value
  printf '\033[1A\033[2K'
  echo -en "${WHITE}"
  printf -v "$result_var" '%s' "$read_value"
}

wait_for_enter() {
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
}

dns_menu_available_height() {
  local used_rows="${1:-3}"
  local fallback_height=22
  local size
  local lines
  local height

  size="$(stty size 2>/dev/null)" || {
    printf '%s' "$fallback_height"
    return
  }
  lines="${size% *}"
  [[ "$lines" =~ ^[0-9]+$ ]] || {
    printf '%s' "$fallback_height"
    return
  }

  height=$((lines - used_rows - 2))
  if ((height < 1)); then
    height=1
  fi
  printf '%s' "$height"
}

fail() {
  printf -- "$1\n" "${@:2}" >&2
  wait_for_enter
  exit 1
}

dns_provider_label() {
  case "$1" in
    selectel) printf '%s' Selectel ;;
    cloudns) printf '%s' ClouDNS ;;
    *) printf '%s' "$1" ;;
  esac
}

show_dns_status() {
  clear
  printf '%s: %s\n' \
    "${MSG[dns.site]}" "${GREEN}$DNS_DOMAIN${WHITE}" \
    "${MSG[dns.zone]}" "${GREEN}${DNS_ZONE_NAME:-—}${WHITE}" \
    "${MSG[dns.provider]}" "${YELLOW}$(dns_provider_label "$DNS_PROVIDER")${WHITE}"
  printf '\n%s\n' "$1"
}

build_dns_info_box_lines() {
  local result_var="$1"
  local title="$2"
  shift 2
  # shellcheck disable=SC2034
  local -n result_ref="$result_var"
  local -a lines=()
  local content_width="${DNS_INFO_BOX_MIN_WIDTH:-30}"
  local title_text=" ${title} "
  local title_len=${#title_text}
  local border_width
  local top_fill_len
  local line
  local pad_len
  local top_fill
  local bottom_fill

  for line in "$@"; do
    if ((${#line} > content_width)); then
      content_width=${#line}
    fi
  done
  if ((title_len > content_width + 2)); then
    content_width=$((title_len - 2))
  fi

  border_width=$((content_width + 2))
  top_fill_len=$((border_width - title_len))
  printf -v top_fill '%*s' "$top_fill_len" ''
  printf -v bottom_fill '%*s' "$border_width" ''
  lines+=("┌${title_text}${top_fill// /─}┐")

  for line in "$@"; do
    pad_len=$((content_width - ${#line}))
    ((pad_len < 0)) && pad_len=0
    printf -v line '│ %s%*s │' "$line" "$pad_len" ''
    lines+=("$line")
  done

  lines+=("└${bottom_fill// /─}┘")
  # shellcheck disable=SC2034
  result_ref=("${lines[@]}")
}

get_current_dns_nameservers() {
  local zone_name="$1"
  local result_var="$2"
  local -n nameservers_ref="$result_var"
  local dig_output
  local nameserver
  local -A seen_nameservers=()
  local -a sorted_nameservers=()

  nameservers_ref=()
  command -v dig >/dev/null 2>&1 || return 1
  if ! dig_output="$(dig +short +time=2 +tries=3 NS "$zone_name" 2>/dev/null)"; then
    return 1
  fi

  while IFS= read -r nameserver; do
    nameserver="${nameserver%.}"
    [[ -n "$nameserver" ]] || continue
    [[ -z "${seen_nameservers[$nameserver]+x}" ]] || continue
    seen_nameservers["$nameserver"]=1
    nameservers_ref+=("$nameserver")
  done <<< "$dig_output"

  if ((${#nameservers_ref[@]} > 1)); then
    mapfile -t sorted_nameservers < <(printf '%s\n' "${nameservers_ref[@]}" | LC_ALL=C sort)
    nameservers_ref=("${sorted_nameservers[@]}")
  fi

  ((${#nameservers_ref[@]} > 0))
}

print_dns_zone_summary() {
  local -a nameservers=()
  local -a left_labels=("${MSG[dns.site]}" "${MSG[dns.zone]}" "${MSG[dns.provider]}" "${MSG[dns.count]}")
  local -a left_values=("$DNS_DOMAIN" "$DNS_ZONE_NAME" "$(dns_provider_label "$DNS_PROVIDER")" "$DNS_RECORD_MENU_TOTAL_ROWS")
  local -a left_colors=("$GREEN" "$GREEN" "$YELLOW" "$YELLOW")
  local -a left_content=()
  local -a right_content=()
  local -a left_lines=()
  local -a right_lines=()
  local nameserver_status=""
  local rows
  local column_width=0
  local i
  local right_index
  local left_value
  local right_value
  local line
  local terminal_columns="${COLUMNS:-0}"
  local terminal_size
  local needed_columns

  if terminal_size="$(stty size 2>/dev/null)"; then
    terminal_columns="${terminal_size#* }"
  fi

  if ! get_current_dns_nameservers "$DNS_ZONE_NAME" nameservers; then
    nameserver_status="${MSG[dns.ns_failed]}"
  fi

  if ((${#nameservers[@]} > 0)); then
    for line in "${nameservers[@]}"; do
      ((${#line} > column_width)) && column_width=${#line}
    done
    rows=$(((${#nameservers[@]} + 1) / 2))
    for ((i = 0; i < rows; i++)); do
      right_index=$((i * 2))
      left_value="${nameservers[$right_index]}"
      right_value="${nameservers[$((right_index + 1))]:-}"
      printf -v line '%-*s   %s' "$column_width" "$left_value" "$right_value"
      right_content+=("$line")
    done
  else
    right_content+=("$nameserver_status")
  fi

  for i in "${!left_labels[@]}"; do
    left_content+=("${left_labels[i]}: ${left_values[i]}")
  done
  rows=${#left_content[@]}
  ((${#right_content[@]} > rows)) && rows=${#right_content[@]}
  while ((${#left_content[@]} < rows)); do left_content+=(""); done
  while ((${#right_content[@]} < rows)); do right_content+=(""); done

  build_dns_info_box_lines left_lines "${MSG[dns.selected_zone]}" "${left_content[@]}"
  build_dns_info_box_lines right_lines "${MSG[dns.public_ns]}" "${right_content[@]}"

  for i in "${!left_labels[@]}"; do
    color_dns_box_content_line left_lines "$i" "${left_content[i]}" \
      "${left_labels[i]}: ${left_colors[i]}${left_values[i]}${WHITE}"
  done
  for i in "${!right_lines[@]}"; do
    for line in "${nameservers[@]}"; do
      right_lines[$i]="${right_lines[$i]/$line/${GREEN}${line}${WHITE}}"
    done
  done

  needed_columns=$((1 + ${#left_lines[0]} + 2 + ${#right_lines[0]}))
  if [[ "$terminal_columns" =~ ^[0-9]+$ ]] && ((terminal_columns > 0 && needed_columns > terminal_columns)); then
    printf ' %s\n' "${left_lines[@]}"
    echo
    printf ' %s\n' "${right_lines[@]}"
  else
    for i in "${!left_lines[@]}"; do
      printf ' %s  %s\n' "${left_lines[$i]}" "${right_lines[$i]}"
    done
  fi

  DNS_STATUS_SUMMARY_ROWS=$((rows + 2))
  if [[ "$terminal_columns" =~ ^[0-9]+$ ]] && ((terminal_columns > 0 && needed_columns > terminal_columns)); then
    DNS_STATUS_SUMMARY_ROWS=$((DNS_STATUS_SUMMARY_ROWS * 2 + 1))
  fi
}

require_command() {
  local command_name="$1"

  if ! command -v "$command_name" >/dev/null 2>&1; then
    fail "${MSG[common.command_missing]}" "$command_name"
  fi
}

validate_domain() {
  local domain="$1"

  [[ "$domain" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]
}

site_is_created() {
  local directory="$1"
  local domain="$2"
  local site_path="${directory%/}/${domain}"

  [[ "$directory" =~ ^/var/www/[^/]+/www$ ]] || return 1
  validate_domain "$domain" || return 1
  [[ -d "$site_path" ]] || return 1
  [[ -f "/etc/httpd/conf.d/${domain}.conf" ]]
}

dns_fqdn() {
  local name="$1"

  name="${name%.}"
  printf '%s.' "$name"
}

dns_record_type_allowed() {
  case "$1" in
    A | AAAA | ALIAS | CAA | CERT | CNAME | DNAME | DS | HINFO | HTTPS | LOC | MX | NAPTR | NS | OPENPGPKEY | PTR | RP | SMIMEA | SPF | SRV | SSHFP | SVCB | TLSA | TXT | WR)
      return 0
      ;;
  esac

  return 1
}

server_ipv4() {
  command -v ip >/dev/null 2>&1 || return 1

  ip -4 route get 1.1.1.1 2>/dev/null |
    awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}'
}

ipv4_is_private() {
  local ip="$1"
  local first
  local second

  IFS=. read -r first second _ _ <<< "$ip"
  case "$first" in
    0 | 10 | 127)
      return 0
      ;;
    100)
      [[ "$second" =~ ^[0-9]+$ && "$second" -ge 64 && "$second" -le 127 ]] && return 0
      ;;
    169)
      [[ "$second" == "254" ]] && return 0
      ;;
    172)
      [[ "$second" =~ ^[0-9]+$ && "$second" -ge 16 && "$second" -le 31 ]] && return 0
      ;;
    192)
      [[ "$second" == "168" ]] && return 0
      ;;
  esac

  return 1
}

dns_config_dir() {
  local domain="$1"

  printf '%s/domains/%s' "$DNS_RUNTIME_DIR" "$domain"
}

dns_config_file() {
  local domain="$1"

  printf '%s/config.sh' "$(dns_config_dir "$domain")"
}

dns_provider_config_file() {
  local domain="$1"
  local provider="$2"

  printf '%s/%s.sh' "$(dns_config_dir "$domain")" "$provider"
}

shell_quote() {
  local value="$1"

  printf '%q' "$value"
}

# Подключение проверяется до записи. Сначала готовим оба файла рядом с ними,
# а config.sh заменяем последним, чтобы сбой не оставил активным непроверенный профиль.
save_domain_config() (
  local domain="$1" previous="$2" action="$3" dir active saved old work
  local rollback=0
  umask 077
  dir="$(dns_config_dir "$domain")"
  active="$dir/config.sh"
  saved="$dir/$DNS_PROVIDER.sh"
  mkdir -p "$dir" || return 1
  work="$(mktemp -d "$dir/.rish-dns.XXXXXXXX")" || return 1
  dns_finish_save() {
    trap '' INT TERM HUP
    if ((rollback)); then
      if [[ -f "$work/backup" ]]; then
        mv -f "$work/backup" "$saved" || {
          printf -- "${MSG[common.backup_file]}\n" "$work/backup" >&2
          return 1
        }
      else
        rm -f -- "$saved"
      fi
    fi
    rm -rf -- "$work"
  }
  trap dns_finish_save EXIT
  trap 'exit 1' INT TERM HUP

  [[ ! -d "$active" && ! -d "$saved" ]] || return 1
  # Даже сохранённое подключение могло получить новый ID при проверке зоны.
  {
    printf '%s\n' '# RISH DNS runtime config. Secrets are stored locally on this server.' &&
      printf 'DNS_PROVIDER=%q\nDNS_DOMAIN=%q\nDNS_ZONE_NAME=%q\nDNS_ZONE_ID=%q\nDNS_DEFAULT_TTL=%q\n\n' \
        "$DNS_PROVIDER" "$domain" "$DNS_ZONE_NAME" "$DNS_ZONE_ID" "${DNS_DEFAULT_TTL:-3600}" &&
      provider_write_config
  } >"$work/active" || return 1
  chmod 600 "$work/active" || return 1

  # Старые установки могли хранить только config.sh.
  if [[ -n "$previous" && "$previous" != "$DNS_PROVIDER" ]]; then
    old="$dir/$previous.sh"
    if [[ ! -e "$old" ]]; then
      cp "$active" "$work/old" && chmod 600 "$work/old" && mv -f "$work/old" "$old" || return 1
    fi
  fi
  if [[ "$action" != saved ]]; then
    cp "$work/active" "$work/saved" && chmod 600 "$work/saved" || return 1
    if [[ -f "$saved" ]]; then
      cp -p "$saved" "$work/backup" || return 1
    fi
    rollback=1
    mv -f "$work/saved" "$saved" || return 1
  fi
  mv -f "$work/active" "$active" || return 1
  rollback=0
)

dns_reset_connection() {
  DNS_DOMAIN="$1"
  DNS_PROVIDER=""
  DNS_ZONE_NAME=""
  DNS_ZONE_ID=""
  DNS_DEFAULT_TTL=3600
  DNS_PROVIDER_ERROR=""
  unset SELECTEL_USERNAME SELECTEL_PASSWORD SELECTEL_ACCOUNT_ID SELECTEL_PROJECT_NAME \
    SELECTEL_TOKEN SELECTEL_TOKEN_EXPIRES_EPOCH CLOUDNS_AUTH_ID CLOUDNS_SUB_AUTH_ID \
    CLOUDNS_SUB_AUTH_USER CLOUDNS_AUTH_PASSWORD
}

load_domain_config() {
  local domain="$1" config_file
  config_file="${2:-$(dns_config_file "$domain")}"
  [[ -f "$config_file" ]] || return 1
  dns_reset_connection "$domain"
  # shellcheck source=/dev/null
  source "$config_file" || return 1
  [[ "$DNS_DOMAIN" == "$domain" && ( "$DNS_PROVIDER" == selectel || "$DNS_PROVIDER" == cloudns ) ]] || return 1
  DNS_DEFAULT_TTL="${DNS_DEFAULT_TTL:-3600}"
}

dns_choose_saved_credentials() {
  local current_domain="$1" provider="$2" title="$3"
  local dir domain file label choice=0 limit=248
  local -a labels=("${MSG[dns.manual]}") files=() domains=()

  for dir in "$DNS_RUNTIME_DIR/domains/"*; do
    [[ -d "$dir" ]] || continue
    domain="${dir##*/}"
    [[ "$domain" != "$current_domain" ]] && validate_domain "$domain" || continue
    file="$dir/$provider.sh"
    if ! "${provider}_config_has_credentials" "$file"; then
      file="$dir/config.sh"
      "${provider}_config_has_credentials" "$file" || continue
    fi
    if ((${#files[@]} >= limit)); then
      printf -- "${MSG[dns.credentials_limit]}\n" "$limit" "$title"
      break
    fi
    printf -v label -- "${MSG[dns.copy_credentials]}" "$domain"
    labels+=("$label")
    domains+=("$domain")
    files+=("$file")
  done

  ((${#files[@]})) || return 2
  printf -- "${MSG[dns.choose_credentials]}\n" "$title"
  vertical_menu current 2 "$(dns_menu_available_height 8)" 52 "${labels[@]}" "${MSG[common.cancel]}" || choice=$?
  ((choice > 0)) || return 2
  ((choice <= ${#files[@]})) || return 130
  "${provider}_load_credentials_from_config" "${files[choice - 1]}" || return 1
  printf -- "${MSG[dns.credentials_copied]}\n" "$title" "${GREEN}${domains[choice - 1]}${WHITE}"
}

# Сертификаты уже загрузили словарь. При прямом запуске DNS читаем его только
# для диагностики, не меняя конфигурацию и переменные вызывающего скрипта.
dns_provider_error() (
  local key="$1"
  shift
  if ! declare -F rish_load_messages >/dev/null || ! declare -p MSG &>/dev/null; then
    local RISH_HOME="${RISH_HOME:-/root/rish}" RISH_LANG=ru
    [[ -f "$RISH_HOME/scripts/i18n.sh" ]] || RISH_HOME="$SCRIPT_DIR/../.."
    if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
      # shellcheck source=/dev/null
      source "$RISH_HOME/rish_config.sh" >/dev/null || return 1
    fi
    # shellcheck source=scripts/i18n.sh
    source "$RISH_HOME/scripts/i18n.sh" || return 1
  fi
  [[ -n "${MSG[$key]:-}" ]] || rish_load_messages selectel_auth || return 1
  printf -- "${MSG[$key]}\n" "$@" >&2
)

load_provider() {
  local provider="$1"
  local provider_file="${SCRIPT_DIR}/providers/${provider}.sh"

  if [[ ! -f "$provider_file" || ! -r "$provider_file" ]]; then
    dns_provider_error selectel_auth.provider_not_found "$provider"
    [[ "${DNS_SKIP_MAIN:-0}" == 1 ]] && return 1
    wait_for_enter
    exit 1
  fi
  # Эти возможности есть не у каждого провайдера.
  unset -f provider_import_rrset_limit provider_export_type_supported
  # shellcheck source=/dev/null
  source "$provider_file"
}

restore_active_domain_config() {
  local domain="$1"

  load_domain_config "$domain" || return 1
  load_provider "$DNS_PROVIDER"
}

normalize_record_name() {
  local input="$1"
  local domain="$2"
  local zone_name="${DNS_ZONE_NAME:-$domain}"
  local input_name
  local input_lower
  local domain_lower
  local zone_lower

  input="${input:-@}"
  domain="${domain%.}"
  zone_name="${zone_name%.}"
  if [[ "$input" == "@" ]]; then
    dns_fqdn "$domain"
  elif [[ "$input" == *"." ]]; then
    printf '%s' "$input"
  else
    input_name="${input%.}"
    input_lower="${input_name,,}"
    domain_lower="${domain,,}"
    zone_lower="${zone_name,,}"
    if [[ "$input_lower" == "$domain_lower" || "$input_lower" == *".${domain_lower}" ||
          "$input_lower" == "$zone_lower" || "$input_lower" == *".${zone_lower}" ]]; then
      dns_fqdn "$input_name"
    else
      dns_fqdn "${input_name}.${domain}"
    fi
  fi
}

record_name_in_selected_zone() {
  local name="${1%.}"
  local zone_name="${DNS_ZONE_NAME:-$DNS_DOMAIN}"

  zone_name="${zone_name%.}"
  name="${name,,}"
  zone_name="${zone_name,,}"
  [[ "$name" == "$zone_name" || "$name" == *".${zone_name}" ]]
}

normalize_record_target_name() {
  local input="$1"
  local zone_name="${DNS_ZONE_NAME:-$DNS_DOMAIN}"

  if [[ "$input" == "@" ]]; then
    dns_fqdn "$zone_name"
  elif [[ "$input" == *"." ]]; then
    printf '%s' "$input"
  elif [[ "$input" == *"."* ]]; then
    dns_fqdn "$input"
  else
    dns_fqdn "${input}.${zone_name%.}"
  fi
}

dns_names_equal() {
  [[ "${1,,}" == "${2,,}" ]]
}

show_self_cname_error() {
  printf '%s\n\n' "${MSG[dns_records.self_cname]}"
  printf '%s: %s\n' "${MSG[dns_records.record_name]}" "$YELLOW$1$WHITE" \
    "${MSG[dns_records.record_value]}" "$YELLOW$2$WHITE"
  printf '\n%s\n' "${MSG[dns_records.cname_hint]}"
}

show_short_name_expansion() {
  local type="$1" input="$2" normalized="$3"
  local zone_name="${DNS_ZONE_NAME:-$DNS_DOMAIN}"
  local prompt="${MSG[dns_records.short_target]}"

  if [[ "$type" == MX ]]; then prompt="${MSG[dns_records.short_mx]}"; fi
  printf -- "\n$prompt\n\n" "$YELLOW$input$WHITE"
  printf -- "${MSG[dns_records.short_zone]}\n" "$GREEN${zone_name%.}$WHITE"
  printf -- "${MSG[dns_records.full_name]}\n\n" "$GREEN$normalized$WHITE"
}

show_record_name_expansion() {
  printf -- "\n${MSG[dns_records.relative_name]}\n\n" "$YELLOW$1$WHITE"
  printf -- "${MSG[dns_records.relative_site]}\n" "$GREEN${DNS_DOMAIN%.}$WHITE"
  printf -- "${MSG[dns_records.full_name]}\n" "$GREEN$2$WHITE"
}

# Подстановка команды отбрасывает завершающие переводы строк TXT.
dns_read_record_value() {
  local index="$1" value_index="$2"
  ((value_index >= 0)) || return 1
  IFS= read -r -d '' "$3" < <(
    jq -j --argjson index "$value_index" '.[$index] | select(. != null) | tostring, "\u0000"' \
      <<< "${DNS_RECORD_VALUES[$index]}"
  )
}

record_value_label() {
  local value="${1//[[:cntrl:]]/ }" limit="${DNS_RECORD_VALUE_WIDTH:-72}"

  if ((${#value} > limit)); then
    printf '%s...' "${value:0:limit-3}"
  else
    printf '%s' "$value"
  fi
}

record_menu_row_label() {
  local type="$1"
  local name="$2"
  local value="$3"
  local name_suffix_width

  if ((${#name} > DNS_RECORD_NAME_WIDTH)); then
    name_suffix_width=$((DNS_RECORD_NAME_WIDTH - 3))
    name="...${name: -name_suffix_width}"
  fi
  printf "%-${DNS_RECORD_TYPE_WIDTH}s │ %${DNS_RECORD_NAME_WIDTH}s │ %s" "$type" "$name" "$(record_value_label "$value")"
}

dns_check_record() {
  local name="$1" type="$2" value="$3" mode="$4" i existing_type

  if [[ -z "$value" ]]; then
    printf '%s\n' "${MSG[dns_records.missing_value]}" >&2
    return 1
  fi
  if [[ "$type" == CNAME ]] && dns_names_equal "$name" "$value"; then
    show_self_cname_error "$name" "$value" >&2
    return 1
  fi
  if ! load_records_cache; then
    printf '%s\n' "${MSG[dns_records.check_failed]}" >&2
    return 1
  fi

  for i in "${!DNS_RECORD_TYPES[@]}"; do
    dns_names_equal "${DNS_RECORD_NAMES[$i]}" "$name" || continue
    existing_type="${DNS_RECORD_TYPES[$i]}"
    if [[ "$existing_type" == "$type" ]]; then
      [[ "$mode" != update ]] || continue
      if jq -e --arg value "$value" 'index($value) != null' <<< "${DNS_RECORD_VALUES[$i]}" >/dev/null; then
        printf -- "${MSG[dns_records.duplicate]}\n" "$YELLOW$type $name$WHITE" >&2
        return 1
      fi
      if [[ "$DNS_PROVIDER" == selectel && "$type" != CNAME && "$5" != "${DNS_RECORD_TTLS[$i]}" ]]; then
        printf -- "${MSG[dns_selectel.keep_ttl]}\n" "$YELLOW${DNS_RECORD_TTLS[$i]}$WHITE"
      fi
    fi
    if [[ "$type" == CNAME || "$existing_type" == CNAME ]]; then
      printf -- "${MSG[dns_records.conflict]}\n" "$YELLOW$name$WHITE" >&2
      return 1
    fi
  done
  return 0
}

find_best_dns_zone() {
  local domain="$1"
  local configured_zone="${DNS_ZONE_NAME:-}"
  local tried_zone=""
  local candidate="${domain%.}"
  local candidate_fqdn
  local parent
  local result_file
  local error_file

  result_file="$(mktemp)" || return 1
  error_file="$(mktemp)" || {
    rm -f "$result_file"
    return 1
  }

  if [[ -n "$configured_zone" ]]; then
    tried_zone="$(dns_fqdn "$configured_zone")"
    DNS_PROVIDER_ERROR=""
    if provider_find_zone "$configured_zone" > "$result_file" 2> "$error_file"; then
      cat "$result_file"
      rm -f "$result_file" "$error_file"
      return 0
    fi
    if [[ "${DNS_PROVIDER_ERROR:-}" != "zone_not_found" ]]; then
      cat "$error_file" >&2
      rm -f "$result_file" "$error_file"
      return 1
    fi
  fi

  DNS_ZONE_ID=""
  DNS_ZONE_NAME=""
  while [[ "$candidate" == *.* ]]; do
    candidate_fqdn="$(dns_fqdn "$candidate")"
    if [[ "$candidate_fqdn" != "$tried_zone" ]]; then
      : > "$result_file"
      : > "$error_file"
      DNS_ZONE_ID=""
      DNS_ZONE_NAME=""
      DNS_PROVIDER_ERROR=""
      if provider_find_zone "$candidate" > "$result_file" 2> "$error_file"; then
        cat "$result_file"
        rm -f "$result_file" "$error_file"
        return 0
      fi
      if [[ "${DNS_PROVIDER_ERROR:-}" != "zone_not_found" ]]; then
        cat "$error_file" >&2
        rm -f "$result_file" "$error_file"
        return 1
      fi
    fi

    parent="${candidate#*.}"
    [[ "$parent" == *.* ]] || break
    candidate="$parent"
  done

  rm -f "$result_file" "$error_file"
  DNS_PROVIDER_ERROR="zone_not_found"
  printf -- "${MSG[dns.zone_missing]}\n" "${YELLOW}$domain${WHITE}" "${YELLOW}$(dns_provider_label "$DNS_PROVIDER")${WHITE}" >&2
  return 1
}

provider_prepare() {
  if ! provider_auth; then
    return 1
  fi
  find_best_dns_zone "$DNS_DOMAIN" >/dev/null || return 1
}

# Проверки, одинаковые для добавления и замены, выполняем ещё до выбора режима.
validate_provider_import_types() {
  local type ttl name records_json key owner
  local apex="${DNS_ZONE_NAME%.}."
  local -A seen_types=() seen_ttls=()
  local -a unsupported_types=()
  local -A unsupported_seen=()

  while IFS=$'\t' read -r type ttl name records_json; do
    [[ -n "$type" ]] || continue
    if ! record_name_in_selected_zone "$name"; then
      printf -- "${MSG[dns_zone.outside]}\n" "$YELLOW$name$WHITE" "$GREEN${DNS_ZONE_NAME%.}$WHITE" >&2
      return 1
    fi
    if ! provider_import_type_supported "$type"; then
      if [[ ! -v unsupported_seen[$type] ]]; then
        unsupported_types+=("$type")
        unsupported_seen[$type]=1
      fi
      continue
    fi

    owner="${name,,}"
    key="$type $owner"
    if [[ "$type" == CNAME ]]; then
      if [[ -n "${seen_types[$owner]:-}" || "$owner" == "${apex,,}" ]] ||
        ! jq -e --arg owner "$owner" '(unique | length) == 1 and (.[0] | ascii_downcase) != $owner' <<< "$records_json" >/dev/null; then
        printf -- "${MSG[dns_zone.conflict]}\n" "$YELLOW${name%.}$WHITE" >&2
        return 1
      fi
    elif [[ "${seen_types[$owner]:-}" == CNAME ]]; then
      printf -- "${MSG[dns_zone.conflict]}\n" "$YELLOW${name%.}$WHITE" >&2
      return 1
    fi
    seen_types[$owner]="$type"
    if [[ "$DNS_PROVIDER" == selectel && -n "${seen_ttls[$key]:-}" && "${seen_ttls[$key]}" != "$ttl" ]]; then
      printf -- "${MSG[dns_zone.different_ttl]}\n" "$YELLOW$type $name$WHITE" >&2
      return 1
    fi
    seen_ttls[$key]="$ttl"
  done <<< "$1"

  if ((${#unsupported_types[@]})); then
    printf -- "${MSG[dns_zone.unsupported]}\n" "$YELLOW$(dns_provider_label "$DNS_PROVIDER")$WHITE" "$YELLOW${unsupported_types[*]}$WHITE" >&2
    return 1
  fi
}

# До первого удаления определяем весь набор будущих запросов. Лимит Selectel
# относится к группам, а лимит ClouDNS — к отдельным записям.
dns_plan_zone_import() {
  local rows="$1" mode="$2"
  local -n plan_ref="$3"
  local i type ttl name owner key records_json count value used total="$DNS_PROVIDER_TOTAL"
  local rrset_limit=0 normalized
  local -a values=() additions=()
  local -A occupied=() existing=() active_type=() retained_ttl=()

  if declare -F provider_import_rrset_limit >/dev/null; then
    rrset_limit="$(provider_import_rrset_limit)" || return 1
    if [[ ! "$rrset_limit" =~ ^[1-9][0-9]*$ ]]; then
      printf '%s\n' "${MSG[dns_zone.invalid_limit]}" >&2
      return 1
    fi
  fi
  for i in "${!DNS_RECORD_TYPES[@]}"; do
    type="${DNS_RECORD_TYPES[i]}"
    owner="${DNS_RECORD_NAMES[i],,}"
    key="$type $owner"
    if ((DNS_RECORD_DISABLED[i])); then retained_ttl[$key]="${DNS_RECORD_TTLS[i]}"; fi
    if [[ "$mode" == replace && "$type" != NS && "$type" != SOA ]]; then
      if ((rrset_limit)); then
        if ((DNS_RECORD_DISABLED[i] || !DNS_RECORD_COUNTS[i])); then
          occupied[$key]="${DNS_RECORD_DISABLED[i]}"
        else
          total=$((total - 1))
        fi
      else
        total=$((total - DNS_RECORD_COUNTS[i]))
      fi
      continue
    fi
    if ((DNS_RECORD_COUNTS[i])); then active_type[$owner]="$type"; fi
    occupied[$key]=$((DNS_RECORD_COUNTS[i] + DNS_RECORD_DISABLED[i]))
    mapfile -d '' -t values < <(jq -j '.[] | ., "\u0000"' <<< "${DNS_RECORD_VALUES[i]}")
    ((${#values[@]} == DNS_RECORD_COUNTS[i])) || return 1
    for value in "${values[@]}"; do
      normalize_dns_value_for_comparison "$type" "$value" normalized
      existing["$key $normalized"]=1
    done
  done

  while IFS=$'\t' read -r type ttl name records_json; do
    [[ -n "$type" ]] || continue
    owner="${name,,}"
    key="$type $owner"
    # У одного имени в ClouDNS могут быть записи с разными TTL. Сравниваем
    # со всеми группами и не отправляем одно значение из файла дважды.
    count="$(jq 'length' <<< "$records_json")" || return 1
    mapfile -d '' -t values < <(jq -j '.[] | ., "\u0000"' <<< "$records_json")
    if ((${#values[@]} != count)); then
      printf -- "${MSG[dns_zone.invalid_group]}\n" "$YELLOW$type $name$WHITE" >&2
      return 1
    fi
    additions=()
    for value in "${values[@]}"; do
      normalize_dns_value_for_comparison "$type" "$value" normalized
      [[ -z "${existing["$key $normalized"]:-}" ]] || continue
      existing["$key $normalized"]=1
      additions+=("$value")
    done
    count="${#additions[@]}"
    ((count)) || continue
    if [[ -n "${active_type[$owner]:-}" && ( "$type" == CNAME || "${active_type[$owner]}" == CNAME ) ]]; then
      printf -- "${MSG[dns_zone.conflict]}\n" "$YELLOW${name%.}$WHITE" >&2
      return 1
    fi
    if ((rrset_limit)); then
      if [[ "$mode" == replace && -n "${retained_ttl[$key]:-}" && "${retained_ttl[$key]}" != "$ttl" ]]; then
        printf -- "${MSG[dns_zone.different_ttl]}\n" "$YELLOW$type $name$WHITE" >&2
        return 1
      fi
      used="${occupied[$key]:-0}"
      if ((used + count > rrset_limit)); then
        printf -- "${MSG[dns_zone.set_limit]}\n" "$YELLOW$type $name$WHITE" \
          "$YELLOW$((used + count))$WHITE" "$YELLOW$rrset_limit$WHITE" >&2
        return 1
      fi
      if [[ -z "${occupied[$key]+x}" ]]; then total=$((total + 1)); fi
    else
      total=$((total + count))
    fi
    if ((total > DNS_PROVIDER_LIST_LIMIT)); then
      printf -- "${MSG[dns_zone.list_limit]}\n" "$YELLOW$(dns_provider_label "$DNS_PROVIDER")$WHITE" \
        "$YELLOW$DNS_PROVIDER_LIST_LIMIT$WHITE" >&2
      return 1
    fi

    for value in "${additions[@]}"; do
      plan_ref+=("$type" "$ttl" "$name" "$value")
    done
  done <<< "$rows"
}

connect_provider() {
  local domain="$1" provider="$2" action="$3" previous="$4" label file status=0
  # Во время проверки providers/selectel.sh работает с токеном в памяти.
  # shellcheck disable=SC2034
  local DNS_CONNECTING=1

  label="$(dns_provider_label "$provider")"
  file="$(dns_provider_config_file "$domain" "$provider")"
  if [[ "$action" == saved ]]; then
    if [[ "$previous" == "$provider" && ! -f "$file" ]]; then
      file="$(dns_config_file "$domain")"
    fi
    if ! load_domain_config "$domain" "$file" || [[ "$DNS_PROVIDER" != "$provider" ]]; then
      printf -- "${MSG[dns.saved_failed]}\n" "$label" >&2
      return 1
    fi
    # При явном выборе проверяем доступ к зоне заново, даже если раньше знали её ID.
    DNS_ZONE_ID=""
    load_provider "$provider" || return 1
    show_dns_status "${MSG[dns.connecting]}"
  else
    if [[ "$provider" == selectel && -f "$file" ]]; then
      dns_when_selectel_unused "$domain" true || return 1
    fi
    dns_reset_connection "$domain"
    DNS_PROVIDER="$provider"
    load_provider "$provider" || return 1
    clear
    printf -- "${MSG[dns.setup]}\n\n" "${GREEN}$label${WHITE}" "${GREEN}$domain${WHITE}"
    provider_setup_config "$domain" || return $?
    printf -- "\n${MSG[dns.checking]}\n" "${GREEN}$(dns_fqdn "$domain")${WHITE}"
  fi

  provider_prepare || return 1
  if [[ "$provider" == selectel && "$action" != saved ]]; then
    dns_when_selectel_unused "$domain" save_domain_config "$domain" "$previous" "$action" || status=$?
  else
    save_domain_config "$domain" "$previous" "$action" || status=$?
  fi
  if ((status != 0)); then
    ((status == 2)) && return 1
    printf '%s\n' "${MSG[dns.save_failed]}" >&2
    return 1
  fi
  if [[ "$provider" == selectel ]]; then
    if [[ "${SELECTEL_TOKEN_EXPIRES_EPOCH:-0}" != 0 ]]; then
      selectel_save_cached_token || printf -- "${MSG[common.write_failed]}\n" "$(selectel_token_cache_file)" >&2
    elif [[ "$action" != saved ]]; then
      rm -f -- "$(selectel_token_cache_file)"
    fi
  fi
  if [[ "$action" == saved ]]; then
    printf -- "${MSG[dns.activated]}\n" "${GREEN}$label${WHITE}"
  else
    printf -- "${MSG[dns.verified]}\n" "${GREEN}$label${WHITE}"
    printf '%s: %s\n' "${MSG[dns.site]}" "${GREEN}$domain${WHITE}"
    printf -- "${MSG[dns.found]}\n" "${GREEN}$DNS_ZONE_NAME${WHITE}"
    printf -- "${MSG[dns.saved]}\n" "${YELLOW}$(dns_config_file "$domain")${WHITE}"
    printf -- "${MSG[dns.connected]}\n" "${GREEN}$label${WHITE}" "${GREEN}$domain${WHITE}"
  fi
  invalidate_records_cache
  DNS_MENU_DEFAULT_INDEX=0
  return 0
}

# Первое подключение и смена провайдера используют один набор действий.
dns_connection_menu() {
  local domain="$1" previous="$2" choice=0 status=0 provider action label
  local old_zone="${DNS_ZONE_NAME:-}" old_id="${DNS_ZONE_ID:-}"
  local old_token="${SELECTEL_TOKEN:-}" old_expiry="${SELECTEL_TOKEN_EXPIRES_EPOCH:-0}"
  local -a labels=() providers=() actions=()

  clear
  if [[ -n "$previous" ]]; then
    printf -- "${MSG[dns.switch_title]}\n" "${GREEN}$domain${WHITE}"
    printf -- "${MSG[dns.current]}\n" "${YELLOW}$(dns_provider_label "$previous")${WHITE}"
  else
    printf -- "${MSG[dns.domain]}\n" "${GREEN}$domain${WHITE}"
    printf '%s\n' "${MSG[dns.not_connected]}"
  fi
  for provider in selectel cloudns; do
    if [[ "$previous" == "$provider" || -f "$(dns_provider_config_file "$domain" "$provider")" ]]; then
      printf -v label -- "${MSG[dns.select_saved]}" "$(dns_provider_label "$provider")"
      labels+=("$label")
      providers+=("$provider")
      actions+=(saved)
    fi
  done
  if ((${#labels[@]})); then
    printf '\n%s\n' "${MSG[dns.saved_hint]}"
  fi
  for provider in selectel cloudns; do
    printf -v label -- "${MSG[dns.connect]}" "$(dns_provider_label "$provider")"
    labels+=("$label")
    providers+=("$provider")
    actions+=(connect)
  done
  if [[ -n "$previous" ]]; then
    labels+=("${MSG[common.back]}")
  else
    labels+=("${MSG[common.exit]}")
  fi

  printf '\n'
  vertical_menu current 2 0 32 "${labels[@]}" || choice=$?
  ((choice < ${#actions[@]})) || return 130
  action="${actions[choice]}"
  connect_provider "$domain" "${providers[choice]}" "$action" "$previous" || status=$?
  if ((status == 0)); then
    if [[ "$action" != saved || -n "$previous" ]]; then wait_for_enter; fi
    return 0
  fi

  # После отмены или ошибки возвращаем прежние функции, зону и токен текущего сеанса.
  if [[ -n "$previous" ]]; then
    restore_active_domain_config "$domain" || fail "${MSG[dns.missing_config]}" "$domain"
    DNS_ZONE_NAME="$old_zone"
    DNS_ZONE_ID="$old_id"
    SELECTEL_TOKEN="$old_token"
    SELECTEL_TOKEN_EXPIRES_EPOCH="$old_expiry"
    if ((status != 130)); then
      printf -- "${MSG[dns.unchanged]}\n" "${GREEN}$(dns_provider_label "$previous")${WHITE}"
    fi
  else
    dns_reset_connection "$domain"
  fi
  if ((status != 130)); then wait_for_enter; fi
  return 1
}

dns_remove_local_config() {
  local domain="$1" provider="$2" dir saved
  dir="$(dns_config_dir "$domain")"
  saved="$(dns_provider_config_file "$domain" "$provider")"
  if [[ "$provider" == selectel ]]; then
    rm -f -- "$dir/selectel-token.sh" || return 1
  fi
  rm -f -- "$saved" && rm -f -- "$dir/config.sh"
}

dns_check_selectel_usage() {
  local saved="$1" usage
  shift
  # Синхронизация может использовать файл даже после смены провайдера сайта.
  usage="$(selectel_cert_dns_config_usage "$saved")" || {
    printf '%s\n' "${MSG[dns.usage_failed]}" >&2
    return 2
  }
  if [[ "$usage" == in-use ]]; then
    printf '%s\n' "${MSG[dns.in_use]}" >&2
    return 2
  fi
  [[ "$usage" == unused ]] || return 1
  "$@"
}

dns_when_selectel_unused() (
  local saved script="$RISH_HOME/scripts/certificates/selectel.sh"
  saved="$(dns_provider_config_file "$1" selectel)"
  shift
  # Загружаем общую проверку и блокировку в отдельной оболочке, не меняя словарь DNS.
  [[ -r "$script" ]] || return 1
  # shellcheck source=/dev/null
  source "$script" || return 1
  rish_load_messages dns || return 1
  selectel_cert_run_locked dns_check_selectel_usage "$saved" "$@"
)

delete_dns_provider_connection() {
  local domain="$1" provider="$DNS_PROVIDER" label choice=0 status=0
  label="$(dns_provider_label "$provider")"
  clear
  printf -- "${MSG[dns.disconnect_title]}\n\n" "${YELLOW}$label${WHITE}" "${GREEN}$domain${WHITE}"
  printf '%s\n%s\n\n' "${MSG[dns.disconnect_local]}" "${MSG[dns.disconnect_remote]}"
  vertical_menu current 2 0 42 "${MSG[common.cancel]}" "${MSG[dns.disconnect]}" || choice=$?
  ((choice == 1)) || return 1
  if [[ "$provider" == selectel ]]; then
    dns_when_selectel_unused "$domain" dns_remove_local_config "$domain" selectel || status=$?
  else
    dns_remove_local_config "$domain" "$provider" || status=$?
  fi
  if ((status != 0)); then
    if ((status != 2)); then
      printf -- "${MSG[dns.disconnect_failed]}\n" "${YELLOW}$label${WHITE}" >&2
    fi
    wait_for_enter
    return 1
  fi
  invalidate_records_cache
  dns_reset_connection "$domain"
  printf -- "${MSG[dns.disconnected]}\n" "${YELLOW}$label${WHITE}" "${GREEN}$domain${WHITE}"
  wait_for_enter
  return 0
}

load_records_cache() {
  if [[ "$DNS_RECORD_CACHE_LOADED" -eq 1 ]]; then
    return 0
  fi

  DNS_RECORD_TYPES=()
  DNS_RECORD_TTLS=()
  DNS_RECORD_NAMES=()
  DNS_RECORD_VALUES=()
  DNS_RECORD_REFS=()
  DNS_RECORD_COUNTS=()
  DNS_RECORD_DISABLED=()
  DNS_ZONE_ACTIVE_COUNT=0
  DNS_ZONE_DISABLED_COUNT=0
  DNS_PROVIDER_TOTAL=0
  DNS_RECORD_LABELS=()
  DNS_RECORD_MENU_INDEXES=()
  DNS_RECORD_VALUE_INDEXES=()
  DNS_RECORD_ROW_VALUES=()
  DNS_RECORD_VALUE_REFS=()
  DNS_RECORD_MENU_TOTAL_ROWS=0
  DNS_RECORD_MENU_TRUNCATED=0
  DNS_RECORD_TYPE_WIDTH=4
  DNS_RECORD_NAME_WIDTH=0

  local type
  local ttl
  local name
  local records_json
  local refs_json
  local records_tmp
  local value
  local value_ref
  local i
  local first_value
  local value_index
  local records_invalid=0 value_count disabled
  local size columns DNS_RECORD_VALUE_WIDTH=72

  records_tmp="$(mktemp)" || return 1
  if ! provider_list_records "$DNS_ZONE_ID" > "$records_tmp"; then
    rm -f "$records_tmp"
    return 1
  fi

  while IFS=$'\t' read -r type ttl name records_json refs_json disabled; do
    [[ -n "$type" ]] || continue
    refs_json="${refs_json:-[]}"
    disabled="${disabled:-0}"
    # NUL разделяет значения при чтении в Bash. Внутри TXT он сместил бы индексы и ID.
    if [[ ! "$disabled" =~ ^[0-9]+$ ]] || ! value_count="$(jq -er '
      select(type == "array" and all(.[]; type == "string" and index("\u0000") == null)) | length
    ' <<< "$records_json" 2>/dev/null)"; then
      printf -- "${MSG[dns.values_invalid]}\n" "${YELLOW}$type $name${WHITE}" >&2
      records_invalid=1
      break
    fi
    if ! jq -e --argjson count "$value_count" '
      type == "array" and length == $count and all(.[]; type == "number" or
        (type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))
    ' <<< "$refs_json" >/dev/null 2>&1; then
      printf -- "${MSG[dns.ids_invalid]}\n" "${YELLOW}$type $name${WHITE}" >&2
      records_invalid=1
      break
    fi
    DNS_RECORD_TYPES+=("$type")
    DNS_RECORD_TTLS+=("$ttl")
    DNS_RECORD_NAMES+=("$name")
    DNS_RECORD_VALUES+=("$records_json")
    DNS_RECORD_REFS+=("$refs_json")
    DNS_RECORD_COUNTS+=("$value_count")
    DNS_RECORD_DISABLED+=("$disabled")
    if [[ "$type" != NS && "$type" != SOA ]]; then
      DNS_ZONE_ACTIVE_COUNT=$((DNS_ZONE_ACTIVE_COUNT + value_count))
      DNS_ZONE_DISABLED_COUNT=$((DNS_ZONE_DISABLED_COUNT + disabled))
    fi
    if ((${#type} > DNS_RECORD_TYPE_WIDTH)); then
      DNS_RECORD_TYPE_WIDTH=${#type}
    fi
    if ((${#name} > DNS_RECORD_NAME_WIDTH)); then
      DNS_RECORD_NAME_WIDTH=${#name}
    fi
  done < "$records_tmp"
  rm -f "$records_tmp"
  ((records_invalid == 0)) || return 1

  if ((DNS_RECORD_NAME_WIDTH < 8)); then
    DNS_RECORD_NAME_WIDTH=8
  elif ((DNS_RECORD_NAME_WIDTH > 32)); then
    DNS_RECORD_NAME_WIDTH=32
  fi

  size="$(stty size 2>/dev/null)" || size=""
  columns="${size#* }"
  if [[ "$columns" =~ ^[1-9][0-9]*$ ]]; then
    # Две разделительные колонки, отступ и рамка vertical_menu.
    DNS_RECORD_VALUE_WIDTH=$((columns - DNS_RECORD_TYPE_WIDTH - DNS_RECORD_NAME_WIDTH - 14))
    if ((DNS_RECORD_VALUE_WIDTH > 72)); then DNS_RECORD_VALUE_WIDTH=72; fi
    if ((DNS_RECORD_VALUE_WIDTH < 4)); then DNS_RECORD_VALUE_WIDTH=4; fi
  fi

  for i in "${!DNS_RECORD_TYPES[@]}"; do
    first_value=1
    value_index=0
    while IFS= read -r -d '' value; do
      value_ref="$(jq -r --argjson index "$value_index" '.[$index] // ""' <<< "${DNS_RECORD_REFS[$i]}")"
      DNS_RECORD_LABELS+=("$(record_menu_row_label "${DNS_RECORD_TYPES[$i]}" "${DNS_RECORD_NAMES[$i]}" "$value")")
      first_value=0
      DNS_RECORD_MENU_INDEXES+=("$i")
      DNS_RECORD_VALUE_INDEXES+=("$value_index")
      DNS_RECORD_ROW_VALUES+=("$value")
      DNS_RECORD_VALUE_REFS+=("$value_ref")
      value_index=$((value_index + 1))
    done < <(jq -j '.[] | ., "\u0000"' <<< "${DNS_RECORD_VALUES[$i]}")
    if ((first_value)); then
      DNS_RECORD_LABELS+=("$(record_menu_row_label "${DNS_RECORD_TYPES[$i]}" "${DNS_RECORD_NAMES[$i]}" "${MSG[dns.empty]}")")
      DNS_RECORD_MENU_INDEXES+=("$i")
      DNS_RECORD_VALUE_INDEXES+=("-1")
      DNS_RECORD_ROW_VALUES+=("")
      DNS_RECORD_VALUE_REFS+=("")
    fi
  done

  DNS_RECORD_MENU_TOTAL_ROWS="${#DNS_RECORD_LABELS[@]}"
  if ((DNS_RECORD_MENU_TOTAL_ROWS > DNS_RECORD_MENU_LIMIT)); then
    DNS_RECORD_LABELS=("${DNS_RECORD_LABELS[@]:0:DNS_RECORD_MENU_LIMIT}")
    DNS_RECORD_MENU_INDEXES=("${DNS_RECORD_MENU_INDEXES[@]:0:DNS_RECORD_MENU_LIMIT}")
    DNS_RECORD_VALUE_INDEXES=("${DNS_RECORD_VALUE_INDEXES[@]:0:DNS_RECORD_MENU_LIMIT}")
    DNS_RECORD_ROW_VALUES=("${DNS_RECORD_ROW_VALUES[@]:0:DNS_RECORD_MENU_LIMIT}")
    DNS_RECORD_VALUE_REFS=("${DNS_RECORD_VALUE_REFS[@]:0:DNS_RECORD_MENU_LIMIT}")
    DNS_RECORD_MENU_TRUNCATED=1
  fi

  DNS_RECORD_CACHE_LOADED=1
}

invalidate_records_cache() {
  DNS_RECORD_CACHE_LOADED=0
}

choose_record_type() {
  local choice=0
  local -a types=(A AAAA CNAME MX TXT)

  printf '%s\n' "${MSG[dns_records.choose_type]}"
  vertical_menu current 2 0 10 "${types[@]}" "${MSG[common.cancel]}" || choice=$?
  ((choice < ${#types[@]})) || return 1
  printf '\033[1A\033[2K'
  SELECTED_RECORD_TYPE="${types[choice]}"
}

read_record_value() {
  local type="$1" result_var="$2" current="${3:-}" priority=10 target="" input_value

  if [[ "$type" == MX ]]; then
    if [[ "$current" =~ ^([0-9]+)[[:space:]]+(.+)$ ]]; then
      priority="${BASH_REMATCH[1]}"
      target="${BASH_REMATCH[2]}"
    else
      target="$current"
    fi
    rish_read_input priority "${MSG[dns_records.mx_priority]}" "$priority"
    rish_read_input input_value "${MSG[dns_records.mx_server]}" "$target"
    if [[ ! "$priority" =~ ^0*([0-9]{1,5})$ ]] || ((10#${BASH_REMATCH[1]} > 65535)); then
      printf '%s\n' "${MSG[dns_records.invalid_priority]}" >&2
      return 1
    fi
    priority=$((10#${BASH_REMATCH[1]}))
    if [[ -z "$input_value" ]]; then
      printf '%s\n' "${MSG[dns_records.missing_server]}" >&2
      return 1
    fi
  elif [[ "$type" == TXT ]]; then
    # В TXT начальные и конечные пробелы входят в значение.
    IFS= rish_read_input input_value "${MSG[dns_records.record_value]}: " "$current"
  else
    rish_read_input input_value "${MSG[dns_records.record_value]}: " "$current"
  fi

  if [[ -n "$input_value" && ( "$type" == CNAME || "$type" == MX ) ]]; then
    target="$(normalize_record_target_name "$input_value")"
    if [[ "$input_value" != "@" && "$input_value" != *"."* ]]; then
      show_short_name_expansion "$type" "$input_value" "$target"
    fi
    input_value="$target"
    if [[ "$type" == MX ]]; then input_value="$priority $target"; fi
  fi
  printf -v "$result_var" '%s' "$input_value"
}

dns_read_ttl() {
  local input
  rish_read_input input "TTL: " "$2"
  if [[ ! "$input" =~ ^0*([0-9]{1,10})$ ]] || ((10#${BASH_REMATCH[1]} > 2147483647)); then
    printf '%s\n' "${MSG[dns_records.invalid_ttl]}" >&2
    return 1
  fi
  printf -v "$1" '%d' "$((10#${BASH_REMATCH[1]}))"
}

create_record() {
  local type name_input name default_value="" value ttl

  clear
  printf -- "${MSG[dns_records.create]}\n" "$GREEN$DNS_DOMAIN$WHITE"
  choose_record_type || return 0
  type="$SELECTED_RECORD_TYPE"
  printf '%s: %s\n' "${MSG[dns_records.record_type]}" "$GREEN$type$WHITE"

  rish_read_input name_input "${MSG[dns_records.input_name]}" "@"
  name_input="${name_input:-@}"
  if [[ "$name_input" == *"@"* && "$name_input" != "@" ]]; then
    printf -- "${MSG[dns_records.bad_name]}\n\n" "$YELLOW$name_input$WHITE" >&2
    printf -- "${MSG[dns_records.at_hint]}\n" "$YELLOW@$WHITE" "$GREEN${DNS_DOMAIN%.}$WHITE" >&2
    wait_for_enter
    return
  fi
  name="$(normalize_record_name "$name_input" "$DNS_DOMAIN")"
  if ! record_name_in_selected_zone "$name"; then
    printf -- "${MSG[dns_records.outside_zone]}\n" "$YELLOW$name$WHITE" "$GREEN${DNS_ZONE_NAME%.}$WHITE" >&2
    printf '%s\n' "${MSG[dns_records.zone_hint]}" >&2
    wait_for_enter
    return
  fi
  if [[ "$name_input" != "@" && "$name_input" != *"." ]] && ! dns_names_equal "$name" "$(dns_fqdn "$name_input")"; then
    show_record_name_expansion "$name_input" "$name"
  fi
  if [[ "$type" == A ]]; then
    default_value="$(server_ipv4)" || default_value=""
    [[ "$default_value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || default_value=""
  fi

  if ! read_record_value "$type" value "$default_value" ||
    ! dns_read_ttl ttl "${DNS_DEFAULT_TTL:-3600}" ||
    ! dns_check_record "$name" "$type" "$value" create "$ttl"; then
    wait_for_enter
    return
  fi
  if provider_add_record_value "$DNS_ZONE_ID" "$name" "$type" "$ttl" "$value"; then
    printf -- "${MSG[dns_records.created]}\n" "$GREEN$type ${name%.}$WHITE"
  else
    printf '\n%s\n' "${MSG[dns_records.create_failed]}" >&2
  fi
  # При обрыве связи провайдер мог применить изменение до потери ответа.
  invalidate_records_cache
  wait_for_enter
}

dns_update_record() {
  local name="$1" type="$2" old_value="$3" new_value="$4" ttl="$5" value_ref="$6"
  if provider_update_record_value "$DNS_ZONE_ID" "$name" "$type" "$old_value" "$new_value" "$ttl" "$value_ref"; then
    printf -- "${MSG[dns_records.updated]}\n" "$GREEN$type ${name%.}$WHITE"
  else
    printf '\n%s\n' "${MSG[dns_records.update_failed]}" >&2
  fi
  invalidate_records_cache
  wait_for_enter
}

edit_record() {
  local index="$1" current_value="$2" value_ref="$3"
  local type="${DNS_RECORD_TYPES[$index]}" name="${DNS_RECORD_NAMES[$index]}" new_value new_ttl

  clear
  printf '%s\n\n' "${MSG[dns_records.edit]}"
  printf '%s: %s\n' "${MSG[dns_records.record_type]}" "$GREEN$type$WHITE" \
    "${MSG[dns_records.record_name]}" "$GREEN$name$WHITE"
  if [[ "$DNS_PROVIDER" == selectel ]]; then
    printf '%s\n' "${MSG[dns_selectel.shared_ttl]}"
  fi
  if ! read_record_value "$type" new_value "$current_value" ||
    ! dns_read_ttl new_ttl "${DNS_RECORD_TTLS[$index]}" ||
    ! dns_check_record "$name" "$type" "$new_value" update "$new_ttl"; then
    wait_for_enter
    return
  fi
  dns_update_record "$name" "$type" "$current_value" "$new_value" "$new_ttl" "$value_ref"
}

set_a_record_to_server_ip() {
  local index="$1" current_value="$2" value_ref="$3" ip_address="$4" choice=0
  clear
  if [[ ! "$ip_address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf '%s\n' "${MSG[dns_records.no_ipv4]}" >&2
    wait_for_enter
    return
  fi
  if ipv4_is_private "$ip_address"; then
    printf -- "${MSG[dns_records.private_ip]}\n" "$YELLOW$ip_address$WHITE" >&2
    vertical_menu current 2 0 12 "${MSG[common.cancel]}" "${MSG[common.apply]}" || choice=$?
    if ((choice != 1)); then
      printf '%s\n' "${MSG[dns_records.unchanged]}"
      wait_for_enter
      return
    fi
  fi

  printf -- "${MSG[dns_records.ipv4]}\n" "$GREEN$ip_address$WHITE"
  dns_update_record "${DNS_RECORD_NAMES[$index]}" A "$current_value" "$ip_address" "${DNS_RECORD_TTLS[$index]}" "$value_ref"
}

delete_record() {
  local index="$1" value="$2" value_ref="$3" choice=0
  local type="${DNS_RECORD_TYPES[$index]}" name="${DNS_RECORD_NAMES[$index]}"

  clear
  printf '%s\n\n' "${MSG[dns_records.delete]}"
  printf '%s: %s\n' "${MSG[dns_records.record_type]}" "$YELLOW$type$WHITE" \
    "${MSG[dns_records.record_name]}" "$YELLOW$name$WHITE" \
    "${MSG[dns_records.record_value]}" "$YELLOW$value$WHITE"
  printf '\n%s\n' "${MSG[dns_records.confirm_delete]}"
  vertical_menu current 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}" || choice=$?
  if ((choice != 1)); then
    printf '%s\n' "${MSG[dns_records.not_deleted]}"
    wait_for_enter
    return
  fi

  if provider_delete_record_value "$DNS_ZONE_ID" "$name" "$type" "$value" "$value_ref"; then
    if ((DNS_MENU_DEFAULT_INDEX == ${#DNS_RECORD_LABELS[@]})); then
      DNS_MENU_DEFAULT_INDEX=$((DNS_MENU_DEFAULT_INDEX - 1))
    fi
    printf '%s\n' "${MSG[dns_records.deleted]}"
  else
    printf '\n%s\n' "${MSG[dns_records.delete_failed]}" >&2
  fi
  invalidate_records_cache
  wait_for_enter
}

normalize_public_dns_txt_value() {
  local input="$1" i char digits quoted=0
  local -n txt_ref="$2"

  # dig разделяет строки TXT кавычками и выводит непечатаемые байты как \DDD.
  # Пробелы внутри кавычек и конечный перевод строки входят в значение.
  txt_ref=""
  for ((i = 0; i < ${#input}; i++)); do
    char="${input:i:1}"
    case "$char" in
      '"') quoted=$((1 - quoted)); continue ;;
      [[:space:]]) ((quoted)) || continue ;;
      \\)
        i=$((i + 1))
        digits="${input:i:3}"
        if [[ "$digits" =~ ^[0-9]{3}$ ]]; then
          ((10#$digits > 0 && 10#$digits < 256)) || return 1
          printf -v char '\\%03o' "$((10#$digits))"
          printf -v char '%b' "$char"
          i=$((i + 2))
        else
          char="${input:i:1}"
          [[ -n "$char" ]] || return 1
        fi
        ;;
    esac
    txt_ref+="$char"
  done
  ((quoted == 0))
}

normalize_ipv6_address() {
  local value="${1,,}"
  local original="$value"
  local ipv4
  local prefix
  local ipv4_groups
  local left
  local right
  local group
  local normalized=""
  local missing
  local octet
  local -a octets=()
  local -a left_groups=()
  local -a right_groups=()
  local -a groups=()

  if [[ "$value" == *.* ]]; then
    ipv4="${value##*:}"
    prefix="${value%:*}"
    IFS='.' read -r -a octets <<< "$ipv4"
    if ((${#octets[@]} != 4)); then
      printf '%s' "$original"
      return
    fi
    for octet in "${octets[@]}"; do
      if [[ ! "$octet" =~ ^[0-9]+$ ]] || ((10#$octet > 255)); then
        printf '%s' "$original"
        return
      fi
    done
    printf -v ipv4_groups '%x:%x' \
      "$((10#${octets[0]} * 256 + 10#${octets[1]}))" \
      "$((10#${octets[2]} * 256 + 10#${octets[3]}))"
    value="${prefix}:${ipv4_groups}"
  fi

  if [[ "$value" == *::* ]]; then
    if [[ "${value#*::}" == *::* ]]; then
      printf '%s' "$original"
      return
    fi
    left="${value%%::*}"
    right="${value#*::}"
    [[ -z "$left" ]] || IFS=':' read -r -a left_groups <<< "$left"
    [[ -z "$right" ]] || IFS=':' read -r -a right_groups <<< "$right"
    missing=$((8 - ${#left_groups[@]} - ${#right_groups[@]}))
    if ((missing < 1)); then
      printf '%s' "$original"
      return
    fi
    groups=("${left_groups[@]}")
    while ((missing > 0)); do
      groups+=(0)
      missing=$((missing - 1))
    done
    groups+=("${right_groups[@]}")
  else
    IFS=':' read -r -a groups <<< "$value"
    if ((${#groups[@]} != 8)); then
      printf '%s' "$original"
      return
    fi
  fi

  for group in "${groups[@]}"; do
    if [[ ! "$group" =~ ^[0-9a-f]{1,4}$ ]]; then
      printf '%s' "$original"
      return
    fi
    printf -v group '%x' "$((16#$group))"
    if [[ -n "$normalized" ]]; then
      normalized+=":"
    fi
    normalized+="$group"
  done
  printf '%s' "$normalized"
}

normalize_dns_value_for_comparison() {
  local type="$1"
  local value="$2"
  local first
  local second
  local third
  local target
  local params

  if [[ "$type" != TXT ]]; then
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
  fi
  case "$type" in
    AAAA)
      value="$(normalize_ipv6_address "$value")"
      ;;
    ALIAS | CNAME | DNAME | NS | PTR)
      value="${value%.}"
      value="${value,,}"
      ;;
    MX)
      if [[ "$value" =~ ^([^[:space:]]+)[[:space:]]+(.+)$ ]]; then
        first="${BASH_REMATCH[1]}"
        target="${BASH_REMATCH[2]%.}"
        value="$first ${target,,}"
      fi
      ;;
    SRV)
      if [[ "$value" =~ ^([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+(.+)$ ]]; then
        first="${BASH_REMATCH[1]}"
        second="${BASH_REMATCH[2]}"
        third="${BASH_REMATCH[3]}"
        target="${BASH_REMATCH[4]%.}"
        value="$first $second $third ${target,,}"
      fi
      ;;
    HTTPS | SVCB)
      if [[ "$value" =~ ^([^[:space:]]+)[[:space:]]+([^[:space:]]+)([[:space:]]+.*)?$ ]]; then
        first="${BASH_REMATCH[1]}"
        target="${BASH_REMATCH[2]%.}"
        params="${BASH_REMATCH[3]}"
        value="$first ${target,,}$params"
      fi
      ;;
  esac
  printf -v "$3" '%s' "$value"
}

get_public_dns_record_answers() {
  local name="$1"
  local type="$2"
  local values_var="$3"
  local ttls_var="$4"
  local resolver="${5:-}"
  # shellcheck disable=SC2034
  local -n values_ref="$values_var"
  # shellcheck disable=SC2034
  local -n ttls_ref="$ttls_var"
  local answer
  local owner
  local ttl
  local dns_class
  local answer_type
  local value
  local -a dig_args=(+noall +comments +answer +time=2 +tries=3)

  values_ref=()
  ttls_ref=()
  PUBLIC_DNS_QUERY_STATUS=""
  if [[ "$type" == "ALIAS" || "$type" == "WR" ]]; then
    PUBLIC_DNS_QUERY_STATUS="UNSUPPORTED"
    return 5
  fi
  command -v dig >/dev/null 2>&1 || return 2
  if [[ -n "$resolver" ]]; then
    dig_args+=("@${resolver}")
  fi
  if ! answer="$(dig "${dig_args[@]}" "$name" "$type" 2>/dev/null)"; then
    return 2
  fi

  if [[ "$answer" =~ status:[[:space:]]*([A-Z]+), ]]; then
    PUBLIC_DNS_QUERY_STATUS="${BASH_REMATCH[1]}"
  else
    PUBLIC_DNS_QUERY_STATUS="UNKNOWN"
    return 4
  fi
  case "$PUBLIC_DNS_QUERY_STATUS" in
    NOERROR) ;;
    NXDOMAIN) return 3 ;;
    *) return 4 ;;
  esac

  while read -r owner ttl dns_class answer_type value; do
    [[ "$dns_class" == "IN" && "$answer_type" == "$type" ]] || continue
    # В ответ после CNAME могут попасть записи целевого домена.
    dns_names_equal "${owner%.}" "${name%.}" || continue
    if [[ "$type" == "TXT" ]]; then
      normalize_public_dns_txt_value "$value" value || {
        PUBLIC_DNS_QUERY_STATUS="INVALID_TXT"
        return 4
      }
    fi
    values_ref+=("$value")
    ttls_ref+=("$ttl")
  done <<< "$answer"

  ((${#values_ref[@]} > 0))
}

query_public_dns_resolver_to_file() {
  local name="$1"
  local type="$2"
  local resolver="$3"
  local output_file="$4"
  local tmp_file="${output_file}.tmp"
  local result=0
  local i
  local -a values=()
  local -a ttls=()

  get_public_dns_record_answers "$name" "$type" values ttls "$resolver" || result=$?
  {
    printf '%s\0%s\0' "$result" "${PUBLIC_DNS_QUERY_STATUS:-TRANSPORT}" || return 1
    for i in "${!values[@]}"; do
      printf '%s\0%s\0' "${ttls[$i]}" "${values[$i]}" || return 1
    done
  } > "$tmp_file" || return 1
  mv "$tmp_file" "$output_file"
}

wrap_dns_info_content() {
  local width="$2" compact="${5:-0}"
  local -n fields_ref="$1" plain_ref="$3" colored_ref="$4"
  local index label value color priority available chunk

  plain_ref=()
  colored_ref=()
  # Each row carries its caption, value, color and optional priority.
  for ((index = 0; index < ${#fields_ref[@]}; index += 4)); do
    label="${fields_ref[index]}"
    value="${fields_ref[index+1]//[[:cntrl:]]/ }"
    color="${fields_ref[index+2]}"
    priority="${fields_ref[index+3]}"
    if ((compact > 0)) && [[ -z "$label" ]]; then
      continue
    fi
    if ((compact > 1)) && [[ "$priority" == extra ]]; then
      continue
    fi

    [[ -z "$label" ]] || label+=": "
    while true; do
      available=$((width - ${#label}))
      ((available < 1)) && available=1
      chunk="${value:0:available}"
      plain_ref+=("$label$chunk")
      if [[ -n "$color" ]]; then
        colored_ref+=("$label$color$chunk$WHITE")
      else
        colored_ref+=("$label$chunk")
      fi
      ((${#value} > available)) || break
      value="${value:available}"
      label="↳ "
    done
  done
}

truncate_dns_info_value() {
  local value="$1"
  local max_length="${2:-40}"

  if ((${#value} > max_length)); then
    printf '%s…' "${value:0:max_length-1}"
  else
    printf '%s' "$value"
  fi
}

build_multi_resolver_public_content() {
  local result_var="$1"
  local type="$2"
  local name="$3"
  local selected_value="$4"
  local result_dir="$5"
  local states_var="$6"
  local -n public_content_ref="$result_var"
  local -n states_ref="$states_var"
  local -a labels=("${MSG[dns_records.system_dns]}" "Google" "Quad9 Secure")
  local -a details=()
  local -a data=()
  local -a display_indices=()
  local normalized_selected
  local normalized_public
  local result
  local value_found
  local display_index
  local answer_count
  local displayed_count
  local display_number
  local display_value
  local display_value_found
  local value_label
  local value_max_length
  local priority
  local max_display_values=4
  local available=0
  local checked=0
  local matched=0
  local unavailable=0
  local dns_errors=0
  local unsupported=0
  local nxdomain=0
  local pending=0
  local i
  local data_index
  local ttl
  local value
  local resolver_status
  local resolver_color
  local summary
  local summary_color="$YELLOW"

  normalize_dns_value_for_comparison "$type" "$selected_value" normalized_selected
  for i in "${!labels[@]}"; do
    answer_count=0
    resolver_color="$YELLOW"
    case "${states_ref[$i]}" in
      pending)
        pending=$((pending + 1))
        resolver_status="${MSG[dns_records.checking]}"
        ;;
      timeout)
        unavailable=$((unavailable + 1))
        resolver_status="${MSG[dns_records.no_response]}"
        resolver_color="$RED"
        ;;
      unsupported)
        unsupported=$((unsupported + 1))
        continue
        ;;
      done)
        data=()
        mapfile -d '' -t data < "${result_dir}/${i}.done"
        result="${data[0]:-2}"
        case "$result" in
          2)
            unavailable=$((unavailable + 1))
            resolver_status="${MSG[dns_records.no_response]}"
            resolver_color="$RED"
            ;;
          4)
            available=$((available + 1))
            dns_errors=$((dns_errors + 1))
            printf -v resolver_status -- "${MSG[dns_records.dns_error]}" "${data[1]:-UNKNOWN}"
            resolver_color="$RED"
            ;;
          5)
            unsupported=$((unsupported + 1))
            continue
            ;;
          1)
            available=$((available + 1))
            checked=$((checked + 1))
            resolver_status="${MSG[dns_records.no_answers]}"
            ;;
          3)
            available=$((available + 1))
            checked=$((checked + 1))
            nxdomain=$((nxdomain + 1))
            resolver_status="${MSG[dns_records.nxdomain]}"
            resolver_color="$RED"
            ;;
          *)
            available=$((available + 1))
            checked=$((checked + 1))
            value_found=0
            display_index=2
            display_indices=()
            answer_count=$(((${#data[@]} - 2) / 2))
            for ((data_index = 2; data_index + 1 < ${#data[@]}; data_index += 2)); do
              value="${data[$((data_index + 1))]}"
              normalize_dns_value_for_comparison "$type" "$value" normalized_public
              if [[ "$normalized_public" == "$normalized_selected" ]]; then
                value_found=1
                display_index="$data_index"
              fi
              if ((${#display_indices[@]} < max_display_values)); then
                display_indices+=("$data_index")
              fi
            done
            if ((value_found && answer_count > max_display_values)); then
              display_value_found=0
              for data_index in "${display_indices[@]}"; do
                if ((data_index == display_index)); then
                  display_value_found=1
                  break
                fi
              done
              if ((!display_value_found)); then
                display_indices[$((max_display_values - 1))]="$display_index"
              fi
            fi
            if ((value_found)); then
              matched=$((matched + 1))
              resolver_status="${MSG[dns_records.visible]}"
              resolver_color="$GREEN"
            else
              resolver_status="${MSG[dns_records.mismatch]}"
            fi
            if ((answer_count > 1)); then
              printf -v resolver_status -- "${MSG[dns_records.with_count]}" "$resolver_status" "$answer_count"
            fi
            ;;
        esac
        ;;
      *) continue ;;
    esac
    ((${#details[@]} == 0)) || details+=("" "" "" "")
    details+=("${labels[$i]}" "$resolver_status" "$resolver_color" "")
    ((answer_count > 0)) || continue

    ttl="${data[2]}"
    details+=("TTL" "$ttl" "$YELLOW" "")
    if ((answer_count == 1)); then
      value_label="${MSG[dns_records.value]}"
      value_max_length=$((DNS_RECORD_INFO_RIGHT_WIDTH - ${#value_label} - 2))
      value="$(truncate_dns_info_value "${data[3]}" "$value_max_length")"
      details+=("$value_label" "$value" "$GREEN" "")
    else
      display_number=1
      priority=""
      for data_index in "${display_indices[@]}"; do
        printf -v value_label -- "${MSG[dns_records.numbered_value]}" "$display_number"
        value_max_length=$((DNS_RECORD_INFO_RIGHT_WIDTH - ${#value_label} - 2))
        display_value="$(truncate_dns_info_value "${data[$((data_index + 1))]}" "$value_max_length")"
        details+=("$value_label" "$display_value" "$GREEN" "$priority")
        priority=extra
        display_number=$((display_number + 1))
      done
      displayed_count=${#display_indices[@]}
      if ((answer_count > displayed_count)); then
        details+=("${MSG[dns_records.more_records]}" "$((answer_count - displayed_count))" "$YELLOW" extra)
      fi
    fi
  done

  if ((unsupported == ${#labels[@]})); then
    printf -v summary -- "${MSG[dns_records.unsupported]}" "$type"
  elif ((pending > 0)); then
    summary="${MSG[dns_records.checking]}"
  elif ((available == 0)); then
    summary="${MSG[dns_records.unavailable]}"
    summary_color="$RED"
  elif ((nxdomain == available)); then
    summary="${MSG[dns_records.name_missing]}"
    summary_color="$RED"
  elif ((matched == 0 && dns_errors == 0)); then
    summary="${MSG[dns_records.value_missing]}"
    summary_color="$RED"
  elif ((matched == 0)); then
    summary="${MSG[dns_records.unconfirmed]}"
    summary_color="$RED"
  elif ((matched == checked && dns_errors == 0)); then
    summary="${MSG[dns_records.confirmed]}"
    summary_color="$GREEN"
  else
    printf -v summary -- "${MSG[dns_records.partial]}" "$matched" "$checked"
  fi

  public_content_ref=(
    "${MSG[dns_records.type]}" "$type" "$GREEN" ""
    "${MSG[dns_records.name]}" "$name" "$GREEN" ""
    "${MSG[dns_records.summary]}" "$summary" "$summary_color" ""
  )
  if ((unavailable > 0)); then
    public_content_ref+=("${MSG[dns_records.timeouts]}" "$unavailable" "$YELLOW" "")
  fi
  if ((dns_errors > 0)); then
    public_content_ref+=("${MSG[dns_records.errors]}" "$dns_errors" "$RED" "")
  fi
  public_content_ref+=("" "" "" "" "${details[@]}")
}

clear_dns_record_info_area() {
  local rows="$1"
  local i

  for ((i = 0; i < rows; i++)); do
    cursor_to "$((i + 1))" 1
    printf '\033[2K'
  done
  cursor_to 1 1
}

color_dns_box_content_line() {
  local lines_var="$1"
  local content_index="$2"
  local raw_content="$3"
  local colored_content="$4"
  local -n lines_ref="$lines_var"
  local line_index=$((content_index + 1))
  local pad_len
  local colored_line

  pad_len=$((${#lines_ref[$line_index]} - ${#raw_content} - 4))
  ((pad_len < 0)) && pad_len=0
  printf -v colored_line '│ %s%*s │' "$colored_content" "$pad_len" ''
  lines_ref[$line_index]="$colored_line"
}

cleanup_dns_record_info_queries() {
  local pid

  for pid in "${DNS_RECORD_INFO_QUERY_PIDS[@]}"; do
    terminate_dns_record_info_query_tree "$pid"
  done
  for pid in "${DNS_RECORD_INFO_QUERY_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  DNS_RECORD_INFO_QUERY_PIDS=()

  if [[ -n "$DNS_RECORD_INFO_RESULT_DIR" ]]; then
    rm -rf -- "$DNS_RECORD_INFO_RESULT_DIR"
    DNS_RECORD_INFO_RESULT_DIR=""
  fi
}

terminate_dns_record_info_query_tree() {
  local pid="$1"
  local child
  local -a children=()

  [[ "$pid" =~ ^[0-9]+$ ]] && ((pid > 1)) || return
  if command -v ps >/dev/null 2>&1; then
    mapfile -t children < <(ps -o pid= --ppid "$pid" 2>/dev/null)
  fi

  kill "$pid" 2>/dev/null || true
  for child in "${children[@]}"; do
    child="${child//[[:space:]]/}"
    [[ -n "$child" ]] || continue
    terminate_dns_record_info_query_tree "$child"
  done
}

restore_dns_record_info_traps() {
  if [[ -n "$DNS_RECORD_INFO_PREVIOUS_INT_TRAP" ]]; then
    eval "$DNS_RECORD_INFO_PREVIOUS_INT_TRAP"
  else
    trap - INT
  fi
  if [[ -n "$DNS_RECORD_INFO_PREVIOUS_TERM_TRAP" ]]; then
    eval "$DNS_RECORD_INFO_PREVIOUS_TERM_TRAP"
  else
    trap - TERM
  fi
  if [[ -n "$DNS_RECORD_INFO_PREVIOUS_HUP_TRAP" ]]; then
    eval "$DNS_RECORD_INFO_PREVIOUS_HUP_TRAP"
  else
    trap - HUP
  fi
  DNS_RECORD_INFO_PREVIOUS_INT_TRAP=""
  DNS_RECORD_INFO_PREVIOUS_TERM_TRAP=""
  DNS_RECORD_INFO_PREVIOUS_HUP_TRAP=""
}

handle_dns_record_info_signal() {
  local signal="$1"

  cleanup_dns_record_info_queries
  restore_dns_record_info_traps
  kill -s "$signal" "${BASHPID:-$$}"

  # Если предыдущий обработчик вернул управление или игнорирует сигнал,
  # продолжаем работу со своими обработчиками.
  install_dns_record_info_traps
}

install_dns_record_info_traps() {
  DNS_RECORD_INFO_PREVIOUS_INT_TRAP="$(trap -p INT)"
  DNS_RECORD_INFO_PREVIOUS_TERM_TRAP="$(trap -p TERM)"
  DNS_RECORD_INFO_PREVIOUS_HUP_TRAP="$(trap -p HUP)"
  trap 'handle_dns_record_info_signal INT' INT
  trap 'handle_dns_record_info_signal TERM' TERM
  trap 'handle_dns_record_info_signal HUP' HUP
}

print_record_info_boxes() {
  local left_var="$1"
  local right_var="$2"
  local -a left_content=() right_content=() left_colored=() right_colored=()
  local -a left_lines=()
  local -a right_lines=()
  local rows
  local projected_rows
  local i
  local terminal_columns="${COLUMNS:-0}"
  local terminal_lines="${LINES:-0}"
  local terminal_size
  local needed_columns
  local DNS_INFO_BOX_MIN_WIDTH
  local left_box_min_width="$DNS_RECORD_INFO_LEFT_WIDTH"
  local right_box_min_width="$DNS_RECORD_INFO_RIGHT_WIDTH"
  local stacked=0

  if terminal_size="$(stty size 2>/dev/null)"; then
    terminal_lines="${terminal_size% *}"
    terminal_columns="${terminal_size#* }"
  fi
  if [[ "$terminal_columns" =~ ^[0-9]+$ ]] && ((terminal_columns >= 30)); then
    # При вертикальном размещении оставляем место для рамки и отступа.
    ((left_box_min_width + 5 <= terminal_columns)) || left_box_min_width=$((terminal_columns - 5))
    ((right_box_min_width + 5 <= terminal_columns)) || right_box_min_width=$((terminal_columns - 5))
  fi
  wrap_dns_info_content "$left_var" "$left_box_min_width" left_content left_colored
  wrap_dns_info_content "$right_var" "$right_box_min_width" right_content right_colored

  DNS_INFO_BOX_MIN_WIDTH="$left_box_min_width"
  build_dns_info_box_lines left_lines "${MSG[dns_records.provider_title]}" "${left_content[@]}"
  DNS_INFO_BOX_MIN_WIDTH="$right_box_min_width"
  build_dns_info_box_lines right_lines "${MSG[dns_records.public_title]}" "${right_content[@]}"

  needed_columns=$((1 + ${#left_lines[0]} + 2 + ${#right_lines[0]}))
  if [[ "$terminal_columns" =~ ^[0-9]+$ ]] && ((terminal_columns > 0 && needed_columns > terminal_columns)); then
    stacked=1
    projected_rows=$((${#left_lines[@]} + 1 + ${#right_lines[@]}))
  else
    projected_rows=${#left_lines[@]}
    ((${#right_lines[@]} > projected_rows)) && projected_rows=${#right_lines[@]}
  fi

  if [[ "$terminal_lines" =~ ^[0-9]+$ ]] && ((terminal_lines > 0 && projected_rows >= terminal_lines)); then
    wrap_dns_info_content "$right_var" "$right_box_min_width" right_content right_colored 1
    projected_rows=$((${#right_content[@]} + 2))

    if ((stacked)); then
      projected_rows=$((projected_rows + ${#left_lines[@]} + 1))
    else
      ((${#left_lines[@]} <= projected_rows)) || projected_rows=${#left_lines[@]}
    fi
    if ((projected_rows >= terminal_lines)); then
      wrap_dns_info_content "$right_var" "$right_box_min_width" right_content right_colored 2
    fi
    DNS_INFO_BOX_MIN_WIDTH="$right_box_min_width"
    build_dns_info_box_lines right_lines "${MSG[dns_records.public_title]}" "${right_content[@]}"
  fi

  if ((!stacked)); then
    rows=${#left_content[@]}
    ((${#right_content[@]} > rows)) && rows=${#right_content[@]}
    while ((${#left_content[@]} < rows)); do left_content+=(""); done
    while ((${#right_content[@]} < rows)); do right_content+=(""); done
    DNS_INFO_BOX_MIN_WIDTH="$left_box_min_width"
    build_dns_info_box_lines left_lines "${MSG[dns_records.provider_title]}" "${left_content[@]}"
    DNS_INFO_BOX_MIN_WIDTH="$right_box_min_width"
    build_dns_info_box_lines right_lines "${MSG[dns_records.public_title]}" "${right_content[@]}"
  fi

  for i in "${!left_colored[@]}"; do
    [[ "${left_content[i]}" != "${left_colored[i]}" ]] || continue
    color_dns_box_content_line left_lines "$i" "${left_content[i]}" "${left_colored[i]}"
  done

  for i in "${!right_colored[@]}"; do
    [[ "${right_content[i]}" != "${right_colored[i]}" ]] || continue
    color_dns_box_content_line right_lines "$i" "${right_content[i]}" "${right_colored[i]}"
  done

  if ((stacked)); then
    DNS_RECORD_INFO_RENDERED_ROWS=$((${#left_lines[@]} + 1 + ${#right_lines[@]}))
    printf ' %s\n' "${left_lines[@]}"
    echo
    printf ' %s\n' "${right_lines[@]}"
    return
  fi

  DNS_RECORD_INFO_RENDERED_ROWS=$((rows + 2))
  for i in "${!left_lines[@]}"; do
    printf ' %s  %s\n' "${left_lines[$i]}" "${right_lines[$i]}"
  done
}

show_full_dns_record_for_copy() {
  local type="$1"
  local name="$2"
  local ttl="$3"
  local value="$4"

  printf '\n%s\n%s\n\n' "${MSG[dns_records.full]}" "${MSG[dns_records.copy_hint]}"
  printf '%s: %s\n' "${MSG[dns_records.type]}" "$GREEN$type$WHITE"
  printf 'TTL: %s\n\n' "$YELLOW$ttl$WHITE"
  printf '%s:\n%s\n\n' "${MSG[dns_records.record_name]}" "$GREEN$name$WHITE"
  printf '%s:\n%s\n\n' "${MSG[dns_records.record_value]}" "$YELLOW$value$WHITE"
  vertical_menu current 2 0 5 nomouse "${MSG[common.press_enter]}" || :
}

show_record_info() {
  local index="$1"
  local value_index="$2"
  local type="${DNS_RECORD_TYPES[$index]}"
  local name="${DNS_RECORD_NAMES[$index]}"
  local display_name
  local value
  local result_dir=""
  local start_ms
  local deadline_ms
  local now_ms
  local pending
  local changed
  local choice=0
  local old_rendered_rows=0
  local i
  local -a resolver_addresses=("" "8.8.8.8" "9.9.9.9")
  local -a resolver_states=(pending pending pending)
  local -a resolver_pids=()
  local -a provider_content=()
  local -a public_content=()

  if ((value_index < 0)); then
    value="${MSG[dns.empty]}"
  elif ! dns_read_record_value "$index" "$value_index" value; then
    printf -- "${MSG[dns.values_invalid]}\n" "$YELLOW$type $name$WHITE" >&2
    wait_for_enter
    return
  fi
  display_name="$(truncate_dns_info_value "$name" 44)"
  provider_content=(
    "${MSG[dns_records.type]}" "$type" "$GREEN" ""
    "${MSG[dns_records.name]}" "$name" "$GREEN" ""
    "TTL" "${DNS_RECORD_TTLS[$index]}" "$YELLOW" ""
    "${MSG[dns_records.value]}" "$value" "$YELLOW" ""
  )

  if ((value_index < 0)); then
    clear
    public_content=("${MSG[dns_records.summary]}" "${MSG[dns.empty]}" "$YELLOW" "")
    print_record_info_boxes provider_content public_content
    wait_for_enter
    return
  fi

  install_dns_record_info_traps

  if [[ "$type" == "ALIAS" || "$type" == "WR" ]]; then
    resolver_states=(unsupported unsupported unsupported)
  elif ! command -v dig >/dev/null 2>&1; then
    resolver_states=(timeout timeout timeout)
  elif result_dir="$(mktemp -d)"; then
    DNS_RECORD_INFO_RESULT_DIR="$result_dir"
    for i in "${!resolver_addresses[@]}"; do
      query_public_dns_resolver_to_file "$name" "$type" "${resolver_addresses[$i]}" "${result_dir}/${i}.done" &
      resolver_pids[$i]=$!
      DNS_RECORD_INFO_QUERY_PIDS+=("${resolver_pids[$i]}")
    done
  else
    resolver_states=(timeout timeout timeout)
  fi

  clear
  DNS_RECORD_INFO_RENDERED_ROWS=0
  build_multi_resolver_public_content public_content "$type" "$display_name" "$value" "$result_dir" resolver_states
  print_record_info_boxes provider_content public_content

  if ((${#resolver_pids[@]} > 0)); then
    start_ms="$(get_time_ms)"
    [[ "$start_ms" =~ ^[0-9]+$ ]] || start_ms=0
    deadline_ms=$((start_ms + 7000))

    while true; do
      changed=0
      pending=0
      for i in "${!resolver_states[@]}"; do
        if [[ "${resolver_states[$i]}" == "pending" ]]; then
          if [[ -f "${result_dir}/${i}.done" ]]; then
            resolver_states[$i]="done"
            changed=1
          else
            pending=$((pending + 1))
          fi
        fi
      done

      if ((changed)); then
        old_rendered_rows="$DNS_RECORD_INFO_RENDERED_ROWS"
        build_multi_resolver_public_content public_content "$type" "$display_name" "$value" "$result_dir" resolver_states
        clear_dns_record_info_area "$old_rendered_rows"
        print_record_info_boxes provider_content public_content
      fi
      ((pending > 0)) || break

      now_ms="$(get_time_ms)"
      [[ "$now_ms" =~ ^[0-9]+$ ]] || now_ms="$deadline_ms"
      if ((now_ms >= deadline_ms)); then
        for i in "${!resolver_states[@]}"; do
          if [[ "${resolver_states[$i]}" == "pending" ]]; then
            resolver_states[$i]="timeout"
            terminate_dns_record_info_query_tree "${resolver_pids[$i]}"
          fi
        done
        old_rendered_rows="$DNS_RECORD_INFO_RENDERED_ROWS"
        build_multi_resolver_public_content public_content "$type" "$display_name" "$value" "$result_dir" resolver_states
        clear_dns_record_info_area "$old_rendered_rows"
        print_record_info_boxes provider_content public_content
        break
      fi
      sleep 0.05
    done

  fi

  cleanup_dns_record_info_queries
  restore_dns_record_info_traps
  vertical_menu current 2 0 30 "${MSG[common.press_enter]}" "${MSG[dns_records.copy]}" || choice=$?
  if ((choice == 1)); then
    show_full_dns_record_for_copy "$type" "$name" "${DNS_RECORD_TTLS[$index]}" "$value"
  fi
}

draw_dns_action_connector() {
  local from_x="$LAST_DNS_MENU_RIGHT_X"
  local to_x="$LAST_DNS_MENU_ACTION_X"
  local row="$LAST_DNS_SELECTED_ROW"
  local length

  length=$((to_x - from_x))
  if ((length <= 1)); then
    return
  fi

  cursor_to "$row" "$from_x"
  printf "├"
  repl "─" "$((length - 1))"
}

record_actions_menu() {
  local index="$1" value_index="$2" value_ref="$3" choice=0
  local type="${DNS_RECORD_TYPES[$index]}" server_ip="" label value
  local menu_x="$LAST_DNS_MENU_ACTION_X" width=20 size columns
  local -a labels=() actions=(info)

  printf -v label -- "${MSG[dns_records.info]}" "${DNS_RECORD_TTLS[$index]}"
  labels+=("$label")
  if ((value_index >= 0)) && [[ "$type" != NS && "$type" != SOA ]]; then
    if ! declare -F provider_import_type_supported >/dev/null || provider_import_type_supported "$type"; then
      if [[ "$type" == A ]] && server_ip="$(server_ipv4)" && [[ "$server_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        printf -v label -- "${MSG[dns_records.set_ip]}" "$server_ip"
        labels+=("$label")
        actions+=(set_ip)
      fi
      labels+=("${MSG[common.edit]}")
      actions+=(edit)
    fi
    labels+=("${MSG[common.delete]}")
    actions+=(delete)
  fi
  labels+=("${MSG[common.back]}")

  # Если справа от списка места нет, открываем меню поверх правой части списка.
  for label in "${labels[@]}"; do
    if ((${#label} > width)); then width=${#label}; fi
  done
  size="$(stty size 2>/dev/null)" || size=""
  columns="${size#* }"
  if [[ "$columns" =~ ^[1-9][0-9]*$ ]] && ((menu_x + width + 6 > columns)); then
    menu_x=$((columns - width - 6))
    if ((menu_x < 1)); then menu_x=1; fi
  else
    draw_dns_action_connector
  fi
  vertical_menu "$((LAST_DNS_SELECTED_ROW - 1))" "$menu_x" 0 "$width" "${labels[@]}" || choice=$?
  ((choice < ${#actions[@]})) || return 0
  if [[ "${actions[choice]}" == info ]]; then
    show_record_info "$index" "$value_index"
    return
  fi
  if ! dns_read_record_value "$index" "$value_index" value; then
    printf -- "${MSG[dns.values_invalid]}\n" "$YELLOW$type ${DNS_RECORD_NAMES[$index]}$WHITE" >&2
    invalidate_records_cache
    wait_for_enter
    return
  fi
  case "${actions[choice]}" in
    set_ip) set_a_record_to_server_ip "$index" "$value" "$value_ref" "$server_ip" ;;
    edit) edit_record "$index" "$value" "$value_ref" ;;
    delete) delete_record "$index" "$value" "$value_ref" ;;
  esac
}

dns_zone_header() {
  clear
  printf -- "$1\n" "$GREEN$DNS_DOMAIN$WHITE"
  printf '%s: %s\n' "${MSG[dns.zone]}" "$GREEN$DNS_ZONE_NAME$WHITE" \
    "${MSG[dns.provider]}" "$YELLOW$(dns_provider_label "$DNS_PROVIDER")$WHITE"
  printf '\n'
}

dns_apply_import() {
  local mode="$1" interactive="$2"
  local -n entries="$3"
  local i type name total=$((${#entries[@]} / 4)) imported=0 failed=0
  local choice=0

  if [[ "$mode" == replace ]]; then
    printf -- "\n${MSG[dns_zone.replace_warning]}\n" "${YELLOW}NS/SOA$WHITE"
    dns_clear_warning
    vertical_menu current 2 0 32 "${MSG[common.cancel]}" "${MSG[dns_zone.replace_confirm]}" || choice=$?
    ((choice == 1)) || return 130
    if ! delete_dns_user_records; then
      printf '%s\n' "${MSG[dns_zone.replace_stopped]}" >&2
      return 1
    fi
  fi

  invalidate_records_cache
  DNS_MENU_DEFAULT_INDEX=0
  for ((i = 0; i < ${#entries[@]}; i += 4)); do
    type="${entries[i]}"
    name="${entries[i + 2]}"
    if ((interactive)); then
      printf '[%s/%s] %s ' "$YELLOW$((i / 4 + 1))$WHITE" "$YELLOW$total$WHITE" "$GREEN$type$WHITE $name"
    fi
    if provider_add_record_value "$DNS_ZONE_ID" "$name" "$type" "${entries[i + 1]}" "${entries[i + 3]}"; then
      imported=$((imported + 1))
      if ((interactive)); then printf '%s\n' "${GREEN}OK$WHITE"; fi
    else
      failed=$((failed + 1))
      if ((interactive)); then printf '%s\n' "$RED${MSG[common.error]}$WHITE"; fi
      printf -- "${MSG[dns_zone.import_failed]}\n" "$YELLOW$type ${name%.}$WHITE" >&2
      ((interactive)) || return 1
    fi
  done

  if ((interactive)); then
    printf -- "${MSG[dns_zone.imported]}\n" "$GREEN$imported$WHITE"
  fi
  if ((failed)); then
    printf -- "${MSG[dns_zone.import_errors]}\n" "$RED$failed$WHITE" >&2
    return 1
  fi
  return 0
}

# Меню и import-zone используют один разбор файла и одинаковые проверки.
# В командной строке не меняем $ORIGIN и не удаляем существующие записи.
dns_import_file() {
  local zone_file="$1" interactive="$2" mode=append choice=0 rows file_origin
  local target_origin="${DNS_ZONE_NAME%.}."
  # Переменные для zonefile_abs_name действуют только во время этого импорта.
  # shellcheck disable=SC2034
  local ZONEFILE_REWRITE_SOURCE_ORIGIN="" ZONEFILE_REWRITE_TARGET_ORIGIN=""
  local -a plan=()

  file_origin="$(zonefile_detect_origin "$zone_file" "${DNS_ZONE_NAME%.}")" || return 1
  if ! dns_names_equal "$file_origin" "$target_origin"; then
    if ((!interactive)); then
      printf -- "${MSG[dns_zone.cli_origin]}\n" "$YELLOW$file_origin$WHITE" "$GREEN${target_origin%.}$WHITE" >&2
      return 1
    fi
    printf -- "\n${MSG[dns_zone.file_origin]}\n" "$YELLOW$file_origin$WHITE"
    printf -- "${MSG[dns_zone.origin_hint]}\n" "$GREEN${target_origin%.}$WHITE"
    vertical_menu current 2 0 44 "${MSG[common.cancel]}" "${MSG[dns_zone.rewrite]}" || choice=$?
    ((choice == 1)) || return 130
    ZONEFILE_REWRITE_SOURCE_ORIGIN="$file_origin"
    ZONEFILE_REWRITE_TARGET_ORIGIN="$target_origin"
  fi

  rows="$(parse_zonefile "$zone_file" "${DNS_ZONE_NAME%.}")" || return 1
  if [[ -z "$rows" ]]; then
    printf '%s\n' "${MSG[dns_zone.no_records]}"
    return 0
  fi
  if ! validate_provider_import_types "$rows"; then
    printf '%s\n' "${MSG[dns_zone.stopped]}" >&2
    return 1
  fi
  if ! load_records_cache; then
    printf '%s\n' "${MSG[dns.records_failed]}" >&2
    return 1
  fi
  if ((interactive && DNS_ZONE_ACTIVE_COUNT > 0)); then
    printf -- "\n${MSG[dns_zone.existing]}\n" "$YELLOW$DNS_ZONE_ACTIVE_COUNT$WHITE"
    choice=0
    vertical_menu current 2 0 44 "${MSG[dns_zone.append]}" "${MSG[dns_zone.replace]}" "${MSG[common.cancel]}" || choice=$?
    case "$choice" in
      0) mode=append ;;
      1) mode=replace ;;
      *) return 130 ;;
    esac
  fi
  if ! dns_plan_zone_import "$rows" "$mode" plan; then
    printf '%s\n' "${MSG[dns_zone.stopped]}" >&2
    return 1
  fi
  if ((${#plan[@]} == 0)); then
    printf '%s\n' "${MSG[dns_zone.unchanged]}"
    return 0
  fi
  dns_apply_import "$mode" "$interactive" plan
}

import_zone_file_menu() {
  local import_dir item path label choice=0 status=0 limit=250
  local -a files=() labels=()

  dns_zone_header "${MSG[dns_zone.import_title]}"
  import_dir="$(dns_config_dir "$DNS_DOMAIN")"
  printf -- "${MSG[dns_zone.folder]}\n\n" "$YELLOW$import_dir$WHITE"
  while IFS= read -r -d '' item; do
    if ((${#files[@]} >= limit)); then
      printf -- "${MSG[dns_zone.files_limit]}\n" "$YELLOW$limit$WHITE"
      break
    fi
    path="${item#* }"
    label="${path##*/}"
    label="${label//[[:cntrl:]]/ }"
    # default= — параметр vertical_menu, даже если его встретили среди имён файлов.
    if [[ "$label" == default=* ]]; then label=" $label"; fi
    files+=("$path")
    labels+=("$label")
  done < <(
    find "$import_dir" -maxdepth 1 -type f \
      \( -name '*.txt' -o -name '*.zone' -o -name '*.bind' -o -name '*.dns' \) \
      -printf '%T@ %p\0' | LC_ALL=C sort -z -nr
  )

  if ((${#files[@]} == 0)); then
    printf -- "${MSG[dns_zone.no_files]}\n" "$YELLOW.txt, .zone, .bind, .dns$WHITE"
    wait_for_enter
    return
  fi
  printf '%s\n' "${MSG[dns_zone.choose_file]}"
  vertical_menu current 2 "$(dns_menu_available_height 9)" 52 "${labels[@]}" "${MSG[common.cancel]}" || choice=$?
  ((choice < ${#files[@]})) || return 0

  dns_import_file "${files[choice]}" 1 || status=$?
  if ((status != 130)); then wait_for_enter; fi
}

dns_export_record_name() {
  local name="$1" origin="$2"

  if dns_names_equal "$name" "$origin"; then
    printf '@'
  elif [[ "${name,,}" == *".${origin,,}" ]]; then
    printf '%s' "${name:0:${#name}-${#origin}-1}"
  else
    printf '%s' "$name"
  fi
}

dns_export_absolute_name() {
  local name="$1"

  if [[ "$name" == *"." ]]; then
    printf '%s' "$name"
  else
    printf '%s.' "$name"
  fi
}

dns_export_txt_value() {
  # Лимит фрагмента — 255 байт исходного текста. Экранирование выполняем
  # после подсчёта длины, не разрезая символы UTF-8.
  jq -nr --arg value "$1" '
    def escaped:
      if . == 34 or . == 92 then "\\" + ([.] | implode)
      elif . < 32 or . == 127 then "\\" + (("00" + tostring)[-3:])
      else [.] | implode end;
    reduce ($value | explode[]) as $c (
      {chunks: [], text: "", size: 0};
      ([$c] | implode | utf8bytelength) as $bytes
      | if .size + $bytes > 255 then
          .chunks += [.text] | .text = "" | .size = 0
        else . end
      | .text += ($c | escaped)
      | .size += $bytes)
    | .chunks + [.text] | map("\"" + . + "\"") | join(" ")
  '
}

dns_export_record_value() {
  local type="$1"
  local value="$2"
  local first
  local second
  local third
  local target
  local params

  case "$type" in
    TXT)
      dns_export_txt_value "$value"
      ;;
    ALIAS | CNAME | DNAME | NS | PTR)
      dns_export_absolute_name "$value"
      ;;
    MX)
      if [[ "$value" =~ ^([^[:space:]]+)[[:space:]]+(.+)$ ]]; then
        first="${BASH_REMATCH[1]}"
        target="${BASH_REMATCH[2]}"
        printf '%s %s' "$first" "$(dns_export_absolute_name "$target")"
      else
        printf '%s' "$value"
      fi
      ;;
    SRV)
      if [[ "$value" =~ ^([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+(.+)$ ]]; then
        first="${BASH_REMATCH[1]}"
        second="${BASH_REMATCH[2]}"
        third="${BASH_REMATCH[3]}"
        target="${BASH_REMATCH[4]}"
        printf '%s %s %s %s' "$first" "$second" "$third" "$(dns_export_absolute_name "$target")"
      else
        printf '%s' "$value"
      fi
      ;;
    HTTPS | SVCB)
      if [[ "$value" =~ ^([^[:space:]]+)[[:space:]]+([^[:space:]]+)([[:space:]]+.*)?$ ]]; then
        first="${BASH_REMATCH[1]}"
        target="${BASH_REMATCH[2]}"
        params="${BASH_REMATCH[3]}"
        printf '%s %s%s' "$first" "$(dns_export_absolute_name "$target")" "$params"
      else
        printf '%s' "$value"
      fi
      ;;
    *)
      printf '%s' "$value"
      ;;
  esac
}

dns_export_zone() (
  local dir="$1" origin="${DNS_ZONE_NAME%.}." tmp timestamp file
  local i type ttl name value formatted exported=0
  local -a values=() skipped=() not_importable=()
  local -A reported=()

  umask 077
  timestamp="$(date +%Y%m%d-%H%M%S)" || return 1
  file="$dir/${origin%.}-export-$timestamp.txt"
  tmp="$(mktemp "$dir/.rish-zone.XXXXXXXX")" || return 1
  trap 'rm -f -- "$tmp"' EXIT
  trap 'exit 1' INT TERM HUP

  {
    printf '$ORIGIN %s\n$TTL %s\n\n' "$origin" "${DNS_DEFAULT_TTL:-3600}" || return 1
    for i in "${!DNS_RECORD_TYPES[@]}"; do
      type="${DNS_RECORD_TYPES[i]}"
      [[ "$type" != SOA ]] && ((DNS_RECORD_COUNTS[i])) || continue
      if declare -F provider_export_type_supported >/dev/null && ! provider_export_type_supported "$type"; then
        if [[ -z "${reported[$type]:-}" ]]; then skipped+=("$type"); fi
        reported[$type]=1
        continue
      fi
      if [[ "$type" != NS && -z "${reported[$type]:-}" ]] && ! provider_import_type_supported "$type"; then
        not_importable+=("$type")
        reported[$type]=1
      fi
      ttl="${DNS_RECORD_TTLS[i]:-${DNS_DEFAULT_TTL:-3600}}"
      name="$(dns_export_record_name "${DNS_RECORD_NAMES[i]}" "$origin")" || return 1
      mapfile -d '' -t values < <(jq -j '.[] | ., "\u0000"' <<< "${DNS_RECORD_VALUES[i]}")
      ((${#values[@]} == DNS_RECORD_COUNTS[i])) || return 1
      for value in "${values[@]}"; do
        formatted="$(dns_export_record_value "$type" "$value")" || return 1
        [[ -n "$formatted" && "$formatted" != *$'\n'* && "$formatted" != *$'\r'* ]] || return 1
        printf '%s %s IN %s %s\n' "$name" "$ttl" "$type" "$formatted" || return 1
        exported=$((exported + 1))
      done
    done
  } >"$tmp" || return 1

  if ((exported)); then
    mv -f -- "$tmp" "$file" || return 1
    printf -- "${MSG[dns_zone.exported]}\n" "$GREEN$exported$WHITE"
    printf -- "${MSG[dns_zone.saved]}\n" "$YELLOW$file$WHITE"
    if ((${#skipped[@]} || DNS_ZONE_DISABLED_COUNT)); then
      printf '%s\n' "${MSG[dns_zone.incomplete]}"
    fi
  elif ((${#skipped[@]})); then
    printf '%s\n' "${MSG[dns_zone.export_unsupported]}"
  else
    printf '%s\n' "${MSG[dns_zone.export_none]}"
  fi
  if ((${#skipped[@]})); then
    printf -- "${MSG[dns_zone.skipped_types]}\n" "$YELLOW${skipped[*]}$WHITE"
  fi
  if ((DNS_ZONE_DISABLED_COUNT)); then
    printf -- "${MSG[dns_zone.skipped_disabled]}\n" "$YELLOW$DNS_ZONE_DISABLED_COUNT$WHITE"
  fi
  if ((${#not_importable[@]})); then
    printf -- "${MSG[dns_zone.unsupported]}\n" "$YELLOW$(dns_provider_label "$DNS_PROVIDER")$WHITE" "$YELLOW${not_importable[*]}$WHITE"
  fi
  return 0
)

export_zone_file_menu() {
  local dir
  dns_zone_header "${MSG[dns_zone.export_title]}"
  dir="$(dns_config_dir "$DNS_DOMAIN")"
  if ! load_records_cache; then
    printf '%s\n' "${MSG[dns.records_failed]}" >&2
  elif ! mkdir -p "$dir"; then
    printf -- "${MSG[dns_zone.export_dir_failed]}\n" "$YELLOW$dir$WHITE" >&2
  elif ! dns_export_zone "$dir"; then
    printf -- "${MSG[dns_zone.export_failed]}\n" "$YELLOW${DNS_ZONE_NAME%.}$WHITE" >&2
  fi
  wait_for_enter
}

dns_clear_warning() {
  printf -- "${MSG[dns_zone.clear_count]}\n" "$YELLOW$DNS_ZONE_ACTIVE_COUNT$WHITE"
  if ((DNS_ZONE_DISABLED_COUNT > 0)); then
    printf -- "${MSG[dns_zone.preserve_disabled]}\n" "$YELLOW$DNS_ZONE_DISABLED_COUNT$WHITE"
  fi
  printf '%s\n\n' "${MSG[dns_zone.partial_warning]}"
}

delete_dns_user_records() {
  local i type name deleted=0
  local -a groups=()

  for i in "${!DNS_RECORD_TYPES[@]}"; do
    type="${DNS_RECORD_TYPES[i]}"
    [[ "$type" != SOA && "$type" != NS ]] || continue
    ((DNS_RECORD_COUNTS[i])) || continue
    groups+=("$i")
  done

  printf '\n%s\n' "${MSG[dns_zone.deleting]}"
  # Даже при ошибке одного запроса провайдер мог уже удалить часть группы.
  invalidate_records_cache
  DNS_MENU_DEFAULT_INDEX=0
  for i in "${groups[@]}"; do
    type="${DNS_RECORD_TYPES[i]}"
    name="${DNS_RECORD_NAMES[i]}"
    printf '[%s/%s] ' "$YELLOW$((deleted + 1))$WHITE" "$YELLOW${#groups[@]}$WHITE"
    printf -- "${MSG[dns_zone.delete_item]} " "$GREEN$type$WHITE $name"
    if ! provider_delete_rrset "$DNS_ZONE_ID" "$name" "$type" "${DNS_RECORD_REFS[i]}"; then
      printf '%s\n' "$RED${MSG[common.error]}$WHITE"
      printf -- "${MSG[dns_zone.delete_failed]}\n" "$YELLOW$type ${name%.}$WHITE" >&2
      break
    fi
    deleted=$((deleted + 1))
    printf '%s\n' "${GREEN}OK$WHITE"
  done
  printf -- "${MSG[dns_zone.deleted]}\n" "$GREEN$deleted$WHITE"
  ((deleted == ${#groups[@]}))
}

clear_dns_zone_menu() {
  local choice=0
  clear
  printf -- "${MSG[dns_zone.clear_title]}\n" "$GREEN$DNS_ZONE_NAME$WHITE"
  printf '%s: %s\n' "${MSG[dns.site]}" "$GREEN$DNS_DOMAIN$WHITE" \
    "${MSG[dns.provider]}" "$YELLOW$(dns_provider_label "$DNS_PROVIDER")$WHITE"
  printf '\n'

  if ! load_records_cache; then
    printf '%s\n' "${MSG[dns.records_failed]}" >&2
  elif ((DNS_ZONE_ACTIVE_COUNT == 0)); then
    printf '%s\n' "${MSG[dns_zone.clear_empty]}"
  else
    printf -- "${MSG[dns_zone.clear_warning]}\n" "${YELLOW}NS/SOA$WHITE"
    dns_clear_warning
    vertical_menu current 2 0 22 "${MSG[common.cancel]}" "${MSG[dns.clear]}" || choice=$?
    if ((choice == 1)); then
      delete_dns_user_records || :
    else
      printf '%s\n' "${MSG[dns_zone.clear_cancelled]}"
    fi
  fi
  wait_for_enter
}

dns_domain_menu() {
  local domain="$1" choice menu_height menu_used_rows ready=0 status row_count
  local -a recovery=("${MSG[common.retry]}" "${MSG[dns.switch]}" "${MSG[dns.disconnect]}" "${MSG[common.exit]}")
  local -a actions=("${MSG[dns.switch]}" "${MSG[dns.disconnect]}" "${MSG[dns.import]}"
    "${MSG[dns.export]}" "${MSG[dns.clear]}" "${MSG[common.exit]}")

  require_command curl
  require_command jq
  if [[ -f "$(dns_config_file "$domain")" ]]; then
    restore_active_domain_config "$domain" || fail "${MSG[dns.missing_config]}" "$domain"
  else
    until ((ready)); do
      status=0
      dns_connection_menu "$domain" "" || status=$?
      if ((status == 130)); then return 0; fi
      if ((status == 0)); then ready=1; fi
    done
  fi

  while true; do
    if ((!ready)); then
      show_dns_status "${MSG[dns.connecting]}"
      if provider_prepare; then ready=1; fi
    fi
    if ((ready && !DNS_RECORD_CACHE_LOADED)); then
      show_dns_status "${MSG[dns.loading]}"
      if ! load_records_cache; then
        printf '%s\n' "${MSG[dns.records_failed]}" >&2
      fi
    fi
    if ((!ready || !DNS_RECORD_CACHE_LOADED)); then
      printf '\n'
      choice=0
      vertical_menu current 2 0 42 "${recovery[@]}" || choice=$?
      case "$choice" in
        0)
          DNS_ZONE_ID=""
          ready=0
          invalidate_records_cache
          ;;
        1) if dns_connection_menu "$domain" "$DNS_PROVIDER"; then ready=1; fi ;;
        2) if delete_dns_provider_connection "$domain"; then return 0; fi ;;
        *) return 0 ;;
      esac
      continue
    fi

    clear
    print_dns_zone_summary
    menu_used_rows="$DNS_STATUS_SUMMARY_ROWS"
    if ((DNS_RECORD_MENU_TRUNCATED)); then
      printf -- "${MSG[dns.truncated]}\n\n" "${YELLOW}$DNS_RECORD_MENU_LIMIT${WHITE}" "${YELLOW}$DNS_RECORD_MENU_TOTAL_ROWS${WHITE}"
      menu_used_rows=$((menu_used_rows + 2))
    fi

    menu_height="$(dns_menu_available_height "$menu_used_rows")"
    choice=0
    vertical_menu current_noclear 2 "$menu_height" 42 "default=$DNS_MENU_DEFAULT_INDEX" \
      "${MSG[dns.create_record]}" "${DNS_RECORD_LABELS[@]}" "${actions[@]}" || choice=$?
    LAST_DNS_MENU_Y="$VERTICAL_MENU_LAST_Y"
    LAST_DNS_MENU_ACTION_X="$(vertical_menu_next_x 2)"
    LAST_DNS_MENU_RIGHT_X="$VERTICAL_MENU_LAST_RIGHT_X"
    LAST_DNS_SELECTED_ROW=$((LAST_DNS_MENU_Y + VERTICAL_MENU_LAST_VISIBLE_SELECTED + 1))

    row_count="${#DNS_RECORD_LABELS[@]}"
    if ((choice == 255 || choice >= row_count + ${#actions[@]})); then
      return 0
    fi
    DNS_MENU_DEFAULT_INDEX="$choice"
    if ((choice <= row_count)); then
      rish_load_messages dns_records || return 1
    elif ((choice - row_count >= 3)); then
      rish_load_messages dns_zone || return 1
    fi
    if ((choice == 0)); then
      create_record
    elif ((choice <= row_count)); then
      record_actions_menu "${DNS_RECORD_MENU_INDEXES[choice - 1]}" "${DNS_RECORD_VALUE_INDEXES[choice - 1]}" "${DNS_RECORD_VALUE_REFS[choice - 1]}"
    else
      case $((choice - row_count)) in
        1) dns_connection_menu "$domain" "$DNS_PROVIDER" || : ;;
        2) if delete_dns_provider_connection "$domain"; then return 0; fi ;;
        3) import_zone_file_menu ;;
        4) export_zone_file_menu ;;
        5) clear_dns_zone_menu ;;
      esac
    fi
  done
}

dns_menu_from_mc() {
  local directory="$1"
  local name="$2"
  local domain
  local site_path

  directory="${directory%/}"
  domain="$name"
  site_path="${directory}/${name}"

  if [[ -z "$directory" || -z "$name" ]]; then
    fail "${MSG[dns.mc_missing]}"
  fi
  if [[ ! "$directory" =~ ^/var/www/[^/]+/www$ ]]; then
    fail "${MSG[dns.mc_path]}" "${YELLOW}/var/www/<user>/www${WHITE}"
  fi
  if ! validate_domain "$domain"; then
    fail "${MSG[dns.invalid_site]}" "${YELLOW}$domain${WHITE}"
  fi
  if ! site_is_created "$directory" "$domain"; then
    fail "${MSG[dns.not_site]}" "${YELLOW}$domain${WHITE}"
  fi

  dns_domain_menu "$domain"
}

dns_import_zone_command() {
  local domain="$1" zone_file="$2" cmd
  # В командной строке ошибки подключения не должны открывать меню.
  local DNS_SKIP_MAIN=1
  rish_load_messages dns_zone || return 1
  if [[ -z "$domain" || -z "$zone_file" ]]; then
    printf -- "${MSG[dns_zone.cli_usage]}\n" "$0" >&2
    return 1
  fi
  if ! validate_domain "$domain"; then
    printf -- "${MSG[dns.invalid_domain]}\n" "$YELLOW$domain$WHITE" >&2
    return 1
  fi
  for cmd in curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      printf -- "${MSG[common.command_missing]}\n" "$cmd" >&2
      return 1
    fi
  done
  zonefile_check_file "$zone_file" || return 1
  if ! load_domain_config "$domain"; then
    printf -- "${MSG[dns.missing_config]}\n" "$YELLOW$domain$WHITE" >&2
    return 1
  fi
  load_provider "$DNS_PROVIDER" && provider_prepare || return 1
  dns_import_file "$zone_file" 0
}

main() {
  local command="${1:-menu-from-mc}"

  case "$command" in
    menu-from-mc)
      dns_menu_from_mc "${2:-}" "${3:-}"
      ;;
    menu)
      validate_domain "${2:-}" || fail "${MSG[dns.invalid_domain]}" "${2:-}"
      dns_domain_menu "$2"
      ;;
    import-zone)
      dns_import_zone_command "${2:-}" "${3:-}"
      ;;
    *)
      dns_menu_from_mc "${1:-}" "${2:-}"
      ;;
  esac
}

if [[ "${DNS_SKIP_MAIN:-0}" != "1" ]]; then
  main "$@"
fi
