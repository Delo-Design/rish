#!/usr/bin/env bash

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  source "$RISH_HOME/rish_config.sh" || exit 1
fi
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages site_permissions || exit 1
source "$RISH_HOME/windows.sh" || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'

run_step() {
  local number="$1" label="$2"
  shift 2

  printf '[%s/5] %s\n' "$number" "$label"
  if ! "$@"; then
    printf -- "${MSG[common.step_failed]}\n" "${RED}$number${WHITE}" >&2
    return 1
  fi
  printf '%s\n' "${GREEN}${MSG[common.done]}${WHITE}"
}

fix_permissions() {
  local directory="${1%/}" folder="$2" user_name user_id www requested logical target owner

  if [[ -z "$directory" || -z "$folder" || "$folder" == */* || "$directory/$folder" == *[[:cntrl:]]* ]]; then
    printf '%s\n' "${MSG[permissions.selection]}" >&2
    return 1
  fi
  if [[ ! "$directory" =~ ^/var/www/([a-zA-Z_][a-zA-Z0-9_-]*)/www(/|$) ]]; then
    printf -- "${MSG[permissions.outside]}\n" '/var/www/<user>/www' >&2
    return 1
  fi
  user_name="${BASH_REMATCH[1]}"
  www="/var/www/$user_name/www"
  requested="$directory/$folder"

  # Проверяем владельца по пути из MC до разрешения ссылок. Сам www менять нельзя.
  if ! logical="$(realpath -ms -- "$requested" 2>/dev/null)" || [[ "$logical" != "$www/"* ]]; then
    printf -- "${MSG[permissions.outside]}\n" "$www" >&2
    return 1
  fi
  if ! target="$(realpath -e -- "$requested" 2>/dev/null)" || [[ ! -d "$target" ]]; then
    printf -- "${MSG[permissions.not_directory]}\n" "${RED}$logical${WHITE}" >&2
    return 1
  fi
  if [[ "$target" != "$www/"* || "$target" == *[[:cntrl:]]* || ! "$logical" -ef "$target" ]]; then
    printf -- "${MSG[permissions.outside]}\n" "$www" >&2
    return 1
  fi
  if ! user_id="$(id -u -- "$user_name" 2>/dev/null)" || [[ ! "$user_id" =~ ^[1-9][0-9]*$ ]]; then
    printf -- "${MSG[permissions.user]}\n" "${RED}$user_name${WHITE}" >&2
    return 1
  fi
  if ! getent group "$user_name" >/dev/null 2>&1; then
    printf -- "${MSG[permissions.group]}\n" "${RED}$user_name${WHITE}" >&2
    return 1
  fi

  owner="$user_name:$user_name"
  printf -- "${MSG[permissions.confirm]}\n" "${GREEN}${target##*/}${WHITE}"
  printf -- "${MSG[permissions.path]}\n" "${GREEN}$target${WHITE}"
  printf -- "${MSG[permissions.summary]}\n" "${GREEN}755${WHITE}" "${GREEN}644${WHITE}" "${GREEN}$owner${WHITE}"
  printf '%s\n' "${MSG[permissions.special]}"
  if ! vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    printf '%s\n' "${MSG[common.no_changes]}"
    return 0
  fi
  if [[ ! -d "$target" || "$(realpath -e -- "$requested" 2>/dev/null)" != "$target" ]]; then
    printf '%s\n' "${MSG[permissions.changed]}" >&2
    return 1
  fi

  run_step 1 "$(printf -- "${MSG[permissions.directories]}" "${GREEN}755${WHITE}")" \
    find "$target" -type d -exec chmod 755 {} + || return 1
  run_step 2 "${MSG[permissions.directory_bits]}" \
    find "$target" -type d -exec chmod u-s,g-s,-t {} + || return 1
  run_step 3 "$(printf -- "${MSG[permissions.files]}" "${GREEN}644${WHITE}")" \
    find "$target" -type f -exec chmod 644 {} + || return 1
  run_step 4 "${MSG[permissions.file_bits]}" \
    find "$target" -type f -exec chmod u-s,g-s,-t {} + || return 1
  run_step 5 "$(printf -- "${MSG[permissions.owner]}" "${GREEN}$owner${WHITE}")" \
    chown -hR -- "$owner" "$target" || return 1
  printf '%s\n' "${MSG[permissions.success]}"
}

status=0
fix_permissions "${1:-}" "${2:-}" || status=$?
vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
exit "$status"
