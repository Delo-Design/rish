#!/usr/bin/env bash

# MSG заполняют каталоги из дистрибутива RISH, читают скрипты меню.
# shellcheck disable=SC2034
declare -A MSG=()

rish_load_messages() {
  local section="${1:-}" lang="${RISH_LANG:-ru}"
  local dir="${RISH_HOME:-/root/rish}/lang"

  [[ "$section" =~ ^[a-z0-9_]+$ ]] || return 1

  # Каждый раздел добавляет свои ключи. Для пропущенных переводов остаётся русский текст.
  # shellcheck source=/dev/null
  source "$dir/ru/$section.sh" || return 1

  if [[ "$lang" != ru && "$lang" =~ ^[a-zA-Z0-9_-]+$ && -r "$dir/$lang/$section.sh" ]]; then
    # shellcheck source=/dev/null
    source "$dir/$lang/$section.sh" || return 1
  fi
}
