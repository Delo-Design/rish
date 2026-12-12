#!/usr/bin/env bash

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
    printf "\n${MSG[cron.edit.not_saved]}\n" "${name_color}${user}${WHITE}" "$RED" "$WHITE"
  else
    printf "\n${MSG[cron.edit.diagnostics]}\n" "${name_color}${user}${WHITE}"
  fi

  if ((missing_newline)) && [[ -n "$draft_path" ]]; then
    printf '%s\n' "${MSG[cron.edit.missing_newline]}"
  elif ((${#diagnostics[@]})); then
    printf '  %s\n' "${diagnostics[@]}"
  elif ((edit_status != 0)); then
    printf -- "${MSG[cron.edit.exit_code]}\n" "$edit_status"
  fi

  if [[ -n "$draft_path" ]]; then
    printf -- "${MSG[cron.edit.draft]}\n" "${YELLOW}${draft_path}${WHITE}"
  fi
  echo
}

function cron_users() {
  local RISH_HOME RISH_LANG=ru
  local RED=$'\033[0;31m' WHITE=$'\033[0m' YELLOW=$'\033[0;33m' ROOT_COLOR=$'\033[1;36m'
  local edit_label open_label
  local context_directory="${1:-$PWD}"
  context_directory="${context_directory%/}/"
  local target_user=""
  local edit_output=""
  local edit_status=0

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
    source "${RISH_HOME}/rish_config.sh" || return 1
  fi
  source "${RISH_HOME}/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  source "${RISH_HOME}/windows.sh" || return 1
  source "${RISH_HOME}/scripts/cron_access.sh" || return 1
  if ! rish_load_messages cron; then
    vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
    return 1
  fi

  while true; do
    clear
    printf '%s\n' "${MSG[cron.title]}"
    if cron_allow_is_secure; then
      printf -- "${MSG[cron.root_only]}\n" "${ROOT_COLOR}root${WHITE}"
    else
      printf "%s: ${MSG[cron.access_warning]}\n" "${RED}${MSG[common.warning]}${WHITE}" "$RISH_CRON_ALLOW_FILE"
    fi
    echo

    local users=("root")
    local home_users=()
    local menu_items=("${MSG[common.exit]}" "${MSG[cron.menu.show_all]}")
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
        printf -v edit_label -- "${MSG[cron.menu.edit]}" "$user"
        menu_items+=("$edit_label")
        menu_users+=("$user")

        if cron_content="$(LC_ALL=C crontab -l -u "$user" 2>&1)"; then
          :
        elif [[ "$cron_content" == "no crontab for ${user}" ]]; then
          cron_content=""
        else
          read_errors=1
          printf -- "${MSG[cron.read_error]}\n" "${YELLOW}${user}${WHITE}"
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
          printf "─ %s%s%s %s\n" \
            "${name_color}" "${user}" "${WHITE}" \
            "$(printf '─%.0s' $(seq 1 $pad_total))"

          printf '%s\n' "$cron_content"

          printf "%s\n\n" "$(printf '─%.0s' $(seq 1 $line_width))"
        fi
      fi
    done

    if [ "$any_jobs" -eq 0 ]; then
      if [[ "$read_errors" -eq 0 ]]; then
        printf '%s\n\n' "${MSG[cron.empty]}"
      fi
    fi

    if [[ "$read_errors" -eq 1 ]]; then
      printf '%s: %s\n\n' "${YELLOW}${MSG[common.warning]}${WHITE}" "${MSG[cron.incomplete]}"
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

    printf '%s\n' "${MSG[common.choose_action]}"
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
      printf -- "${MSG[cron.help.title]}\n\n" "${YELLOW}${target_user}${WHITE}"
      printf '%s\n%s\n\n' "${MSG[cron.help.line]}" "${MSG[cron.help.newline]}"
      printf '%s\n\n' "${MSG[cron.help.fields]}"
      printf '# ┌──────── %s\n' "${MSG[cron.help.minute]}"
      printf '# │ ┌────── %s\n' "${MSG[cron.help.hour]}"
      printf '# │ │ ┌──── %s\n' "${MSG[cron.help.day]}"
      printf '# │ │ │ ┌── %s\n' "${MSG[cron.help.month]}"
      printf '# │ │ │ │ ┌ %s\n' "${MSG[cron.help.weekday]}"
      printf '# │ │ │ │ │\n'
      printf '# * * * * * %s\n\n' "${MSG[cron.help.command]}"
      printf '%s\n%s\n\n' "${MSG[cron.help.star]}" "${MSG[cron.help.star_example]}"
      printf '%s\n' "${MSG[cron.help.example]}"
      echo "5 3 * * * /bin/php82 /var/www/siteuser/www/rish.su/cli/joomla.php radicalsitemap:scan --live-site=https://rish.su/"
      echo
      printf '%s\n' "${MSG[cron.help.generator]}"
      echo "https://crontab-generator.org/"
      echo
      printf -v open_label -- "${MSG[cron.menu.open]}" "$target_user"
      vertical_menu "current" 2 0 5 "$open_label" "${MSG[common.exit]}"
      local edit_choice=$?
      if ((edit_choice == 0)); then
        clear
        printf -- "${MSG[cron.help.retry]}\n" "${YELLOW}Y${WHITE}"
        printf '%s\n' "${MSG[cron.help.same_draft]}"
        printf -- "${MSG[cron.help.premature_eof]}\n\n" 'premature EOF'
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
