#!/usr/bin/env bash

source /root/rish/windows.sh
source /root/rish/scripts/cron_access.sh

GREEN='\033[0;32m'
RED='\033[0;31m'
WHITE='\033[0m'
YELLOW='\033[0;33m'
ROOT_COLOR='\033[1;36m'

function cron_users_edit() {
  local user="$1"
  local editor="${VISUAL:-${EDITOR:-/usr/bin/vi}}"
  local restore_visual='unset VISUAL;'

  if [[ -v VISUAL ]]; then
    printf -v restore_visual 'export VISUAL=%q;' "$VISUAL"
  fi

  # Сообщения Cronie идут в один поток. Редактор открывается на исходном терминале.
  # Для повторного вывода сохраняем только конец диагностики.
  VISUAL="exec 1>&3 2>&4 3>&- 4>&-; $restore_visual $editor" \
    crontab -e -u "$user" 2>&1 |
    tee -a /dev/fd/3 4>&- |
    tail -c 16384
  return "${PIPESTATUS[0]}"
}

function cron_users_show_edit_error() {
  local user="$1" edit_output="$2" edit_status="$3"
  local line draft_path="" missing_newline=0 install_failed=0
  local retry_prompt='Do you want to retry the same edit? (Y/N) '
  local name_color="$YELLOW"
  local -a diagnostics=()

  while IFS= read -r line; do
    # Cronie печатает вопрос без перевода строки перед следующим сообщением.
    line=${line#"$retry_prompt"}
    case "$line" in
      'crontab: installing new crontab'|'crontab: no changes made to crontab')
        # После ответа Y Cronie может сохранить файл с новой попытки.
        draft_path=""
        missing_newline=0
        install_failed=0
        diagnostics=()
        ;;
      'crontab: edits left in '*)
        draft_path=${line#'crontab: edits left in '}
        ;;
      *': premature EOF')
        missing_newline=1
        diagnostics+=("$line")
        ;;
      'crontab: illegal crontab'|'cannot read new crontab:'*|'swapping uids:'*)
        install_failed=1
        diagnostics+=("$line")
        ;;
      ''|'no crontab for '*'- using an empty one'|'Enter Y or N'|\
      'Backup of '*"'s previous crontab saved to "*)
        ;;
      *)
        diagnostics+=("$line")
        ;;
    esac
  done <<< "$edit_output"

  if ((edit_status == 0 && ${#diagnostics[@]} == 0)) && [[ -z "$draft_path" ]]; then
    return 1
  fi

  if [[ "$user" == "root" ]]; then
    name_color="$ROOT_COLOR"
  fi
  if ((edit_status != 0 || install_failed)) || [[ -n "$draft_path" ]]; then
    printf '\nИзменения CRON для %b%s%b %bне сохранены%b\n' \
      "$name_color" "$user" "$WHITE" "$RED" "$WHITE"
  else
    printf '\nДиагностика CRON для %b%s%b\n' "$name_color" "$user" "$WHITE"
  fi

  if ((missing_newline)) && [[ -n "$draft_path" ]]; then
    echo 'В конце последней строки отсутствует перевод строки.'
  elif ((${#diagnostics[@]})); then
    printf '  %s\n' "${diagnostics[@]}"
  elif ((edit_status != 0)); then
    printf 'Код завершения crontab %s\n' "$edit_status"
  fi

  if [[ -n "$draft_path" ]]; then
    printf 'Черновик %b%s%b\n' "$YELLOW" "$draft_path" "$WHITE"
  fi
  echo
}

function cron_users() {
  local context_directory="${1:-$PWD}"
  context_directory="${context_directory%/}/"
  local target_user=""
  local edit_output=""
  local edit_status=0

  while true; do
    clear
    echo -e "${WHITE}CRON для пользователей (/home/*) и root:${WHITE}"
    if cron_allow_is_secure; then
      echo -e "Управление crontab разрешено только пользователю ${ROOT_COLOR}root${WHITE}."
    else
      echo -e "${RED}Внимание:${WHITE} /etc/cron.allow не соответствует безопасной конфигурации RISH."
    fi
    echo

    local users=("root")
    local home_users=()
    local menu_items=("Выход" "Вывести все cron-задания всех пользователей")
    local menu_users=()
    local default_index=0
    local user
    local size
    local columns
    local pad_total
    local cron_content
    local cron_filtered
    local read_errors=0

    if [ -d /home ]; then
      for d in /home/*; do
        [ -d "$d" ] || continue
        home_users+=("$(basename "$d")")
      done
      if [ "${#home_users[@]}" -gt 0 ]; then
        mapfile -t home_users < <(printf '%s\n' "${home_users[@]}" | sort)
      fi
      users+=("${home_users[@]}")
    fi

    local any_jobs=0
    for user in "${users[@]}"; do
      if [ -n "$user" ] && (id "$user" >/dev/null 2>&1); then
        if [[ "$context_directory" == "/var/www/${user}/"* || "$context_directory" == "/home/${user}/"* ]]; then
          default_index=${#menu_items[@]}
        fi
        menu_items+=("Создать/отредактировать CRON для ${user}")
        menu_users+=("$user")

        if cron_content="$(LC_ALL=C crontab -l -u "$user" 2>&1)"; then
          :
        elif [[ "$cron_content" == "no crontab for ${user}" ]]; then
          cron_content=""
        else
          read_errors=1
          echo -e "Не удалось прочитать CRON пользователя ${YELLOW}${user}${WHITE}:"
          printf '  %s\n\n' "$cron_content"
          continue
        fi
        cron_filtered="$(printf '%s\n' "$cron_content" | sed '/^[[:space:]]*#/d;/^[[:space:]]*$/d')"
        if [[ -n "$cron_filtered" ]]; then
          any_jobs=1
          size=$(stty size 2>/dev/null)
          columns=${size#* }
          if [ -z "$columns" ] || [ "$columns" -lt 20 ]; then
            columns=80
          fi
          local line_width=$((columns - 1))
          if [ "$line_width" -lt 20 ]; then
            line_width=80
          fi

          local header_len=$(( ${#user} + 3 ))
          pad_total=$((line_width - header_len))
          if [ "$pad_total" -lt 0 ]; then
            pad_total=0
          fi
          local name_color="${YELLOW}"
          if [[ "$user" == "root" ]]; then
            name_color="${ROOT_COLOR}"
          fi
          printf "─ %b%s%b %s\n" \
            "${name_color}" "${user}" "${WHITE}" \
            "$(printf '─%.0s' $(seq 1 $pad_total))"

          printf '%s\n' "$cron_content"

          printf "%s\n\n" "$(printf '─%.0s' $(seq 1 $line_width))"
        fi
      fi
    done

    if [ "$any_jobs" -eq 0 ]; then
      if [[ "$read_errors" -eq 0 ]]; then
        echo -e "Не создано ни одного ${YELLOW}cron-задания${WHITE} у root и пользователей из /home."
        echo
      fi
    fi

    if [[ "$read_errors" -eq 1 ]]; then
      echo -e "${YELLOW}Список CRON может быть неполным из-за ошибок чтения.${WHITE}"
      echo
    fi

    local menu_height=0
    if [[ -n "$edit_output" ]] || ((edit_status != 0)); then
      if cron_users_show_edit_error "$target_user" "$edit_output" "$edit_status"; then
        size=$(stty size 2>/dev/null)
        local rows="${size%% *}"
        # Оставляем место над прокручиваемым меню для сообщения.
        menu_height=$((rows / 3))
        ((menu_height > 0)) || menu_height=1
      fi
      edit_output=""
      edit_status=0
    fi

    echo -e "${WHITE}Выберите действие:${WHITE}"
    vertical_menu "current" 2 "$menu_height" 5 "default=$default_index" "${menu_items[@]}"
    local choice=$?
    if ((choice == 255)) || ((choice == 0)); then
      break
    fi
    if ((choice == 1)); then
      continue
    fi

    local idx=$((choice - 2))
    target_user="${menu_users[$idx]}"
    if [ -n "$target_user" ]; then
      clear
      echo -e "${WHITE}Сейчас откроется редактор crontab для пользователя ${YELLOW}${target_user}${WHITE}."
      echo
      echo "Каждая задача — это отдельная строка."
      echo "Важно: каждая строка должна заканчиваться Enter,"
      echo "и последняя строка тоже должна оканчиваться переводом строки."
      echo
      echo "Схема полей (пример из crontab):"
      echo ""
      echo "# ┌──────── минуты (0 - 59)"
      echo "# │ ┌────── часы (0 - 23)"
      echo "# │ │ ┌──── день месяца (1 - 31)"
      echo "# │ │ │ ┌── месяц (1 - 12) или jan,feb,mar,apr ..."
      echo "# │ │ │ │ ┌ день недели (0 - 6) (Sunday=0 или 7) или sun,mon,tue,wed,thu,fri,sat"
      echo "# │ │ │ │ │"
      echo "# * * * * * команда для исполнения"
      echo
      echo "Звездочка (*) означает «каждое значение» этого поля"
      echo "(например, в минутах — каждую минуту, в часах — каждый час)."
      echo
      echo "Пример (вызывает скрипт php в 3:05 ночи каждый день):"
      echo "5 3 * * * /bin/php82 /var/www/siteuser/www/rish.su/cli/joomla.php radicalsitemap:scan --live-site=https://rish.su/"
      echo
      echo "Если вы не справитесь самостоятельно, то вот понятный генератор cron в интернете:"
      echo "https://crontab-generator.org/"
      echo
      vertical_menu "current" 2 0 5 "Открыть редактор crontab для ${target_user}" "Выйти"
      local edit_choice=$?
      if ((edit_choice == 0)); then
        clear
        printf 'Если Cronie предложит повторить редактирование, введите %bY%b и нажмите Enter.\n' \
          "$YELLOW" "$WHITE"
        printf '%s\n' 'Откроется тот же черновик.'
        printf '%s\n\n' 'При ошибке premature EOF нажмите Enter в конце последней строки задания.'
        {
          edit_output="$(cron_users_edit "$target_user")" || edit_status=$?
        } 3>&1 4>&2
      fi
    fi
  done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  cron_users "$@"
fi
