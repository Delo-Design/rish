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
    elif $endpoint != "dns/records" or . == [] or . == {} then ""
    elif type == "object" and any(.[]; type == "object")
      and all(.[] | objects; (.type | type == "string" and length > 0)
        and (.host // "" | type == "string")) then ""
    else empty end' <<< "$response" 2>/dev/null)"; then
    DNS_PROVIDER_ERROR="api_error"
    if [[ "$endpoint" == dns/records ]]; then
      printf -- "${MSG[dns.records_invalid]}\n" ClouDNS >&2
    else
      printf '%s\n' "${MSG[selectel_auth.unknown_response]}" >&2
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
  local page
  local page_json
  local page_records
  local total_records=0
  local pages_tmp
  local status

  pages_tmp="$(mktemp)" || return 1
  for ((page = 1; page <= 11; page++)); do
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
    if ((total_records > 1000)); then
      rm -f "$pages_tmp"
      printf -- "${MSG[dns_cloudns.records_limit]}\n" "${YELLOW}1000${WHITE}" >&2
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

  jq -c -s '
    reduce .[] as $page ({};
      if ($page | type) == "object" then . + $page else . end
    )
  ' "$pages_tmp"
  status=$?
  rm -f "$pages_tmp"
  return "$status"
}

provider_list_records() {
  local zone_id="$1"
  local zone_name="${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
  local records_json

  records_json="$(cloudns_records_json "$zone_name")" || return 1
  jq -r --arg zone "$(dns_fqdn "$zone_name")" '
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
      | select(.type != "SOA")
    ]
    | group_by(.name + "\u0000" + .type)
    | .[]
    | "\(.[0].type)\t\(.[0].ttl)\t\(.[0].name)\t\([.[].record] | tojson)\t\([.[].id] | tojson)"
  ' <<< "$records_json"
}

cloudns_host_from_name() {
  local name="$1"
  local zone_name="${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
  local zone_fqdn

  zone_fqdn="$(dns_fqdn "$zone_name")"
  if [[ "$name" == "$zone_fqdn" || "${name%.}" == "$zone_name" ]]; then
    return
  fi

  name="${name%.}"
  printf '%s' "${name%."$zone_name"}"
}

cloudns_split_record() {
  local type="$1"
  local record="$2"
  local priority=""

  if [[ "$type" == "MX" && "$record" == *" "* ]]; then
    priority="${record%% *}"
    record="${record#* }"
  fi

  printf '%s\t%s\n' "$record" "$priority"
}

cloudns_add_single_record() {
  local name="$1"
  local type="$2"
  local ttl="$3"
  local record="$4"
  local host
  local record_value
  local priority
  local weight=""
  local port=""
  local algorithm=""
  local fp_type=""
  local caa_flag=""
  local caa_type=""
  local caa_value=""
  local split
  local -a params

  host="$(cloudns_host_from_name "$name")"
  split="$(cloudns_split_record "$type" "$record")"
  record_value="${split%%$'\t'*}"
  priority="${split#*$'\t'}"

  case "$type" in
    SRV)
      read -r priority weight port record_value <<< "$record"
      ;;
    SSHFP)
      read -r algorithm fp_type record_value <<< "$record"
      ;;
    CAA)
      read -r caa_flag caa_type caa_value <<< "$record"
      caa_value="${caa_value#\"}"
      caa_value="${caa_value%\"}"
      record_value="$caa_value"
      ;;
  esac

  params=(
    "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
    "record-type=${type}"
    "host=${host}"
    "record=${record_value}"
    "ttl=${ttl}"
  )
  if [[ -n "$priority" && "$priority" != "$record_value" ]]; then
    params+=("priority=${priority}")
  fi
  [[ -z "$weight" ]] || params+=("weight=${weight}")
  [[ -z "$port" ]] || params+=("port=${port}")
  [[ -z "$algorithm" ]] || params+=("algorithm=${algorithm}")
  [[ -z "$fp_type" ]] || params+=("fp_type=${fp_type}")
  [[ -z "$caa_flag" ]] || params+=("caa_flag=${caa_flag}")
  [[ -z "$caa_type" ]] || params+=("caa_type=${caa_type}")
  [[ -z "$caa_value" ]] || params+=("caa_value=${caa_value}")

  cloudns_api "dns/add-record" "${params[@]}" >/dev/null
}

cloudns_modify_single_record() {
  local record_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local record="$5"
  local host
  local record_value
  local priority
  local weight=""
  local port=""
  local algorithm=""
  local fp_type=""
  local caa_flag=""
  local caa_type=""
  local caa_value=""
  local split
  local -a params

  host="$(cloudns_host_from_name "$name")"
  split="$(cloudns_split_record "$type" "$record")"
  record_value="${split%%$'\t'*}"
  priority="${split#*$'\t'}"

  case "$type" in
    SRV)
      read -r priority weight port record_value <<< "$record"
      ;;
    SSHFP)
      read -r algorithm fp_type record_value <<< "$record"
      ;;
    CAA)
      read -r caa_flag caa_type caa_value <<< "$record"
      caa_value="${caa_value#\"}"
      caa_value="${caa_value%\"}"
      record_value="$caa_value"
      ;;
  esac

  params=(
    "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
    "record-id=${record_id}"
    "host=${host}"
    "record=${record_value}"
    "ttl=${ttl}"
  )
  if [[ -n "$priority" && "$priority" != "$record_value" ]]; then
    params+=("priority=${priority}")
  fi
  [[ -z "$weight" ]] || params+=("weight=${weight}")
  [[ -z "$port" ]] || params+=("port=${port}")
  [[ -z "$algorithm" ]] || params+=("algorithm=${algorithm}")
  [[ -z "$fp_type" ]] || params+=("fp_type=${fp_type}")
  [[ -z "$caa_flag" ]] || params+=("caa_flag=${caa_flag}")
  [[ -z "$caa_type" ]] || params+=("caa_type=${caa_type}")
  [[ -z "$caa_value" ]] || params+=("caa_value=${caa_value}")

  cloudns_api "dns/mod-record" "${params[@]}" >/dev/null
}

provider_create_record() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local records_json="$5"
  local record

  while IFS= read -r record; do
    [[ -n "$record" || "$type" == "TXT" ]] || continue
    cloudns_add_single_record "$name" "$type" "$ttl" "$record" || return 1
  done < <(jq -r '.[]' <<< "$records_json")
}

provider_add_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local value="$5"

  cloudns_add_single_record "$name" "$type" "$ttl" "$value"
}

cloudns_find_record_ids() {
  local name="$1"
  local type="$2"
  local zone_name="${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
  local records_json

  records_json="$(cloudns_records_json "$zone_name")" || return 1
  jq -r --arg zone "$(dns_fqdn "$zone_name")" --arg name "$name" --arg type "$type" '
    def fqdn($host):
      if $host == "" or $host == "@" then $zone
      elif ($host | endswith(".")) then $host
      else "\($host).\($zone)"
      end;

    to_entries[]
    | select(.value | type == "object")
    | select((.value.type | ascii_upcase) == $type and fqdn(.value.host // "@") == $name)
    | (.value.id // .key)
  ' <<< "$records_json"
}

cloudns_find_record_id() {
  local name="$1"
  local type="$2"
  local value="$3"
  local zone_name="${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}"
  local records_json

  records_json="$(cloudns_records_json "$zone_name")" || return 1
  jq -r --arg zone "$(dns_fqdn "$zone_name")" --arg name "$name" --arg type "$type" --arg value "$value" '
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

    to_entries[]
    | select(.value | type == "object")
    | select((.value.type | ascii_upcase) == $type and fqdn(.value.host // "@") == $name and (.value | .type = (.type | ascii_upcase) | user_record) == $value)
    | (.value.id // .key)
  ' <<< "$records_json" | head -n 1
}

provider_delete_rrset() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local record_refs="${4:-[]}"
  local record_id
  local found=0

  if jq -e 'type == "array" and length > 0' <<< "$record_refs" >/dev/null 2>&1; then
    while IFS= read -r record_id; do
      [[ -n "$record_id" ]] || continue
      found=1
      cloudns_api "dns/delete-record" "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}" "record-id=${record_id}" >/dev/null || return 1
    done < <(jq -r '.[]' <<< "$record_refs")
  else
    while IFS= read -r record_id; do
      [[ -n "$record_id" ]] || continue
      found=1
      cloudns_api "dns/delete-record" "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}" "record-id=${record_id}" >/dev/null || return 1
    done < <(cloudns_find_record_ids "$name" "$type")
  fi

  if ((found == 0)); then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Запись ${YELLOW}${type} ${name}${WHITE} не найдена." >&2
    return 1
  fi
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
    record_id="$(cloudns_find_record_id "$name" "$type" "$old_value")" || return 1
  fi
  if [[ -z "$record_id" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Значение ${YELLOW}${old_value}${WHITE} в ${YELLOW}${type} ${name}${WHITE} не найдено." >&2
    return 1
  fi

  cloudns_modify_single_record "$record_id" "$name" "$type" "$ttl" "$new_value"
}

provider_delete_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local value="$4"
  local record_id="${5:-}"

  if [[ -z "$record_id" ]]; then
    record_id="$(cloudns_find_record_id "$name" "$type" "$value")" || return 1
  fi
  if [[ -z "$record_id" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Значение ${YELLOW}${value}${WHITE} в ${YELLOW}${type} ${name}${WHITE} не найдено." >&2
    return 1
  fi

  cloudns_api "dns/delete-record" "domain-name=${DNS_ZONE_NAME:-${DNS_DOMAIN%.}}" "record-id=${record_id}" >/dev/null
}
