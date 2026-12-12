#!/usr/bin/env bash

# Генерация меню F2 при установке, обновлении и после смены RISH_LANG.
rish_render_mc_template() {
  local template="$1" version="$2" line key suffix
  # Переводим только подписи после горячей клавиши. Команды и макросы MC остаются как есть.
  local title='^([^ ]+  )\{(mc\.[a-z_]+)\}(.*)$'

  if [[ ! -f "$template" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$template" >&2
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $title ]]; then
      key="${BASH_REMATCH[2]}"
      suffix="${BASH_REMATCH[3]}"
      if [[ "$suffix" == ' {VER}' ]]; then
        suffix=" $version"
      fi
      line="${BASH_REMATCH[1]}${MSG[$key]}$suffix"
    fi
    printf '%s\n' "$line" || return 1
  done <"$template"
}

rish_generate_mc_menu() (
  local target="$1" temporary version
  version=$(awk 'NF { sub(/\r$/, ""); print $1; exit }' "$RISH_HOME/version") || return 1
  [[ -n "$version" ]] || return 1

  # Заменяем действующее меню только после сборки обоих шаблонов и подстановки IP.
  temporary=$(mktemp "$target.XXXXXX") || return 1
  trap 'rm -f -- "$temporary"' EXIT
  rish_render_mc_template "$RISH_HOME/templates/mc.menu" "$version" >"$temporary" || return 1
  if [[ "$LocalServer" == true ]]; then
    rish_render_mc_template "$RISH_HOME/templates/mc.menu.local" "$version" >>"$temporary" || return 1
  fi
  rish_refresh_mc_menu_server_ip "$temporary" >/dev/null || return 1
  chmod 644 "$temporary" && mv -f -- "$temporary" "$target" || return 1
  trap - EXIT
)

rish_mc_menu_main() {
  local RISH_HOME RISH_LANG=ru LocalServer=false
  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || return 1
  fi
  source "$RISH_HOME/scripts/server_common.sh" || return 1
  source "$RISH_HOME/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages mc_menu || return 1

  if ! rish_generate_mc_menu /etc/mc/mc.menu; then
    printf -- "${MSG[mc.failed]}\n" 'Midnight Commander' >&2
    return 1
  fi
  printf -- "${MSG[mc.updated]}\n" 'Midnight Commander'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rish_mc_menu_main
fi
