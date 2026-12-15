#!/usr/bin/env bash

set -o pipefail
REMOTE_NAME="${1:-${RCLONE_REMOTE:-ydisk}}"
COLOR_GREEN=$'\033[0;32m'
COLOR_YELLOW=$'\033[0;33m'
COLOR_RESET=$'\033[0m'
SCOPES="${YANDEX_SCOPES:-cloud_api:disk.read cloud_api:disk.write cloud_api:disk.info}"
DEFAULT_YANDEX_CLIENT_ID="df3690bb894848c18fc25a4be575ee13"
DEFAULT_YANDEX_CLIENT_SECRET="310862a82b4c44b79032eed57d0eb27c"

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
RISH_LANG=ru
config_file="$RISH_HOME/rish_config.sh"
# shellcheck source=scripts/i18n.sh
source "$RISH_HOME/scripts/i18n.sh" || exit 1
# shellcheck disable=SC1090
if [[ -f "$config_file" ]] && ! source "$config_file"; then
  rish_load_messages common || exit 1
  printf -- "${MSG[common.config_read_failed]}\n" "$config_file" >&2
  exit 1
fi
rish_load_messages common || exit 1
rish_load_messages backup || exit 1
rish_load_messages ydisk || exit 1
# shellcheck source=windows.sh
if ! source "$RISH_HOME/windows.sh"; then
  printf -- "${MSG[common.load_failed]}\n" "$RISH_HOME/windows.sh" >&2
  exit 1
fi

cancel_setup() {
  printf '%s\n' "${MSG[common.action_cancelled]}"
  exit 0
}

# Без аргумента проверяем, не нажали ли Esc во время запроса.
wait_or_cancel() {
  local key suffix timeout=${1:-0.01} deadline=$((SECONDS + ${1:-0}))
  if [[ ! -t 0 ]]; then
    if (($#)); then sleep "$1"; fi
    return
  fi

  while IFS= read -rsn1 -t "$timeout" key; do
    if [[ "$key" == $'\e' ]]; then
      # У стрелок и функциональных клавиш после Esc идёт [ или O.
      IFS= read -rsn1 -t 0.05 suffix || cancel_setup
      [[ "$suffix" == '[' || "$suffix" == O ]] || cancel_setup
    fi
    if (($#)); then
      timeout=$((deadline - SECONDS))
      ((timeout > 0)) || break
    fi
  done
}

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf -- "${MSG[common.command_missing]}\n" "$cmd" >&2
    exit 1
  fi
}

require_cmd rclone
require_cmd jq
require_cmd curl

load_remote_names() {
  if ! KNOWN_REMOTES="$(rclone listremotes 2>/dev/null)"; then
    printf '%s\n' "${MSG[backup.list_failed]}" >&2
    return 1
  fi
}

remote_name_exists() {
  local name="$1" env_type
  [[ "$name" != *$'\n'* ]] || return 1
  if grep -Fxq -- "$name:" <<< "$KNOWN_REMOTES"; then
    return 0
  fi

  # rclone interprets an environment type before the file type and uppercases the key.
  env_type="$(printenv "RCLONE_CONFIG_${name^^}_TYPE")" || return 1
  [[ -n "$env_type" ]]
}

available_remote_name() {
  local base="$1" candidate="$1" suffix=2
  while remote_name_exists "$candidate"; do
    candidate="${base}${suffix}"
    suffix=$((suffix + 1))
  done
  printf '%s\n' "$candidate"
}

YANDEX_CLIENT_ID="${YANDEX_CLIENT_ID:-$DEFAULT_YANDEX_CLIENT_ID}"
YANDEX_CLIENT_SECRET="${YANDEX_CLIENT_SECRET:-$DEFAULT_YANDEX_CLIENT_SECRET}"

if [[ -z "$YANDEX_CLIENT_ID" ]]; then
  printf -- "${MSG[common.enter_value]} " YANDEX_CLIENT_ID
  read -r YANDEX_CLIENT_ID || cancel_setup
fi

if [[ -z "$YANDEX_CLIENT_SECRET" ]]; then
  printf -- "${MSG[common.enter_value]} " YANDEX_CLIENT_SECRET
  read -r -s YANDEX_CLIENT_SECRET || cancel_setup
  echo
fi

if [[ -z "$YANDEX_CLIENT_ID" || -z "$YANDEX_CLIENT_SECRET" ]]; then
  printf '%s\n' "${MSG[ydisk.credentials]}" >&2
  exit 1
fi

printf '%s\n\n' "${MSG[ydisk.intro]}"

load_remote_names || exit 1
if ! YANDEX_REMOTE_NAMES="$(rclone config dump 2>/dev/null | jq -er \
    '[to_entries[] | select(.value.type == "yandex") | .key] | join("\n")' 2>/dev/null)"; then
  printf '%s\n' "${MSG[ydisk.list_failed]}" >&2
  exit 1
fi

REMOTE_ITEMS=("${MSG[ydisk.create]}")
REMOTE_NAMES=()
while IFS= read -r rem; do
  [[ -n "$rem" ]] || continue
  REMOTE_NAMES+=("$rem")
  printf -v label -- "${MSG[ydisk.edit]}" "$rem"
  REMOTE_ITEMS+=("$label")
done <<< "$YANDEX_REMOTE_NAMES"

MENU_CHOICE=0
if ((${#REMOTE_NAMES[@]} > 0)); then
  printf '%s\n' "${MSG[ydisk.options]}"
  REMOTE_ITEMS+=("${MSG[common.exit]}")
  vertical_menu "current" 1 0 0 "${REMOTE_ITEMS[@]}"
  MENU_CHOICE=$?
  if ((MENU_CHOICE == 255 || MENU_CHOICE > ${#REMOTE_NAMES[@]})); then
    cancel_setup
  fi
fi

if ((MENU_CHOICE == 0)); then
  REMOTE_NAME="$(available_remote_name "$REMOTE_NAME")"
  printf -- "${MSG[ydisk.name_default]} " "$COLOR_GREEN$REMOTE_NAME$COLOR_RESET"
  read -r -e -i "$REMOTE_NAME" INPUT_REMOTE || cancel_setup
  if [[ -n "$INPUT_REMOTE" ]]; then
    REMOTE_NAME="$INPUT_REMOTE"
  fi

  while remote_name_exists "$REMOTE_NAME"; do
    printf -- "${MSG[ydisk.exists]}\n" "$COLOR_YELLOW$REMOTE_NAME$COLOR_RESET"
    SUGGESTED="$(available_remote_name "$REMOTE_NAME")"
    printf -- "${MSG[ydisk.suggest]}\n" "$COLOR_GREEN$SUGGESTED$COLOR_RESET"
    printf -v label -- "${MSG[backup.list.use_remote]}" "$SUGGESTED"
    vertical_menu "current" 1 0 0 "$label" "${MSG[ydisk.custom]}" "${MSG[common.exit]}"
    case $? in
      0) REMOTE_NAME="$SUGGESTED" ;;
      1)
        printf '%s ' "${MSG[ydisk.name]}"
        read -r REMOTE_NAME && [[ -n "$REMOTE_NAME" ]] || cancel_setup
        ;;
      *) cancel_setup ;;
    esac
  done
else
  REMOTE_NAME="${REMOTE_NAMES[MENU_CHOICE - 1]}"
fi

printf -- "${MSG[ydisk.selected]}\n" "$COLOR_YELLOW$REMOTE_NAME$COLOR_RESET"

printf '%s\n' "${MSG[ydisk.request]}"
if ! DEVICE_RAW="$(curl -sS --max-time 30 -X POST 'https://oauth.yandex.com/device/code' \
  --data-urlencode "client_id=${YANDEX_CLIENT_ID}" \
  --data-urlencode 'response_type=device_code' \
  --data-urlencode "scope=${SCOPES}")"; then
  printf '%s\n' "${MSG[ydisk.network]}" >&2
  exit 1
fi

DEVICE_ERROR="$(jq -r '.error // empty' <<< "$DEVICE_RAW" 2>/dev/null)"
if [[ -n "$DEVICE_ERROR" ]]; then
  DESC="$(jq -r '.error_description // .message // empty' <<< "$DEVICE_RAW" 2>/dev/null)"
  printf -- "${MSG[ydisk.device_failed]}\n" "$DEVICE_ERROR${DESC:+ $DESC}" >&2
  exit 1
fi

if ! DEVICE_CODE="$(jq -er '.device_code | strings' <<< "$DEVICE_RAW" 2>/dev/null)" ||
   ! USER_CODE="$(jq -er '.user_code | strings' <<< "$DEVICE_RAW" 2>/dev/null)" ||
   [[ -z "$DEVICE_CODE" || -z "$USER_CODE" ]]; then
  printf '%s\n' "${MSG[ydisk.device_invalid]}" >&2
  exit 1
fi
VERIFY_URL="$(jq -r '.verification_url // .verification_uri // "https://oauth.yandex.com/device"' <<< "$DEVICE_RAW")"
EXPIRES_IN="$(jq -r '.expires_in // 600' <<< "$DEVICE_RAW")"
INTERVAL="$(jq -r '.interval // 5' <<< "$DEVICE_RAW")"
if [[ ! "$EXPIRES_IN" =~ ^[0-9]+$ || ! "$INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
  printf '%s\n' "${MSG[ydisk.device_invalid]}" >&2
  exit 1
fi

printf '\n%s\n  %s\n%s\n  %s\n\n' "${MSG[ydisk.open]}" "$VERIFY_URL" "${MSG[ydisk.enter_code]}" "$USER_CODE"
printf -- "${MSG[ydisk.wait]}\n" "$EXPIRES_IN"
if [[ -t 0 ]]; then
  printf '%s\n' "${MSG[ydisk.cancel_hint]}"
fi
START_TS="$(date +%s)"

while true; do
  NOW_TS="$(date +%s)"
  if (( NOW_TS - START_TS >= EXPIRES_IN )); then
    printf '%s\n' "${MSG[ydisk.expired]}" >&2
    exit 1
  fi

  token_status=0
  TOKEN_RAW="$(curl -sS --max-time 30 -u "${YANDEX_CLIENT_ID}:${YANDEX_CLIENT_SECRET}" \
    -X POST 'https://oauth.yandex.com/token' \
    --data-urlencode 'grant_type=device_code' \
    --data-urlencode "code=${DEVICE_CODE}")" || token_status=$?
  wait_or_cancel
  if ((token_status != 0)); then
    printf '%s\n' "${MSG[ydisk.network]}" >&2
    exit 1
  fi

  if ACCESS_TOKEN="$(jq -er '.access_token | strings' <<< "$TOKEN_RAW" 2>/dev/null)" && [[ -n "$ACCESS_TOKEN" ]]; then
    break
  fi

  ERR="$(jq -r '.error // empty' <<< "$TOKEN_RAW" 2>/dev/null)"
  case "$ERR" in
    authorization_pending) ;;
    slow_down)
      INTERVAL="$((INTERVAL + 5))"
      ;;
    "")
      printf '%s\n' "${MSG[ydisk.token_invalid]}" >&2
      exit 1
      ;;
    *)
      DESC="$(jq -r '.error_description // .message // empty' <<< "$TOKEN_RAW" 2>/dev/null)"
      case "$ERR" in
        access_denied|expired_token|invalid_grant)
          printf -- "${MSG[ydisk.denied]}\n" "$ERR${DESC:+ $DESC}" >&2 ;;
        *)
          printf -- "${MSG[ydisk.token_failed]}\n" "$ERR${DESC:+ $DESC}" >&2 ;;
      esac
      exit 1
      ;;
  esac
  wait_or_cancel "$INTERVAL"
done

TOKEN_TYPE="$(printf '%s' "$TOKEN_RAW" | jq -r '.token_type // "OAuth"')"
REFRESH_TOKEN="$(printf '%s' "$TOKEN_RAW" | jq -r '.refresh_token // empty')"
EXPIRES_TOKEN_SEC="$(printf '%s' "$TOKEN_RAW" | jq -r '.expires_in // 0')"
EXPIRY=""
if [[ "$EXPIRES_TOKEN_SEC" =~ ^[0-9]+$ ]] && (( EXPIRES_TOKEN_SEC > 0 )); then
  EXPIRY="$(date -u -d "+${EXPIRES_TOKEN_SEC} seconds" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || true)"
  if [[ -z "$EXPIRY" ]]; then
    EXPIRY="$(date -u -v+"${EXPIRES_TOKEN_SEC}"S +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || true)"
  fi
fi
if ! RCLONE_TOKEN_JSON="$(jq -cn \
  --arg at "$ACCESS_TOKEN" \
  --arg tt "$TOKEN_TYPE" \
  --arg rt "$REFRESH_TOKEN" \
  --arg ex "$EXPIRY" \
  '{access_token:$at,token_type:$tt,refresh_token:$rt,expiry:$ex}')"; then
  printf '%s\n' "${MSG[ydisk.token_invalid]}" >&2
  exit 1
fi

credentials=(client_id "$YANDEX_CLIENT_ID" client_secret "$YANDEX_CLIENT_SECRET" token "$RCLONE_TOKEN_JSON")
if ((MENU_CHOICE == 0)); then
  load_remote_names || exit 1
  if remote_name_exists "$REMOTE_NAME"; then
    printf -- "${MSG[ydisk.taken]}\n" "$COLOR_YELLOW$REMOTE_NAME$COLOR_RESET" >&2
    exit 1
  fi
  config_args=(create "$REMOTE_NAME" yandex "${credentials[@]}" hard_delete true)
else
  if ! rclone config dump 2>/dev/null | jq -e --arg remote "$REMOTE_NAME" \
      '.[$remote].type == "yandex"' >/dev/null 2>&1; then
    printf -- "${MSG[ydisk.update_unavailable]}\n" "$COLOR_YELLOW$REMOTE_NAME$COLOR_RESET" >&2
    exit 1
  fi
  # Обновляем только данные авторизации, сохраняя остальные настройки подключения.
  config_args=(update "$REMOTE_NAME" "${credentials[@]}" config_refresh_token false)
fi

printf -- "${MSG[ydisk.saving]}\n" "$COLOR_GREEN$REMOTE_NAME$COLOR_RESET"
if ! rclone config "${config_args[@]}" --non-interactive >/dev/null 2>&1; then
  printf '%s\n' "${MSG[ydisk.save_failed]}" >&2
  exit 1
fi

printf '%s\n' "${MSG[ydisk.check]}"
if ! rclone about "${REMOTE_NAME}:" 2>/dev/null; then
  printf -- "${MSG[ydisk.unverified]}\n" "$COLOR_YELLOW$REMOTE_NAME$COLOR_RESET" >&2
  exit 1
fi

printf '\n%s\n' "${MSG[common.done]}"
printf -- "${MSG[ydisk.ready]}\n" "$COLOR_GREEN$REMOTE_NAME$COLOR_RESET"
