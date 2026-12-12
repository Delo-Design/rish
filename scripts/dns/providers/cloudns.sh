#!/usr/bin/env bash

CLOUDNS_API_BASE="${CLOUDNS_API_BASE:-https://api.cloudns.net}"

# Читаем только поля выбранного подключения. Данные активной зоны сюда не переходят.
cloudns_read_credentials() (
  local config_file="$1"
  [[ -f "$config_file" ]] || return 1
  unset DNS_PROVIDER CLOUDNS_AUTH_ID CLOUDNS_SUB_AUTH_ID CLOUDNS_SUB_AUTH_USER CLOUDNS_AUTH_PASSWORD
  # shellcheck source=/dev/null
  source "$config_file" >/dev/null 2>&1 || return 1
  [[ "${DNS_PROVIDER:-}" == cloudns && -n "${CLOUDNS_AUTH_PASSWORD:-}" ]] || return 1
  [[ -n "${CLOUDNS_AUTH_ID:-}" || -n "${CLOUDNS_SUB_AUTH_ID:-}" || -n "${CLOUDNS_SUB_AUTH_USER:-}" ]] || return 1
  printf '%s\0' "${CLOUDNS_AUTH_ID:-}" "${CLOUDNS_SUB_AUTH_ID:-}" "${CLOUDNS_SUB_AUTH_USER:-}" "$CLOUDNS_AUTH_PASSWORD"
)

cloudns_config_has_credentials() {
  cloudns_read_credentials "$1" >/dev/null
}

cloudns_load_credentials_from_config() {
  local -a credentials=()
  mapfile -d '' -t credentials < <(cloudns_read_credentials "$1")
  ((${#credentials[@]} == 4)) || return 1
  CLOUDNS_AUTH_ID="${credentials[0]}"
  CLOUDNS_SUB_AUTH_ID="${credentials[1]}"
  CLOUDNS_SUB_AUTH_USER="${credentials[2]}"
  CLOUDNS_AUTH_PASSWORD="${credentials[3]}"
}

provider_setup_config() {
  local domain="$1" auth_mode=0 credentials_status=0 server_ip
  local -a fields=(auth-id sub-auth-id sub-auth-user)
  local identifier password

  DNS_PROVIDER_ERROR=""
  server_ip="$(server_ipv4)" || server_ip=""
  if [[ "$server_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf -- "${MSG[dns_cloudns.server_ip]}\n\n" "${GREEN}$server_ip${WHITE}"
  else
    printf '%s\n\n' "${MSG[dns_cloudns.no_ip]}"
  fi

  dns_choose_saved_credentials "$domain" cloudns ClouDNS || credentials_status=$?
  case "$credentials_status" in
    0) ;;
    2)
      printf '%s\n' "${MSG[dns_cloudns.choose_auth]}"
      vertical_menu current 2 0 36 "${MSG[dns_cloudns.auth_id]}" "${MSG[dns_cloudns.sub_auth_id]}" \
        "${MSG[dns_cloudns.sub_auth_user]}" "${MSG[common.cancel]}" || auth_mode=$?
      if ((auth_mode >= ${#fields[@]})); then
        printf '%s\n' "${MSG[dns.cancelled]}"
        return 130
      fi
      rish_read_input identifier "$(printf -- "${MSG[dns.input]}" "${fields[$auth_mode]}")"
      if [[ -z "$identifier" ]]; then
        printf '%s\n' "${MSG[dns.cancelled]}"
        return 130
      fi
      rish_read_visible_secret password "$(printf -- "${MSG[dns.input]}" "${MSG[dns_cloudns.password]}")"
      if [[ -z "$password" ]]; then
        printf '%s\n' "${MSG[dns.cancelled]}"
        return 130
      fi
      CLOUDNS_AUTH_ID=""
      CLOUDNS_SUB_AUTH_ID=""
      CLOUDNS_SUB_AUTH_USER=""
      case "$auth_mode" in
        0) CLOUDNS_AUTH_ID="$identifier" ;;
        1) CLOUDNS_SUB_AUTH_ID="$identifier" ;;
        2) CLOUDNS_SUB_AUTH_USER="$identifier" ;;
      esac
      CLOUDNS_AUTH_PASSWORD="$password"
      ;;
    130)
      printf '%s\n' "${MSG[dns.cancelled]}"
      return 130
      ;;
    *)
      printf -- "${MSG[dns.copy_failed]}\n" ClouDNS >&2
      return 1
      ;;
  esac

  DNS_ZONE_NAME="${domain%.}"
}

provider_write_config() {
  echo "CLOUDNS_AUTH_ID=$(shell_quote "${CLOUDNS_AUTH_ID:-}")"
  echo "CLOUDNS_SUB_AUTH_ID=$(shell_quote "${CLOUDNS_SUB_AUTH_ID:-}")"
  echo "CLOUDNS_SUB_AUTH_USER=$(shell_quote "${CLOUDNS_SUB_AUTH_USER:-}")"
  echo "CLOUDNS_AUTH_PASSWORD=$(shell_quote "${CLOUDNS_AUTH_PASSWORD:-}")"
}

provider_zone_ready() {
  [[ -n "${DNS_ZONE_NAME:-}" ]]
}

provider_import_type_supported() {
  case "$1" in
    A | AAAA | ALIAS | CAA | CNAME | DNAME | MX | PTR | SRV | SSHFP | TXT)
      return 0
      ;;
  esac

  return 1
}

provider_export_type_supported() {
  case "$1" in
    A | AAAA | ALIAS | CAA | CNAME | DNAME | MX | NS | PTR | SRV | SSHFP | TXT)
      return 0
      ;;
  esac

  return 1
}

provider_check_config() {
  local missing=0

  if [[ -z "${CLOUDNS_AUTH_PASSWORD:-}" ]]; then
    printf -- "${MSG[selectel_auth.unset]}\n" "${YELLOW}CLOUDNS_AUTH_PASSWORD${WHITE}" >&2
    missing=1
  fi
  if [[ -z "${CLOUDNS_AUTH_ID:-}" && -z "${CLOUDNS_SUB_AUTH_ID:-}" && -z "${CLOUDNS_SUB_AUTH_USER:-}" ]]; then
    printf -- "${MSG[dns_cloudns.id_missing]}\n" "${YELLOW}CLOUDNS_AUTH_ID${WHITE}" \
      "${YELLOW}CLOUDNS_SUB_AUTH_ID${WHITE}" "${YELLOW}CLOUDNS_SUB_AUTH_USER${WHITE}" >&2
    missing=1
  fi

  ((missing == 0))
}

provider_auth() {
  provider_check_config
}

cloudns_auth_args() {
  if [[ -n "${CLOUDNS_AUTH_ID:-}" ]]; then
    printf '%s\0' --data-urlencode "auth-id=${CLOUDNS_AUTH_ID}"
  elif [[ -n "${CLOUDNS_SUB_AUTH_ID:-}" ]]; then
    printf '%s\0' --data-urlencode "sub-auth-id=${CLOUDNS_SUB_AUTH_ID}"
  else
    printf '%s\0' --data-urlencode "sub-auth-user=${CLOUDNS_SUB_AUTH_USER}"
  fi
  printf '%s\0' --data-urlencode "auth-password=${CLOUDNS_AUTH_PASSWORD}"
}

cloudns_api() {
  local endpoint="$1"
  shift
  local response
  local status
  local description
  local param zone_name=""
  local -a curl_args

  DNS_PROVIDER_ERROR=""
  mapfile -d '' -t curl_args < <(cloudns_auth_args)
  for param in "$@"; do
    curl_args+=(--data-urlencode "$param")
    [[ "$param" != domain-name=* ]] || zone_name="${param#domain-name=}"
  done

  response="$(curl -fsS -G "${curl_args[@]}" "${CLOUDNS_API_BASE}/${endpoint}.json")" || {
    DNS_PROVIDER_ERROR="api_unavailable"
    printf -- "${MSG[selectel_auth.request_failed]}\n" "${YELLOW}ClouDNS API${WHITE}" >&2
    return 1
  }

  # Проверка подключения использует тот же запрос, что и список записей.
  if ! status="$(jq -ser --arg endpoint "$endpoint" '
    select(length == 1) | .[0] |
    if type == "object" and .status == "Failed" then "Failed"
    elif $endpoint != "dns/records" then
      if type == "object" and .status == "Success" then "Success" else empty end
    elif . == [] or . == {} then ""
    elif type == "object" and any(.[]; type == "object")
      and all(.[] | objects; (.type | type == "string" and length > 0 and (test("[[:cntrl:]]") | not))
        and (.host // "" | type == "string" and (test("[[:cntrl:]]") | not))) then ""
    else empty end' <<< "$response" 2>/dev/null)"; then
    DNS_PROVIDER_ERROR="api_error"
    if [[ "$endpoint" == dns/records ]]; then
      printf -- "${MSG[dns.records_invalid]}\n" ClouDNS >&2
    else
      printf -- "${MSG[dns.write_unconfirmed]}\n" ClouDNS >&2
    fi
    return 1
  fi
  if [[ "$status" == "Failed" ]]; then
    description="$(jq -r '.statusDescription | strings' <<< "$response")"
    case "${description,,}" in
      "invalid authentication"*)
        DNS_PROVIDER_ERROR="auth_failed"
        printf '%s\n' "${MSG[dns_cloudns.auth_failed]}" >&2
        ;;
      "missing domain-name"* | "missing domain name"*)
        DNS_PROVIDER_ERROR="zone_not_found"
        printf -- "${MSG[dns.zone_not_found]}\n" "${YELLOW}$zone_name${WHITE}" ClouDNS >&2
        ;;
      *)
        DNS_PROVIDER_ERROR="api_error"
        printf 'ClouDNS API: %s\n' "${description:-${MSG[selectel_auth.unknown_response]}}" >&2
        ;;
    esac
  fi

  [[ -z "$DNS_PROVIDER_ERROR" ]] || return 1
  printf '%s' "$response"
}

provider_find_zone() {
  local domain="$1"
  local zone_name="${domain%.}"

  cloudns_api "dns/records" "domain-name=${zone_name}" "rows-per-page=10" "page=1" >/dev/null || return 1

  # ClouDNS вместо ID использует имя зоны. Пустое поле нужно общей функции find_best_dns_zone.
  # shellcheck disable=SC2034
  DNS_ZONE_ID=""
  DNS_ZONE_NAME="$zone_name"
  printf '\t%s\n' "$DNS_ZONE_NAME"
}

cloudns_records_json() {
  local zone_name="$1"
  local limit="${DNS_PROVIDER_LIST_LIMIT:-1000}"
  local page
  local page_json
  local page_records
  local total_records=0
  local pages_tmp
  local status

  pages_tmp="$(mktemp)" || return 1
  for ((page = 1; page <= limit / 100 + 1; page++)); do
    page_json="$(cloudns_api "dns/records" "domain-name=${zone_name}" "rows-per-page=100" "page=${page}")" || {
      rm -f "$pages_tmp"
      return 1
    }
    page_records="$(
      jq -r '
        if type == "object" then
          [to_entries[] | select(.value | type == "object")] | length
        else
          0
        end
      ' <<< "$page_json" 2>/dev/null
    )"
    [[ "$page_records" =~ ^[0-9]+$ ]] || {
      rm -f "$pages_tmp"
      printf -- "${MSG[dns.records_invalid]}\n" ClouDNS >&2
      return 1
    }
    total_records=$((total_records + page_records))
    if ((total_records > limit)); then
      rm -f "$pages_tmp"
      printf -- "${MSG[dns_cloudns.records_limit]}\n" "$YELLOW$limit$WHITE" >&2
      return 1
    fi
    if ! printf '%s\n' "$page_json" >> "$pages_tmp"; then
      printf -- "${MSG[common.write_failed]}\n" "$pages_tmp" >&2
      rm -f "$pages_tmp"
      return 1
    fi
    if ((page_records < 100)); then
      break
    fi
  done

  # При пересечении страниц объединение по ключам теряет записи.
  status=0
  jq -ces --argjson count "$total_records" '
    reduce .[] as $page ({};
      if ($page | type) == "object" then . + $page else . end
    )
    | select(([.[] | objects] | length) == $count)
  ' "$pages_tmp" || {
    printf -- "${MSG[dns.records_invalid]}\n" ClouDNS >&2
    status=1
  }
  rm -f "$pages_tmp"
  return "$status"
}

# Одинаковое представление значений для меню и для поиска ID по содержимому.
cloudns_record_rows() {
  local zone_name="${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
  local records_json

  records_json="$(cloudns_records_json "$zone_name")" || return 1
  jq -c --arg zone "$(dns_fqdn "$zone_name")" '
    def fqdn($host):
      if $host == "" or $host == "@" then $zone
      elif ($host | endswith(".")) then $host
      else "\($host).\($zone)"
      end;
    def user_record:
      if .type == "SRV" and ((.priority // "") | tostring) != "" and ((.weight // "") | tostring) != "" and ((.port // "") | tostring) != "" then
        "\((.priority // "") | tostring) \((.weight // "") | tostring) \((.port // "") | tostring) \(.record // "")"
      elif .type == "SSHFP" and ((.algorithm // "") | tostring) != "" and ((.fp_type // "") | tostring) != "" then
        "\((.algorithm // "") | tostring) \((.fp_type // "") | tostring) \(.record // "")"
      elif .type == "CAA" and ((.caa_flag // "") | tostring) != "" and ((.caa_type // "") | tostring) != "" then
        "\((.caa_flag // "") | tostring) \((.caa_type // "") | tostring) \((.caa_value // .record // "") | tojson)"
      elif .type == "MX" and ((.priority // "") | tostring) != "" and ((.record // "") | test("^[0-9]+[[:space:]]") | not) then
        "\((.priority // "") | tostring) \(.record // "")"
      else
        (.record // "")
      end;

    [
      to_entries[]
      | select(.value | type == "object")
      | {
          id: (.value.id // .key),
          type: (.value.type | ascii_upcase),
          ttl: ((.value.ttl // "3600") | tostring),
          name: fqdn(.value.host // "@"),
          record: (.value | .type = (.type | ascii_upcase) | user_record)
        }
      | select(.type != "")
    ]
  ' <<< "$records_json"
}

provider_list_records() {
  local rows
  rows="$(cloudns_record_rows)" || return 1
  # Лимит загрузки учитывает и SOA. При повторении ID нельзя однозначно выбрать запись.
  # shellcheck disable=SC2034
  DNS_PROVIDER_TOTAL="$(jq -er '
    select(length == (map(.id | tostring) | unique | length)) | length
  ' <<< "$rows")" || {
    printf -- "${MSG[dns.records_invalid]}\n" ClouDNS >&2
    return 1
  }
  # У ClouDNS TTL может отличаться у записей с одинаковыми именем и типом.
  jq -r '
    map(select(.type != "SOA")) | group_by(.name, .type, .ttl)
    | .[]
    | "\(.[0].type)\t\(.[0].ttl)\t\(.[0].name)\t\([.[].record] | tojson)\t\([.[].id] | tojson)"
  ' <<< "$rows"
}

cloudns_host_from_name() {
  local name="${1%.}"
  local zone_name="${DNS_ZONE_NAME:-$DNS_DOMAIN}"

  zone_name="${zone_name%.}"
  [[ "${name,,}" != "${zone_name,,}" ]] || return 0
  if [[ "${name,,}" == *".${zone_name,,}" ]]; then
    name="${name:0:${#name}-${#zone_name}-1}"
  fi
  printf '%s' "$name"
}

cloudns_write_record() {
  local name="$1" type="$2" ttl="$3" record="$4" record_id="${5:-}"
  local endpoint host priority="" weight="" port="" algorithm="" fp_type=""
  local caa_flag="" caa_type="" caa_value=""
  local -a params

  host="$(cloudns_host_from_name "$name")"
  params=("domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}")
  if [[ -n "$record_id" ]]; then
    endpoint="dns/mod-record"
    params+=("record-id=$record_id")
  else
    endpoint="dns/add-record"
    params+=("record-type=$type")
  fi

  # TXT передаём целиком, в том числе табуляции и переводы строк.
  case "$type" in
    MX)
      if [[ "$record" =~ ^([0-9]+)[[:space:]]+(.+)$ ]]; then
        priority="${BASH_REMATCH[1]}"
        record="${BASH_REMATCH[2]}"
      fi
      ;;
    SRV)
      read -r priority weight port record <<< "$record"
      ;;
    SSHFP)
      read -r algorithm fp_type record <<< "$record"
      ;;
    CAA)
      read -r caa_flag caa_type caa_value <<< "$record"
      # cloudns_record_rows экранирует значение CAA через tojson.
      if [[ "$caa_value" == '"'* ]]; then
        if ! record="$(jq -ers 'select(length == 1) | .[0] | strings' <<< "$caa_value" 2>/dev/null)" &&
          ! normalize_public_dns_txt_value "$caa_value" record; then
          printf -- "${MSG[dns.values_invalid]}\n" "$YELLOW$type $name$WHITE" >&2
          return 1
        fi
        caa_value="$record"
      fi
      record="$caa_value"
      ;;
  esac

  params+=("host=$host" "record=$record" "ttl=$ttl")
  [[ -z "$priority" ]] || params+=("priority=$priority")
  [[ -z "$weight" ]] || params+=("weight=$weight")
  [[ -z "$port" ]] || params+=("port=$port")
  [[ -z "$algorithm" ]] || params+=("algorithm=$algorithm")
  [[ -z "$fp_type" ]] || params+=("fp_type=$fp_type")
  [[ -z "$caa_flag" ]] || params+=("caa_flag=$caa_flag")
  [[ -z "$caa_type" ]] || params+=("caa_type=$caa_type")
  [[ -z "$caa_value" ]] || params+=("caa_value=$caa_value")

  cloudns_api "$endpoint" "${params[@]}" >/dev/null
}

provider_create_record() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local records_json="$5"
  local record

  if ! jq -e 'type == "array" and all(.[]; type == "string" and index("\u0000") == null)' \
    <<< "$records_json" >/dev/null 2>&1; then
    printf -- "${MSG[dns.values_invalid]}\n" "${YELLOW}$type $name${WHITE}" >&2
    return 1
  fi
  while IFS= read -r -d '' record; do
    [[ -n "$record" || "$type" == "TXT" ]] || continue
    cloudns_write_record "$name" "$type" "$ttl" "$record" || return 1
  done < <(jq -j '.[] | ., "\u0000"' <<< "$records_json")
}

provider_add_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local value="$5"

  cloudns_write_record "$name" "$type" "$ttl" "$value"
}

cloudns_find_record_ids() {
  local name="$1" type="$2" rows

  rows="$(cloudns_record_rows)" || return 1
  jq -r --arg name "${name,,}" --arg type "$type" --arg value "${3:-}" --argjson count "$#" '
    map(select(.type == $type and (.name | ascii_downcase) == $name))
    | if $count == 3 then first(.[] | select(.record == $value) | .id) else .[].id end
  ' <<< "$rows"
}

provider_delete_rrset() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local record_ids record_id

  case "${type^^}" in NS | SOA) return 1 ;; esac
  if (($# >= 4)); then
    # При ошибке в списке ID не удаляем все записи с тем же именем и типом.
    record_ids="$(jq -er '
      select(type == "array" and all(.[];
        type == "number" or (type == "string" and length > 0 and (test("[[:cntrl:]]") | not))))
      | .[]
    ' <<< "$4" 2>/dev/null)" || {
      printf -- "${MSG[dns.ids_invalid]}\n" "$YELLOW$type $name$WHITE" >&2
      return 1
    }
  else
    record_ids="$(cloudns_find_record_ids "$name" "$type")" || return 1
  fi

  if [[ -z "$record_ids" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    printf -- "${MSG[dns.record_not_found]}\n" "${YELLOW}$type $name${WHITE}" >&2
    return 1
  fi
  while IFS= read -r record_id; do
    cloudns_api "dns/delete-record" "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}" "record-id=${record_id}" >/dev/null || return 1
  done <<< "$record_ids"
}

provider_update_rrset() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local records_json="$5"

  provider_delete_rrset "$zone_id" "$name" "$type" || return 1
  provider_create_record "$zone_id" "$name" "$type" "$ttl" "$records_json"
}

provider_update_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local old_value="$4"
  local new_value="$5"
  local ttl="$6"
  local record_id="${7:-}"

  if [[ -z "$record_id" ]]; then
    record_id="$(cloudns_find_record_ids "$name" "$type" "$old_value")" || return 1
  fi
  if [[ -z "$record_id" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    printf -- "${MSG[dns.value_not_found]}\n" "${YELLOW}${old_value}${WHITE}" "${YELLOW}$type $name${WHITE}" >&2
    return 1
  fi

  cloudns_write_record "$name" "$type" "$ttl" "$new_value" "$record_id"
}

provider_delete_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local value="$4"
  local record_id="${5:-}"

  if [[ -z "$record_id" ]]; then
    record_id="$(cloudns_find_record_ids "$name" "$type" "$value")" || return 1
  fi
  if [[ -z "$record_id" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    printf -- "${MSG[dns.value_not_found]}\n" "${YELLOW}${value}${WHITE}" "${YELLOW}$type $name${WHITE}" >&2
    return 1
  fi

  cloudns_api "dns/delete-record" "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}" "record-id=${record_id}" >/dev/null
}
