#!/usr/bin/env bash

SELECTEL_DNS_API_BASE="${SELECTEL_DNS_API_BASE:-https://api.selectel.ru/domains/v2}"
SELECTEL_IDENTITY_URL="${SELECTEL_IDENTITY_URL:-https://cloud.api.selcloud.ru/identity/v3/auth/tokens}"
SELECTEL_PROJECTS_API_BASE="${SELECTEL_PROJECTS_API_BASE:-https://api.selectel.ru/vpc/resell/v2}"
SELECTEL_TOKEN="${SELECTEL_TOKEN:-}"
SELECTEL_TOKEN_EXPIRES_EPOCH="${SELECTEL_TOKEN_EXPIRES_EPOCH:-0}"
SELECTEL_TOKEN_REFRESH_MARGIN="${SELECTEL_TOKEN_REFRESH_MARGIN:-60}"
SELECTEL_API_CONNECT_TIMEOUT="${SELECTEL_API_CONNECT_TIMEOUT:-10}"
SELECTEL_API_MAX_TIME="${SELECTEL_API_MAX_TIME:-120}"

selectel_config_has_credentials() {
  local config_file="$1"

  [[ -f "$config_file" ]] || return 1
  (
    source "$config_file" >/dev/null 2>&1 || exit 1
    [[ "${DNS_PROVIDER:-}" == "selectel" ]] || exit 1
    [[ -n "${SELECTEL_USERNAME:-}" ]] || exit 1
    [[ -n "${SELECTEL_PASSWORD:-}" ]] || exit 1
    [[ -n "${SELECTEL_ACCOUNT_ID:-}" ]] || exit 1
  )
}

selectel_find_saved_credentials_configs() {
  local current_domain="$1"
  local menu_limit=248
  local truncated=0
  local domain_dir
  local domain_name
  local saved_config
  local active_config

  SELECTEL_SAVED_CREDENTIAL_DOMAINS=()
  SELECTEL_SAVED_CREDENTIAL_FILES=()
  SELECTEL_SAVED_CREDENTIALS_TRUNCATED=0

  for domain_dir in "${DNS_RUNTIME_DIR}/domains/"*; do
    [[ -d "$domain_dir" ]] || continue
    domain_name="${domain_dir##*/}"
    [[ "$domain_name" != "$current_domain" ]] || continue
    if ((${#SELECTEL_SAVED_CREDENTIAL_DOMAINS[@]} >= menu_limit)); then
      truncated=1
      continue
    fi

    saved_config="${domain_dir}/selectel.sh"
    active_config="${domain_dir}/config.sh"
    if selectel_config_has_credentials "$saved_config"; then
      SELECTEL_SAVED_CREDENTIAL_DOMAINS+=("$domain_name")
      SELECTEL_SAVED_CREDENTIAL_FILES+=("$saved_config")
    elif selectel_config_has_credentials "$active_config"; then
      SELECTEL_SAVED_CREDENTIAL_DOMAINS+=("$domain_name")
      SELECTEL_SAVED_CREDENTIAL_FILES+=("$active_config")
    fi
  done
  SELECTEL_SAVED_CREDENTIALS_TRUNCATED="$truncated"
}

selectel_load_credentials_from_config() {
  local config_file="$1"
  local config_output

  config_output="$(
    (
      source "$config_file" >/dev/null 2>&1 || exit 1
      [[ "${DNS_PROVIDER:-}" == "selectel" ]] || exit 1
      [[ -n "${SELECTEL_USERNAME:-}" ]] || exit 1
      [[ -n "${SELECTEL_PASSWORD:-}" ]] || exit 1
      [[ -n "${SELECTEL_ACCOUNT_ID:-}" ]] || exit 1
      printf 'SELECTEL_SOURCE_USERNAME=%q\n' "$SELECTEL_USERNAME"
      printf 'SELECTEL_SOURCE_PASSWORD=%q\n' "$SELECTEL_PASSWORD"
      printf 'SELECTEL_SOURCE_ACCOUNT_ID=%q\n' "$SELECTEL_ACCOUNT_ID"
    )
  )" || return 1

  eval "$config_output"
  SELECTEL_USERNAME="$SELECTEL_SOURCE_USERNAME"
  SELECTEL_PASSWORD="$SELECTEL_SOURCE_PASSWORD"
  SELECTEL_ACCOUNT_ID="$SELECTEL_SOURCE_ACCOUNT_ID"
}

selectel_choose_saved_credentials() {
  local domain="$1"
  local selected_index
  local config_index
  local -a labels

  selectel_find_saved_credentials_configs "$domain"
  ((${#SELECTEL_SAVED_CREDENTIAL_DOMAINS[@]} > 0)) || return 2
  if ((SELECTEL_SAVED_CREDENTIALS_TRUNCATED)); then
    echo "Показаны первые 248 доменов с доступами Selectel."
  fi

  labels=("Ввести вручную")
  for domain in "${SELECTEL_SAVED_CREDENTIAL_DOMAINS[@]}"; do
    labels+=("Скопировать доступы из ${domain}")
  done
  labels+=("Отмена")

  echo "Выберите способ настройки доступа Selectel:"
  vertical_menu "current" 2 0 52 "${labels[@]}"
  selected_index=$?
  if ((selected_index == 255 || selected_index >= ${#labels[@]})); then
    return 130
  fi
  if ((selected_index == 0)); then
    return 2
  fi
  if ((selected_index == ${#labels[@]} - 1)); then
    return 130
  fi

  config_index=$((selected_index - 1))
  selectel_load_credentials_from_config "${SELECTEL_SAVED_CREDENTIAL_FILES[$config_index]}" || return 1
  echo -e "Доступы Selectel скопированы из ${GREEN}${SELECTEL_SAVED_CREDENTIAL_DOMAINS[$config_index]}${WHITE}."
}

provider_setup_config() {
  local domain="$1"
  local select_status
  local credentials_status

  DNS_PROVIDER_ERROR=""

  selectel_choose_saved_credentials "$domain"
  credentials_status=$?
  case "$credentials_status" in
    0)
      ;;
    2)
      rish_read_input SELECTEL_USERNAME "Сервисный пользователь (Enter - отмена): "
      [[ -n "$SELECTEL_USERNAME" ]] || {
        echo "Подключение отменено."
        return 1
      }
      rish_read_visible_secret SELECTEL_PASSWORD "Пароль (Enter - отмена): "
      [[ -n "$SELECTEL_PASSWORD" ]] || {
        echo "Подключение отменено."
        return 1
      }
      rish_read_input SELECTEL_ACCOUNT_ID "Account ID (Enter - отмена): "
      [[ -n "$SELECTEL_ACCOUNT_ID" ]] || {
        echo "Подключение отменено."
        return 1
      }
      ;;
    130)
      echo "Подключение отменено."
      return 1
      ;;
    *)
      echo "Не удалось скопировать сохраненные доступы Selectel." >&2
      return 1
      ;;
  esac
  selectel_clear_cached_token

  selectel_choose_project "$domain"
  select_status=$?
  case "$select_status" in
    0)
      ;;
    130)
      echo "Подключение отменено."
      return 1
      ;;
    11)
      return 1
      ;;
    2)
      selectel_read_project_name || return 1
      ;;
    *)
      if [[ "${DNS_PROVIDER_ERROR:-}" == "auth_failed" ]]; then
        return 1
      fi
      echo "Не удалось загрузить список проектов Selectel, введите проект вручную."
      selectel_read_project_name || return 1
      ;;
  esac

  selectel_clear_cached_token
  provider_auth || return 1

  selectel_choose_zone "$domain"
  select_status=$?
  case "$select_status" in
    0)
      ;;
    130)
      echo "Подключение отменено."
      return 1
      ;;
    2)
      selectel_read_zone_name "$domain" || return 1
      ;;
    *)
      echo "Не удалось загрузить список DNS-зон Selectel, введите зону вручную."
      selectel_read_zone_name "$domain" || return 1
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

  token_file="$(selectel_token_cache_file)"
  [[ -f "$token_file" ]] || return 1
  source "$token_file"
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

selectel_save_cached_token() {
  local token_file

  [[ -n "${SELECTEL_TOKEN:-}" ]] || return 1
  [[ "${SELECTEL_TOKEN_EXPIRES_EPOCH:-}" =~ ^[0-9]+$ ]] || return 1

  token_file="$(selectel_token_cache_file)"
  mkdir -p "$(dirname "$token_file")" || return 1
  {
    echo "# RISH Selectel DNS token cache."
    echo "SELECTEL_TOKEN=$(shell_quote "$SELECTEL_TOKEN")"
    echo "SELECTEL_TOKEN_EXPIRES_EPOCH=$(shell_quote "$SELECTEL_TOKEN_EXPIRES_EPOCH")"
    echo "SELECTEL_TOKEN_USERNAME=$(shell_quote "$SELECTEL_USERNAME")"
    echo "SELECTEL_TOKEN_ACCOUNT_ID=$(shell_quote "$SELECTEL_ACCOUNT_ID")"
    echo "SELECTEL_TOKEN_PROJECT_NAME=$(shell_quote "$SELECTEL_PROJECT_NAME")"
  } > "$token_file"
  chmod 600 "$token_file" 2>/dev/null || true
}

selectel_clear_cached_token() {
  SELECTEL_TOKEN=""
  SELECTEL_TOKEN_EXPIRES_EPOCH=0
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
    selectel_save_cached_token || true
  fi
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
    "$(selectel_identity_base)${path}"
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
    echo -e "Не удалось выполнить запрос к ${YELLOW}Selectel Projects API${WHITE}." >&2
    return 1
  }
  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    rm -f "$response_file"
    DNS_PROVIDER_ERROR="account_access_denied"
    echo -e "Selectel не разрешил управление проектами. Проверьте роль ${YELLOW}member${WHITE} и область доступа ${YELLOW}Аккаунт${WHITE}." >&2
    return 1
  fi
  if [[ ! "$http_code" =~ ^2 ]]; then
    echo -e "${YELLOW}Selectel Projects API${WHITE} вернул HTTP ${YELLOW}${http_code}${WHITE}." >&2
    selectel_print_api_error_body "$response_file"
    rm -f "$response_file"
    return 1
  fi

  cat "$response_file"
  rm -f "$response_file"
}

selectel_read_project_name() {
  rish_read_input SELECTEL_PROJECT_NAME "Проект (Enter - отмена): "
  [[ -n "$SELECTEL_PROJECT_NAME" ]] || {
    echo "Подключение отменено."
    return 1
  }
}

selectel_find_project_name() {
  local token="$1"
  local project_name="$2"
  local projects_json

  projects_json="$(selectel_projects_api GET "$token" "/projects")" || return 1
  if ! jq -e '.projects | type == "array"' <<< "$projects_json" >/dev/null 2>&1; then
    echo -e "Selectel вернул некорректный список ${YELLOW}проектов${WHITE}." >&2
    return 1
  fi
  jq -r --arg project_name "$project_name" '
    .projects[]?
    | select(.enabled != false and .name == $project_name)
    | .name
  ' <<< "$projects_json" | head -n 1
}

selectel_create_project() {
  local domain="$1"
  local account_token="${2:-}"
  local project_name
  local token
  local token_status
  local request_body
  local response
  local created_name
  local recovered_after_error=0
  local choice

  rish_read_input project_name "Новый проект (очистить и Enter - отмена): " "$domain"
  [[ -n "$project_name" ]] || return 2
  if ((${#project_name} > 64)); then
    echo -e "Имя проекта должно содержать не больше ${YELLOW}64${WHITE} символов." >&2
    return 1
  fi

  echo -e "Создать проект Selectel ${GREEN}${project_name}${WHITE}?"
  vertical_menu "current" 2 0 30 "Отмена" "Создать проект"
  choice=$?
  ((choice == 1)) || return 2

  if [[ -n "$account_token" ]]; then
    token="$account_token"
  else
    token="$(selectel_fetch_token "" 0 "account")"
    token_status=$?
    ((token_status == 0)) || return 1
  fi
  request_body="$(jq -n --arg name "$project_name" '{project: {name: $name}}')" || return 1
  if response="$(selectel_projects_api POST "$token" "/projects" "$request_body")"; then
    created_name="$(jq -r '.project.name // empty' <<< "$response" 2>/dev/null)"
  else
    created_name="$(selectel_find_project_name "$token" "$project_name")" || return 1
    recovered_after_error=1
  fi
  if [[ -z "$created_name" ]]; then
    if ((recovered_after_error)); then
      return 1
    fi
    created_name="$project_name"
  fi

  SELECTEL_PROJECT_NAME="$created_name"
  if ((recovered_after_error)); then
    echo -e "Проект Selectel ${GREEN}${SELECTEL_PROJECT_NAME}${WHITE} найден после ошибки ответа и выбран."
  else
    echo -e "Проект Selectel ${GREEN}${SELECTEL_PROJECT_NAME}${WHITE} создан."
  fi
}

selectel_choose_project() {
  local domain="$1"
  local token
  local token_status
  local account_token
  local account_token_status
  local can_create_project=0
  local project_creation_check_error=0
  local projects_json
  local selected_index
  local create_status
  local project_index_offset
  local manual_index
  local menu_limit=248
  local -a project_names
  local -a labels

  token="$(selectel_fetch_token "" 0)"
  token_status=$?
  if ((token_status == 11)); then
    return 11
  fi
  if ((token_status != 0)); then
    return 1
  fi
  projects_json="$(selectel_identity_api_get "$token" "/auth/projects")" || return 1
  if ! jq -e '.projects | type == "array"' <<< "$projects_json" >/dev/null 2>&1; then
    echo -e "Selectel вернул некорректный список ${YELLOW}проектов${WHITE}." >&2
    return 1
  fi
  mapfile -t project_names < <(
    jq -r '
      .projects[]?
      | select(.enabled != false)
      | .name // empty
    ' <<< "$projects_json" | awk 'NF' | LC_ALL=C sort -f
  )
  if ((${#project_names[@]} > menu_limit)); then
    echo "Показаны первые ${menu_limit} проектов Selectel. Если нужного нет в списке, выберите ручной ввод."
    project_names=("${project_names[@]:0:$menu_limit}")
  fi

  account_token="$(selectel_fetch_token "" 0 "account" "member" 2>/dev/null)"
  account_token_status=$?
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
      labels+=("Создать новый проект")
      project_index_offset=1
    fi
    labels+=("${project_names[@]}")
    if ((${#project_names[@]} > 0)); then
      labels+=("Ввести вручную")
      manual_index=$((project_index_offset + ${#project_names[@]}))
    elif ((can_create_project)); then
      echo "В аккаунте Selectel нет доступных проектов."
    elif ((project_creation_check_error)); then
      echo "Не удалось проверить права на создание проектов Selectel."
    else
      echo "Проекты Selectel недоступны для этого пользователя."
    fi
    if ((project_creation_check_error && ${#project_names[@]} > 0)); then
      echo "Не удалось проверить права на создание проектов Selectel."
    fi
    labels+=("Отмена")

    echo "Выберите проект Selectel:"
    vertical_menu "current" 2 0 42 "${labels[@]}"
    selected_index=$?
    if ((selected_index == 255)); then
      return 130
    fi
    if ((can_create_project && selected_index == 0)); then
      selectel_create_project "$domain" "$account_token"
      create_status=$?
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

  rish_read_input zone_name "DNS-зона (очистить и Enter - отмена): " "$(dns_fqdn "$domain")"
  [[ -n "$zone_name" ]] || {
    echo "Подключение отменено."
    return 1
  }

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
  local created_id
  local created_name
  local post_status
  local recovered_after_error=0
  local choice

  rish_read_input zone_name "Новая DNS-зона (очистить и Enter - отмена): " "${domain%.}"
  [[ -n "$zone_name" ]] || return 2
  zone_name="${zone_name%.}"
  if ! validate_domain "$zone_name"; then
    echo -e "Некорректное имя DNS-зоны ${YELLOW}${zone_name}${WHITE}." >&2
    return 1
  fi
  zone_fqdn="$(dns_fqdn "$zone_name")"

  echo -e "Создать DNS-зону Selectel ${GREEN}${zone_name}${WHITE}?"
  vertical_menu "current" 2 0 30 "Отмена" "Создать DNS-зону"
  choice=$?
  ((choice == 1)) || return 2

  request_body="$(jq -n --arg name "$zone_fqdn" '{name: $name}')" || return 1
  response="$(selectel_api POST "/zones" "$request_body")"
  post_status=$?
  if ((post_status == 0)); then
    created_id="$(jq -r '.id // empty' <<< "$response" 2>/dev/null)"
    created_name="$(jq -r '.name // empty' <<< "$response" 2>/dev/null)"
  else
    recovered_after_error=1
  fi
  if [[ -z "$created_id" || -z "$created_name" ]]; then
    zones_json="$(selectel_api GET "/zones?filter=${zone_fqdn}")" || return 1
    while IFS=$'\t' read -r created_id created_name; do
      [[ -n "$created_id" && -n "$created_name" ]] && break
    done < <(
      jq -r --arg zone_name "$zone_fqdn" '
        .result[]?
        | select(.id and .name == $zone_name)
        | [.id, .name]
        | @tsv
      ' <<< "$zones_json"
    )
  fi
  if [[ -z "$created_id" || -z "$created_name" ]]; then
    if ((post_status == 0)); then
      echo -e "Selectel вернул успешный ответ, но созданная DNS-зона ${YELLOW}${zone_name}${WHITE} не найдена." >&2
    fi
    return 1
  fi

  DNS_ZONE_ID="$created_id"
  DNS_ZONE_NAME="$created_name"
  if ((recovered_after_error)); then
    echo -e "DNS-зона Selectel ${GREEN}${DNS_ZONE_NAME%.}${WHITE} найдена после ошибки ответа и выбрана."
  else
    echo -e "DNS-зона Selectel ${GREEN}${DNS_ZONE_NAME%.}${WHITE} создана."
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
  local -a zone_ids
  local -a zone_names
  local -a labels

  target_zone="$(dns_fqdn "$domain")"
  target_domain="${target_zone%.}"
  zones_json="$(selectel_api GET "/zones?limit=1000&sort_by=name.ascend")" || return 1
  if ! jq -e '.result | type == "array"' <<< "$zones_json" >/dev/null 2>&1; then
    echo -e "Selectel вернул некорректный список ${YELLOW}DNS-зон${WHITE}." >&2
    return 1
  fi
  while IFS=$'\t' read -r zone_id zone_name; do
    [[ -n "$zone_id" && -n "$zone_name" ]] || continue
    if ((${#zone_names[@]} >= menu_limit)); then
      truncated=1
      continue
    fi
    zone_ids+=("$zone_id")
    zone_names+=("$zone_name")
    labels+=("$zone_name")
    zone_domain="${zone_name%.}"
    if [[ "$target_domain" == "$zone_domain" || "$target_domain" == *".${zone_domain}" ]] && ((${#zone_domain} > default_match_length)); then
      default_index=$((${#zone_names[@]} - 1))
      default_match_length=${#zone_domain}
    fi
  done < <(
    jq -r '
      [.result[]? | select(.id and .name)]
      | sort_by(.name | ascii_downcase)[]
      | select(.id and .name)
      | [.id, .name]
      | @tsv
    ' <<< "$zones_json"
  )
  if ((truncated)); then
    echo "Показаны первые ${menu_limit} DNS-зон Selectel. Если нужной нет в списке, выберите ручной ввод."
  fi

  while true; do
    labels=("${zone_names[@]}" "Создать новую DNS-зону")
    if ((${#zone_names[@]} > 0)); then
      labels+=("Ввести вручную")
    else
      echo -e "В проекте ${GREEN}${SELECTEL_PROJECT_NAME}${WHITE} нет DNS-зон."
    fi
    labels+=("Отмена")
    create_index=${#zone_names[@]}

    echo "Выберите DNS-зону Selectel:"
    vertical_menu "current" 2 0 42 "default=${default_index}" "${labels[@]}"
    selected_index=$?
    if ((selected_index == 255)); then
      return 130
    fi
    if ((selected_index < ${#zone_names[@]})); then
      DNS_ZONE_ID="${zone_ids[$selected_index]}"
      DNS_ZONE_NAME="${zone_names[$selected_index]}"
      return 0
    fi
    if ((selected_index == create_index)); then
      selectel_create_zone "$domain"
      create_status=$?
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
    echo -e "${YELLOW}Selectel token${WHITE} не получен." >&2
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

  http_code="$(curl "${curl_args[@]}" "${SELECTEL_DNS_API_BASE}${path}")"
  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    rm -f "$response_file"
    selectel_clear_cached_token
    if [[ "$retry_auth" == "1" ]]; then
      provider_auth || return 1
      selectel_api "$method" "$path" "$data" 0
      return
    fi
    DNS_PROVIDER_ERROR="auth_expired"
    echo -e "${YELLOW}Selectel API${WHITE} вернул ${YELLOW}${http_code}${WHITE}: нет доступа или token истек." >&2
    return 1
  fi
  if [[ ! "$http_code" =~ ^2 ]]; then
    echo -e "${YELLOW}Selectel API${WHITE} вернул HTTP ${YELLOW}${http_code}${WHITE}." >&2
    selectel_print_api_error_body "$response_file"
    rm -f "$response_file"
    return 1
  fi

  cat "$response_file"
  rm -f "$response_file"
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
  zone_id="$(
    jq -r --arg zone_name "$zone_name" '
      .result[]
      | select(.name == $zone_name)
      | .id
    ' <<< "$zones_json" | head -n 1
  )"

  if [[ -z "$zone_id" ]]; then
    DNS_PROVIDER_ERROR="zone_not_found"
    echo -e "DNS-зона ${YELLOW}${zone_name}${WHITE} в Selectel не найдена." >&2
    return 1
  fi

  DNS_ZONE_ID="$zone_id"
  DNS_ZONE_NAME="$zone_name"
  printf '%s\t%s\n' "$DNS_ZONE_ID" "$DNS_ZONE_NAME"
}

selectel_list_records_json() {
  local zone_id="$1"
  local rrsets_json
  local rrsets_count

  rrsets_json="$(selectel_api GET "/zones/${zone_id}/rrset?limit=1000&sort_by=name.ascend&sort_by=type.ascend")" || return 1
  rrsets_count="$(jq -r '.count // (.result | length) // 0' <<< "$rrsets_json" 2>/dev/null)"
  [[ "$rrsets_count" =~ ^[0-9]+$ ]] || {
    echo -e "Selectel вернул некорректное количество DNS-записей." >&2
    return 1
  }
  if ((rrsets_count > 1000)); then
    echo -e "В DNS-зоне больше ${YELLOW}1000${WHITE} групп записей. Операция отменена." >&2
    return 1
  fi
  printf '%s' "$rrsets_json"
}

provider_list_records() {
  local zone_id="$1"
  local rrsets_json

  rrsets_json="$(selectel_list_records_json "$zone_id")" || return 1
  jq -r '
    def user_content($record_type):
      . as $content
      | if $record_type == "TXT" and startswith("\"") and endswith("\"") then
          try ($content | gsub("\"[[:space:]]+\""; "") | fromjson) catch $content
        else
          $content
        end;

    .result[]
    | select(.type != "SOA")
    | .type as $record_type
    | "\(.type)\t\(.ttl | tostring)\t\(.name)\t\([.records[]? | select(.disabled != true) | (.content | user_content($record_type))] | tojson)"
  ' <<< "$rrsets_json"
}

selectel_get_rrset_json() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local rrsets_json

  rrsets_json="$(selectel_list_records_json "$zone_id")" || return 1
  jq -c --arg name "$name" --arg type "$type" '
    .result[]
    | select(.name == $name and .type == $type)
  ' <<< "$rrsets_json" | head -n 1
}

selectel_user_records_json() {
  local rrset_json="$1"

  jq -c '
    def user_content($record_type):
      . as $content
      | if $record_type == "TXT" and startswith("\"") and endswith("\"") then
          try ($content | gsub("\"[[:space:]]+\""; "") | fromjson) catch $content
        else
          $content
        end;

    .type as $record_type
    | [.records[]? | select(.disabled != true) | (.content | user_content($record_type))]
  ' <<< "$rrset_json"
}

selectel_find_rrset_id() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local rrsets_json
  local rrset_id

  rrsets_json="$(selectel_list_records_json "$zone_id")" || return 1
  rrset_id="$(
    jq -r --arg name "$name" --arg type "$type" '
      .result[]
      | select(.name == $name and .type == $type)
      | .id // empty
    ' <<< "$rrsets_json" | head -n 1
  )"

  if [[ -z "$rrset_id" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Запись ${YELLOW}${type} ${name}${WHITE} не найдена." >&2
    return 1
  fi

  printf '%s' "$rrset_id"
}

selectel_record_body() {
  local name="$1"
  local type="$2"
  local ttl="$3"
  local records_json="$4"

  jq -n \
    --arg name "$name" \
    --arg type "$type" \
    --argjson ttl "$ttl" \
    --argjson records "$records_json" \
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
      records: (
        $records
        | map(if $type == "TXT" then txt_content else . end)
        | map({content: ., disabled: false})
      )
    }'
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

provider_add_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local ttl="$4"
  local value="$5"
  local rrset_json
  local rrset_id
  local records_json
  local body

  rrset_json="$(selectel_get_rrset_json "$zone_id" "$name" "$type")" || return 1
  if [[ -z "$rrset_json" ]]; then
    records_json="$(jq -cn --arg value "$value" '[$value]')" || return 1
    provider_create_record "$zone_id" "$name" "$type" "$ttl" "$records_json"
    return
  fi

  rrset_id="$(jq -r '.id' <<< "$rrset_json")"
  ttl="$(jq -r '.ttl' <<< "$rrset_json")"
  records_json="$(
    selectel_user_records_json "$rrset_json" |
      jq -c --arg value "$value" '
        (. + [$value]) as $items
        | reduce $items[] as $item ([]; if index($item) then . else . + [$item] end)
      '
  )" || return 1
  body="$(selectel_record_body "$name" "$type" "$ttl" "$records_json")" || return 1
  selectel_api PATCH "/zones/${zone_id}/rrset/${rrset_id}" "$body" >/dev/null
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
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local old_value="$4"
  local new_value="$5"
  local ttl="$6"
  local rrset_json
  local rrset_id
  local records_json
  local body

  rrset_json="$(selectel_get_rrset_json "$zone_id" "$name" "$type")" || return 1
  if [[ -z "$rrset_json" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Запись ${YELLOW}${type} ${name}${WHITE} не найдена." >&2
    return 1
  fi

  rrset_id="$(jq -r '.id' <<< "$rrset_json")"
  records_json="$(
    selectel_user_records_json "$rrset_json" |
      jq -c --arg old_value "$old_value" --arg new_value "$new_value" '
        if index($old_value) == null then empty else map(if . == $old_value then $new_value else . end) end
      '
  )" || return 1
  if [[ -z "$records_json" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Значение ${YELLOW}${old_value}${WHITE} в ${YELLOW}${type} ${name}${WHITE} не найдено." >&2
    return 1
  fi
  body="$(selectel_record_body "$name" "$type" "$ttl" "$records_json")" || return 1
  selectel_api PATCH "/zones/${zone_id}/rrset/${rrset_id}" "$body" >/dev/null
}

provider_delete_rrset() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local rrset_id

  rrset_id="$(selectel_find_rrset_id "$zone_id" "$name" "$type")" || return 1
  selectel_api DELETE "/zones/${zone_id}/rrset/${rrset_id}" >/dev/null
}

provider_delete_record_value() {
  local zone_id="$1"
  local name="$2"
  local type="$3"
  local value="$4"
  local rrset_json
  local rrset_id
  local ttl
  local records_json
  local body

  rrset_json="$(selectel_get_rrset_json "$zone_id" "$name" "$type")" || return 1
  if [[ -z "$rrset_json" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Запись ${YELLOW}${type} ${name}${WHITE} не найдена." >&2
    return 1
  fi

  rrset_id="$(jq -r '.id' <<< "$rrset_json")"
  ttl="$(jq -r '.ttl' <<< "$rrset_json")"
  records_json="$(
    selectel_user_records_json "$rrset_json" |
      jq -c --arg value "$value" '
        if index($value) == null then empty else map(select(. != $value)) end
      '
  )" || return 1
  if [[ -z "$records_json" ]]; then
    DNS_PROVIDER_ERROR="record_not_found"
    echo -e "Значение ${YELLOW}${value}${WHITE} в ${YELLOW}${type} ${name}${WHITE} не найдено." >&2
    return 1
  fi
  if [[ "$(jq 'length' <<< "$records_json")" -eq 0 ]]; then
    selectel_api DELETE "/zones/${zone_id}/rrset/${rrset_id}" >/dev/null
    return
  fi

  body="$(selectel_record_body "$name" "$type" "$ttl" "$records_json")" || return 1
  selectel_api PATCH "/zones/${zone_id}/rrset/${rrset_id}" "$body" >/dev/null
}
