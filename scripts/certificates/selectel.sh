#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2178

umask 077

CERTIFICATE_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
RISH_HOME="${RISH_HOME:-${CERTIFICATE_SCRIPT_DIR%/scripts/certificates}}"
RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  source "$RISH_HOME/rish_config.sh" >/dev/null || exit 1
fi
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common && rish_load_messages certs &&
  rish_load_messages selectel_auth && rish_load_messages selectel || exit 1

DNS_SCRIPT="$RISH_HOME/scripts/dns/dns.sh"
DNS_SKIP_MAIN=1
if [[ ! -r "$DNS_SCRIPT" ]] || ! source "$DNS_SCRIPT"; then
  printf -- "${MSG[common.load_failed]}\n" "$DNS_SCRIPT" >&2
  exit 1
fi

# DNS задаёт цвета для echo -e. В printf параметры подставляются буквально.
printf -v GREEN '%b' "$GREEN"
printf -v YELLOW '%b' "$YELLOW"
printf -v WHITE '%b' "$WHITE"

SELECTEL_LE_CERT_API_BASE="${SELECTEL_LE_CERT_API_BASE:-https://api.selectel.ru/certs/le}"
SELECTEL_CERT_API_BASE="${SELECTEL_CERT_API_BASE:-https://cloud.api.selcloud.ru/certificate-manager/v1}"
SELECTEL_CERT_API_CONNECT_TIMEOUT="${SELECTEL_CERT_API_CONNECT_TIMEOUT:-10}"
SELECTEL_CERT_API_MAX_TIME="${SELECTEL_CERT_API_MAX_TIME:-120}"
RISH_SELECTEL_CERT_CONFIG_DIR="${RISH_SELECTEL_CERT_CONFIG_DIR:-${RISH_HOME}/certificates/selectel}"
RISH_SELECTEL_CERT_STORAGE_DIR="${RISH_SELECTEL_CERT_STORAGE_DIR:-/etc/pki/tls/rish/selectel}"
RISH_SELECTEL_CERT_LOCK_FILE="${RISH_SELECTEL_CERT_LOCK_FILE:-/run/lock/rish-selectel-certificates.lock}"
RISH_SELECTEL_CERT_SYNC_TIMER="rish-selectel-certificates-sync.timer"
SELECTEL_CERT_ZONE=""
SELECTEL_CERT_DNS_CONFIG=""
SELECTEL_CERT_SELECTED_JSON=""

selectel_cert_fail() {
  printf -- "$1\n" "${@:2}" >&2
  return 1
}

selectel_cert_require_commands() {
  local command_name

  for command_name in "$@"; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
      printf -- "${MSG[common.command_missing]}\n" "${YELLOW}$command_name${WHITE}" >&2
      return 1
    fi
  done
}

selectel_cert_sync_script_path() {
  local sync_script="${RISH_HOME}/scripts/certificates/selectel_sync.sh"

  if [[ ! -f "$sync_script" ]]; then
    sync_script="${CERTIFICATE_SCRIPT_DIR}/selectel_sync.sh"
  fi
  printf '%s' "$sync_script"
}

selectel_cert_sync_is_enabled() {
  systemctl is-enabled --quiet "$RISH_SELECTEL_CERT_SYNC_TIMER" 2>/dev/null
}

selectel_cert_sync_is_active() {
  systemctl is-active --quiet "$RISH_SELECTEL_CERT_SYNC_TIMER" 2>/dev/null
}

selectel_cert_sync_is_ready() {
  selectel_cert_sync_is_enabled && selectel_cert_sync_is_active
}

selectel_cert_manage_sync() {
  local action="$1"
  local sync_script

  sync_script="$(selectel_cert_sync_script_path)"
  if [[ ! -f "$sync_script" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "${YELLOW}$sync_script${WHITE}" >&2
    return 1
  fi
  bash "$sync_script" "$action"
}

selectel_cert_run_locked() {
  local lock_fd
  local status

  selectel_cert_require_commands flock || return 1
  exec {lock_fd}> "$RISH_SELECTEL_CERT_LOCK_FILE" || {
    printf -- "${MSG[selectel.lock_open_failed]}\n" "${YELLOW}$RISH_SELECTEL_CERT_LOCK_FILE${WHITE}" >&2
    return 1
  }
  if ! flock -n "$lock_fd"; then
    exec {lock_fd}>&-
    printf '%s\n' "${MSG[selectel.locked]}" >&2
    return 1
  fi

  status=0
  "$@" || status=$?
  flock -u "$lock_fd"
  exec {lock_fd}>&-
  return "$status"
}

selectel_cert_offer_enable_sync() {
  selectel_cert_sync_is_ready && return 0
  printf '\n%s\n%s\n' "${MSG[certs.sync_off]}" "${MSG[selectel.sync_question]}"
  vertical_menu current 2 0 52 "${MSG[selectel.enable]}" "${MSG[selectel.skip]}" || return 0
  selectel_cert_manage_sync enable
}

selectel_cert_vhost_file() {
  local site_name="$1"

  printf '/etc/httpd/conf.d/%s-selectel-ssl.conf' "$site_name"
}

selectel_cert_metadata_file() {
  local zone="$1"

  printf '%s/%s.conf' "$RISH_SELECTEL_CERT_CONFIG_DIR" "$zone"
}

selectel_cert_storage_dir() {
  local zone="$1"

  printf '%s/%s' "$RISH_SELECTEL_CERT_STORAGE_DIR" "$zone"
}

selectel_cert_is_owned_vhost() {
  local vhost_file="$1"

  [[ -f "$vhost_file" && ! -L "$vhost_file" ]] || return 1
  grep -Fqx '# Managed by RISH Selectel certificate integration.' "$vhost_file"
}

selectel_cert_has_installed_vhosts() {
  local vhost_file

  for vhost_file in /etc/httpd/conf.d/*-selectel-ssl.conf; do
    [[ -f "$vhost_file" ]] || continue
    selectel_cert_is_owned_vhost "$vhost_file" || continue
    if awk -v storage_prefix="${RISH_SELECTEL_CERT_STORAGE_DIR}/" '
      {gsub(/^["\047]|["\047]$/, "", $2)}
      tolower($1)=="sslcertificatefile" && index($2, storage_prefix)==1 {certificate=1}
      tolower($1)=="sslcertificatekeyfile" && index($2, storage_prefix)==1 {private_key=1}
      END {exit !(certificate && private_key)}
    ' "$vhost_file"; then
      return 0
    fi
  done

  return 1
}

selectel_cert_disable_sync_if_unused() {
  selectel_cert_has_installed_vhosts && return 0
  if ! selectel_cert_sync_is_enabled && ! selectel_cert_sync_is_active; then
    return 0
  fi

  printf '%s\n' "${MSG[selectel.disable_unused]}"
  selectel_cert_manage_sync disable
}

selectel_cert_is_owned_metadata() {
  local metadata_file="$1"

  [[ -f "$metadata_file" && ! -L "$metadata_file" ]] || return 1
  grep -Fqx '# RISH Selectel certificate metadata. No credentials are stored here.' "$metadata_file"
}

selectel_cert_find_zone_config() {
  local site_name="$1"
  local candidate="${site_name%.}"
  local active_config
  local saved_config

  SELECTEL_CERT_ZONE=""
  SELECTEL_CERT_DNS_CONFIG=""

  while [[ -n "$candidate" && "$candidate" == *.* ]]; do
    active_config="${DNS_RUNTIME_DIR}/domains/${candidate}/config.sh"
    saved_config="${DNS_RUNTIME_DIR}/domains/${candidate}/selectel.sh"
    if [[ -f "$active_config" && -f "$saved_config" ]] && (
      unset DNS_PROVIDER
      source "$active_config" >/dev/null 2>&1 || exit 1
      [[ "${DNS_PROVIDER:-}" == "selectel" ]]
    ) && (
      unset DNS_PROVIDER SELECTEL_USERNAME SELECTEL_PASSWORD SELECTEL_ACCOUNT_ID SELECTEL_PROJECT_NAME
      source "$saved_config" >/dev/null 2>&1 || exit 1
      [[ "${DNS_PROVIDER:-}" == selectel && -n "${SELECTEL_USERNAME:-}" &&
        -n "${SELECTEL_PASSWORD:-}" && -n "${SELECTEL_ACCOUNT_ID:-}" &&
        -n "${SELECTEL_PROJECT_NAME:-}" ]]
    ); then
      SELECTEL_CERT_ZONE="$candidate"
      SELECTEL_CERT_DNS_CONFIG="$saved_config"
      return 0
    fi
    candidate="${candidate#*.}"
  done

  return 1
}

selectel_cert_prepare_provider() {
  local site_name="$1"

  if ! selectel_cert_find_zone_config "$site_name"; then
    printf -- "${MSG[selectel.no_zone]}\n" "${YELLOW}$site_name${WHITE}" >&2
    printf '%s\n' "${MSG[selectel.connect_first]}" >&2
    return 1
  fi

  source "$SELECTEL_CERT_DNS_CONFIG" >/dev/null || {
    selectel_cert_fail "${MSG[selectel.read_failed]}" "$SELECTEL_CERT_DNS_CONFIG"
    return 1
  }
  DNS_DOMAIN="$SELECTEL_CERT_ZONE"
  load_provider selectel || return 1
  provider_auth
}

selectel_cert_api_to_file() {
  local method="$1"
  local base_url="$2"
  local path="$3"
  local output_file="$4"
  local retry_auth="${5:-1}"
  local http_code

  http_code="$(curl -sS \
    --connect-timeout "$SELECTEL_CERT_API_CONNECT_TIMEOUT" \
    --max-time "$SELECTEL_CERT_API_MAX_TIME" \
    -o "$output_file" -w '%{http_code}' \
    -X "$method" \
    -H "X-Auth-Token: ${SELECTEL_TOKEN}" \
    -H 'Accept: application/json, application/x-pem-file, application/octet-stream' \
    "${base_url}${path}")" || {
      printf -- "${MSG[selectel_auth.request_failed]}\n" "${YELLOW}Selectel Certificate Manager API${WHITE}" >&2
      return 1
    }

  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    if [[ "$retry_auth" == "1" ]]; then
      selectel_clear_cached_token
      provider_auth || {
        return 1
      }
      selectel_cert_api_to_file "$method" "$base_url" "$path" "$output_file" 0
      return
    fi
    printf -- "${MSG[selectel.denied]}\n" "${YELLOW}$http_code${WHITE}" >&2
    return 1
  fi

  if [[ ! "$http_code" =~ ^2 ]]; then
    printf -- "${MSG[selectel_auth.http]}\n" "${YELLOW}Selectel Certificate Manager API${WHITE}" "${YELLOW}$http_code${WHITE}" >&2
    selectel_print_api_error_body "$output_file"
    return 1
  fi
}

selectel_cert_list_to_file() {
  local output_file="$1"

  selectel_cert_api_to_file GET "$SELECTEL_LE_CERT_API_BASE" / "$output_file"
}

selectel_cert_collect_vhost_names() {
  local source_vhost="$1"
  local result_var="$2"
  local -n names_ref="$result_var"
  local name
  local -a raw_names=()
  declare -A seen_names=()

  mapfile -t raw_names < <(awk '
    tolower($1) == "servername" || tolower($1) == "serveralias" {
      for (i = 2; i <= NF && $i !~ /^#/; i++) {
        gsub(/^["\047]|["\047]$/, "", $i)
        sub(/^[^:]+:\/\//, "", $i)
        sub(/:[0-9]+$/, "", $i)
        print $i
        if (tolower($1) == "servername") break
      }
    }
  ' "$source_vhost")

  names_ref=()
  for name in "${raw_names[@]}"; do
    name="${name%.}"
    [[ -n "$name" ]] || continue
    if [[ -z "${seen_names[${name,,}]:-}" ]]; then
      names_ref+=("$name")
      seen_names["${name,,}"]=1
    fi
  done
}

selectel_cert_primary_vhost_name() {
  local name
  name="$(selectel_cert_apache_directive_value "$1" ServerName)" || return 1
  name="${name#*://}"
  name="${name%%:*}"
  printf '%s' "${name%.}"
}

selectel_cert_pattern_covers_host() {
  local pattern="${1,,}"
  local host="${2,,}"
  local suffix
  local prefix

  pattern="${pattern%.}"
  host="${host%.}"
  [[ "$pattern" == "$host" ]] && return 0
  [[ "$pattern" == \*.* ]] || return 1
  [[ "$host" != \*.* ]] || return 1

  suffix="${pattern#*.}"
  [[ "$host" == *."$suffix" ]] || return 1
  prefix="${host%."$suffix"}"
  [[ -n "$prefix" && "$prefix" != *.* ]]
}

selectel_cert_vhost_names_overlap() {
  local first="$1"
  local second="$2"

  selectel_cert_pattern_covers_host "$first" "$second" ||
    selectel_cert_pattern_covers_host "$second" "$first"
}

selectel_cert_json_covers_names() {
  local certificate_json="$1"
  local names_var="$2"
  local -n names_ref="$names_var"
  local host
  local pattern
  local covered
  local -a patterns=()

  ((${#names_ref[@]} > 0)) || return 1
  mapfile -t patterns < <(jq -r '.domains[]? // empty' <<< "$certificate_json")
  ((${#patterns[@]} > 0)) || return 1

  for host in "${names_ref[@]}"; do
    covered=0
    for pattern in "${patterns[@]}"; do
      if selectel_cert_pattern_covers_host "$pattern" "$host"; then
        covered=1
        break
      fi
    done
    ((covered)) || return 1
  done
}

selectel_cert_json_covers_host() {
  local certificate_json="$1"
  local host="$2"
  local pattern

  while IFS= read -r pattern; do
    [[ -n "$pattern" ]] || continue
    if selectel_cert_pattern_covers_host "$pattern" "$host"; then
      return 0
    fi
  done < <(jq -r '.domains[]? // empty' <<< "$certificate_json")

  return 1
}

selectel_cert_print_uncovered_aliases() {
  local certificate_json="$1"
  local source_vhost="$2"
  local primary_name
  local name
  local uncovered=0
  local -a vhost_names=()

  primary_name="$(selectel_cert_primary_vhost_name "$source_vhost")"
  selectel_cert_collect_vhost_names "$source_vhost" vhost_names
  for name in "${vhost_names[@]}"; do
    [[ "${name,,}" != "${primary_name,,}" ]] || continue
    if ! selectel_cert_json_covers_host "$certificate_json" "$name"; then
      if ((uncovered == 0)); then
        printf '%s\n' "${MSG[selectel.uncovered]}"
      fi
      printf '  %s\n' "${YELLOW}$name${WHITE}"
      uncovered=1
    fi
  done
}

selectel_cert_choose_certificate() {
  local source_vhost="$1"
  local temp_dir="$2"
  local list_file="${temp_dir}/certificates.json"
  local expiry
  local certificate_json
  local certificate_name
  local domains
  local expire_at
  local label
  local choice=0
  local primary_name
  local -a required_names=()
  local -a labels=()
  local -a certificates=()

  SELECTEL_CERT_SELECTED_JSON=""
  primary_name="$(selectel_cert_primary_vhost_name "$source_vhost")"
  [[ -n "$primary_name" ]] || {
    printf -- "${MSG[selectel.no_name]}\n" "${YELLOW}$source_vhost${WHITE}" >&2
    return 1
  }
  required_names=("$primary_name")

  selectel_cert_list_to_file "$list_file" || return 1
  if ! jq -e '.items | type == "array"' "$list_file" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[selectel.invalid_list]}" >&2
    return 1
  fi

  while IFS= read -r certificate_json; do
    selectel_cert_json_covers_names "$certificate_json" required_names || continue

    certificate_name="$(jq -r '.name // empty' <<< "$certificate_json" | tr -d '[:cntrl:]')"
    domains="$(jq -r '.domains | join(", ")' <<< "$certificate_json" | tr -d '[:cntrl:]')"
    expire_at="$(jq -r '.expire_at // empty' <<< "$certificate_json" | tr -d '[:cntrl:]')"
    if [[ -n "$expire_at" ]]; then
      printf -v expiry -- "${MSG[selectel.until]}" "$expire_at"
    else
      expiry="${MSG[selectel.no_expiry]}"
    fi
    label="${certificate_name:-${MSG[selectel.unnamed]}} | $domains | $expiry"
    # vertical_menu считает default=... параметром даже среди пунктов.
    [[ "$label" != default=* ]] || label=" $label"
    labels+=("$label")
    certificates+=("$certificate_json")
    ((${#labels[@]} < 247)) || break
  done < <(jq -c '
    .items[] | select(type == "object")
    | select((.status // "" | tostring | ascii_upcase) | IN("ACTIVE", "RENEWING", "ISSUED"))
    | select((.id // "" | tostring) != "" and (.knox_cert_id // "" | tostring) != "")
    | select(.domains | type == "array")' "$list_file")

  if ((${#labels[@]} == 0)); then
    printf -- "${MSG[selectel.no_match]}\n" "${YELLOW}$primary_name${WHITE}" >&2
    return 1
  fi

  labels+=("${MSG[common.exit]}")
  printf '%s\n' "${MSG[selectel.choose]}"
  vertical_menu current 2 12 72 "${labels[@]}" || choice=$?
  if ((choice == 255 || choice >= ${#certificates[@]})); then
    return 130
  fi

  SELECTEL_CERT_SELECTED_JSON="${certificates[$choice]}"
}

selectel_cert_extract_certificate_blocks() {
  local input_file="$1"
  local output_file="$2"
  local normalized_file="${output_file}.normalized"

  : > "$normalized_file"
  if grep -q -- '-----BEGIN CERTIFICATE-----' "$input_file"; then
    if jq -e . "$input_file" >/dev/null 2>&1; then
      jq -r '.. | strings | select(contains("-----BEGIN CERTIFICATE-----"))' "$input_file" > "$normalized_file"
    else
      cp "$input_file" "$normalized_file"
    fi
  fi

  awk '
    /-----BEGIN CERTIFICATE-----/ {inside=1}
    inside {print}
    /-----END CERTIFICATE-----/ {inside=0; print ""}
  ' "$normalized_file" > "$output_file"
  rm -f "$normalized_file"
  grep -q -- '-----BEGIN CERTIFICATE-----' "$output_file"
}

selectel_cert_extract_private_key() {
  local input_file="$1"
  local output_file="$2"
  local normalized_file="${output_file}.normalized"

  : > "$normalized_file"
  if grep -q -- 'PRIVATE KEY-----' "$input_file"; then
    if jq -e . "$input_file" >/dev/null 2>&1; then
      jq -r '.. | strings | select(contains("PRIVATE KEY-----"))' "$input_file" > "$normalized_file"
    else
      cp "$input_file" "$normalized_file"
    fi
  fi

  awk '
    /-----BEGIN ([A-Z]+ )?PRIVATE KEY-----/ {inside=1}
    inside {print}
    /-----END ([A-Z]+ )?PRIVATE KEY-----/ {exit}
  ' "$normalized_file" > "$output_file"
  rm -f "$normalized_file"
  grep -q -- 'PRIVATE KEY-----' "$output_file"
}

selectel_cert_first_certificate() {
  local input_file="$1"
  local output_file="$2"

  awk '
    /-----BEGIN CERTIFICATE-----/ {inside=1}
    inside {print}
    /-----END CERTIFICATE-----/ {exit}
  ' "$input_file" > "$output_file"
  grep -q -- '-----BEGIN CERTIFICATE-----' "$output_file"
}

selectel_cert_without_leaf() {
  local leaf_file="$1"
  local certificates_file="$2"
  local output_file="$3"
  local temp_dir="$4"
  local split_dir="${temp_dir}/chain-parts"
  local part
  local leaf_fingerprint
  local part_fingerprint

  mkdir -p "$split_dir" || return 1
  awk -v directory="$split_dir" '
    /-----BEGIN CERTIFICATE-----/ {
      number++
      file=sprintf("%s/%03d.pem", directory, number)
      inside=1
    }
    inside {print > file}
    /-----END CERTIFICATE-----/ {
      close(file)
      inside=0
    }
  ' "$certificates_file" || return 1

  leaf_fingerprint="$(openssl x509 -in "$leaf_file" -noout -fingerprint -sha256 2>/dev/null)" || return 1
  : > "$output_file"
  for part in "$split_dir"/*.pem; do
    [[ -f "$part" ]] || continue
    part_fingerprint="$(openssl x509 -in "$part" -noout -fingerprint -sha256 2>/dev/null)" || return 1
    if [[ "$part_fingerprint" != "$leaf_fingerprint" ]]; then
      cat "$part" >> "$output_file" && echo >> "$output_file" || return 1
    fi
  done
}

selectel_cert_public_key_fingerprint() (
  local type="$1"
  local file="$2"

  set -o pipefail
  case "$type" in
    certificate)
      openssl x509 -in "$file" -pubkey -noout 2>/dev/null |
        openssl pkey -pubin -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}'
      ;;
    private_key)
      openssl pkey -in "$file" -passin pass: -pubout -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}'
      ;;
  esac
)

selectel_cert_validate_download() {
  local certificate_file="$1"
  local chain_file="$2"
  local private_key_file="$3"
  local source_vhost="$4"
  local certificate_json="$5"
  local certificate_fingerprint
  local key_fingerprint
  local host
  local -a vhost_names=()

  openssl x509 -in "$certificate_file" -noout >/dev/null 2>&1 || {
    printf '%s\n' "${MSG[selectel.invalid_certificate]}" >&2
    return 1
  }
  openssl pkey -in "$private_key_file" -passin pass: -noout >/dev/null 2>&1 || {
    printf '%s\n' "${MSG[selectel.invalid_key]}" >&2
    return 1
  }
  openssl x509 -in "$certificate_file" -checkend 86400 -noout >/dev/null 2>&1 || {
    printf '%s\n' "${MSG[selectel.expiring]}" >&2
    return 1
  }

  if ! certificate_fingerprint="$(selectel_cert_public_key_fingerprint certificate "$certificate_file")" ||
    ! key_fingerprint="$(selectel_cert_public_key_fingerprint private_key "$private_key_file")" ||
    [[ -z "$certificate_fingerprint" || "$certificate_fingerprint" != "$key_fingerprint" ]]; then
    printf '%s\n' "${MSG[selectel.key_mismatch]}" >&2
    return 1
  fi

  [[ -s "$chain_file" ]] || {
    printf '%s\n' "${MSG[selectel.no_chain]}" >&2
    return 1
  }
  if ! openssl verify -partial_chain -trusted "$chain_file" "$certificate_file" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[selectel.invalid_chain]}" >&2
    return 1
  fi

  selectel_cert_collect_vhost_names "$source_vhost" vhost_names
  for host in "${vhost_names[@]}"; do
    selectel_cert_json_covers_host "$certificate_json" "$host" || continue
    if ! openssl verify -partial_chain -trusted "$chain_file" -verify_hostname "$host" "$certificate_file" >/dev/null 2>&1; then
      printf -- "${MSG[selectel.host_mismatch]}\n" "${YELLOW}$host${WHITE}" >&2
      return 1
    fi
  done
}

selectel_cert_download() {
  local certificate_json="$1"
  local source_vhost="$2"
  local temp_dir="$3"
  local knox_cert_id
  local certificate_response="${temp_dir}/certificate.response"
  local chain_response="${temp_dir}/chain.response"
  local key_response="${temp_dir}/private-key.response"
  local certificate_blocks="${temp_dir}/certificate-blocks.pem"
  local chain_blocks="${temp_dir}/chain-blocks.pem"
  local certificate_file="${temp_dir}/cert.pem"
  local chain_file="${temp_dir}/chain.pem"
  local private_key_file="${temp_dir}/privkey.pem"
  local fullchain_file="${temp_dir}/fullchain.pem"

  knox_cert_id="$(jq -r '.knox_cert_id // empty' <<< "$certificate_json")"
  [[ "$knox_cert_id" =~ ^[A-Za-z0-9._-]+$ && "$knox_cert_id" != . && "$knox_cert_id" != .. ]] || {
    printf '%s\n' "${MSG[selectel.invalid_id]}" >&2
    return 1
  }

  selectel_cert_api_to_file GET "$SELECTEL_CERT_API_BASE" "/cert/${knox_cert_id}" "$certificate_response" || return 1
  selectel_cert_api_to_file GET "$SELECTEL_CERT_API_BASE" "/cert/${knox_cert_id}/ca_chain" "$chain_response" || return 1
  selectel_cert_api_to_file GET "$SELECTEL_CERT_API_BASE" "/cert/${knox_cert_id}/private_key" "$key_response" || return 1

  selectel_cert_extract_certificate_blocks "$certificate_response" "$certificate_blocks" || true
  selectel_cert_extract_certificate_blocks "$chain_response" "$chain_blocks" || {
    printf '%s\n' "${MSG[selectel.no_chain]}" >&2
    return 1
  }

  if ! selectel_cert_first_certificate "$certificate_blocks" "$certificate_file"; then
    selectel_cert_first_certificate "$chain_blocks" "$certificate_file" || {
      printf '%s\n' "${MSG[selectel.no_leaf]}" >&2
      return 1
    }
  fi
  selectel_cert_without_leaf "$certificate_file" "$chain_blocks" "$chain_file" "$temp_dir" || {
    printf '%s\n' "${MSG[selectel.invalid_chain]}" >&2
    return 1
  }
  selectel_cert_extract_private_key "$key_response" "$private_key_file" || {
    printf '%s\n' "${MSG[selectel.no_key]}" >&2
    return 1
  }

  if ! cat "$certificate_file" "$chain_file" > "$fullchain_file"; then
    printf -- "${MSG[common.write_failed]}\n" "$fullchain_file" >&2
    return 1
  fi

  selectel_cert_validate_download "$certificate_file" "$chain_file" "$private_key_file" "$source_vhost" "$certificate_json"
}

selectel_cert_find_other_https_vhost() {
  local source_vhost="$1"
  local own_vhost="$2"
  local config_file
  local known_vhost
  local name
  local existing_name
  local -a names=()
  local -a existing_names=()

  for known_vhost in \
    "${source_vhost%.conf}-ssl.conf" \
    "${source_vhost%.conf}-le-ssl.conf"; do
    if [[ -f "$known_vhost" && "$known_vhost" != "$own_vhost" ]]; then
      printf '%s' "$known_vhost"
      return 0
    fi
  done

  selectel_cert_collect_vhost_names "$source_vhost" names
  for config_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$config_file" ]] || continue
    [[ "$config_file" != "$source_vhost" ]] || continue
    [[ "$config_file" != "$own_vhost" ]] || continue
    grep -Eqi '<VirtualHost[[:space:]][^>]*:443([[:space:]]|>)' "$config_file" || continue
    mapfile -t existing_names < <(awk '
      tolower($0) ~ /^[[:space:]]*<virtualhost[[:space:]][^>]*:443([[:space:]]|>)/ {inside=1}
      inside && (tolower($1)=="servername" || tolower($1)=="serveralias") {
        for (i=2; i<=NF && $i !~ /^#/; i++) {
          gsub(/^["\047]|["\047]$/, "", $i)
          sub(/^[^:]+:\/\//, "", $i)
          sub(/:[0-9]+$/, "", $i)
          sub(/[.]$/, "", $i)
          print $i
        }
      }
      tolower($1) ~ /^<\/virtualhost/ {inside=0}
    ' "$config_file")
    for name in "${names[@]}"; do
      for existing_name in "${existing_names[@]}"; do
        if selectel_cert_vhost_names_overlap "$name" "$existing_name"; then
          printf '%s' "$config_file"
          return 0
        fi
      done
    done
  done

  return 1
}

# RISH создаёт отдельный файл для каждого сайта. Не заменяем сразу несколько VirtualHost.
selectel_cert_check_vhost() {
  local file="$1" site="$2" port="$3"
  if [[ "$(selectel_cert_primary_vhost_name "$file" | tr '[:upper:]' '[:lower:]')" == "$site" ]] &&
    awk -v port="$port" '
      tolower($1) == "<virtualhost" {
        if (++blocks != 1 || $0 !~ (":" port "[[:space:]]*>")) exit 1
        inside=1
      }
      tolower($1) ~ /^<\/virtualhost/ {closed++; inside=0}
      inside && tolower($1) == "servername" {names++}
      inside && tolower($1) == "sslcertificatefile" {certs++}
      inside && tolower($1) == "sslcertificatekeyfile" {keys++}
      END {
        if (blocks != 1 || closed != 1 || inside || names != 1) exit 1
        if (port == 443 && (certs != 1 || keys != 1)) exit 1
      }
    ' "$file"; then
    return 0
  fi
  if [[ "$port" == 443 ]]; then
    printf -- "${MSG[certs.ambiguous_vhost]}\n" "$file" "$site" >&2
  else
    printf -- "${MSG[certs.invalid_vhost]}\n" "$file" >&2
  fi
  return 1
}

selectel_cert_render_vhost() {
  local source_vhost="$1" output_file="$2" fullchain_file="$3" private_key_file="$4"
  local certificate_json="$5" own_vhost="$6" template="$1" reinstall=0
  local primary_name name
  local -a names=() aliases=()

  if grep -Eqi '^[[:space:]]*SSLCertificate(File|KeyFile|ChainFile)[[:space:]]' "$source_vhost"; then
    printf -- "${MSG[selectel.has_ssl]}\n" "${YELLOW}$source_vhost${WHITE}" >&2
    return 1
  fi
  # При переустановке сохраняем настройки HTTPS, включая политику TLS.
  if [[ -f "$own_vhost" ]]; then
    template="$own_vhost"
    reinstall=1
  fi
  primary_name="$(selectel_cert_primary_vhost_name "$source_vhost")"
  selectel_cert_collect_vhost_names "$source_vhost" names || return 1
  for name in "${names[@]}"; do
    [[ "${name,,}" != "${primary_name,,}" ]] || continue
    if selectel_cert_json_covers_host "$certificate_json" "$name"; then
      aliases+=("$name")
    fi
  done

  awk -v existing="$reinstall" -v aliases="${aliases[*]}" -v cert="$fullchain_file" -v key="$private_key_file" '
    BEGIN { if (!existing) print "# Managed by RISH Selectel certificate integration." }
    !existing && tolower($1) == "<virtualhost" { sub(/:80[[:space:]]*>/, ":443>") }
    tolower($1) == "serveralias" { next }
    tolower($1) == "servername" {
      print
      if (aliases != "") print "ServerAlias " aliases
      next
    }
    tolower($1) == "serversignature" { signature=tolower($2) }
    !existing && tolower($1) ~ /^<\/virtualhost/ {
      if (signature != "off") print "ServerSignature Off"
      print "SSLCertificateFile " cert
      print "SSLCertificateKeyFile " key
    }
    {print}
  ' "$template" > "$output_file"
}

selectel_cert_write_metadata() {
  local certificate_json="$1"
  local zone="$2"
  local storage_dir="$3"
  local output_file="$4"
  local certificate_id
  local knox_cert_id
  local certificate_version
  local certificate_name
  local certificate_domains
  local certificate_expire_at

  certificate_id="$(jq -r '.id // empty' <<< "$certificate_json")"
  knox_cert_id="$(jq -r '.knox_cert_id // empty' <<< "$certificate_json")"
  certificate_version="$(jq -r '.version // 0' <<< "$certificate_json")"
  certificate_name="$(jq -r '.name // empty' <<< "$certificate_json")"
  certificate_domains="$(jq -c '.domains // []' <<< "$certificate_json")"
  certificate_expire_at="$(jq -r '.expire_at // empty' <<< "$certificate_json")"

  {
    echo '# RISH Selectel certificate metadata. No credentials are stored here.'
    echo "SELECTEL_CERT_ZONE=$(shell_quote "$zone")"
    echo "SELECTEL_DNS_CONFIG=$(shell_quote "$SELECTEL_CERT_DNS_CONFIG")"
    echo "SELECTEL_CERT_ID=$(shell_quote "$certificate_id")"
    echo "SELECTEL_KNOX_CERT_ID=$(shell_quote "$knox_cert_id")"
    echo "SELECTEL_CERT_VERSION=$(shell_quote "$certificate_version")"
    echo "SELECTEL_CERT_NAME=$(shell_quote "$certificate_name")"
    echo "SELECTEL_CERT_DOMAINS_JSON=$(shell_quote "$certificate_domains")"
    echo "SELECTEL_CERT_EXPIRES_AT=$(shell_quote "$certificate_expire_at")"
    echo "SELECTEL_CERT_DIRECTORY=$(shell_quote "$storage_dir")"
    echo "SELECTEL_CERT_FULLCHAIN=$(shell_quote "${storage_dir}/fullchain.pem")"
    echo "SELECTEL_CERT_PRIVATE_KEY=$(shell_quote "${storage_dir}/privkey.pem")"
  } > "$output_file"
}

selectel_cert_apache_directive_value() {
  awk -v directive="$2" '
    tolower($1) == tolower(directive) { gsub(/^["\047]|["\047]$/, "", $2); print $2; exit }
  ' "$1"
}

# Сайт с обычным именем файла конфигурации тоже может использовать общий ключ.
selectel_cert_collect_other_references() {
  local fullchain_file="$1" excluded_vhost="$2" config_file found
  local -n result_ref="$3"

  result_ref=()
  for config_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$config_file" && "$config_file" != "$excluded_vhost" ]] || continue
    if ! found="$(awk -v dir="${fullchain_file%/*}/" '
      { gsub(/^["\047]|["\047]$/, "", $2) }
      tolower($1) ~ /^sslcertificate(file|keyfile|chainfile)$/ &&
        ($2 == dir "fullchain.pem" || $2 == dir "privkey.pem" ||
         $2 == dir "cert.pem" || $2 == dir "chain.pem") { print 1; exit }
    ' "$config_file")"; then
      printf -- "${MSG[selectel.read_failed]}\n" "$config_file" >&2
      return 1
    fi
    if [[ -n "$found" ]]; then
      result_ref+=("$config_file")
    fi
  done
}

selectel_cert_check_shared_vhost() {
  local file="$1" fullchain="$2" site="${1##*/}"
  if [[ "$file" != *-selectel-ssl.conf ]] || ! selectel_cert_is_owned_vhost "$file"; then
    printf -- "${MSG[selectel.foreign]}\n" "$file" >&2
    return 1
  fi
  selectel_cert_check_vhost "$file" "${site%-selectel-ssl.conf}" 443 || return 1
  if [[ "$(selectel_cert_apache_directive_value "$file" SSLCertificateFile)" != "$fullchain" ||
    "$(selectel_cert_apache_directive_value "$file" SSLCertificateKeyFile)" != "${fullchain%/*}/privkey.pem" ]]; then
    printf -- "${MSG[selectel.invalid_paths]}\n" "$file" >&2
    return 1
  fi
}

selectel_cert_restore_file() {
  local backup_file="$1"
  local destination="$2"

  if [[ -f "$backup_file" ]]; then
    cp -p "$backup_file" "$destination" || return 1
    if command -v restorecon >/dev/null 2>&1; then
      restorecon "$destination" >/dev/null 2>&1 || return 1
    fi
  else
    rm -f -- "$destination"
  fi
}

selectel_cert_backup_file() {
  local source_file="$1"
  local backup_file="$2"

  if [[ -L "$source_file" || ( -e "$source_file" && ! -f "$source_file" ) ]]; then
    printf -- "${MSG[certs.unsafe_file]}\n" "$source_file" >&2
    return 1
  fi
  [[ -f "$source_file" ]] || return 0
  cp -p "$source_file" "$backup_file" || {
    printf -- "${MSG[common.backup_failed]}\n" "$source_file" >&2
    return 1
  }
}

# Аргументы, пути и состояние отката локальны для одной операции установки или удаления.
selectel_cert_finish_change() {
  local status=$? item failed=0
  trap '' INT TERM HUP
  if ((rollback)); then
    for item in "${changed[@]}"; do
      selectel_cert_restore_file "$temp_dir/backup/$item" "${destinations[$item]}" || failed=1
    done
    if ((!failed && reload_attempted)) && ! { apachectl configtest && systemctl reload httpd; }; then
      failed=1
    fi
    if ((failed)); then
      printf '%s\n' "${MSG[selectel.rollback_failed]}" >&2
      printf -- "${MSG[selectel.backups_kept]}\n" "$temp_dir/backup" >&2
      return 1
    fi
    printf '%s\n' "${MSG[certs.restored]}" >&2
  fi
  if ((created_storage && status != 0)); then
    rmdir "$storage_dir" 2>/dev/null || true
  fi
  rm -rf -- "$temp_dir"
}

selectel_cert_apply_change() {
  local action="$1" item
  shift
  mkdir -p "$temp_dir/backup" || return 1
  for item in "$@"; do
    selectel_cert_backup_file "${destinations[$item]}" "$temp_dir/backup/$item" || return 1
  done

  rollback=1
  for item in "$@"; do
    changed+=("$item")
    if [[ "$action" == remove ]]; then
      if ! rm -f -- "${destinations[$item]}"; then
        printf -- "${MSG[common.remove_file]}\n" "${destinations[$item]}" >&2
        return 1
      fi
    elif ! install -m "${modes[$item]}" -o root -g root "$temp_dir/$item" "${destinations[$item]}"; then
      printf -- "${MSG[common.write_failed]}\n" "${destinations[$item]}" >&2
      return 1
    fi
  done

  if [[ "$action" == install ]] && command -v restorecon >/dev/null 2>&1; then
    restorecon -R "$storage_dir" "$own_vhost" >/dev/null 2>&1 || true
  fi
  if ! apachectl configtest; then
    printf '%s\n' "${MSG[selectel.config_failed]}" >&2
    return 1
  fi
  reload_attempted=1
  if ! systemctl reload httpd; then
    printf '%s\n' "${MSG[selectel.reload_failed]}" >&2
    return 1
  fi
  rollback=0
}

selectel_cert_install_selected() (
  local site_name="$1"
  local source_vhost="/etc/httpd/conf.d/${site_name}.conf"
  local own_vhost
  local other_vhost
  local temp_dir
  local zone
  local storage_dir
  local metadata_file
  local existing_certificate_id=""
  local selected_certificate_id
  local fullchain_file
  local private_key_file
  local rollback=0 reload_attempted=0 created_storage=0
  local -a changed=()
  local -A destinations=() modes=()
  local -a other_vhosts=()
  local -a other_vhost_names=()

  selectel_cert_require_commands curl jq openssl apachectl systemctl install sha256sum || return 1
  own_vhost="$(selectel_cert_vhost_file "$site_name")"
  if [[ ! -f "$source_vhost" ]]; then
    printf -- "${MSG[certs.no_site]}\n" "$site_name" >&2
    return 1
  fi
  selectel_cert_check_vhost "$source_vhost" "$site_name" 80 || return 1

  if [[ -L "$own_vhost" ]] || { [[ -e "$own_vhost" ]] && ! selectel_cert_is_owned_vhost "$own_vhost"; }; then
    printf -- "${MSG[selectel.foreign]}\n" "${YELLOW}$own_vhost${WHITE}" >&2
    return 1
  fi
  if other_vhost="$(selectel_cert_find_other_https_vhost "$source_vhost" "$own_vhost")"; then
    printf -- "${MSG[selectel.conflict]}\n" "${YELLOW}$other_vhost${WHITE}" >&2
    return 1
  fi

  selectel_cert_prepare_provider "$site_name" || return 1
  zone="$SELECTEL_CERT_ZONE"
  storage_dir="$(selectel_cert_storage_dir "$zone")"
  metadata_file="$(selectel_cert_metadata_file "$zone")"
  fullchain_file="${storage_dir}/fullchain.pem"
  private_key_file="${storage_dir}/privkey.pem"

  if [[ -f "$own_vhost" ]]; then
    selectel_cert_check_shared_vhost "$own_vhost" "$fullchain_file" || return 1
  fi
  if [[ -L "$storage_dir" || ( -d "$storage_dir" && ! -f "$metadata_file" ) ]]; then
    printf -- "${MSG[selectel.unmanaged]}\n" "${YELLOW}$storage_dir${WHITE}" >&2
    return 1
  fi
  if [[ -f "$metadata_file" ]]; then
    if ! selectel_cert_is_owned_metadata "$metadata_file"; then
      printf -- "${MSG[selectel.foreign]}\n" "${YELLOW}$metadata_file${WHITE}" >&2
      return 1
    fi
    existing_certificate_id="$(
      unset SELECTEL_CERT_ID
      source "$metadata_file" >/dev/null 2>&1 || exit 1
      printf '%s' "${SELECTEL_CERT_ID:-}"
    )" || {
      printf -- "${MSG[selectel.read_failed]}\n" "${YELLOW}$metadata_file${WHITE}" >&2
      return 1
    }
    if [[ -z "$existing_certificate_id" ]]; then
      printf -- "${MSG[selectel.no_id]}\n" "${YELLOW}$metadata_file${WHITE}" >&2
      return 1
    fi
  fi

  temp_dir="$(mktemp -d)" || { printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2; return 1; }
  trap selectel_cert_finish_change EXIT
  trap 'exit 1' INT TERM HUP
  selectel_cert_choose_certificate "$source_vhost" "$temp_dir" || return $?

  selected_certificate_id="$(jq -r '.id // empty' <<< "$SELECTEL_CERT_SELECTED_JSON")"
  selectel_cert_collect_other_references "$fullchain_file" "$own_vhost" other_vhosts || return 1
  if ((${#other_vhosts[@]} > 0)) && [[ "$existing_certificate_id" != "$selected_certificate_id" ]]; then
    printf '%s\n' "${MSG[selectel.shared]}" >&2
    return 1
  fi
  for other_vhost in "${other_vhosts[@]}"; do
    selectel_cert_check_shared_vhost "$other_vhost" "$fullchain_file" || return 1
    selectel_cert_collect_vhost_names "$other_vhost" other_vhost_names || return 1
    if ! selectel_cert_json_covers_names "$SELECTEL_CERT_SELECTED_JSON" other_vhost_names; then
      printf -- "${MSG[selectel.shared_mismatch]}\n" "${YELLOW}$other_vhost${WHITE}" >&2
      printf '%s\n' "${MSG[selectel.shared_unchanged]}" >&2
      return 1
    fi
  done

  selectel_cert_print_uncovered_aliases "$SELECTEL_CERT_SELECTED_JSON" "$source_vhost"
  printf -- "${MSG[selectel.download]}\n" "${GREEN}$site_name${WHITE}"
  selectel_cert_download "$SELECTEL_CERT_SELECTED_JSON" "$source_vhost" "$temp_dir" || return 1
  for other_vhost in "${other_vhosts[@]}"; do
    if ! selectel_cert_validate_download \
      "${temp_dir}/cert.pem" \
      "${temp_dir}/chain.pem" \
      "${temp_dir}/privkey.pem" \
      "$other_vhost" \
      "$SELECTEL_CERT_SELECTED_JSON"; then
      printf -- "${MSG[selectel.download_mismatch]}\n" "${YELLOW}$other_vhost${WHITE}" >&2
      printf '%s\n' "${MSG[selectel.shared_unchanged]}" >&2
      return 1
    fi
  done
  selectel_cert_render_vhost "$source_vhost" "$temp_dir/vhost.conf" "$fullchain_file" \
    "$private_key_file" "$SELECTEL_CERT_SELECTED_JSON" "$own_vhost" || return 1
  selectel_cert_write_metadata "$SELECTEL_CERT_SELECTED_JSON" "$zone" "$storage_dir" "$temp_dir/metadata.conf" || return 1

  [[ -d "$storage_dir" ]] || created_storage=1
  if ! mkdir -p "$storage_dir" "$RISH_SELECTEL_CERT_CONFIG_DIR" ||
    ! chmod 700 "$RISH_SELECTEL_CERT_STORAGE_DIR" "$storage_dir" "$RISH_SELECTEL_CERT_CONFIG_DIR"; then
    printf '%s\n' "${MSG[selectel.install_failed]}" >&2
    return 1
  fi
  destinations=([cert.pem]="$storage_dir/cert.pem" [chain.pem]="$storage_dir/chain.pem"
    [fullchain.pem]="$fullchain_file" [privkey.pem]="$private_key_file"
    [metadata.conf]="$metadata_file" [vhost.conf]="$own_vhost")
  modes=([cert.pem]=644 [chain.pem]=644 [fullchain.pem]=644 [privkey.pem]=600 [metadata.conf]=600 [vhost.conf]=644)
  selectel_cert_apply_change install cert.pem chain.pem fullchain.pem privkey.pem metadata.conf vhost.conf || return 1
  printf -- "${MSG[selectel.installed]}\n" "${GREEN}$site_name${WHITE}"
  printf -- "${MSG[certs.vhost]}\n" "${YELLOW}$own_vhost${WHITE}"
  printf -- "${MSG[certs.certificate]}\n" "${YELLOW}$fullchain_file${WHITE}"
  printf -- "${MSG[certs.key]}\n" "${YELLOW}$private_key_file${WHITE}"
)

selectel_cert_bundle_path() {
  local file="$1" fullchain storage zone
  if ! selectel_cert_is_owned_vhost "$file"; then
    printf -- "${MSG[selectel.foreign]}\n" "$file" >&2
    return 1
  fi
  fullchain="$(selectel_cert_apache_directive_value "$file" SSLCertificateFile)"
  storage="${fullchain%/fullchain.pem}"
  zone="${storage##*/}"
  if ! validate_domain "$zone" || [[ "$storage" != "$(selectel_cert_storage_dir "$zone")" ||
    "$fullchain" != "$storage/fullchain.pem" || -L "$storage" ||
    "$(selectel_cert_apache_directive_value "$file" SSLCertificateKeyFile)" != "$storage/privkey.pem" ]]; then
    printf -- "${MSG[selectel.invalid_paths]}\n" "$file" >&2
    return 1
  fi
  printf '%s' "$storage"
}

# После удаления сайта или SSL-конфигурации сюда передаётся её резервная копия.
selectel_cert_cleanup_local_files_from_vhost() {
  local storage_dir metadata_file
  local -a other_vhosts=()
  storage_dir="$(selectel_cert_bundle_path "$1")" || return 1
  metadata_file="$(selectel_cert_metadata_file "${storage_dir##*/}")"
  selectel_cert_collect_other_references "$storage_dir/fullchain.pem" '' other_vhosts || return 1
  if ((${#other_vhosts[@]})); then
    printf '%s\n' "${MSG[selectel.shared_kept]}"
    return 0
  fi

  if [[ -e "$metadata_file" ]] && ! selectel_cert_is_owned_metadata "$metadata_file"; then
    printf -- "${MSG[selectel.foreign]}\n" "$metadata_file" >&2
    return 1
  fi
  if ! rm -f -- \
    "${storage_dir}/cert.pem" \
    "${storage_dir}/chain.pem" \
    "${storage_dir}/fullchain.pem" \
    "${storage_dir}/privkey.pem" \
    "$metadata_file"; then
    printf '%s\n' "${MSG[selectel.cleanup_failed]}" >&2
    return 1
  fi
  rmdir "$storage_dir" 2>/dev/null || true
  printf '%s\n' "${MSG[selectel.cleaned]}"
}

selectel_cert_cleanup_local_files_and_sync() {
  local vhost_file="$1"
  local status=0

  selectel_cert_cleanup_local_files_from_vhost "$vhost_file" || status=1
  selectel_cert_disable_sync_if_unused || status=1
  return "$status"
}

selectel_cert_dns_config_usage() {
  local dns_config="$1"
  local metadata_file
  local saved_dns_config

  for metadata_file in "${RISH_SELECTEL_CERT_CONFIG_DIR}"/*.conf; do
    [[ -f "$metadata_file" ]] || continue
    selectel_cert_is_owned_metadata "$metadata_file" || continue
    saved_dns_config="$(
      unset SELECTEL_DNS_CONFIG
      source "$metadata_file" >/dev/null 2>&1 || exit 1
      [[ -n "${SELECTEL_DNS_CONFIG:-}" ]] || exit 1
      printf '%s' "$SELECTEL_DNS_CONFIG"
    )" || {
      printf -- "${MSG[selectel.dns_usage_failed]}\n" "$metadata_file" >&2
      return 1
    }
    if [[ "$saved_dns_config" == "$dns_config" ]]; then
      printf 'in-use'
      return 0
    fi
  done

  printf 'unused'
}

selectel_cert_cleanup_dns_if_unused() {
  local dns_domain_dir="$1"
  local expected_prefix="${DNS_RUNTIME_DIR}/domains/"
  local domain
  local usage

  domain="${dns_domain_dir#"${expected_prefix}"}"
  if ! validate_domain "$domain" || [[ "$dns_domain_dir" != "${expected_prefix}${domain}" ]]; then
    printf '%s\n' "${MSG[selectel.invalid_dns]}" >&2
    return 1
  fi
  if [[ ! -e "$dns_domain_dir" && ! -L "$dns_domain_dir" ]]; then
    printf 'absent'
    return 0
  fi

  usage="$(selectel_cert_dns_config_usage "${dns_domain_dir}/selectel.sh")" || return 1
  if [[ "$usage" == "in-use" ]]; then
    printf 'in-use'
    return 0
  fi
  rm -rf -- "$dns_domain_dir" || {
    printf -- "${MSG[common.remove_directory]}\n" "$dns_domain_dir" >&2
    return 1
  }
  printf 'removed'
}

selectel_cert_remove_local() (
  local site_name="$1" own_vhost storage_dir temp_dir retry
  local rollback=0 reload_attempted=0 created_storage=0
  local -a changed=()
  local -A destinations=() modes=()

  selectel_cert_require_commands apachectl systemctl || return 1
  own_vhost="$(selectel_cert_vhost_file "$site_name")"
  if ! selectel_cert_is_owned_vhost "$own_vhost"; then
    printf '%s\n' "${MSG[selectel.no_vhost]}" >&2
    return 1
  fi
  selectel_cert_check_vhost "$own_vhost" "$site_name" 443 || return 1
  storage_dir="$(selectel_cert_bundle_path "$own_vhost")" || return 1

  printf -- "${MSG[selectel.remove_question]}\n" "${YELLOW}$site_name${WHITE}"
  printf '%s\n' "${MSG[selectel.remove_hint]}"
  vertical_menu current 2 0 38 "${MSG[certs.remove_button]}" "${MSG[common.cancel]}" || return 0

  temp_dir="$(mktemp -d)" || { printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2; return 1; }
  trap selectel_cert_finish_change EXIT
  trap 'exit 1' INT TERM HUP
  destinations=([vhost.conf]="$own_vhost")
  selectel_cert_apply_change remove vhost.conf || return 1
  if ! selectel_cert_cleanup_local_files_from_vhost "$temp_dir/backup/vhost.conf"; then
    trap - EXIT
    printf -v retry 'bash %q cleanup-local-files %q' "$CERTIFICATE_SCRIPT_DIR/selectel.sh" "$temp_dir/backup/vhost.conf"
    printf -- "${MSG[selectel.retry_cleanup]}\n" "$retry" >&2
    return 1
  fi

  printf -- "${MSG[selectel.removed]}\n" "${GREEN}$site_name${WHITE}"
  if ! selectel_cert_disable_sync_if_unused; then
    printf '%s\n' "${MSG[selectel.disable_failed]}" >&2
    return 1
  fi
)

main() {
  local command="${1:-}"

  case "$command" in
    install|remove-local)
      [[ -n "${2:-}" ]] || { selectel_cert_fail "${MSG[selectel.site_required]}"; return 1; }
      validate_domain "$2" || { selectel_cert_fail "${MSG[selectel.invalid_site]}" "$2"; return 1; }
      if [[ "$command" == remove-local ]]; then
        selectel_cert_run_locked selectel_cert_remove_local "$2"
        return $?
      fi
      selectel_cert_run_locked selectel_cert_install_selected "$2" || return $?
      selectel_cert_offer_enable_sync
      ;;
    sync-enable)
      if ! selectel_cert_has_installed_vhosts; then
        selectel_cert_fail "${MSG[selectel.none_installed]}"
        return 1
      fi
      selectel_cert_manage_sync enable
      ;;
    sync-disable)
      selectel_cert_manage_sync disable
      ;;
    cleanup-local-files)
      [[ -n "${2:-}" ]] || { selectel_cert_fail "${MSG[selectel.vhost_required]}"; return 1; }
      if [[ "${RISH_SELECTEL_CERT_LOCK_HELD:-0}" == "1" ]]; then
        selectel_cert_cleanup_local_files_and_sync "$2"
      else
        selectel_cert_run_locked selectel_cert_cleanup_local_files_and_sync "$2"
      fi
      ;;
    cleanup-dns-if-unused)
      [[ -n "${2:-}" ]] || { selectel_cert_fail "${MSG[selectel.dns_required]}"; return 1; }
      if [[ "${RISH_SELECTEL_CERT_LOCK_HELD:-0}" == "1" ]]; then
        selectel_cert_cleanup_dns_if_unused "$2"
      else
        selectel_cert_run_locked selectel_cert_cleanup_dns_if_unused "$2"
      fi
      ;;
    *)
      printf -- "${MSG[common.unknown_command]}\n" "$command" >&2
      return 1
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
