#!/usr/bin/env bash

SELECTEL_DNS_API_BASE="${SELECTEL_DNS_API_BASE:-https://api.selectel.ru/domains/v2}"
SELECTEL_IDENTITY_URL="${SELECTEL_IDENTITY_URL:-https://cloud.api.selcloud.ru/identity/v3/auth/tokens}"
SELECTEL_PROJECTS_API_BASE="${SELECTEL_PROJECTS_API_BASE:-https://api.selectel.ru/vpc/resell/v2}"
SELECTEL_TOKEN="${SELECTEL_TOKEN:-}"
SELECTEL_TOKEN_EXPIRES_EPOCH="${SELECTEL_TOKEN_EXPIRES_EPOCH:-0}"
SELECTEL_TOKEN_REFRESH_MARGIN="${SELECTEL_TOKEN_REFRESH_MARGIN:-60}"
SELECTEL_API_CONNECT_TIMEOUT="${SELECTEL_API_CONNECT_TIMEOUT:-10}"
SELECTEL_API_MAX_TIME="${SELECTEL_API_MAX_TIME:-120}"

selectel_read_credentials() (
  local config_file="$1"
  [[ -f "$config_file" ]] || return 1
  unset DNS_PROVIDER SELECTEL_USERNAME SELECTEL_PASSWORD SELECTEL_ACCOUNT_ID
  # shellcheck source=/dev/null
  source "$config_file" >/dev/null 2>&1 || return 1
  [[ "${DNS_PROVIDER:-}" == selectel && -n "${SELECTEL_USERNAME:-}" &&
    -n "${SELECTEL_PASSWORD:-}" && -n "${SELECTEL_ACCOUNT_ID:-}" ]] || return 1
  printf '%s\0' "$SELECTEL_USERNAME" "$SELECTEL_PASSWORD" "$SELECTEL_ACCOUNT_ID"
)

selectel_config_has_credentials() {
  selectel_read_credentials "$1" >/dev/null
}

selectel_load_credentials_from_config() {
  local -a credentials=()
  mapfile -d '' -t credentials < <(selectel_read_credentials "$1")
  ((${#credentials[@]} == 3)) || return 1
  SELECTEL_USERNAME="${credentials[0]}"
  SELECTEL_PASSWORD="${credentials[1]}"
  SELECTEL_ACCOUNT_ID="${credentials[2]}"
}

provider_setup_config() {
  local domain="$1"
  local select_status=0 credentials_status=0

  DNS_PROVIDER_ERROR=""
  dns_choose_saved_credentials "$domain" selectel Selectel || credentials_status=$?
  case "$credentials_status" in
    0)
      ;;
    2)
      rish_read_input SELECTEL_USERNAME "$(printf -- "${MSG[dns.input]}" "${MSG[dns_selectel.service_user]}")"
      [[ -n "$SELECTEL_USERNAME" ]] || {
        printf '%s\n' "${MSG[dns.cancelled]}"
        return 130
      }
      rish_read_visible_secret SELECTEL_PASSWORD "$(printf -- "${MSG[dns.input]}" "${MSG[common.password]}")"
      [[ -n "$SELECTEL_PASSWORD" ]] || {
        printf '%s\n' "${MSG[dns.cancelled]}"
        return 130
      }
      rish_read_input SELECTEL_ACCOUNT_ID "$(printf -- "${MSG[dns.input]}" 'Account ID')"
      [[ -n "$SELECTEL_ACCOUNT_ID" ]] || {
        printf '%s\n' "${MSG[dns.cancelled]}"
        return 130
      }
      ;;
    130)
      printf '%s\n' "${MSG[dns.cancelled]}"
      return 130
      ;;
    *)
      printf -- "${MSG[dns.copy_failed]}\n" Selectel >&2
      return 1
      ;;
  esac
  selectel_clear_cached_token

  selectel_choose_project "$domain" || select_status=$?
  case "$select_status" in
    0)
      ;;
    130)
      printf '%s\n' "${MSG[dns.cancelled]}"
      return 130
      ;;
    11)
      DNS_PROVIDER_ERROR="auth_failed"
      return 1
      ;;
    2)
      selectel_read_project_name || return $?
      ;;
    *)
      [[ "${DNS_PROVIDER_ERROR:-}" != auth_failed ]] || return 1
      printf '%s\n' "${MSG[dns_selectel.project_fallback]}"
      selectel_read_project_name || return $?
      ;;
  esac

  selectel_clear_cached_token
  provider_auth || return 1

  select_status=0
  selectel_choose_zone "$domain" || select_status=$?
  case "$select_status" in
    0)
      ;;
    130)
      printf '%s\n' "${MSG[dns.cancelled]}"
      return 130
      ;;
    2)
      selectel_read_zone_name "$domain" || return $?
      ;;
    *)
      printf '%s\n' "${MSG[dns_selectel.zone_fallback]}"
      selectel_read_zone_name "$domain" || return $?
      ;;
  esac
}

provider_write_config() {
  echo "SELECTEL_USERNAME=$(shell_quote "$SELECTEL_USERNAME")"
  echo "SELECTEL_PASSWORD=$(shell_quote "$SELECTEL_PASSWORD")"
  echo "SELECTEL_ACCOUNT_ID=$(shell_quote "$SELECTEL_ACCOUNT_ID")"
  echo "SELECTEL_PROJECT_NAME=$(shell_quote "$SELECTEL_PROJECT_NAME")"
}

provider_zone_ready() {
  [[ -n "${DNS_ZONE_ID:-}" && -n "${DNS_ZONE_NAME:-}" ]]
}

provider_import_type_supported() {
  case "$1" in
    A | AAAA | ALIAS | CAA | CNAME | DNAME | HTTPS | MX | SRV | SSHFP | SVCB | TXT)
      return 0
      ;;
  esac

  return 1
}

provider_import_rrset_limit() {
  printf '100'
}

provider_check_config() {
  local missing=0 key label

  for key in SELECTEL_USERNAME SELECTEL_PASSWORD SELECTEL_ACCOUNT_ID SELECTEL_PROJECT_NAME; do
    if [[ -z "${!key:-}" ]]; then
      printf -v label '%b%s%b' "$YELLOW" "$key" "$WHITE"
      dns_provider_error selectel_auth.unset "$label"
      missing=1
    fi
  done

  ((missing == 0))
}

selectel_token_cache_file() {
  printf '%s/selectel-token.sh' "$(dns_config_dir "$DNS_DOMAIN")"
}

selectel_load_cached_token() {
  local token_file
  local now

  # Пока новое подключение не сохранено, токен доступен только в текущем сеансе.
  if [[ "${DNS_CONNECTING:-0}" == 1 ]]; then
    [[ -n "${SELECTEL_TOKEN:-}" ]]
    return
  fi
  token_file="$(selectel_token_cache_file)"
  [[ -f "$token_file" ]] || return 1
  # shellcheck source=/dev/null
  source "$token_file" || return 1
  [[ -n "${SELECTEL_TOKEN:-}" ]] || return 1
  [[ "${SELECTEL_TOKEN_EXPIRES_EPOCH:-}" =~ ^[0-9]+$ ]] || return 1
  [[ "${SELECTEL_TOKEN_USERNAME:-}" == "${SELECTEL_USERNAME:-}" ]] || return 1
  [[ "${SELECTEL_TOKEN_ACCOUNT_ID:-}" == "${SELECTEL_ACCOUNT_ID:-}" ]] || return 1
  [[ "${SELECTEL_TOKEN_PROJECT_NAME:-}" == "${SELECTEL_PROJECT_NAME:-}" ]] || return 1

  now="$(date +%s)"
  if ((SELECTEL_TOKEN_EXPIRES_EPOCH - now > SELECTEL_TOKEN_REFRESH_MARGIN)); then
    return 0
  fi

  SELECTEL_TOKEN=""
  return 1
}

selectel_save_cached_token() (
  local token_file tmp
  umask 077

  [[ -n "${SELECTEL_TOKEN:-}" ]] || return 1
  [[ "${SELECTEL_TOKEN_EXPIRES_EPOCH:-}" =~ ^[0-9]+$ ]] || return 1

  # Синхронизация сертификатов может читать этот файл одновременно с меню DNS.
  token_file="$(selectel_token_cache_file)" || return 1
  [[ ! -d "$token_file" ]] || return 1
  mkdir -p "${token_file%/*}" || return 1
  tmp="$(TMPDIR="${token_file%/*}" mktemp)" || return 1
  trap 'rm -f -- "$tmp"' EXIT
  trap 'exit 1' INT TERM HUP
  {
    printf '%s\n' '# RISH Selectel DNS token cache.' &&
      printf 'SELECTEL_TOKEN=%q\nSELECTEL_TOKEN_EXPIRES_EPOCH=%q\n' "$SELECTEL_TOKEN" "$SELECTEL_TOKEN_EXPIRES_EPOCH" &&
      printf 'SELECTEL_TOKEN_USERNAME=%q\nSELECTEL_TOKEN_ACCOUNT_ID=%q\nSELECTEL_TOKEN_PROJECT_NAME=%q\n' \
        "$SELECTEL_USERNAME" "$SELECTEL_ACCOUNT_ID" "$SELECTEL_PROJECT_NAME"
  } > "$tmp" || return 1
  chmod 600 "$tmp" && mv -f -- "$tmp" "$token_file" || return 1
  trap - EXIT
)

selectel_clear_cached_token() {
  SELECTEL_TOKEN=""
  SELECTEL_TOKEN_EXPIRES_EPOCH=0
  [[ "${DNS_CONNECTING:-0}" != 1 ]] || return 0
  rm -f "$(selectel_token_cache_file)" 2>/dev/null || true
}

selectel_identity_base() {
  local base="$SELECTEL_IDENTITY_URL"

  base="${base%/auth/tokens}"
  printf '%s' "$base"
}

selectel_auth_body() {
  local project_name="${1:-}"
  local token_scope="${2:-}"

  if [[ -n "$project_name" ]]; then
    jq -n \
      --arg username "$SELECTEL_USERNAME" \
      --arg password "$SELECTEL_PASSWORD" \
      --arg account_id "$SELECTEL_ACCOUNT_ID" \
      --arg project_name "$project_name" \
      '{
        auth: {
          identity: {
            methods: ["password"],
            password: {
              user: {
                name: $username,
                domain: {name: $account_id},
                password: $password
              }
            }
          },
          scope: {
            project: {
              name: $project_name,
              domain: {name: $account_id}
            }
          }
        }
      }'
    return
  fi

  if [[ "$token_scope" == "account" ]]; then
    jq -n \
      --arg username "$SELECTEL_USERNAME" \
      --arg password "$SELECTEL_PASSWORD" \
      --arg account_id "$SELECTEL_ACCOUNT_ID" \
      '{
        auth: {
          identity: {
            methods: ["password"],
            password: {
              user: {
                name: $username,
                domain: {name: $account_id},
                password: $password
              }
            }
          },
          scope: {
            domain: {name: $account_id}
          }
        }
      }'
    return
  fi

  jq -n \
    --arg username "$SELECTEL_USERNAME" \
    --arg password "$SELECTEL_PASSWORD" \
    --arg account_id "$SELECTEL_ACCOUNT_ID" \
    '{
      auth: {
        identity: {
          methods: ["password"],
          password: {
            user: {
              name: $username,
              domain: {name: $account_id},
              password: $password
            }
          }
        }
      }
    }'
}

selectel_print_api_error_body() {
  local response_file="$1"
  local error_value
  local description
  local location
  local label

  [[ -s "$response_file" ]] || return 0

  # Ответ при ошибке загрузки сертификата может содержать закрытый ключ.
  # В журнал попадают только известные поля ошибки, не исходное тело ответа.
  if ! jq -e 'type == "object"' "$response_file" >/dev/null 2>&1; then
    dns_provider_error selectel_auth.unknown_response
    return 0
  fi

  error_value="$(jq -r '
    if type != "object" then empty
    elif (.error | type) == "string" then .error
    elif (.error | type) == "object" then (.error.title // empty)
    else empty
    end | strings
  ' "$response_file")"
  description="$(jq -r '
    if type != "object" then empty
    else
      .description
      // .message
      // (if (.error | type) == "object" then .error.message else empty end)
      // empty
    end | strings
  ' "$response_file")"
  location="$(jq -r 'if type == "object" then (.location // empty) else empty end | strings' "$response_file")"

  if [[ -n "$error_value" ]]; then
    printf -v label '%b%s%b' "$YELLOW" "$error_value" "$WHITE"
    dns_provider_error selectel_auth.error "$label"
  fi
  if [[ -n "$description" ]]; then
    dns_provider_error selectel_auth.description "$description"
  fi
  if [[ -n "$location" ]]; then
    printf -v label '%b%s%b' "$YELLOW" "$location" "$WHITE"
    dns_provider_error selectel_auth.field "$label"
  fi
  if [[ -z "${error_value}${description}${location}" ]]; then
    dns_provider_error selectel_auth.unknown_response
  fi
}

selectel_fetch_token() {
  local project_name="${1:-}"
  local save_cache="${2:-0}"
  local token_scope="${3:-}"
  local required_role="${4:-}"
  local headers_file
  local body_file
  local body
  local http_code
  local token
  local expires_at
  local expires_epoch
  local label

  headers_file="$(mktemp)" || return 1
  body_file="$(mktemp)" || {
    rm -f "$headers_file"
    return 1
  }
  body="$(selectel_auth_body "$project_name" "$token_scope")" || {
    rm -f "$headers_file" "$body_file"
    return 1
  }

  http_code="$(curl -sS \
    --connect-timeout "$SELECTEL_API_CONNECT_TIMEOUT" \
    --max-time "$SELECTEL_API_MAX_TIME" \
    -D "$headers_file" -o "$body_file" -w "%{http_code}" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "$body" \
    "$SELECTEL_IDENTITY_URL")" || {
    rm -f "$headers_file" "$body_file"
    dns_provider_error selectel_auth.request_failed 'Selectel Identity API'
    return 1
  }

  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    rm -f "$headers_file" "$body_file"
    if [[ "$token_scope" == "account" ]]; then
      DNS_PROVIDER_ERROR="account_access_denied"
      printf -v label '%bmember%b' "$YELLOW" "$WHITE"
      dns_provider_error selectel_auth.account_denied "$label"
    else
      DNS_PROVIDER_ERROR="auth_failed"
      dns_provider_error selectel_auth.auth_failed
    fi
    return 11
  fi
  if [[ ! "$http_code" =~ ^2 ]]; then
    printf -v label '%b%s%b' "$YELLOW" "$http_code" "$WHITE"
    dns_provider_error selectel_auth.http 'Selectel Identity API' "$label"
    selectel_print_api_error_body "$body_file"
    rm -f "$headers_file" "$body_file"
    return 1
  fi

  if [[ -n "$required_role" ]] && ! jq -e --arg role "$required_role" 'any(.token.roles[]?; .name == $role)' "$body_file" >/dev/null 2>&1; then
    rm -f "$headers_file" "$body_file"
    return 12
  fi

  token="$(
    awk 'tolower($0) ~ /^x-subject-token:/ {
      sub(/^[^:]*:[ \t]*/, "")
      sub(/[ \t\r]+$/, "")
      token = $0
    }
    END { print token }' "$headers_file"
  )"
  expires_at="$(jq -r '.token.expires_at // empty' "$body_file" 2>/dev/null)"
  rm -f "$headers_file" "$body_file"

  if [[ -z "$token" ]]; then
    printf -v label '%bX-Subject-Token%b' "$YELLOW" "$WHITE"
    dns_provider_error selectel_auth.no_token 'Selectel Identity API' "$label"
    return 1
  fi

  if [[ "$save_cache" != "1" ]]; then
    printf '%s' "$token"
    return 0
  fi

  SELECTEL_TOKEN="$token"
  SELECTEL_TOKEN_EXPIRES_EPOCH=0
  expires_epoch=""
  if [[ -n "$expires_at" ]]; then
    expires_epoch="$(date -d "$expires_at" +%s 2>/dev/null || true)"
  fi
  if [[ "$expires_epoch" =~ ^[0-9]+$ ]]; then
    SELECTEL_TOKEN_EXPIRES_EPOCH="$expires_epoch"
    if [[ "${DNS_CONNECTING:-0}" != 1 ]] && ! selectel_save_cached_token; then
      printf -- "${MSG[common.write_failed]}\n" "$(selectel_token_cache_file)" >&2
    fi
  fi
  return 0
}

provider_auth() {
  provider_check_config || return 1
  if selectel_load_cached_token; then
    return 0
  fi

  selectel_fetch_token "$SELECTEL_PROJECT_NAME" 1
}

selectel_identity_api_get() {
  local token="$1"
  local path="$2"

  curl -fsS \
    --connect-timeout "$SELECTEL_API_CONNECT_TIMEOUT" \
    --max-time "$SELECTEL_API_MAX_TIME" \
    -H "X-Auth-Token: ${token}" \
    -H "Accept: application/json" \
    "$(selectel_identity_base)${path}" || {
    dns_provider_error selectel_auth.request_failed 'Selectel Identity API'
    return 1
  }
}

selectel_projects_api() {
  local method="$1"
  local token="$2"
  local path="$3"
  local data="${4:-}"
  local response_file
  local http_code
  local -a curl_args

  response_file="$(mktemp)" || return 1
  curl_args=(
    -sS
    --connect-timeout "$SELECTEL_API_CONNECT_TIMEOUT"
    --max-time "$SELECTEL_API_MAX_TIME"
    -o "$response_file"
    -w "%{http_code}"
    -X "$method"
    -H "X-Auth-Token: ${token}"
    -H "Accept: application/json"
  )
  if [[ -n "$data" ]]; then
    curl_args+=(-H "Content-Type: application/json" -d "$data")
  fi

  http_code="$(curl "${curl_args[@]}" "${SELECTEL_PROJECTS_API_BASE}${path}")" || {
    rm -f "$response_file"
    dns_provider_error selectel_auth.request_failed 'Selectel Projects API'
    return 1
  }
  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    rm -f "$response_file"
    DNS_PROVIDER_ERROR="account_access_denied"
    printf -- "${MSG[dns_selectel.projects_denied]}\n" "${YELLOW}member${WHITE}" >&2
    return 1
  fi
  if [[ ! "$http_code" =~ ^2 ]]; then
    dns_provider_error selectel_auth.http 'Selectel Projects API' "${YELLOW}$http_code${WHITE}"
    selectel_print_api_error_body "$response_file"
    rm -f "$response_file"
    return 1
  fi

  cat "$response_file"
  rm -f "$response_file"
}

selectel_read_project_name() {
  rish_read_input SELECTEL_PROJECT_NAME "$(printf -- "${MSG[dns.input]}" "${MSG[dns_selectel.project]}")"
  [[ -n "$SELECTEL_PROJECT_NAME" ]] || {
    printf '%s\n' "${MSG[dns.cancelled]}"
    return 130
  }
}

selectel_find_project_name() {
  local token="$1"
  local project_name="$2"
  local projects_json

  projects_json="$(selectel_projects_api GET "$token" "/projects")" || return 1
  if ! jq -e '.projects | type == "array"' <<< "$projects_json" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[dns_selectel.projects_invalid]}" >&2
    return 1
  fi
  jq -r --arg project_name "$project_name" '
    first(.projects[]? | select(.enabled != false and .name == $project_name) | .name) // empty
  ' <<< "$projects_json"
}

selectel_create_project() {
  local domain="$1"
  local account_token="${2:-}"
  local project_name
  local token
  local request_body
  local response
  local created_name
  local recovered_after_error=0
  local choice=0

  rish_read_input project_name "${MSG[dns_selectel.project_input]}" "$domain"
  [[ -n "$project_name" ]] || return 2
  if ((${#project_name} > 64)); then
    printf -- "${MSG[dns_selectel.project_limit]}\n" "${YELLOW}64${WHITE}" >&2
    return 1
  fi

  printf -- "${MSG[dns_selectel.project_confirm]}\n" "${GREEN}$project_name${WHITE}"
  vertical_menu current 2 0 30 "${MSG[common.cancel]}" "${MSG[dns_selectel.project_create]}" || choice=$?
  ((choice == 1)) || return 2

  if [[ -n "$account_token" ]]; then
    token="$account_token"
  else
    token="$(selectel_fetch_token "" 0 "account")" || return 1
  fi
  request_body="$(jq -n --arg name "$project_name" '{project: {name: $name}}')" || return 1
  if response="$(selectel_projects_api POST "$token" "/projects" "$request_body")"; then
    created_name="$(jq -r '.project.name // empty' <<< "$response" 2>/dev/null)" || created_name=""
  fi
  if [[ "${created_name:-}" != "$project_name" ]]; then
    created_name="$(selectel_find_project_name "$token" "$project_name")" || return 1
    if [[ -z "$created_name" ]]; then
      printf -- "${MSG[dns_selectel.project_missing]}\n" "${YELLOW}$project_name${WHITE}" >&2
      return 1
    fi
    recovered_after_error=1
  fi

  SELECTEL_PROJECT_NAME="$created_name"
  if ((recovered_after_error)); then
    printf -- "${MSG[dns_selectel.project_recovered]}\n" "${GREEN}$SELECTEL_PROJECT_NAME${WHITE}"
  else
    printf -- "${MSG[dns_selectel.project_created]}\n" "${GREEN}$SELECTEL_PROJECT_NAME${WHITE}"
  fi
}

selectel_choose_project() {
  local domain="$1"
  local token
  local token_status=0
  local account_token
  local account_token_status=0
  local can_create_project=0
  local project_creation_check_error=0
  local projects_json
  local selected_index
  local create_status
  local project_index_offset
  local manual_index
  local menu_limit=248
  local name
  local -a project_names=()
  local -a labels

  token="$(selectel_fetch_token "" 0)" || token_status=$?
  if ((token_status == 11)); then
    return 11
  fi
  if ((token_status != 0)); then
    return 1
  fi
  projects_json="$(selectel_identity_api_get "$token" "/auth/projects")" || return 1
  if ! jq -e '.projects | type == "array"' <<< "$projects_json" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[dns_selectel.projects_invalid]}" >&2
    return 1
  fi
  mapfile -t project_names < <(
    jq -r '
      .projects[]?
      | select(.enabled != false)
      | .name | strings | select(test("[[:cntrl:]]") | not)
    ' <<< "$projects_json" | awk 'NF' | LC_ALL=C sort -f
  )
  if ((${#project_names[@]} > menu_limit)); then
    printf -- "${MSG[dns_selectel.projects_truncated]}\n" "$menu_limit"
    project_names=("${project_names[@]:0:$menu_limit}")
  fi

  account_token="$(selectel_fetch_token "" 0 "account" "member" 2>/dev/null)" || account_token_status=$?
  case "$account_token_status" in
    0)
      can_create_project=1
      ;;
    11 | 12)
      ;;
    *)
      project_creation_check_error=1
      ;;
  esac

  while true; do
    labels=()
    project_index_offset=0
    if ((can_create_project)); then
      labels+=("${MSG[dns_selectel.project_new]}")
      project_index_offset=1
    fi
    for name in "${project_names[@]}"; do
      # Параметры vertical_menu не должны сдвигать индексы реальных проектов.
      case "$name" in
        default=*|nomouse|"${MSG[dns_selectel.project_new]}"|"${MSG[dns.manual]}"|"${MSG[common.cancel]}") name=" $name" ;;
      esac
      labels+=("$name")
    done
    if ((${#project_names[@]} > 0)); then
      labels+=("${MSG[dns.manual]}")
      manual_index=$((project_index_offset + ${#project_names[@]}))
    elif ((can_create_project)); then
      printf '%s\n' "${MSG[dns_selectel.projects_empty]}"
    elif ((project_creation_check_error)); then
      printf '%s\n' "${MSG[dns_selectel.projects_permissions]}"
    else
      printf '%s\n' "${MSG[dns_selectel.projects_unavailable]}"
    fi
    if ((project_creation_check_error && ${#project_names[@]} > 0)); then
      printf '%s\n' "${MSG[dns_selectel.projects_permissions]}"
    fi
    labels+=("${MSG[common.cancel]}")

    printf '%s\n' "${MSG[dns_selectel.project_choose]}"
    selected_index=0
    vertical_menu current 2 "$(dns_menu_available_height 3)" 42 "${labels[@]}" || selected_index=$?
    if ((selected_index == 255)); then
      return 130
    fi
    if ((can_create_project && selected_index == 0)); then
      create_status=0
      selectel_create_project "$domain" "$account_token" || create_status=$?
      if ((create_status == 0)); then
        return 0
      fi
      if ((create_status != 2)); then
        wait_for_enter
      fi
      continue
    fi
    if ((selected_index >= project_index_offset && selected_index < project_index_offset + ${#project_names[@]})); then
      SELECTEL_PROJECT_NAME="${project_names[$((selected_index - project_index_offset))]}"
      return 0
    fi
    if ((${#project_names[@]} > 0 && selected_index == manual_index)); then
      return 2
    fi

    return 130
  done
}

selectel_read_zone_name() {
  local domain="$1"
  local zone_name

  rish_read_input zone_name "${MSG[dns_selectel.zone_input]}" "$(dns_fqdn "$domain")"
  [[ -n "$zone_name" ]] || {
    printf '%s\n' "${MSG[dns.cancelled]}"
    return 130
  }
  zone_name="${zone_name,,}"
  if ! validate_domain "${zone_name%.}"; then
    printf -- "${MSG[dns_selectel.zone_invalid]}\n" "${YELLOW}$zone_name${WHITE}" >&2
    return 1
  fi

  DNS_ZONE_NAME="$(dns_fqdn "$zone_name")"
  DNS_ZONE_ID=""
}

selectel_create_zone() {
  local domain="$1"
  local zone_name
  local zone_fqdn
  local request_body
  local response
  local zones_json
  local created_id="" created_name=""
  local recovered_after_error=0
  local choice=0

  rish_read_input zone_name "${MSG[dns_selectel.zone_new_input]}" "${domain%.}"
  [[ -n "$zone_name" ]] || return 2
  zone_name="${zone_name,,}"
  zone_name="${zone_name%.}"
  if ! validate_domain "$zone_name"; then
    printf -- "${MSG[dns_selectel.zone_invalid]}\n" "${YELLOW}$zone_name${WHITE}" >&2
    return 1
  fi
  zone_fqdn="$(dns_fqdn "$zone_name")"

  printf -- "${MSG[dns_selectel.zone_confirm]}\n" "${GREEN}$zone_name${WHITE}"
  vertical_menu current 2 0 30 "${MSG[common.cancel]}" "${MSG[dns_selectel.zone_create]}" || choice=$?
  ((choice == 1)) || return 2

  request_body="$(jq -n --arg name "$zone_fqdn" '{name: $name}')" || return 1
  if response="$(selectel_api POST "/zones" "$request_body")"; then
    created_id="$(jq -r '.id // empty' <<< "$response" 2>/dev/null)" || created_id=""
    created_name="$(jq -r '.name // empty' <<< "$response" 2>/dev/null)" || created_name=""
  fi
  if [[ -z "$created_id" || "${created_name%.}" != "$zone_name" ]]; then
    zones_json="$(selectel_api GET "/zones?filter=${zone_fqdn}")" || return 1
    created_id="$(selectel_zone_id "$zone_fqdn" "$zones_json")" || return 1
    if [[ -z "$created_id" ]]; then
      printf -- "${MSG[dns_selectel.zone_missing]}\n" "${YELLOW}$zone_name${WHITE}" >&2
      return 1
    fi
    recovered_after_error=1
  fi

  DNS_ZONE_ID="$created_id"
  DNS_ZONE_NAME="$zone_fqdn"
  if ((recovered_after_error)); then
    printf -- "${MSG[dns_selectel.zone_recovered]}\n" "${GREEN}${DNS_ZONE_NAME%.}${WHITE}"
  else
    printf -- "${MSG[dns_selectel.zone_created]}\n" "${GREEN}${DNS_ZONE_NAME%.}${WHITE}"
  fi
}

selectel_choose_zone() {
  local domain="$1"
  local target_zone
  local zones_json
  local selected_index
  local create_index
  local create_status
  local default_index=0
  local default_match_length=0
  local menu_limit=248
  local truncated=0
  local zone_id
  local zone_name
  local zone_domain
  local target_domain
  local -a zone_ids=()
  local -a zone_names=()
  local -a labels

  target_zone="$(dns_fqdn "$domain")"
  target_domain="${target_zone%.}"
  zones_json="$(selectel_api GET "/zones?limit=1000&sort_by=name.ascend")" || return 1
  if ! jq -e '.result | type == "array"' <<< "$zones_json" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[dns_selectel.zones_invalid]}" >&2
    return 1
  fi
  while IFS=$'\t' read -r zone_id zone_name; do
    [[ -n "$zone_id" && -n "$zone_name" ]] || continue
    zone_domain="${zone_name,,}"
    zone_domain="${zone_domain%.}"
    validate_domain "$zone_domain" || continue
    if ((${#zone_names[@]} >= menu_limit)); then
      truncated=1
      break
    fi
    zone_ids+=("$zone_id")
    zone_names+=("$zone_name")
    if [[ "$target_domain" == "$zone_domain" || "$target_domain" == *".${zone_domain}" ]] && ((${#zone_domain} > default_match_length)); then
      default_index=$((${#zone_names[@]} - 1))
      default_match_length=${#zone_domain}
    fi
  done < <(
    jq -r '
      [.result[]? | select(.id and (.name | type == "string"))]
      | sort_by(.name | ascii_downcase)[]
      | [.id, .name]
      | @tsv
    ' <<< "$zones_json"
  )
  if ((truncated)); then
    printf -- "${MSG[dns_selectel.zones_truncated]}\n" "$menu_limit"
  fi

  while true; do
    labels=("${zone_names[@]}" "${MSG[dns_selectel.zone_new]}")
    if ((${#zone_names[@]} > 0)); then
      labels+=("${MSG[dns.manual]}")
    else
      printf -- "${MSG[dns_selectel.zones_empty]}\n" "${GREEN}$SELECTEL_PROJECT_NAME${WHITE}"
    fi
    labels+=("${MSG[common.cancel]}")
    create_index=${#zone_names[@]}

    printf '%s\n' "${MSG[dns_selectel.zone_choose]}"
    selected_index=0
    vertical_menu current 2 "$(dns_menu_available_height 3)" 42 "default=$default_index" "${labels[@]}" || selected_index=$?
    if ((selected_index == 255)); then
      return 130
    fi
    if ((selected_index < ${#zone_names[@]})); then
      DNS_ZONE_ID="${zone_ids[$selected_index]}"
      DNS_ZONE_NAME="${zone_names[$selected_index]}"
      return 0
    fi
    if ((selected_index == create_index)); then
      create_status=0
      selectel_create_zone "$domain" || create_status=$?
      if ((create_status == 0)); then
        return 0
      fi
      if ((create_status != 2)); then
        wait_for_enter
      fi
      continue
    fi
    if ((${#zone_names[@]} > 0 && selected_index == create_index + 1)); then
      return 2
    fi

    return 130
  done
}

selectel_api() {
  local method="$1"
  local path="$2"
  local data="${3:-}"
  local retry_auth="${4:-1}"
  local response_file
  local http_code
  local -a curl_args

  if [[ -z "$SELECTEL_TOKEN" ]]; then
    printf '%s\n' "${MSG[dns_selectel.no_token]}" >&2
    return 1
  fi

  response_file="$(mktemp)" || return 1
  curl_args=(
    -sS
    --connect-timeout "$SELECTEL_API_CONNECT_TIMEOUT"
    --max-time "$SELECTEL_API_MAX_TIME"
    -o "$response_file"
    -w "%{http_code}"
    -X "$method"
    -H "X-Auth-Token: ${SELECTEL_TOKEN}"
    -H "Accept: application/json"
  )
  if [[ -n "$data" ]]; then
    curl_args+=(-H "Content-Type: application/json" -d "$data")
  fi

  http_code="$(curl "${curl_args[@]}" "${SELECTEL_DNS_API_BASE}${path}")" || {
    rm -f "$response_file"
    dns_provider_error selectel_auth.request_failed 'Selectel DNS API'
    return 1
  }
  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    rm -f "$response_file"
    selectel_clear_cached_token
    if [[ "$retry_auth" == "1" ]]; then
      provider_auth || return 1
      selectel_api "$method" "$path" "$data" 0
      return
    fi
    DNS_PROVIDER_ERROR="auth_expired"
    printf -- "${MSG[dns_selectel.denied]}\n" "${YELLOW}$http_code${WHITE}" >&2
    return 1
  fi
  if [[ ! "$http_code" =~ ^2 ]]; then
    dns_provider_error selectel_auth.http 'Selectel DNS API' "${YELLOW}$http_code${WHITE}"
    selectel_print_api_error_body "$response_file"
    rm -f "$response_file"
    return 1
  fi

  # DELETE может вернуть пустое тело. Для остальных ответов не выдаём
  # страницу ошибки или JSON с полем error за успешное изменение записи.
  if [[ "$method" != GET && "$path" == /zones/*/rrset* && -s "$response_file" ]] &&
    ! jq -se 'length == 1 and (.[0] | type == "object" and (.error | not))' "$response_file" >/dev/null 2>&1; then
    DNS_PROVIDER_ERROR="api_error"
    printf -- "${MSG[dns.write_unconfirmed]}\n" Selectel >&2
    selectel_print_api_error_body "$response_file"
    rm -f "$response_file"
    return 1
  fi

  cat "$response_file"
  rm -f "$response_file"
}

selectel_zone_id() {
  local zone_name="$1" zones_json="$2"
  if ! jq -e '.result | type == "array"' <<< "$zones_json" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[dns_selectel.zones_invalid]}" >&2
    return 1
  fi
  jq -r --arg zone_name "$zone_name" '
    first(.result[]? | select(.id and .name == $zone_name) | .id) // empty
  ' <<< "$zones_json"
}

provider_find_zone() {
  local domain="$1"
  local zone_name
  local zones_json
  local zone_id

  if [[ -n "${DNS_ZONE_ID:-}" && -n "${DNS_ZONE_NAME:-}" ]]; then
    printf '%s\t%s\n' "$DNS_ZONE_ID" "$DNS_ZONE_NAME"
    return 0
  fi

  zone_name="${DNS_ZONE_NAME:-$(dns_fqdn "$domain")}"
  zone_name="$(dns_fqdn "$zone_name")"
  zones_json="$(selectel_api GET "/zones?filter=${zone_name}")" || return 1
  zone_id="$(selectel_zone_id "$zone_name" "$zones_json")" || return 1

  if [[ -z "$zone_id" ]]; then
    DNS_PROVIDER_ERROR="zone_not_found"
    printf -- "${MSG[dns.zone_not_found]}\n" "${YELLOW}$zone_name${WHITE}" Selectel >&2
    return 1
  fi

  DNS_ZONE_ID="$zone_id"
  DNS_ZONE_NAME="$zone_name"
  printf '%s\t%s\n' "$DNS_ZONE_ID" "$DNS_ZONE_NAME"
}

selectel_list_records_json() {
  local zone_id="$1" name="${2:-}" type="${3:-}"
  local rrsets_json rrsets_count limit="${DNS_PROVIDER_LIST_LIMIT:-1000}"

  rrsets_json="$(selectel_api GET "/zones/${zone_id}/rrset?limit=${limit}&sort_by=name.ascend&sort_by=type.ascend")" || return 1
  rrsets_count="$(jq -sr --argjson limit "$limit" '
    select(length == 1) | .[0] | select(.result | type == "array")
    | (.result | length) as $length
    | (.count // $length | tonumber)
    | select(. == $length or . > $limit)' <<< "$rrsets_json" 2>/dev/null)" || rrsets_count=""
  [[ "$rrsets_count" =~ ^[0-9]+$ ]] || {
    printf -- "${MSG[dns.records_invalid]}\n" Selectel >&2
    return 1
  }
  if ((rrsets_count > limit)); then
    printf -- "${MSG[dns_selectel.records_limit]}\n" "$YELLOW$limit$WHITE" >&2
    return 1
  fi

  # Сохраняем исходную позицию каждой видимой записи в группе, включая
  # пропуски на месте отключённых записей. Раскодируем TXT только для меню.
  jq -c --arg name "${name,,}" --arg type "$type" '
    def user_content($record_type):
      . as $content
      | if $record_type == "TXT" and startswith("\"") and endswith("\"") then
          # Сохраняем экранированные символы, убираем только границы частей TXT.
          try ($content | gsub("(?<escaped>\\\\.)|\"[[:space:]]+\""; .escaped // "") | fromjson) catch $content
        else
          $content
        end;

    .result[] | .type |= ascii_upcase
    | select($name == "" or (.type == $type and (.name | ascii_downcase) == $name))
    | if .type == "SOA" then .
      elif (.name | test("^$|[[:cntrl:]]")) or (.type | test("^$|[[:cntrl:]]"))
        or (.ttl | tostring | test("^[0-9]+$") | not)
        or (.records | type != "array") or any(.records[]; .content | type != "string")
      then error("rrset")
      else .type as $type
        | .active = [.records | to_entries[]
            | select(.value.disabled != true)
            | {index: .key, value: (.value.content | user_content($type))}]
      end
  ' <<< "$rrsets_json" 2>/dev/null || {
    printf -- "${MSG[dns.records_invalid]}\n" Selectel >&2
    return 1
  }
}

provider_list_records() {
  local rows
  rows="$(selectel_list_records_json "$1")" || return 1
  # Лимит загрузки учитывает и служебную группу SOA.
  # shellcheck disable=SC2034
  DNS_PROVIDER_TOTAL="$(jq -s 'length' <<< "$rows")" || return 1
  jq -r '
    select(.type != "SOA")
    | ((.records | length) - (.active | length)) as $disabled
    | "\(.type)\t\(.ttl)\t\(.name)\t\([.active[].value] | tojson)\t\([.active[].index] | tojson)\t\($disabled)"
  ' <<< "$rows"
}

selectel_get_rrset_json() {
  local zone_id="$1" name="$2" type="$3" action="${4:-}" rrset
  rrset="$(selectel_list_records_json "$zone_id" "$name" "$type")" || return 1
  if [[ -z "$rrset" ]]; then
    [[ "$action" != add ]] || return 0
    printf -- "${MSG[dns.record_not_found]}\n" "${YELLOW}$type $name${WHITE}" >&2
    return 1
  fi
  if ! jq -se 'length == 1 and (.[0].id // "" | tostring | test("^[a-zA-Z0-9_-]+$"))' <<< "$rrset" >/dev/null; then
    printf -- "${MSG[dns.ids_invalid]}\n" "${YELLOW}$type $name${WHITE}" >&2
    return 1
  fi
  printf '%s' "$rrset"
}

selectel_find_rrset_id() {
  local rrset
  rrset="$(selectel_get_rrset_json "$1" "$2" "$3")" || return 1
  jq -r '.id' <<< "$rrset"
}

selectel_record_body() {
  local name="$1"
  local type="$2"
  local ttl="$3"
  local records_json="$4"

  jq -c \
    --arg name "$name" \
    --arg type "$type" \
    --argjson ttl "$ttl" \
    '
    def txt_content:
      reduce (explode[]) as $codepoint (
        {chunks: [], current: [], bytes: 0};
        ($codepoint | [.] | implode | utf8bytelength) as $char_bytes
        | if .bytes + $char_bytes > 255 and (.current | length) > 0 then
            .chunks += [(.current | implode)]
            | .current = [$codepoint]
            | .bytes = $char_bytes
          else
            .current += [$codepoint]
            | .bytes += $char_bytes
          end
      )
      | .chunks + [(.current | implode)]
      | map(tojson)
      | join(" ");

    {
      name: $name,
      type: $type,
      ttl: $ttl,
      records: map(
        if type == "object" then {content, disabled: (.disabled // false)}
        else {content: (if $type == "TXT" then txt_content else . end), disabled: false}
        end)
    }' <<< "$records_json"
}

provider_create_record() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local records_json="$5"
  local body

  body="$(selectel_record_body "$name" "$type" "$ttl" "$records_json")" || return 1
  selectel_api POST "/zones/${zone_id}/rrset" "$body" >/dev/null
}

# Selectel принимает группу целиком. Меняем только выбранный элемент,
# остальные передаём в исходном виде, включая отключённые значения и части TXT.
selectel_change_record_value() {
  local action="$1" zone_id="$2" name="$3" type="$4" old_value="$5" new_value="$6" ttl="$7" ref="${8:-}"
  local rrset rrset_id index=0 records_json body

  rrset="$(selectel_get_rrset_json "$zone_id" "$name" "$type" "$action")" || return 1
  if [[ -z "$rrset" ]]; then
    records_json="$(jq -cn --arg value "$new_value" '[$value]')" || return 1
    provider_create_record "$zone_id" "$name" "$type" "$ttl" "$records_json"
    return
  fi

  rrset_id="$(jq -r '.id' <<< "$rrset")" || return 1
  if [[ "$action" != update ]]; then
    ttl="$(jq -r '.ttl' <<< "$rrset")" || return 1
  fi
  if [[ "$action" == add ]]; then
    # Повторный импорт значения оставляет группу без изменений.
    if jq -e --arg value "$new_value" 'any(.active[]; .value == $value)' <<< "$rrset" >/dev/null; then
      return 0
    fi
  else
    index="$(jq -r --arg value "$old_value" --arg ref "$ref" '
      first(.active[] | select(.value == $value and ($ref == "" or (.index | tostring) == $ref)) | .index)
    ' <<< "$rrset")" || return 1
    if [[ -z "$index" ]]; then
      DNS_PROVIDER_ERROR="record_not_found"
      printf -- "${MSG[dns.value_not_found]}\n" "${YELLOW}${old_value}${WHITE}" "${YELLOW}$type $name${WHITE}" >&2
      return 1
    fi
  fi
  records_json="$(jq -c --arg action "$action" --argjson index "$index" --arg value "$new_value" '
    .records
    | if $action == "add" then . + [$value]
      elif $action == "delete" then del(.[$index])
      else .[$index] = $value end
  ' <<< "$rrset")" || return 1
  if [[ "$records_json" == "[]" ]]; then
    selectel_api DELETE "/zones/${zone_id}/rrset/${rrset_id}" >/dev/null
    return
  fi

  body="$(selectel_record_body "$name" "$type" "$ttl" "$records_json")" || return 1
  selectel_api PATCH "/zones/${zone_id}/rrset/${rrset_id}" "$body" >/dev/null
}

provider_add_record_value() {
  selectel_change_record_value add "$1" "$2" "$3" "" "$5" "$4"
}

provider_update_rrset() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local records_json="$5"
  local rrset_id
  local body

  rrset_id="$(selectel_find_rrset_id "$zone_id" "$name" "$type")" || return 1
  body="$(selectel_record_body "$name" "$type" "$ttl" "$records_json")" || return 1
  selectel_api PATCH "/zones/${zone_id}/rrset/${rrset_id}" "$body" >/dev/null
}

provider_update_record_value() {
  selectel_change_record_value update "$@"
}

provider_delete_rrset() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local rrset rrset_id disabled ttl body

  case "${type^^}" in NS | SOA) return 1 ;; esac
  rrset="$(selectel_get_rrset_json "$zone_id" "$name" "$type")" || return 1
  rrset_id="$(jq -r '.id' <<< "$rrset")" || return 1
  # При очистке удаляем только видимые значения, как и при удалении по одному.
  disabled="$(jq -c '[.records[] | select(.disabled == true)]' <<< "$rrset")" || return 1
  if [[ "$disabled" == "[]" ]]; then
    selectel_api DELETE "/zones/${zone_id}/rrset/${rrset_id}" >/dev/null
    return
  fi
  if jq -e '.active | length == 0' <<< "$rrset" >/dev/null; then return 0; fi
  ttl="$(jq -r '.ttl' <<< "$rrset")" || return 1
  body="$(selectel_record_body "$name" "$type" "$ttl" "$disabled")" || return 1
  selectel_api PATCH "/zones/${zone_id}/rrset/${rrset_id}" "$body" >/dev/null
}

provider_delete_record_value() {
  selectel_change_record_value delete "$1" "$2" "$3" "$4" "" "" "${5:-}"
}
