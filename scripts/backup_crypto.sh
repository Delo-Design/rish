#!/usr/bin/env bash

# Общие функции шифрования архивов RISH.
# Файл предназначен для source из backup2.sh и archive.sh.

BACKUP_ARCHIVE_MODE=""
BACKUP_ARCHIVE_POLICY_ERROR=""
BACKUP_AGE_RECIPIENTS=()
BACKUP_AGE_ARGS=()

# Постраничный выбор списка или набора ключей в backup2.sh и archive.sh.
choose_backup_menu_item() {
  local result_var="$1"
  shift
  local offset=0 page_size=250 page_count choice has_done=0 previous_index next_index
  local columns i keep
  local -a page menu_options=(nomouse)

  if [[ "${1:-}" == --done ]]; then
    has_done=1
    menu_options=("default=0")
    shift
  fi

  columns="$(tput cols 2>/dev/null)" || columns=80
  [[ "$columns" =~ ^[0-9]+$ ]] && ((columns > 12)) || columns=80
  keep=$(((columns - 9) / 2))
  while true; do
    # vertical_menu возвращает индекс через код выхода. Код 255 означает Esc.
    page=("${@:offset+1:page_size}")
    page_count=${#page[@]}
    # У списков часто совпадает начало имени. Сохраняем также конец и подключение.
    for i in "${!page[@]}"; do
      if ((${#page[i]} > columns - 8)); then
        page[i]="${page[i]:0:keep}…${page[i]: -keep}"
      fi
    done
    if ((has_done)); then
      page=("${MSG[common.done]}" "${page[@]}")
    fi
    previous_index=-1
    next_index=-1
    if ((offset > 0)); then
      previous_index=${#page[@]}
      page+=("${MSG[common.previous_page]}")
    fi
    if ((offset + page_count < $#)); then
      next_index=${#page[@]}
      page+=("${MSG[common.next_page]}")
    fi
    ((has_done)) || page+=("${MSG[common.cancel]}")
    vertical_menu "current" 2 12 5 "${menu_options[@]}" "${page[@]}"
    choice=$?
    if ((has_done && choice == 0)); then
      return 1
    fi
    if ((choice < page_count + has_done)); then
      printf -v "$result_var" '%d' "$((offset + choice - has_done))"
      return 0
    fi
    if ((choice == previous_index)); then
      offset=$((offset - page_size))
    elif ((choice == next_index)); then
      offset=$((offset + page_size))
    else
      return 1
    fi
  done
}

backup_crypto_trim() {
  local value="$1"

  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

backup_crypto_has_typographic_dash() {
  case "$1" in
    *'‐'*|*'‑'*|*'‒'*|*'–'*|*'—'*|*'−'*|*'－'*) return 0 ;;
    *) return 1 ;;
  esac
}

backup_crypto_line_is_key_end() {
  local line="$1"
  local key_type="$2"

  case "$key_type" in
    age)
      [[ "$line" == *"END AGE ENCRYPTED FILE"* ]]
      return
      ;;
    ssh)
      case "$line" in
        *"END OPENSSH PRIVATE KEY"*|*"END RSA PRIVATE KEY"*|*"END PRIVATE KEY"*|*"END ENCRYPTED PRIVATE KEY"*) return 0 ;;
      esac
      ;;
  esac
  return 1
}

backup_crypto_warn_typographic_dash() {
  printf -- "${MSG[archive.dash]}\n" "-"
  printf '%s\n' "${MSG[archive.dash_hint]}"
}

# Код 1 — пользователь отменил ввод, 2 — неверный формат или ошибка записи.
backup_crypto_read_key() {
  local key_type="$1" key_file="$2" line expected_end="" actual_type=""
  local typographic_dash=0 complete=0

  if [[ "$key_type" == age ]]; then
    printf -- "${MSG[archive.age_prompt]}\n" BEGIN
  else
    printf -- "${MSG[archive.ssh_prompt]}\n" BEGIN
  fi
  printf -- "${MSG[archive.key_hidden]}\n" END Enter
  printf -- "${MSG[common.blank_cancel]}\n\n" Enter

  if ! : > "$key_file"; then
    printf -- "${MSG[common.write_failed]}\n" "$key_file" >&2
    return 2
  fi
  while IFS= read -rs line; do
    line="${line%$'\r'}"
    [[ -n "$line" ]] || break
    if backup_crypto_has_typographic_dash "$line"; then
      typographic_dash=1
    fi
    if ((typographic_dash)); then
      if backup_crypto_line_is_key_end "$line" age || backup_crypto_line_is_key_end "$line" ssh; then
        break
      fi
      continue
    fi
    if [[ -z "$expected_end" ]]; then
      case "$line" in
        "-----BEGIN AGE ENCRYPTED FILE-----") actual_type=age ;;
        "-----BEGIN OPENSSH PRIVATE KEY-----"|"-----BEGIN RSA PRIVATE KEY-----"|\
        "-----BEGIN PRIVATE KEY-----"|"-----BEGIN ENCRYPTED PRIVATE KEY-----") actual_type=ssh ;;
        "-----BEGIN "*"-----") actual_type=invalid ;;
        *) actual_type=invalid; break ;;
      esac
      expected_end="${line/BEGIN/END}"
    fi
    # Если выбрали другой тип ключа, дочитываем блок до END, не передавая остаток в меню.
    if [[ "$actual_type" == "$key_type" ]] && ! printf '%s\n' "$line" >> "$key_file"; then
      printf -- "${MSG[common.write_failed]}\n" "$key_file" >&2
      return 2
    fi
    if [[ "$line" == "$expected_end" ]]; then
      complete=1
      break
    fi
  done
  if ((typographic_dash)); then
    backup_crypto_warn_typographic_dash
    return 2
  fi
  [[ -n "$actual_type" ]] || return 1
  if [[ "$actual_type" != "$key_type" ]]; then
    if [[ "$key_type" == age ]]; then
      printf '%s\n' "${MSG[archive.age_invalid]}" >&2
    else
      printf '%s\n' "${MSG[archive.ssh_invalid]}" >&2
    fi
    return 2
  fi
  if ((!complete)); then
    printf '%s\n' "${MSG[archive.key_incomplete]}" >&2
    return 2
  fi
}

backup_crypto_available() {
  command -v age >/dev/null 2>&1
}

backup_crypto_keygen_available() {
  command -v age-keygen >/dev/null 2>&1
}

backup_parse_archive_policy() {
  local value
  local normalized
  local recipients_value
  local recipient
  local -a recipients=()
  local -A seen=()

  value="$(backup_crypto_trim "$1")"
  normalized="${value,,}"
  BACKUP_ARCHIVE_MODE="invalid"
  BACKUP_ARCHIVE_POLICY_ERROR=""
  BACKUP_AGE_RECIPIENTS=()
  BACKUP_AGE_ARGS=()

  case "$normalized" in
    yes|y|true|on|archive|да)
      BACKUP_ARCHIVE_MODE="plain"
      return 0
      ;;
    no|n|false|off|нет)
      BACKUP_ARCHIVE_MODE="disabled"
      return 0
      ;;
  esac

  if [[ "$normalized" != crypto:* ]]; then
    if [[ -z "$value" ]]; then
      BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.mode_missing]}"
    elif [[ "$normalized" == "crypto" ]]; then
      BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.keys_missing]}"
    else
      printf -v BACKUP_ARCHIVE_POLICY_ERROR -- "${MSG[archive.mode_unknown]}" "$value"
    fi
    return 1
  fi

  recipients_value="${value#*:}"
  if [[ -z "$(backup_crypto_trim "$recipients_value")" ]]; then
    BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.keys_missing]}"
    return 1
  fi

  IFS=',' read -r -a recipients <<< "$recipients_value"
  if ((${#recipients[@]} > 2)); then
    BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.keys_limit]}"
    return 1
  fi

  for recipient in "${recipients[@]}"; do
    recipient="$(backup_crypto_trim "$recipient")"
    if [[ -z "$recipient" ]]; then
      BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.key_empty]}"
      return 1
    fi
    if [[ "$recipient" =~ ^(ssh-ed25519|ssh-rsa)[[:space:]]+([A-Za-z0-9+/]+={0,2})$ ]]; then
      recipient="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
    elif [[ ! "$recipient" =~ ^age1[023456789acdefghjklmnpqrstuvwxyz]+$ ]]; then
      BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.key_invalid]}"
      return 1
    fi
    if [[ -n "${seen[$recipient]+x}" ]]; then
      BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.key_duplicate]}"
      return 1
    fi
    seen["$recipient"]=1
    BACKUP_AGE_RECIPIENTS+=("$recipient")
    BACKUP_AGE_ARGS+=(-r "$recipient")
  done

  BACKUP_ARCHIVE_MODE="crypto"
  return 0
}

backup_validate_age_recipients() {
  if [[ "$BACKUP_ARCHIVE_MODE" != "crypto" || ${#BACKUP_AGE_ARGS[@]} -eq 0 ]]; then
    BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.keys_not_ready]}"
    return 1
  fi
  if ! backup_crypto_available; then
    BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.age_missing]}"
    return 1
  fi

  if ! age "${BACKUP_AGE_ARGS[@]}" </dev/null >/dev/null 2>&1; then
    BACKUP_ARCHIVE_POLICY_ERROR="${MSG[archive.keys_rejected]}"
    return 1
  fi
  return 0
}

backup_crypto_policy_value() {
  local recipient
  local value="crypto:"
  local separator=""

  for recipient in "$@"; do
    value+="${separator}${recipient}"
    separator=","
  done
  printf '%s' "$value"
}

backup_crypto_short_recipient() {
  local recipient="$1"
  local key_type key_data

  if [[ "$recipient" =~ ^(ssh-ed25519|ssh-rsa)[[:space:]]+(.+)$ ]]; then
    key_type="${BASH_REMATCH[1]}"
    key_data="${BASH_REMATCH[2]}"
    if ((${#key_data} <= 20)); then
      printf '%s %s' "$key_type" "$key_data"
    else
      printf '%s %s…%s' "$key_type" "${key_data:0:10}" "${key_data: -8}"
    fi
    return
  fi

  if ((${#recipient} <= 24)); then
    printf '%s' "$recipient"
  else
    printf '%s…%s' "${recipient:0:14}" "${recipient: -8}"
  fi
}
