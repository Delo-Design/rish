#!/usr/bin/env bash

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
RISH_HOME="$SCRIPT_DIR"
# shellcheck source=windows.sh
source "$SCRIPT_DIR/windows.sh" || exit 1
# shellcheck source=scripts/site_helpers.sh
source "$SCRIPT_DIR/scripts/site_helpers.sh" || exit 1
# shellcheck source=scripts/mariadb_grants.sh
source "$SCRIPT_DIR/scripts/mariadb_grants.sh" || exit 1
# shellcheck source=scripts/backup_crypto.sh
source "$SCRIPT_DIR/scripts/backup_crypto.sh" || exit 1
# shellcheck source=scripts/backup_source.sh
source "$SCRIPT_DIR/scripts/backup_source.sh" || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

ARCHIVE_USE_CRYPTO=0
ARCHIVE_CRYPTO_LISTS=()
ARCHIVE_CRYPTO_POLICIES=()
ARCHIVE_CRYPTO_ARGS=()

prepare_archive_crypto_for_path() {
  local selected_path="$1"
  local resolved_path user target row_user row_target row_policy line matched
  local list_file list_label object policy invalid=0
  local -a lists=()
  local -A valid_policies=()

  ARCHIVE_USE_CRYPTO=0
  ARCHIVE_CRYPTO_LISTS=()
  ARCHIVE_CRYPTO_POLICIES=()
  ARCHIVE_CRYPTO_ARGS=()

  # Нормализуем путь, но не разрешаем симлинки: имя объекта в списке
  # определяется по пути /var/www/<user>/www/<target>, а не по его назначению.
  resolved_path="$(realpath -ms -- "$selected_path" 2>/dev/null)" || return 0
  if [[ ! "$resolved_path" =~ ^/var/www/([^/]+)/www/([^/]+)(/|$) ]]; then
    return 0
  fi
  user="${BASH_REMATCH[1]}"
  target="${BASH_REMATCH[2]}"

  collect_backup_lists "$RISH_HOME" "${backupall2:-$RISH_HOME/backup_list_all}" lists
  for list_file in "${lists[@]}"; do
    list_label="${list_file#"$RISH_HOME"/}"
    object="$target"
    ((${#lists[@]} <= 1)) || object+=" ($list_label)"
    matched=""
    while IFS= read -r line || [[ -n "$line" ]]; do
      IFS=';' read -r row_user row_target _ <<< "$line"
      [[ "$row_user" == "$user" && "$row_target" == "$target" ]] || continue
      if [[ -n "$matched" ]]; then
        printf -- "${MSG[archive.policy_duplicate]}\n" "$YELLOW$object$WHITE" >&2
        invalid=1
        continue 2
      fi
      matched="$line"
    done < "$list_file"
    [[ -n "$matched" ]] || continue

    IFS=';' read -r _ _ _ _ _ row_policy _ <<< "$matched"
    if ! backup_parse_archive_policy "$row_policy"; then
      printf -- "${MSG[archive.policy_invalid]}\n" "$RED$object$WHITE" "$BACKUP_ARCHIVE_POLICY_ERROR" >&2
      invalid=1
      continue
    fi
    [[ "$BACKUP_ARCHIVE_MODE" == crypto ]] || continue

    # Для шифрования порядок основного и запасного ключей не меняет набор получателей.
    if [[ ${#BACKUP_AGE_RECIPIENTS[@]} == 2 && ${BACKUP_AGE_RECIPIENTS[0]} > ${BACKUP_AGE_RECIPIENTS[1]} ]]; then
      policy="$(backup_crypto_policy_value "${BACKUP_AGE_RECIPIENTS[1]}" "${BACKUP_AGE_RECIPIENTS[0]}")"
    else
      policy="$(backup_crypto_policy_value "${BACKUP_AGE_RECIPIENTS[@]}")"
    fi
    if [[ -z "${valid_policies[$policy]:-}" ]] && ! backup_validate_age_recipients; then
      printf -- "${MSG[archive.crypto_unavailable]}\n" "$RED$object$WHITE" "$BACKUP_ARCHIVE_POLICY_ERROR" >&2
      invalid=1
      continue
    fi
    valid_policies["$policy"]=1
    ARCHIVE_CRYPTO_LISTS+=("$list_label")
    ARCHIVE_CRYPTO_POLICIES+=("$row_policy")
  done
  # При одинаковых ключах выбор не нужен. При разных показываем каждый список отдельно.
  if ((${#valid_policies[@]} == 1)); then
    ARCHIVE_CRYPTO_LISTS=("${ARCHIVE_CRYPTO_LISTS[0]}")
    ARCHIVE_CRYPTO_POLICIES=("${ARCHIVE_CRYPTO_POLICIES[0]}")
  fi
  ((invalid == 0 || ${#ARCHIVE_CRYPTO_POLICIES[@]} > 0))
}

select_archive_crypto() {
  local selected=0 index
  local -a labels=()
  if ((${#ARCHIVE_CRYPTO_POLICIES[@]} > 1)); then
    for index in "${!ARCHIVE_CRYPTO_LISTS[@]}"; do
      labels+=("[${ARCHIVE_CRYPTO_LISTS[index]}]")
    done
    printf '%s\n' "${MSG[archive.crypto_choose_list]}"
    if ! choose_backup_menu_item selected "${labels[@]}"; then
      printf '%s\n' "${MSG[common.action_cancelled]}"
      return 1
    fi
  fi
  backup_parse_archive_policy "${ARCHIVE_CRYPTO_POLICIES[selected]}" || return 1
  [[ "$BACKUP_ARCHIVE_MODE" == crypto ]] || return 1
  ARCHIVE_USE_CRYPTO=1
  ARCHIVE_CRYPTO_ARGS=("${BACKUP_AGE_ARGS[@]}")
}

function normalize_archive_exclude_dir() {
  local value="$1"

  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  [[ -n "$value" ]] || return 1
  while [[ "$value" == ./* ]]; do
    value="${value#./}"
  done
  if [[ -z "$value" || "$value" == /* || "$value" == *//* || "/$value/" == *"/./"* || "/$value/" == *"/../"* ]]; then
    printf -- "${MSG[archive.invalid_exclude]}\n" "$RED$1$WHITE" >&2
    return 2
  fi
  value="${value%/}"
  if [[ ! "$value" =~ ^[A-Za-z0-9._@+/-]+$ ]]; then
    printf -- "${MSG[common.exclude_chars]}\n" "$RED$value$WHITE" "$YELLOW. _ - + @ /$WHITE" >&2
    return 2
  fi
  printf '%s' "$value"
}

function save_archive_exclude() {
  local exclude_input="$1"
  local config_file="$RISH_HOME/rish_config.sh"
  local exclude_line

  printf -v exclude_line 'ARCHIVE_EXCLUDE=%q' "$exclude_input"

  if [[ -f "$config_file" ]] && grep -q "^ARCHIVE_EXCLUDE=" "$config_file"; then
    sed -i "s|^ARCHIVE_EXCLUDE=.*|${exclude_line}|" "$config_file"
  else
    echo "$exclude_line" >> "$config_file"
  fi
}

function select_archive_exclude_dirs() {
  local default_exclude="${ARCHIVE_EXCLUDE:-}"
  local exclude_input
  local excl
  local normalized
  local normalized_input
  local invalid_exclude
  local exclude_arr=()
  local normalized_exclude_arr=()

  while true; do
    printf '%s\n' "${MSG[common.exclude_examples]}"
    printf -- "${MSG[common.exclude_example]}\n" Joomla "${YELLOW}administrator/cache,administrator/logs,cache,tmp$WHITE"
    printf -- "${MSG[common.exclude_example]}\n" "Joomla + YOOtheme" "${YELLOW}administrator/cache,administrator/logs,cache,tmp,templates/yootheme/cache$WHITE"
    printf -- "${MSG[common.exclude_example]}\n" "Joomla + Akeeba" "${YELLOW}administrator/cache,administrator/logs,cache,tmp,administrator/components/com_akeeba/backup$WHITE"
    printf '\n%s\n%s' "${MSG[archive.exclude_prompt]}" "$YELLOW"
    read -r -e -i "$default_exclude" exclude_input || { printf '%s\n' "$WHITE"; return 1; }
    printf '%s\n' "$WHITE"

    IFS=',' read -ra exclude_arr <<< "$exclude_input"
    ARCHIVE_EXCLUDE_ARGS=()
    normalized_exclude_arr=()
    invalid_exclude=0
    for excl in "${exclude_arr[@]}"; do
      normalized="$(normalize_archive_exclude_dir "$excl")"
      case "$?" in
        0)
          normalized_exclude_arr+=("$normalized")
          ARCHIVE_EXCLUDE_ARGS+=("--exclude=./${normalized}/*")
          ;;
        1) ;;
        *)
          invalid_exclude=1
          break
          ;;
      esac
    done
    if [[ "$invalid_exclude" == "1" ]]; then
      echo
      continue
    fi

    local IFS=','
    normalized_input="${normalized_exclude_arr[*]}"
    ARCHIVE_EXCLUDE="$normalized_input"
    return 0
  done
}

archive_enter_directory() {
  local path="$1" lexical resolved
  lexical="$(realpath -ms -- "$path")" || return 1
  if [[ "$lexical" =~ ^(/var/www/[^/]+)/www/ ]]; then
    backup_source_enter_user "${BASH_REMATCH[1]}" "$lexical"
  elif ! resolved="$(realpath -e -- "$path")" || ! backup_source_enter_resolved "$resolved"; then
    printf -- "${MSG[common.directory_unavailable]}\n" "$RED$path$WHITE" >&2
    return 1
  fi
}

archive_show_exclusions() {
  local arg clean_path
  (($#)) || return 0
  printf '%s\n' "${MSG[common.exclude_list]}"
  for arg in "$@"; do
    clean_path="${arg#--exclude=./}"
    printf ' %s\n' "$YELLOW${clean_path%/*}$WHITE"
  done
  echo
}

function print_archive_exclude_preview() (
  local folder_path="$1" disk_free size
  shift
  disk_free="$(df -h -P -- "$(dirname -- "$folder_path")" | awk 'NR==2 {print $4}')"
  archive_enter_directory "$folder_path" || return 1
  archive_show_exclusions "$@"
  if size="$(du --apparent-size -sm "$@" -- .)"; then
    printf -- "${MSG[archive.estimate]}\n" "$GREEN${folder_path##*/}$WHITE" "$YELLOW${size%%$'\t'*} MB$WHITE"
  else
    printf -- "${MSG[common.size_failed]}\n" "$YELLOW${folder_path##*/}$WHITE" >&2
  fi
  printf -- "${MSG[common.disk_free]}\n\n" "$YELLOW${disk_free:-${MSG[common.unknown]}}$WHITE"
)

function confirm_archive_with_exclude() {
  local folder_path="$1"
  local choice ARCHIVE_EXCLUDE="${ARCHIVE_EXCLUDE:-}"

  while true; do
    select_archive_exclude_dirs || return 1
    print_archive_exclude_preview "$folder_path" "${ARCHIVE_EXCLUDE_ARGS[@]}" || return 1

    vertical_menu current 1 0 30 "${MSG[archive.start]}" "${MSG[archive.edit_exclude]}" "${MSG[common.exit]}"
    choice=$?
    case "$choice" in
      0)
        if ! save_archive_exclude "$ARCHIVE_EXCLUDE"; then
          printf -- "${MSG[common.write_failed]}\n" "$RED$RISH_HOME/rish_config.sh$WHITE" >&2
          return 1
        fi
        return 0
        ;;
      1)
        echo
        continue
        ;;
      *)
        printf '%s\n' "${MSG[common.action_cancelled]}"
        return 1
        ;;
    esac
  done
}

function archive() {
  local path="$1"
  local folder="$2"
  local fullpath="$path/$folder"
  local crypto_available=0
  if [[ "$folder" == ".." || "$folder" == "." ]]; then
    printf -- "${MSG[archive.invalid_selection]}\n" "$YELLOW$folder$WHITE"
    return 1
  fi
  if [[ ! -f "$fullpath" && ! -d "$fullpath" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$RED$fullpath$WHITE" >&2
    return 1
  fi

  if ! prepare_archive_crypto_for_path "$fullpath"; then
    printf '%s\n' "${MSG[archive.plain_only]}"
  fi
  echo
  if ((${#ARCHIVE_CRYPTO_POLICIES[@]} > 0)); then
    crypto_available=1
    if ((${#ARCHIVE_CRYPTO_POLICIES[@]} == 1)); then
      backup_parse_archive_policy "${ARCHIVE_CRYPTO_POLICIES[0]}" || return 1
      printf -- "${MSG[archive.crypto_available]}\n" "${GREEN}age$WHITE" "$YELLOW${#BACKUP_AGE_RECIPIENTS[@]}$WHITE"
    else
      printf '%s\n' "${MSG[archive.crypto_multiple]}"
    fi
    echo
  fi

  if [[ -f "$fullpath" ]]; then
    local label choice action item menu_default=0
    local -a options=() menu_items=()
    printf -v label -- "${MSG[archive.file]}" "$folder"
    if ((crypto_available)); then
      options+=("archive_file_crypto::$(printf -- "${MSG[archive.encrypted]}" "$label")")
      menu_default=1
    fi
    options+=("archive_file::$label" "exit::${MSG[common.exit]}")

    for item in "${options[@]}"; do
      menu_items+=("${item#*::}")
    done

    vertical_menu "current" 1 0 60 "default=${menu_default}" "${menu_items[@]}"
    choice=$?
    if [[ $choice -eq 255 || "${options[$choice]%%::*}" == "exit" ]]; then
      printf '%s\n' "${MSG[common.action_cancelled]}"
      return
    fi

    action="${options[$choice]%%::*}"
    if [[ "$action" == "archive_file_crypto" ]]; then
      select_archive_crypto || return 1
      action="archive_file"
    fi
    [[ "$action" == "archive_file" ]] && archive_file "$fullpath"
    return
  fi

  # Недоступный каталог и сбой оценки размера — разные случаи.
  (
    local size
    archive_enter_directory "$fullpath" || exit 1
    if size="$(du --apparent-size -sm -- .)"; then
      printf -- "${MSG[common.folder_size]}\n\n" "$GREEN$folder$WHITE" "$YELLOW${size%%$'\t'*} MB$WHITE"
    else
      printf -- "${MSG[common.size_failed]}\n" "$YELLOW$folder$WHITE" >&2
    fi
  ) || return 1

  local is_site=0 has_db=0
  if [[ -f "/etc/httpd/conf.d/$folder.conf" || -f "/etc/httpd/conf.d/$folder-ssl.conf" ||
    -f "/etc/httpd/conf.d/$folder-le-ssl.conf" ]]; then
    is_site=1
    printf -- "${MSG[archive.site]}\n" "$GREEN$folder$WHITE"
  else
    printf '%s\n' "${MSG[archive.not_site]}"
  fi
  if rish_database_exists "$folder"; then
    has_db=1
    printf -- "${MSG[archive.db_found]}\n" "$GREEN$folder$WHITE"
  elif [[ $? == 2 ]]; then
    printf -- "${MSG[common.db_check_failed]}\n" "$YELLOW$folder$WHITE" >&2
  fi

  echo
  local base_options=()
  local options=()
  local menu_items=()
  local choice
  local action
  local item
  local item_action
  local item_label
  local menu_default=0

  if ((is_site && has_db)); then
    base_options+=("archive_site_and_db::$(printf -- "${MSG[archive.site_db]}" "$folder" "$folder")")
  fi
  base_options+=("archive_site::$(printf -- "${MSG[archive.folder]}" "$folder")")
  if ((has_db)); then
    base_options+=("archive_db::$(printf -- "${MSG[archive.db]}" "$folder")")
  fi
  if ((is_site && has_db)); then
    base_options+=("archive_site_with_exclude::$(printf -- "${MSG[archive.site_exclude_db]}" "$folder" "$folder")")
  fi
  base_options+=("archive_folder_with_exclude::$(printf -- "${MSG[archive.folder_exclude]}" "$folder")")

  for item in "${base_options[@]}"; do
    item_action="${item%%::*}"
    item_label="${item#*::}"
    if [[ "$crypto_available" -eq 1 ]]; then
      options+=("${item_action}_crypto::$(printf -- "${MSG[archive.encrypted]}" "$item_label")")
    fi
    options+=("$item")
  done
  options+=("download_remote::${MSG[archive.download]}" "restore_remote::${MSG[archive.restore_remote]}" "exit::${MSG[common.exit]}")

  [[ "$crypto_available" -eq 1 ]] && menu_default=1
  for item in "${options[@]}"; do
    menu_items+=("${item#*::}")
  done

  vertical_menu "current" 1 0 60 "default=${menu_default}" "${menu_items[@]}"
  choice=$?
  if [[ $choice -eq 255 || "${options[$choice]%%::*}" == "exit" ]]; then
    printf '%s\n' "${MSG[common.action_cancelled]}"
    return 1
  fi

  action="${options[$choice]%%::*}"
  if [[ "$action" == "download_remote" ]]; then
    (cd -- "$path" && bash /root/rish/backup2.sh --download-backup)
    return $?
  fi
  if [[ "$action" == "restore_remote" ]]; then
    bash /root/rish/backup2.sh --restore-stream "$fullpath"
    return $?
  fi
  if [[ "$action" == *_crypto ]]; then
    select_archive_crypto || return 1
    action="${action%_crypto}"
  fi

  local dt
  dt=$(date "+%Y-%m-%d_%H-%M")
  local base_name="${folder}_${dt}"
  ARCHIVE_EXCLUDE_ARGS=()

  case "$action" in
    archive_site_and_db|archive_site_with_exclude)
      if [[ "$action" == archive_site_with_exclude ]]; then
        confirm_archive_with_exclude "$fullpath" || return 1
      fi
      archive_site "$fullpath" "$base_name" "${ARCHIVE_EXCLUDE_ARGS[@]}" || return "$?"
      if ! archive_db "$folder" "$path/$base_name"; then
        printf -- "${MSG[archive.partial]}\n" "$YELLOW$folder$WHITE" >&2
        return 1
      fi
      ;;
    archive_site)
      archive_site "$fullpath" "$base_name"
      ;;
    archive_db)
      archive_db "$folder" "$path/$base_name"
      ;;
    archive_folder_with_exclude)
      confirm_archive_with_exclude "$fullpath" || return 1
      archive_site "$fullpath" "$base_name" "${ARCHIVE_EXCLUDE_ARGS[@]}"
      ;;
  esac

}

# Временный файл находится рядом с результатом. Публикуем его только после записи всего потока.
archive_publish() {
  local temp="$1" output="$2" mode
  printf -v mode '%03o' "$((0666 & ~$(umask)))"
  if ! chmod "$mode" -- "$temp" || ! mv -fT -- "$temp" "$output"; then
    printf -- "${MSG[common.write_failed]}\n" "$RED$output$WHITE" >&2
    return 1
  fi
}

function archive_site() (
  local folder_path="$1"
  local archive_name="$2"
  shift 2
  local size
  local extra_args=("$@")
  local parent_path
  local folder transform
  local crypto_suffix=""
  local tar_command=(/usr/bin/env -u TAR_OPTIONS /usr/bin/tar)
  parent_path="$(realpath -e -- "$(dirname -- "$folder_path")")" || return 1
  folder="$(basename "$folder_path")"
  archive_enter_directory "$folder_path" || return 1
  if [[ "$parent_path" == "$PWD" || "$parent_path" == "$PWD/"* ]]; then
    printf '%s\n' "${MSG[archive.inside]}" >&2
    return 1
  fi
  transform="$(backup_source_tar_transform "$folder")" || return 1
  [[ "$ARCHIVE_USE_CRYPTO" -eq 1 ]] && crypto_suffix=".age"
  local archive_path="${parent_path}/${archive_name}.tar.gz${crypto_suffix}"

  local checkpoint=50000 recordsize=1024
  local -x RISH_ARCHIVE_PROGRESS_LABEL="${MSG[archive.progress]}"
  local -a tar_options=(--transform="$transform" "${extra_args[@]}"
    --record-size="$recordsize" --checkpoint="$checkpoint"
    --checkpoint-action=exec='printf "\r%s %s MB\033[K\r" "$RISH_ARCHIVE_PROGRESS_LABEL" "$((TAR_CHECKPOINT / 1000))" >&3'
    -- .)

  printf -- "${MSG[archive.creating]}\n" "$GREEN$folder$WHITE"
  if size="$(du --apparent-size -sm "${extra_args[@]}" -- .)"; then
    printf -- "${MSG[common.folder_size]}\n" "$GREEN$folder$WHITE" "$YELLOW${size%%$'\t'*} MB$WHITE"
  else
    printf -- "${MSG[common.size_failed]}\n" "$YELLOW$folder$WHITE" >&2
  fi
  archive_show_exclusions "${extra_args[@]}"
  echo

  local tar_rc
  local age_rc=0
  local archive_tmp tar_err_file
  local tar_reason=""
  local -a pipeline_status=()

  tar_err_file="$(mktemp)" || {
    printf '%s\n' "${MSG[common.temp_file_failed]}" >&2
    return 2
  }
  archive_tmp=""
  trap 'rm -f -- "$tar_err_file"; [[ -z "$archive_tmp" ]] || rm -f -- "$archive_tmp"' EXIT
  archive_tmp="$(mktemp -- "${archive_path}.rish-tmp.XXXXXXXX")" || {
    printf -- "${MSG[common.write_failed]}\n" "$RED$archive_path$WHITE" >&2
    return 2
  }
  archive_tar() {
    # fd 3 ведёт прогресс в терминал, а fd 4 сохраняет stdout tar для потока age.
    # В tee поступает только диагностика, и bash дожидается её записи.
    "${tar_command[@]}" -czf "$1" "${tar_options[@]}" 3>&2 2>&1 1>&4 4>&- |
      tee "$tar_err_file" >&2 4>&-
    return "${PIPESTATUS[0]}"
  }

  if [[ "$ARCHIVE_USE_CRYPTO" -eq 1 ]]; then
    archive_tar - 4>&1 | age "${ARCHIVE_CRYPTO_ARGS[@]}" > "$archive_tmp"
    pipeline_status=("${PIPESTATUS[@]}")
    tar_rc="${pipeline_status[0]}"
    age_rc="${pipeline_status[1]}"
  else
    archive_tar "$archive_tmp" 4>&1
    tar_rc=$?
  fi
  printf '\r\033[K' >&2
  if ((age_rc != 0)); then
    printf -- "${MSG[archive.encrypt_failed]}\n" "$RED$archive_name$WHITE"
    printf -v tar_reason -- "${MSG[archive.age_error]}" "$age_rc"
    printf -- "${MSG[common.reason]}\n" "$RED$tar_reason$WHITE"
    return 2
  fi
  if ((tar_rc < 2)); then
    archive_publish "$archive_tmp" "$archive_path" || return 2
  fi

  if [[ -s "$tar_err_file" ]]; then
    tar_reason="$(grep '^tar:' "$tar_err_file" | sed 's/\r$//' | awk 'NR==1{out=$0;next}{out=out "; " $0} END{print out}')"
    if [[ -z "$tar_reason" ]]; then
      tar_reason="$(sed '/^[[:space:]]*$/d' "$tar_err_file" | tail -n 1)"
    fi
  fi
  case "$tar_rc" in
    0)
      printf -- "${MSG[archive.created]}\n" "$GREEN${archive_path##*/}$WHITE"
      if size="$(du -sm -- "$archive_path")"; then
        printf -- "${MSG[archive.size]}\n" "$YELLOW${size%%$'\t'*} MB$WHITE"
      fi
      ;;
    1)
      printf -- "${MSG[archive.tar_warning]}\n" "$YELLOW$archive_name$WHITE"
      if [[ -n "$tar_reason" ]]; then
        printf -- "${MSG[common.reason]}\n" "$YELLOW$tar_reason$WHITE"
      fi
      printf '%s\n' "${MSG[archive.changed]}"
      ;;
    *)
      printf -- "${MSG[archive.tar_failed]}\n" "$RED$archive_name$WHITE" "$tar_rc"
      if [[ -n "$tar_reason" ]]; then
        printf -- "${MSG[common.reason]}\n" "$RED$tar_reason$WHITE"
      fi
      return "$tar_rc"
      ;;
  esac
  return 0
)

# Команда в "$@" пишет сжатые данные в stdout, при необходимости передаём их в age.
archive_write() (
  local output="$1" temp
  shift
  temp="$(mktemp -- "${output}.rish-tmp.XXXXXXXX")" || {
    printf -- "${MSG[common.write_failed]}\n" "$RED$output$WHITE" >&2
    return 1
  }
  trap 'rm -f -- "$temp"' EXIT
  if ((ARCHIVE_USE_CRYPTO)); then
    set -o pipefail
    "$@" | age "${ARCHIVE_CRYPTO_ARGS[@]}" > "$temp" || return 1
  else
    "$@" > "$temp" || return 1
  fi
  archive_publish "$temp" "$output"
)

function archive_db() {
  local dbname="$1" output="$2.sql.gz"
  ((ARCHIVE_USE_CRYPTO)) && output+=.age

  printf -- "${MSG[archive.db_creating]}\n" "$GREEN$dbname$WHITE"
  if ! archive_write "$output" backup_dump_gzip "$dbname"; then
    printf -- "${MSG[archive.db_failed]}\n" "$RED$dbname$WHITE" >&2
    return 1
  fi
  printf -- "${MSG[archive.db_created]}\n" "$GREEN${output##*/}$WHITE"
}

function archive_file() {
  local filepath="$1" filename="${1##*/}" name ext="" dt output
  dt=$(date "+%Y-%m-%d_%H-%M") || return 1
  name="$filename"
  if [[ "$filename" == ?*.* && "$filename" != *. ]]; then
    name="${filename%.*}"
    ext=".${filename##*.}"
  fi
  output="$(dirname -- "$filepath")/${name}_${dt}${ext}.gz"
  ((ARCHIVE_USE_CRYPTO)) && output+=.age

  printf -- "${MSG[archive.file_creating]}\n" "$GREEN$filename$WHITE"
  if ! archive_write "$output" gzip -c -- "$filepath"; then
    printf -- "${MSG[archive.file_failed]}\n" "$RED$filename$WHITE" >&2
    return 1
  fi
  printf -- "${MSG[archive.file_created]}\n" "$GREEN${output##*/}$WHITE"
}

function clean_directory_contents() {
  local target_dir="$1"
  local cleanup_dir="$target_dir"

  if [[ -L "$target_dir" ]]; then
    cleanup_dir="$(realpath "$target_dir")" || return 1
  fi

  [[ -d "$cleanup_dir" ]] || return 1
  find "$cleanup_dir" -mindepth 1 -delete
}

# Источник можно открывать повторно: файл либо последовательность удалённых
# частей. Контекст передаётся по имени associative array, без eval и FIFO.
restore_source_bytes() (
  local context="$1" role="$2" source_file identity manifest
  local -n source_ref="$context"
  set -o pipefail
  if [[ "$role" == tar ]]; then
    source_file="${source_ref['tar']}"
    identity="${source_ref['identity']:-}"
    manifest="${source_ref['tar_manifest']:-}"
  else
    source_file="${source_ref['sql']}"
    identity="${source_ref['sql_identity']:-}"
    manifest="${source_ref['sql_manifest']:-}"
  fi
  if [[ "${source_ref['kind']}" == remote ]]; then
    if [[ -n "$identity" ]]; then
      rish_restore_read_parts "$manifest" "${source_ref['remote']}" "${source_ref['workdir']}" | age -d -i "$identity"
    else
      rish_restore_read_parts "$manifest" "${source_ref['remote']}" "${source_ref['workdir']}"
    fi
  elif [[ -n "$identity" ]]; then
    age -d -i "$identity" "$source_file"
  else
    cat -- "$source_file"
  fi
)

restore_source_tar() (
  local context="$1" tar_mode="$2" tar_status
  shift 2
  set -o pipefail
  restore_source_bytes "$context" tar | gzip -dc | (
    LC_ALL=C.UTF-8 tar "$tar_mode" - --quoting-style=escape "$@"
    tar_status=$?
    # tar может завершиться до конца gzip. Дочитываем источник, чтобы
    # проверить CRC, age и все части, а читатель успел сохранить SHA-256.
    cat >/dev/null || exit 1
    exit "$tar_status"
  )
)

restore_source_sql() (
  local context="$1" member
  local -n source_ref="$context"
  set -o pipefail
  member="${source_ref['sql_member']:-}"
  if [[ -n "$member" ]]; then
    if [[ "$member" == *.gz ]]; then
      restore_source_tar "$context" -xOf -- "$member" | gzip -dc
    else
      restore_source_tar "$context" -xOf -- "$member"
    fi
  elif [[ "${source_ref['sql']%.age}" == *.gz ]]; then
    restore_source_bytes "$context" sql | gzip -dc
  else
    restore_source_bytes "$context" sql
  fi
)

restore_source_protect() {
  local context="$1" target="$2" item canonical target_real
  local -n source_ref="$context"
  target_real="$(realpath -m -- "$target")" || return 1
  local -a protected=("${source_ref['identity']:-}" "${source_ref['sql_identity']:-}" "${source_ref['workdir']:-}")
  if [[ "${source_ref['kind']}" == file ]]; then
    protected+=("${source_ref['tar']:-}" "${source_ref['sql']:-}")
  fi
  for item in "${protected[@]}"; do
    [[ -n "$item" ]] || continue
    canonical="$(realpath -m -- "$item")" || return 1
    if [[ "$canonical" == "$target_real" || "$canonical" == "$target_real/"* ]]; then
      printf -- "${MSG[archive.source_inside]}\n" "$YELLOW$canonical$WHITE" >&2
      return 1
    fi
  done
}

function validate_database_archive() {
  local file="$1" decrypt_identity="${2:-}" context="${3:-validation_restore_source}"
  # Контекст передаётся помощникам по имени переменной.
  # shellcheck disable=SC2034
  local -A validation_restore_source=(['kind']=file ['sql']="$file" ['sql_identity']="$decrypt_identity")
  # Проверяем весь поток и не принимаем пустой SQL. Сам дамп не сохраняем.
  if ! (set -o pipefail; restore_source_sql "$context" | (
    local first_byte
    # Первый символ нужен только для проверки непустого потока.
    # shellcheck disable=SC2034
    IFS= read -r -N 1 first_byte || exit 1
    cat >/dev/null
  )); then
    printf -- "${MSG[archive.invalid_dump]}\n" "$YELLOW${file##*/}$WHITE" >&2
    return 1
  fi
}

function inspect_tar_archive_layout() {
  local archive_path="$1" decrypt_identity="${2:-}" context="${3:-inspect_restore_source}"
  local tar_list_file entry
  # shellcheck disable=SC2034
  local -A inspect_restore_source=(['kind']=file ['tar']="$archive_path" ['identity']="$decrypt_identity")
  local -n inspect_source_ref="$context"
  tar_list_file="$(mktemp)" || {
    printf '%s\n' "${MSG[common.temp_file_failed]}" >&2
    return 1
  }
  if ! restore_source_tar "$context" -tf > "$tar_list_file"; then
    printf -- "${MSG[archive.invalid_tar]}\n" "$YELLOW${archive_path##*/}$WHITE" >&2
    rm -f -- "$tar_list_file"
    return 1
  fi
  if [[ "${inspect_source_ref['kind']}" == remote ]]; then
    while IFS= read -r entry; do
      if [[ -z "$entry" || "$entry" == /* || "$entry" == -* || "$entry" == *\\* ||
            "/$entry/" == */../* || "/$entry/" == */./* ]]; then
        printf '%s\n' "${MSG[archive.unsupported_paths]}" >&2
        rm -f -- "$tar_list_file"
        return 1
      fi
    done < "$tar_list_file"
  fi
  inspect_tar_archive_entries "$tar_list_file"
  local layout_status=$?
  rm -f -- "$tar_list_file"
  return "$layout_status"
}

function inspect_tar_archive_entries() {
  local tar_list_file="$1"
  local entry top item seen
  local -a root_dirs=() root_files=() root_items=() sql_candidates=()

  ARCHIVE_SINGLE_ROOT_DIR=""
  ARCHIVE_SQL_ENTRY=""
  ARCHIVE_LAYOUT="mixed"

  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue

    if [[ "$entry" == */* ]]; then
      top="${entry%%/*}"
      seen=0
      for item in "${root_dirs[@]}"; do
        if [[ "$item" == "$top" ]]; then
          seen=1
          break
        fi
      done
      [[ "$seen" -eq 0 ]] && root_dirs+=("$top")
    else
      root_files+=("$entry")
    fi
  done < "$tar_list_file"

  root_items=("${root_dirs[@]}")
  for item in "${root_files[@]}"; do
    seen=0
    for top in "${root_items[@]}"; do
      if [[ "$top" == "$item" ]]; then
        seen=1
        break
      fi
    done
    [[ "$seen" -eq 0 ]] && root_items+=("$item")
  done

  if [[ "${#root_dirs[@]}" -eq 1 ]]; then
    ARCHIVE_SINGLE_ROOT_DIR="${root_dirs[0]}"
  fi

  local non_sql_root_files=0
  for item in "${root_files[@]}"; do
    if [[ "$item" == *.sql || "$item" == *.sql.gz ]]; then
      sql_candidates+=("$item")
    else
      non_sql_root_files=1
    fi
  done

  if [[ "${#sql_candidates[@]}" -gt 0 ]]; then
    if [[ -n "$ARCHIVE_SINGLE_ROOT_DIR" ]]; then
      local preferred_sql_gz="${ARCHIVE_SINGLE_ROOT_DIR}.sql.gz"
      local preferred_sql="${ARCHIVE_SINGLE_ROOT_DIR}.sql"
      for item in "${sql_candidates[@]}"; do
        if [[ "$item" == "$preferred_sql_gz" ]]; then
          ARCHIVE_SQL_ENTRY="$item"
          break
        fi
      done
      if [[ -z "$ARCHIVE_SQL_ENTRY" ]]; then
        for item in "${sql_candidates[@]}"; do
          if [[ "$item" == "$preferred_sql" ]]; then
            ARCHIVE_SQL_ENTRY="$item"
            break
          fi
        done
      fi
    fi
    [[ -z "$ARCHIVE_SQL_ENTRY" ]] && ARCHIVE_SQL_ENTRY="${sql_candidates[0]}"
  fi

  if [[ "${#root_dirs[@]}" -eq 1 && "${#root_files[@]}" -eq 0 ]]; then
    ARCHIVE_LAYOUT="single_dir"
  elif [[ "${#root_dirs[@]}" -eq 1 && "${#sql_candidates[@]}" -ge 1 && "$non_sql_root_files" -eq 0 ]]; then
    ARCHIVE_LAYOUT="site_plus_sql"
  fi
}


# Имя создаётся в backup2.sh. В зашифрованном варианте проверяем его без суффикса .age.
CRON_ARCHIVE_PATTERN='^cron_(.+)_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}\.tar\.gz$'
CRON_USER_PATTERN='^[A-Za-z0-9_][A-Za-z0-9_.-]*[$]?$'

is_cron_archive() {
  [[ "$1" =~ $CRON_ARCHIVE_PATTERN && "${BASH_REMATCH[1]}" =~ $CRON_USER_PATTERN ]]
}

restore_cron() (
  local archive_path="$1"
  local decrypt_identity="${2:-}"
  local filename logical_filename source_user cron_entry archive_entries archive_details
  local temp_dir new_cron current_cron latest_cron cron_error install_cron user_path candidate target_user
  local choice action_choice default_index current_exists cron_exists=0
  local -a users=() menu_items=()
  # Контекст передаётся в restore_source_tar по имени переменной.
  # shellcheck disable=SC2034
  local -A cron_source=([kind]=file [tar]="$archive_path" [identity]="$decrypt_identity")

  rish_load_messages cron || return 1

  if [[ "$(id -u)" != "0" ]]; then
    printf -- "${MSG[cron.root_only]}\n" "${YELLOW}root$WHITE" >&2
    return 1
  fi
  if [[ ! -f "$archive_path" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$RED$archive_path$WHITE" >&2
    return 1
  fi

  filename="${archive_path##*/}"
  logical_filename="$filename"
  if [[ -n "$decrypt_identity" && "$filename" == *.age ]]; then
    logical_filename="${filename%.age}"
  fi
  if [[ ! "$logical_filename" =~ $CRON_ARCHIVE_PATTERN ]]; then
    printf -- "${MSG[cron.restore.format]}\n" "${YELLOW}cron_<user>_<YYYY-MM-DD_HH-MM>.tar.gz$WHITE" .age >&2
    return 1
  fi
  source_user="${BASH_REMATCH[1]}"
  if [[ ! "$source_user" =~ $CRON_USER_PATTERN ]]; then
    printf '%s\n' "${MSG[cron.restore.invalid_user]}" >&2
    return 1
  fi
  if ! command -v crontab >/dev/null 2>&1; then
    printf -- "${MSG[common.command_missing]}\n" crontab >&2
    return 1
  fi
  cron_entry="crontab_${source_user}.txt"

  umask 077
  temp_dir="$(mktemp -d)" || {
    printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2
    return 1
  }
  trap 'rm -rf -- "$temp_dir"' EXIT
  trap 'exit 130' INT
  trap 'exit 129' HUP
  trap 'exit 143' TERM
  new_cron="${temp_dir}/new-crontab.txt"
  current_cron="${temp_dir}/current-crontab.txt"
  latest_cron="${temp_dir}/latest-crontab.txt"
  cron_error="${temp_dir}/crontab-error.txt"

  read_current_cron() {
    local output_file="$1"
    local cron_status

    cron_exists=0
    if LC_ALL=C crontab -l -u "$target_user" > "$output_file" 2> "$cron_error"; then
      cron_exists=1
      return 0
    else
      cron_status=$?
    fi
    if [[ "$cron_status" -eq 1 && "$(cat "$cron_error")" == "no crontab for ${target_user}" && ! -s "$output_file" ]]; then
      return 0
    fi
    printf -- "${MSG[cron.read_error]}\n" "$YELLOW$target_user$WHITE" >&2
    cat -- "$cron_error" >&2
    return 1
  }

  if ! archive_entries="$(restore_source_tar cron_source -tf)" ||
    ! archive_details="$(restore_source_tar cron_source -tvf)"; then
    printf -- "${MSG[archive.invalid_tar]}\n" "$YELLOW$filename$WHITE" >&2
    return 1
  fi
  # Только один обычный файл в корне: без каталогов, ссылок и дополнительных записей.
  if [[ "$archive_entries" != "$cron_entry" || "$archive_details" != -* || "$archive_details" == *$'\n'* ]]; then
    printf -- "${MSG[cron.restore.layout]}\n" "$YELLOW$cron_entry$WHITE" >&2
    return 1
  fi
  if ! restore_source_tar cron_source -xOf -- "$cron_entry" > "$new_cron" || [[ ! -s "$new_cron" ]]; then
    printf -- "${MSG[cron.restore.extract_failed]}\n" "$RED$cron_entry$WHITE" >&2
    return 1
  fi

  # Как в меню CRON: root, пользователи /home и владельцы существующих crontab.
  # Исходного пользователя включаем и при нестандартном домашнем каталоге.
  for candidate in root "$source_user"; do
    if id -u "$candidate" >/dev/null 2>&1 && [[ " ${users[*]} " != *" ${candidate} "* ]]; then
      users+=("$candidate")
    fi
  done
  for user_path in /home/* /var/spool/cron/*; do
    [[ -d "$user_path" || -f "$user_path" ]] || continue
    candidate="${user_path##*/}"
    if [[ "$candidate" =~ $CRON_USER_PATTERN ]] &&
      id -u "$candidate" >/dev/null 2>&1 && [[ " ${users[*]} " != *" ${candidate} "* ]]; then
      users+=("$candidate")
    fi
  done
  default_index=${#users[@]}
  for candidate in "${users[@]}"; do
    if [[ "$candidate" == "$source_user" ]]; then
      default_index=${#menu_items[@]}
    fi
    menu_items+=("$(printf -- "${MSG[cron.restore.target]}" "$candidate")")
  done
  menu_items+=("${MSG[common.cancel]}")

  printf -- "${MSG[cron.restore.source]}\n" "$YELLOW$source_user$WHITE" "$GREEN$filename$WHITE"
  if ((default_index == ${#users[@]})); then
    printf -- "${MSG[common.user_missing]}\n" "$YELLOW$source_user$WHITE"
    printf '%s\n' "${MSG[cron.restore.choose_other]}"
  fi
  vertical_menu "current" 2 12 50 "default=${default_index}" "${menu_items[@]}"
  choice=$?
  if ((choice == 255 || choice >= ${#users[@]})); then
    printf '%s\n' "${MSG[common.action_cancelled]}"
    return 0
  fi
  target_user="${users[$choice]}"
  read_current_cron "$current_cron" || return 1
  current_exists=$cron_exists

  echo
  printf -- "${MSG[cron.restore.archived]}\n" "$YELLOW$source_user$WHITE"
  cat -- "$new_cron" || return 1
  printf '\n    │\n    ▼\n\n'
  printf -- "${MSG[cron.restore.current]}\n" "$YELLOW$target_user$WHITE"
  if [[ -s "$current_cron" ]]; then
    cat -- "$current_cron" || return 1
  elif ((current_exists == 1)); then
    printf '%s\n' "${MSG[cron.restore.empty]}"
  else
    printf '%s\n' "${MSG[cron.restore.absent]}"
  fi
  echo
  vertical_menu current 2 0 50 default=2 \
    "${MSG[cron.restore.replace]}" "${MSG[cron.restore.append]}" "${MSG[common.cancel]}"
  action_choice=$?
  if ((action_choice != 0 && action_choice != 1)); then
    printf '%s\n' "${MSG[common.action_cancelled]}"
    return 0
  fi
  if ! id -u "$target_user" >/dev/null 2>&1; then
    printf -- "${MSG[common.user_missing]}\n" "$RED$target_user$WHITE" >&2
    return 1
  fi

  read_current_cron "$latest_cron" || return 1
  if ((cron_exists != current_exists)) || ! cmp -s -- "$current_cron" "$latest_cron"; then
    printf -- "${MSG[cron.restore.changed]}\n" "$YELLOW$target_user$WHITE" >&2
    return 1
  fi

  install_cron="$new_cron"
  if ((action_choice == 1)) && [[ -s "$current_cron" ]]; then
    install_cron="${temp_dir}/merged-crontab.txt"
    if ! { cat -- "$current_cron" && printf '\n' && cat -- "$new_cron"; } > "$install_cron"; then
      printf '%s\n' "${MSG[cron.restore.merge_failed]}" >&2
      return 1
    fi
  fi

  if ! id -u "$target_user" >/dev/null 2>&1 || ! crontab -u "$target_user" "$install_cron"; then
    printf -- "${MSG[cron.restore.install_failed]}\n" "$RED$target_user$WHITE" >&2
    return 1
  fi
  if ((action_choice == 1)); then
    printf -- "${MSG[cron.restore.appended]}\n" "$GREEN$target_user$WHITE"
  else
    printf -- "${MSG[cron.restore.replaced]}\n" "$GREEN$target_user$WHITE"
  fi
)


restore_site_check_target() {
  local target="$1" parent user name canonical_parent
  [[ "$target" =~ ^/var/www/([a-z_][a-z0-9_-]*)/www/([^/]+)$ ]] || {
    printf -- "${MSG[archive.site_target]}\n" "${YELLOW}/var/www/USER/www/SITE$WHITE" >&2
    return 1
  }
  user="${BASH_REMATCH[1]}"
  name="${BASH_REMATCH[2]}"
  validate_site_name "$name" && id -u "$user" >/dev/null 2>&1 || {
    printf '%s\n' "${MSG[archive.invalid_target]}" >&2
    return 1
  }
  parent="${target%/*}"
  canonical_parent="$(realpath -e -- "$parent")" || return 1
  if [[ "$canonical_parent" != "$parent" || -L "$target" || ( -e "$target" && ! -d "$target" ) ]]; then
    printf '%s\n' "${MSG[archive.no_links]}" >&2
    return 1
  fi
}

# Поля плана читаются другими функциями через nameref.
# shellcheck disable=SC2034
restore_folder_plan() {
  local plan_name="$1" target="$2" ask_create="${3:-0}" first_entry
  local -n plan_ref="$plan_name"
  plan_ref['target']="$target"
  plan_ref['action']=create
  plan_ref['inode']=""
  if [[ -d "$target" ]]; then
    plan_ref['inode']="$(stat -Lc '%d:%i' -- "$target")" || return 1
    first_entry="$(find -H "$target" -mindepth 1 -maxdepth 1 -printf x -quit)" || return 1
    plan_ref['action']=empty
    if [[ -n "$first_entry" ]]; then
      printf -- "${MSG[common.folder_not_empty]}\n" "$YELLOW$target$WHITE"
      vertical_menu current 2 0 60 default=2 \
        "${MSG[archive.clean]}" "${MSG[archive.overlay]}" "${MSG[common.cancel]}"
      case "$?" in
        0) plan_ref['action']=clean ;;
        1) plan_ref['action']=overlay ;;
        *) printf '%s\n' "${MSG[common.action_cancelled]}"; return 1 ;;
      esac
    else
      printf -- "${MSG[common.folder_empty]}\n" "$GREEN$target$WHITE"
    fi
  elif [[ -e "$target" || -L "$target" ]]; then
    printf -- "${MSG[archive.destination_busy]}\n" "$RED$target$WHITE" >&2
    return 1
  elif [[ "$ask_create" -eq 1 ]]; then
    printf -- "${MSG[common.folder_missing]}\n" "$YELLOW$target$WHITE"
    vertical_menu current 2 0 60 default=1 "${MSG[archive.create_folder]}" "${MSG[common.cancel]}"
    [[ "$?" -eq 0 ]] || return 1
  fi
}

restore_folder_check_plan() {
  local plan_name="$1" target first_entry
  local -n check_plan_ref="$plan_name"
  target="${check_plan_ref['target']}"
  if [[ -n "${check_plan_ref['inode']}" ]]; then
    [[ "$(stat -Lc '%d:%i' -- "$target")" == "${check_plan_ref['inode']}" ]] || {
      printf '%s\n' "${MSG[archive.destination_changed]}" >&2
      return 1
    }
  elif [[ -e "$target" || -L "$target" ]]; then
    printf '%s\n' "${MSG[archive.destination_changed]}" >&2
    return 1
  fi
  if [[ "${check_plan_ref['action']}" == empty ]]; then
    first_entry="$(find -H "$target" -mindepth 1 -maxdepth 1 -printf x -quit)" || return 1
    [[ -z "$first_entry" ]] || { printf '%s\n' "${MSG[archive.destination_changed]}" >&2; return 1; }
  fi
}

function restore_folder() {
  local archive_path="$1" site_guess="$2" mode="${3:-manual}" decrypt_identity="${4:-}"
  local archive_prevalidated="${5:-0}" context="${6:-folder_restore_source}" plan_name="${7:-folder_restore_plan}"
  local folder_name="$site_guess" abs_path user_dir
  # shellcheck disable=SC2034
  local -A folder_restore_source=(['kind']=file ['tar']="$archive_path" ['identity']="$decrypt_identity")
  # shellcheck disable=SC2034
  local -A folder_restore_plan=()
  local -n folder_source_ref="$context" folder_plan_ref="$plan_name"
  local -a extract_args=()

  if [[ "$mode" != auto ]]; then
    printf '%s\n%s' "${MSG[archive.folder_prompt]}" "$YELLOW"
    IFS= read -r -e -i "$site_guess" folder_name || folder_name=""
    printf '%s' "$WHITE"
    [[ -n "$folder_name" ]] || { printf '%s\n' "${MSG[common.action_cancelled]}"; return 1; }
    # Прямой запуск из другой папки должен давать тот же результат, что и F2.
    if [[ "$folder_name" != /* ]]; then
      folder_name="$(dirname -- "$archive_path")/$folder_name"
    fi
  fi
  if [[ "$mode" == zip ]]; then
    if ! unzip -tqq "$archive_path"; then
      printf -- "${MSG[archive.invalid_zip]}\n" "$RED${archive_path##*/}$WHITE" >&2
      return 1
    fi
  elif [[ "$archive_prevalidated" -ne 1 ]]; then
    inspect_tar_archive_layout "$archive_path" "$decrypt_identity" "$context" || return 1
  fi
  if [[ -z "${7:-}" ]]; then
    restore_folder_plan "$plan_name" "$folder_name" || return 1
  fi
  restore_folder_check_plan "$plan_name" || return 1
  if [[ "${folder_source_ref['kind']}" == remote ]]; then
    restore_site_check_target "$folder_name" || return 1
  fi
  if [[ "${folder_plan_ref['action']}" == clean ]]; then
    restore_source_protect "$context" "$folder_name" || return 1
    printf -- "${MSG[archive.clearing]}\n" "$YELLOW$folder_name$WHITE"
    if ! clean_directory_contents "$folder_name"; then
      printf -- "${MSG[common.clear_failed]}\n" "$RED$folder_name$WHITE" >&2
      return 1
    fi
  fi
  # Для нового корня задаём 755 независимо от umask окружения age/remote.
  if [[ ! -d "$folder_name" ]]; then
    # Режим 755 нужен только конечному корню восстановления.
    # shellcheck disable=SC2174
    mkdir -p -m 755 -- "$folder_name" || {
      printf -- "${MSG[common.folder_create_failed]}\n" "$RED$folder_name$WHITE" >&2
      return 1
    }
  fi
  printf -- "${MSG[archive.extracting]}\n" "$GREEN$folder_name$WHITE"
  local extract_status=0
  if [[ "$mode" == zip ]]; then
    unzip -o -q "$archive_path" -d "$folder_name" || extract_status=$?
  else
    if [[ "${folder_source_ref['kind']}" == remote ]]; then
      # backup2 сохраняет единственную папку сайта; имя назначения может отличаться.
      extract_args=(--strip-components=1 -C "$folder_name" -- "${folder_source_ref['root']}")
    elif [[ "$ARCHIVE_LAYOUT" == site_plus_sql && -n "$ARCHIVE_SINGLE_ROOT_DIR" ]]; then
      extract_args=(--strip-components=1 -C "$folder_name" -- "$ARCHIVE_SINGLE_ROOT_DIR")
    elif [[ "$ARCHIVE_LAYOUT" == single_dir ]]; then
      extract_args=(--strip-components=1 -C "$folder_name")
    else
      extract_args=(-C "$folder_name")
    fi
    restore_source_tar "$context" -xf "${extract_args[@]}" || extract_status=$?
  fi
  if ((extract_status)); then
    printf -- "${MSG[archive.extract_failed]}\n" "$RED$folder_name$WHITE" >&2
    return 1
  fi
  abs_path="$(realpath -e -- "$folder_name")" || return 1
  if [[ "$abs_path" =~ ^/var/www/([^/]+)/www(/|$) ]]; then
    user_dir="${BASH_REMATCH[1]}"
    if ! chown -R "${user_dir}:${user_dir}" -- "$folder_name"; then
      printf -- "${MSG[common.owner_failed]}\n" "$RED$user_dir$WHITE" "$RED$folder_name$WHITE" >&2
      return 1
    fi
    printf -- "${MSG[archive.owner]}\n" "$YELLOW$user_dir$WHITE"
  fi
  printf -- "${MSG[archive.folder_restored]}\n" "$GREEN$folder_name$WHITE"
}

restore_site_find_config() {
  local name="$1" named_config="/etc/httpd/conf.d/$1.conf" f roots
  RESTORE_SITE_CONF=""
  if [[ -f "$named_config" ]]; then
    RESTORE_SITE_CONF="$named_config"
    if roots="$(rish_read_vhost_document_roots "$name" --inherit "$named_config")" && [[ -n "$roots" ]]; then
      return 0
    fi
  fi
  for f in /etc/httpd/conf.d/*.conf; do
    [[ "$f" != "$named_config" && -f "$f" ]] || continue
    if roots="$(rish_read_vhost_document_roots "$name" --inherit "$f")"; then
      if [[ -n "$roots" ]]; then
        RESTORE_SITE_CONF="$f"
        return 0
      fi
      [[ -n "$RESTORE_SITE_CONF" ]] || RESTORE_SITE_CONF="$f"
    fi
  done
  [[ -n "$RESTORE_SITE_CONF" ]]
}

restore_site_check_config() {
  local conf_file="$1" target="$2" document_root document_roots
  if ! document_roots="$(rish_read_vhost_document_roots "${target##*/}" --inherit "$conf_file")" || [[ -z "$document_roots" ]]; then
    printf -- "${MSG[create_site.unknown_root]}\n" "$YELLOW$conf_file$WHITE"
    return 1
  fi
  while IFS= read -r document_root; do
    if [[ "$document_root" != /* ]]; then
      printf -- "${MSG[archive.root_absolute]}\n" "$YELLOW$conf_file$WHITE"
      return 1
    fi
    document_root="$(realpath -ms -- "$document_root")" || return 1
    if [[ "$document_root" != "$target" && "$document_root" != "$target/"* ]]; then
      printf -- "${MSG[archive.root_mismatch]}\n" "$YELLOW$document_root$WHITE"
      return 1
    fi
  done <<< "$document_roots"
}

restore_site_offer_document_root() (
  local SM_DIRECTORY="$1" SM_FILE_NAME="$2" public_path="$3" new_root
  local RISH_HOME="$SCRIPT_DIR" RISH_LANG=ru

  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || return 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages site_manager || return 1
  source "${SCRIPT_DIR}/scripts/site_manager.sh" || return 1
  if ! site_manager_resolve_context || ((!SM_DELETE_AVAILABLE)) ||
    [[ "$SM_SITE_PATH" != "$SM_DIRECTORY/$SM_FILE_NAME" ]]; then
    return 1
  fi
  new_root="$SM_SITE_PATH/${public_path##*/}"
  [[ ! -L "$new_root" && "$(realpath -e -- "$new_root")" == "$public_path" ]] || return 1

  site_manager_commit_document_root /etc/httpd/conf.d "$new_root" select
)

restore_site_find_sql_file() {
  local base="${1%.tar.gz}" decrypt_identity="$2" selected_sql="$3"

  # При запуске из меню SQL используем выбранный дамп, даже если рядом есть второй.
  if [[ -n "$selected_sql" || -n "$decrypt_identity" ]]; then
    [[ -f "$selected_sql" ]] || return 1
    printf '%s\n' "$selected_sql"
  elif [[ -f "${base}.sql" ]]; then
    printf '%s\n' "${base}.sql"
  elif [[ -f "${base}.sql.gz" ]]; then
    printf '%s\n' "${base}.sql.gz"
  else
    return 1
  fi
}

function restore_site() {
  local file="$1" site_guess="$2" site_path="${3:-}" decrypt_identity="${4:-}" selected_sql="${5:-}"
  local context="${6:-site_restore_source}" sql_file target_path target_user target_hint document_root document_roots choice ret
  local skip_create=0 has_database=0 conf_file="" sql_label
  # shellcheck disable=SC2034
  local -A site_restore_source=(['kind']=file ['tar']="$file" ['identity']="$decrypt_identity")
  # shellcheck disable=SC2034
  local -A site_restore_plan=()
  local -n site_source_ref="$context"
  rish_load_messages create_site || return 1
  [[ -n "$site_path" ]] || site_path="$(dirname -- "$file")"

  if [[ "${site_source_ref['kind']}" == remote ]]; then
    target_hint="${site_source_ref['target_hint']:-}"
    if [[ -z "$target_hint" ]]; then
      if [[ "$PWD" =~ ^/var/www/[^/]+/www$ ]]; then
        target_hint="${PWD}/${site_guess}"
      elif [[ "$PWD" =~ ^(/var/www/[^/]+/www/[^/]+)(/|$) ]]; then
        target_hint="${BASH_REMATCH[1]}"
      else
        # Вне каталога сайтов сначала учитываем фактического владельца
        # существующего vhost: он мог отличаться от владельца в бэкапе.
        if restore_site_find_config "$site_guess" &&
          document_roots="$(rish_read_vhost_document_roots "$site_guess" --inherit "$RESTORE_SITE_CONF")"; then
          document_root="${document_roots%%$'\n'*}"
          if [[ "$document_root" =~ ^(/var/www/[^/]+/www/[^/]+)(/|$) ]]; then
            target_path="${BASH_REMATCH[1]}"
            [[ "${target_path##*/}" != "$site_guess" ]] || target_hint="$target_path"
          fi
        fi
        [[ -n "$target_hint" ]] || target_hint="/var/www/${site_source_ref['user']}/www/${site_guess}"
      fi
    fi
    target_path="$(realpath -ms -- "$target_hint")" || return 1
    if ! restore_site_check_target "$target_path"; then
      printf -- "${MSG[archive.open_site]}\n" "${YELLOW}/var/www/USER/www$WHITE"
      return 1
    fi
    site_path="${target_path%/*}"
    site_guess="${target_path##*/}"
    printf -- "${MSG[common.backup_file]}\n" "$GREEN$file$WHITE"
  else
    if [[ "$file" != *.tar.gz && "$file" != *.tar.gz.age ]]; then
      printf -- "${MSG[archive.site_format]}\n" tar.gz tar.gz.age
      return 1
    fi
    site_path="$(realpath -e -- "$site_path")" || return 1
    if sql_file="$(restore_site_find_sql_file "$file" "$decrypt_identity" "$selected_sql")"; then
      site_source_ref['sql']="$sql_file"
      site_source_ref['sql_identity']="$decrypt_identity"
    fi
  fi
  if [[ "${site_source_ref['kind']}" == remote ]]; then
    # Формат backup2 известен: папка сайта в TAR, дамп БД — отдельным потоком.
    # Полное чтение до распаковки привело бы к повторному скачиванию всех частей.
    ARCHIVE_LAYOUT=single_dir
    ARCHIVE_SINGLE_ROOT_DIR="${site_source_ref['root']}"
    ARCHIVE_SQL_ENTRY=""
    site_source_ref['sql_member']=""
  else
    printf -- "${MSG[archive.checking]}\n" "$GREEN${file##*/}$WHITE"
    inspect_tar_archive_layout "$file" "$decrypt_identity" "$context" || return 1
    if [[ -z "${site_source_ref['sql']:-}" && -n "$ARCHIVE_SQL_ENTRY" ]]; then
      site_source_ref['sql_member']="$ARCHIVE_SQL_ENTRY"
    fi
  fi
  sql_label="${site_source_ref['sql']:-${site_source_ref['sql_member']:-}}"
  if [[ -n "$sql_label" ]]; then
    if [[ "${site_source_ref['kind']}" != remote ]]; then
      validate_database_archive "$sql_label" "${site_source_ref['sql_identity']:-}" "$context" || return 1
    fi
    if ! mariadb -N -e 'SELECT 1' >/dev/null; then
      printf '%s\n' "${MSG[common.db_unavailable]}" >&2
      return 1
    fi
    has_database=1
  fi
  target_path="${site_path}/${site_guess}"
  restore_source_protect "$context" "$target_path" || return 1
  if restore_site_find_config "$site_guess"; then
    conf_file="$RESTORE_SITE_CONF"
    printf -- "${MSG[create_site.exists]}\n" "$YELLOW$site_guess$WHITE"
    if restore_site_check_config "$conf_file" "$target_path"; then
      vertical_menu current 2 0 60 default=2 \
        "$(printf -- "${MSG[archive.existing_folder]}" "$site_guess")" "${MSG[archive.new_site_name]}" "${MSG[common.cancel]}"
      choice=$?
      case "$choice" in
        0) skip_create=1 ;;
        1) ;;
        *) return 1 ;;
      esac
    else
      vertical_menu current 2 0 60 default=1 "${MSG[archive.new_site_name]}" "${MSG[common.cancel]}"
      [[ "$?" -eq 0 ]] || return 1
    fi
  fi

  site_name="$site_guess"
  # Один и тот же мастер создания сайта используется для обоих источников.
  # Создание vhost завершается до очистки или распаковки файлов.
  if [[ "$skip_create" -eq 0 ]]; then
    # shellcheck source=create_site.sh
    source "$SCRIPT_DIR/create_site.sh" || return 1
    # Мастер создания сайта инициализирует MSG заново.
    rish_load_messages archive || return 1
    ret=0
    create_site "$site_guess" "$site_path" || ret=$?
    if [[ "$ret" -ne 0 && "$ret" -ne 2 ]]; then
      return 1
    fi
    restore_site_find_config "$site_name" || { printf '%s\n' "${MSG[create_site.restore_aborted]}"; return 1; }
    conf_file="$RESTORE_SITE_CONF"
  fi
  target_path="${site_path}/${site_name}"
  restore_site_check_config "$conf_file" "$target_path" || return 1
  if [[ "${site_source_ref['kind']}" == remote ]]; then
    restore_site_check_target "$target_path" || return 1
  fi
  restore_source_protect "$context" "$target_path" || return 1
  restore_folder_plan site_restore_plan "$target_path" || return 1
  if [[ "$site_path" =~ ^/var/www/([^/]+)/www$ ]]; then
    target_user="${BASH_REMATCH[1]}"
  else
    printf -- "${MSG[archive.site_location]}\n" "${YELLOW}/var/www/USER/www$WHITE" >&2
    return 1
  fi
  if ((has_database)) && ((${#site_name} > 64)); then
    printf -- "${MSG[common.db_name_long]}\n" "$RED$site_name$WHITE" >&2
    return 1
  fi
  local restore_default=1
  printf -- "${MSG[archive.destination]}\n" "$GREEN$target_path$WHITE" "$YELLOW$target_user$WHITE"
  if ((has_database)); then
    if [[ "${site_source_ref['kind']}" == file ]]; then
      restore_default=0
    fi
    printf -- "${MSG[archive.import_target]}\n" "$YELLOW$site_name$WHITE"
  else
    printf '%s\n' "${MSG[archive.files_only]}"
  fi
  printf '%s\n' "${MSG[archive.partial_warning]}"
  vertical_menu current 2 0 60 "default=${restore_default}" "${MSG[archive.start_restore]}" "${MSG[common.cancel]}"
  [[ "$?" -eq 0 ]] || return 1
  restore_site_check_config "$conf_file" "$target_path" || return 1
  if ! restore_folder "$file" "$target_path" auto "$decrypt_identity" 1 "$context" site_restore_plan; then
    return 1
  fi
  if ((has_database)); then
    restore_db_core "$sql_label" "$site_name" 0 "${site_source_ref['sql_identity']:-}" 1 "$context" "$target_user" || return 1
  fi
  local restore_public_folder="" public_folder_result=""
  if [[ -t 0 && -t 1 ]]; then
    public_folder_result=restore_public_folder
  fi
  if ! fix_site_configuration "$site_path" "$site_name" "$public_folder_result"; then
    printf -- "${MSG[joomla_configuration.restore_failed]}\n" "$YELLOW$site_name$WHITE" >&2
    return 1
  fi
  if [[ -n "$restore_public_folder" ]]; then
    ret=0
    restore_site_offer_document_root "$site_path" "$site_name" "$restore_public_folder" || ret=$?
    if ((ret != 0)); then
      if ((has_database)); then
        printf -- "${MSG[common.site_files_db_restored]}\n" "$GREEN$site_name$WHITE"
      else
        printf -- "${MSG[common.site_files_restored]}\n" "$GREEN$site_name$WHITE"
      fi
      if ((ret == 2)); then
        printf '%s\n' "${MSG[common.root_cancelled]}"
      else
        printf '%s\n' "${MSG[common.root_failed]}"
        printf -- "${MSG[joomla_configuration.public_folder]}\n" "$YELLOW$restore_public_folder$WHITE"
        printf '%s\n' "${MSG[joomla_configuration.choose_root]}"
      fi
      return 0
    fi
  fi
  printf -- "${MSG[common.site_restored]}\n" "$GREEN$site_name$WHITE"
}

function restore_db_auto() {
  restore_db_core "$1" "$2" 0 "${3:-}" "${4:-0}"
}

function restore_db_custom() {
  restore_db_core "$1" "$2" 1 "${3:-}" "${4:-0}"
}

function restore_db_core() {
  local file="$1" db_default="$2" allow_edit="$3" decrypt_identity="${4:-}" archive_prevalidated="${5:-0}"
  local context="${6:-db_restore_source}" user_dir="${7:-}" custom_db="$2" filepath grant_name
  # shellcheck disable=SC2034
  local -A db_restore_source=(['kind']=file ['sql']="$file" ['sql_identity']="$decrypt_identity")
  local -a import_cmd=(mariadb)
  if [[ -z "$user_dir" ]]; then
    filepath="$(realpath -e -- "$file")" || return 1
    if [[ "$filepath" =~ ^/var/www/([^/]+)/www/ ]]; then
      user_dir="${BASH_REMATCH[1]}"
    else
      printf -- "${MSG[archive.db_location]}\n" "${YELLOW}/var/www/USER/www$WHITE" >&2
      return 1
    fi
  fi
  if [[ "$allow_edit" -eq 1 ]]; then
    printf '%s\n' "${MSG[archive.db_prompt]}"
    IFS= read -r -e -i "$db_default" custom_db || return 1
  fi
  [[ -n "$custom_db" ]] || { printf '%s\n' "${MSG[common.action_cancelled]}"; return 1; }
  if ((${#custom_db} > 64)); then
    printf -- "${MSG[common.db_name_long]}\n" "$RED$custom_db$WHITE" >&2
    return 1
  fi
  if [[ "$custom_db" == *\`* || "$custom_db" == *\'* || "$custom_db" == *\\* ||
        "$user_dir" == *\'* || "$user_dir" == *\\* ]]; then
    printf '%s\n' "${MSG[archive.db_invalid]}" >&2
    return 1
  fi
  if [[ "$archive_prevalidated" -ne 1 ]]; then
    validate_database_archive "$file" "$decrypt_identity" "$context" || return 1
  fi
  local db_status=0
  rish_database_exists "$custom_db" || db_status=$?
  if ((db_status == 2)); then
    printf -- "${MSG[common.db_check_failed]}\n" "$RED$custom_db$WHITE" >&2
    return 1
  elif ((db_status == 1)); then
    printf -- "${MSG[archive.db_create]}\n" "$YELLOW$custom_db$WHITE"
    vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
    [[ "$?" -eq 0 ]] || { printf '%s\n' "${MSG[common.action_cancelled]}"; return 1; }
    printf -- "${MSG[common.db_creating]}\n" "$GREEN$custom_db$WHITE"
    if ! mariadb -e "CREATE DATABASE \`${custom_db}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then
      printf -- "${MSG[common.db_create_failed]}\n" "$RED$custom_db$WHITE" >&2
      return 1
    fi
  fi
  # В GRANT символы _ и % имеют специальное значение, в имени самой базы — нет.
  grant_name="$(rish_database_grant_name "$custom_db")" || return 1
  printf -- "${MSG[common.db_grant]}\n" "$GREEN$custom_db$WHITE" "$GREEN$user_dir$WHITE"
  if ! mariadb -e "GRANT ALL PRIVILEGES ON \`${grant_name}\`.* TO '${user_dir}'@'localhost';"; then
    printf -- "${MSG[common.db_grant_failed]}\n" "$RED$custom_db$WHITE" "$RED$user_dir$WHITE" >&2
    return 1
  fi
  if ! mariadb -e 'FLUSH PRIVILEGES;'; then
    printf -- "${MSG[common.command_failed]}\n" "${RED}FLUSH PRIVILEGES$WHITE" >&2
    return 1
  fi
  if mariadb --help | grep -q -- '--sandbox'; then
    import_cmd+=(--sandbox)
  fi
  import_cmd+=(-- "$custom_db")
  printf -- "${MSG[common.db_importing]}\n" "$GREEN$custom_db$WHITE" "$GREEN${file##*/}$WHITE"
  if ! (set -o pipefail; restore_source_sql "$context" | (
    # Проверяем непустоту SQL на том же проходе, которым импортируем дамп.
    local first_byte
    IFS= read -r -N 1 first_byte || exit 1
    printf '%s' "$first_byte" || exit 1
    cat
  ) | "${import_cmd[@]}"); then
    printf -- "${MSG[common.db_import_failed]}\n" "$RED$custom_db$WHITE" >&2
    return 1
  fi
  printf -- "${MSG[common.db_imported]}\n" "$GREEN$custom_db$WHITE"
}

unpack_gzip_stream() (
  local file="$1" identity="$2"
  set -o pipefail
  if [[ -n "$identity" ]]; then
    age -d -i "$identity" "$file" | gzip -dc
  else
    gzip -dc -- "$file"
  fi
)

AGE_SELECTED_IDENTITY=""
AGE_SELECTED_IDENTITY_TYPE=""
AGE_DECRYPT_ERROR=""

ssh_identity_file_valid() {
  local identity_path="$1"
  local summary

  command -v ssh-keygen >/dev/null 2>&1 || return 1
  summary="$(LC_ALL=C ssh-keygen -lf "$identity_path" 2>/dev/null)" || return 1
  [[ "$summary" == *" (ED25519)" || "$summary" == *" (RSA)" ]]
}

age_identity_file_type() {
  local identity_path="$1"
  local first_line

  [[ -f "$identity_path" && ! -L "$identity_path" ]] || return 1
  IFS= read -r -n 64 first_line < "$identity_path" || return 1
  first_line="${first_line%$'\r'}"
  case "$first_line" in
    "-----BEGIN AGE ENCRYPTED FILE-----")
      printf 'age'
      ;;
    "-----BEGIN OPENSSH PRIVATE KEY-----"|"-----BEGIN RSA PRIVATE KEY-----"|"-----BEGIN PRIVATE KEY-----"|"-----BEGIN ENCRYPTED PRIVATE KEY-----")
      ssh_identity_file_valid "$identity_path" || return 1
      printf 'ssh'
      ;;
    *)
      return 1
      ;;
  esac
}

select_age_identity() {
  local temp_dir="$1" choice identity_choice identity_path identity_type
  local -a identity_files=() identity_types=() identity_labels=()

  AGE_SELECTED_IDENTITY=""
  AGE_SELECTED_IDENTITY_TYPE=""
  printf '\n%s\n' "${MSG[archive.select_identity]}"
  vertical_menu current 2 0 48 \
    "$(printf -- "${MSG[archive.key_file]}" /root)" \
    "${MSG[archive.paste_age]}" "${MSG[archive.paste_ssh]}" "${MSG[common.cancel]}"
  choice=$?

  case "$choice" in
    0)
      if ! command -v ssh-keygen >/dev/null 2>&1; then
        printf -- "${MSG[common.command_missing]}\n" ssh-keygen >&2
      fi
      for identity_path in /root/*; do
        identity_type="$(age_identity_file_type "$identity_path")" || continue
        if [[ "$identity_type" == age && "$identity_path" != *.age ]]; then
          continue
        fi
        identity_files+=("$identity_path")
        identity_types+=("$identity_type")
        if [[ "$identity_type" == ssh ]]; then
          identity_labels+=("[SSH] ${identity_path##*/}")
        else
          identity_labels+=("[age] ${identity_path##*/}")
        fi
      done
      if ((${#identity_files[@]} == 0)); then
        printf -- "${MSG[archive.no_keys]}\n" "${YELLOW}/root$WHITE"
        printf -- "${MSG[archive.copy_key]}\n" /root
        return 2
      fi
      printf '\n%s\n' "${MSG[archive.pick_key]}"
      vertical_menu current 2 12 48 "${identity_labels[@]}" "${MSG[common.cancel]}"
      identity_choice=$?
      if ((identity_choice == 255 || identity_choice >= ${#identity_files[@]})); then
        return 1
      fi
      AGE_SELECTED_IDENTITY="${identity_files[$identity_choice]}"
      AGE_SELECTED_IDENTITY_TYPE="${identity_types[$identity_choice]}"
      ;;
    1|2)
      if ((choice == 1)); then
        identity_type=age
        identity_path="$temp_dir/pasted-identity.age"
      else
        if ! command -v ssh-keygen >/dev/null 2>&1; then
          printf -- "${MSG[common.command_missing]}\n" ssh-keygen >&2
          return 2
        fi
        identity_type=ssh
        identity_path="$temp_dir/pasted-ssh-identity"
      fi
      backup_crypto_read_key "$identity_type" "$identity_path" || return $?
      if [[ "$identity_type" == ssh ]] && ! ssh_identity_file_valid "$identity_path"; then
        printf '%s\n' "${MSG[archive.ssh_unsupported]}" >&2
        return 2
      fi
      AGE_SELECTED_IDENTITY="$identity_path"
      AGE_SELECTED_IDENTITY_TYPE="$identity_type"
      ;;
    *) return 1 ;;
  esac
}

unlock_age_identity() {
  local protected_identity_file="$1"
  local unlocked_identity_file="$2"
  local error_file="${unlocked_identity_file}.age-error"

  AGE_DECRYPT_ERROR=""
  rm -f -- "$unlocked_identity_file" "$error_file"
  if ! age -d -o "$unlocked_identity_file" "$protected_identity_file" 2> "$error_file"; then
    if grep -Fqi -- "incorrect passphrase" "$error_file"; then
      AGE_DECRYPT_ERROR="incorrect_passphrase"
    else
      AGE_DECRYPT_ERROR="identity_unlock_failed"
    fi
    rm -f -- "$unlocked_identity_file" "$error_file"
    return 1
  fi
  rm -f -- "$error_file"
  if ! chmod 600 "$unlocked_identity_file"; then
    rm -f -- "$unlocked_identity_file"
    AGE_DECRYPT_ERROR="identity_unlock_failed"
    return 1
  fi
  return 0
}

prepare_ssh_identity() {
  local source_identity_file="$1"
  local prepared_identity_file="$2"
  local error_file="${prepared_identity_file}.ssh-error"

  AGE_DECRYPT_ERROR=""
  rm -f -- "$prepared_identity_file" "$error_file"
  if ! command -v ssh-keygen >/dev/null 2>&1; then
    AGE_DECRYPT_ERROR="ssh_keygen_missing"
    return 1
  fi
  if ! ssh_identity_file_valid "$source_identity_file"; then
    AGE_DECRYPT_ERROR="ssh_identity_invalid"
    return 1
  fi
  if ! install -m 600 "$source_identity_file" "$prepared_identity_file"; then
    AGE_DECRYPT_ERROR="ssh_identity_prepare_failed"
    return 1
  fi

  if LC_ALL=C ssh-keygen -y -P '' -f "$prepared_identity_file" >/dev/null 2> "$error_file"; then
    rm -f -- "$error_file"
    return 0
  fi

  echo
  printf '%s\n' "${MSG[archive.ssh_protected]}" "${MSG[archive.password_prompt]}" "${MSG[common.passphrase_hidden]}"
  if ! LC_ALL=C ssh-keygen -p -q -N '' -f "$prepared_identity_file" >/dev/null 2> "$error_file"; then
    rm -f -- "$prepared_identity_file" "$error_file"
    AGE_DECRYPT_ERROR="ssh_identity_unlock_failed"
    return 1
  fi
  if ! LC_ALL=C ssh-keygen -y -P '' -f "$prepared_identity_file" >/dev/null 2> "$error_file"; then
    rm -f -- "$prepared_identity_file" "$error_file"
    AGE_DECRYPT_ERROR="ssh_identity_prepare_failed"
    return 1
  fi
  rm -f -- "$error_file"
  if ! chmod 600 "$prepared_identity_file"; then
    rm -f -- "$prepared_identity_file"
    AGE_DECRYPT_ERROR="ssh_identity_prepare_failed"
    return 1
  fi
  return 0
}

prepare_archive_identity() {
  local key_dir="$1" output_file="$2" status=0

  select_age_identity "$key_dir" || status=$?
  if ((status != 0)); then
    if ((status == 1)); then
      printf '%s\n' "${MSG[archive.decrypt_cancelled]}"
    fi
    return 1
  fi
  case "$AGE_SELECTED_IDENTITY_TYPE" in
    age)
      printf '\n%s\n' "${MSG[archive.password_prompt]}" "${MSG[common.passphrase_hidden]}"
      if ! unlock_age_identity "$AGE_SELECTED_IDENTITY" "$output_file"; then
        if [[ "$AGE_DECRYPT_ERROR" == incorrect_passphrase ]]; then
          printf '%s\n' "${MSG[archive.bad_password]}" >&2
        else
          printf '%s\n' "${MSG[archive.unlock_failed]}" >&2
        fi
        return 1
      fi
      ;;
    ssh)
      if ! prepare_ssh_identity "$AGE_SELECTED_IDENTITY" "$output_file"; then
        case "$AGE_DECRYPT_ERROR" in
          ssh_keygen_missing) printf -- "${MSG[common.command_missing]}\n" ssh-keygen >&2 ;;
          ssh_identity_invalid) printf '%s\n' "${MSG[archive.ssh_unsupported]}" >&2 ;;
          *) printf '%s\n' "${MSG[archive.ssh_prepare_failed]}" >&2 ;;
        esac
        return 1
      fi
      ;;
    *)
      printf '%s\n' "${MSG[archive.key_type_failed]}" >&2
      return 1
      ;;
  esac
}

# Оба файла расшифровываем в закрытой папке. Права задаём до переноса на место.
decrypt_age_file() {
  local encrypted_file="$1" identity_file="$2" output_file="$3" error_message="$4"

  printf -- "${MSG[archive.decrypting]}\n" "$GREEN${encrypted_file##*/}$WHITE"
  if ! age -d -i "$identity_file" -o "$output_file" "$encrypted_file" 2>/dev/null; then
    printf -- "$error_message\n" "$RED${encrypted_file##*/}$WHITE" >&2
    return 1
  fi
  if ! chmod 600 "$output_file"; then
    printf -- "${MSG[common.mode_failed]}\n" 600 "$RED${output_file##*/}$WHITE" >&2
    return 1
  fi
}

decrypt_age_archive() (
  local encrypted_file="$1" requested_action="${2:-}"
  local filename="${1##*/}" parent_dir plain_filename plain_file temp_dir="" key_temp_dir=""
  local companion_encrypted="" companion_filename="" companion_plain=""
  local choice identity_file

  if ! backup_crypto_available; then
    printf -- "${MSG[common.command_missing]}\n" age >&2
    return 1
  fi
  parent_dir="$(dirname -- "$encrypted_file")" || return 1
  plain_filename="${filename%.age}"
  if [[ "$plain_filename" != *.gz ]]; then
    printf -- "${MSG[archive.unsupported_name]}\n" "$RED$filename$WHITE" >&2
    return 1
  fi

  if [[ "$filename" == *.tar.gz.age ]]; then
    companion_encrypted="${encrypted_file%.tar.gz.age}.sql.gz.age"
  elif [[ "$filename" == *.sql.gz.age ]]; then
    companion_encrypted="${encrypted_file%.sql.gz.age}.tar.gz.age"
  fi
  if [[ -n "$companion_encrypted" && ! -f "$companion_encrypted" ]]; then
    companion_encrypted=""
  fi

  clear
  printf -- "${MSG[archive.encrypted_file]}\n" "$GREEN$filename$WHITE"
  if [[ -n "$companion_encrypted" ]]; then
    printf -- "${MSG[archive.companion]}\n" "$GREEN${companion_encrypted##*/}$WHITE"
  fi
  echo
  if [[ "$requested_action" == restore_cron ]]; then
    choice=0
  else
    vertical_menu current 2 0 54 "${MSG[archive.open]}" "${MSG[archive.decrypt]}" "${MSG[common.exit]}"
    choice=$?
    if ((choice == 255 || choice == 2)); then
      return 0
    fi
  fi

  umask 077
  trap '[[ -z "$temp_dir" ]] || rm -rf -- "$temp_dir"; [[ -z "$key_temp_dir" ]] || rm -rf -- "$key_temp_dir"' EXIT
  trap 'exit 130' INT
  trap 'exit 129' HUP
  trap 'exit 143' TERM
  key_temp_dir="$(mktemp -d /run/rish-age-key.XXXXXX 2>/dev/null)" || {
    printf -- "${MSG[archive.key_dir_failed]}\n" "${RED}/run$WHITE" >&2
    return 1
  }
  identity_file="$key_temp_dir/unlocked-private-key.txt"
  prepare_archive_identity "$key_temp_dir" "$identity_file" || return 1
  echo

  if ((choice == 0)); then
    printf -- "${MSG[archive.opening]}\n" "$GREEN$filename$WHITE"
    if [[ "$requested_action" == restore_cron ]]; then
      restore_cron "$encrypted_file" "$identity_file"
    else
      extract "$encrypted_file" "$parent_dir" "$identity_file" "$companion_encrypted"
    fi
    return $?
  fi

  plain_file="$parent_dir/$plain_filename"
  if [[ -d "$plain_file" ]]; then
    printf -- "${MSG[common.write_failed]}\n" "$RED$plain_file$WHITE" >&2
    return 1
  fi
  if [[ -n "$companion_encrypted" ]]; then
    companion_filename="${companion_encrypted##*/}"
    companion_filename="${companion_filename%.age}"
    companion_plain="$parent_dir/$companion_filename"
    if [[ -d "$companion_plain" ]]; then
      printf -- "${MSG[common.write_failed]}\n" "$RED$companion_plain$WHITE" >&2
      return 1
    fi
  fi
  if [[ -e "$plain_file" || -L "$plain_file" ]]; then
    printf -- "${MSG[common.file_exists]}\n" "$YELLOW$plain_file$WHITE"
    vertical_menu current 2 0 42 "${MSG[common.cancel]}" "${MSG[common.overwrite]}"
    if [[ "$?" -ne 1 ]]; then
      printf '%s\n' "${MSG[archive.decrypt_cancelled]}"
      return 1
    fi
  fi

  temp_dir="$(mktemp -d -- "$parent_dir/.rish-decrypt.XXXXXX")" || {
    printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2
    return 1
  }
  decrypt_age_file "$encrypted_file" "$identity_file" "$temp_dir/$plain_filename" "${MSG[archive.open_failed]}" || return 1
  if [[ -n "$companion_encrypted" ]]; then
    decrypt_age_file "$companion_encrypted" "$identity_file" "$temp_dir/$companion_filename" "${MSG[archive.companion_failed]}" || return 1
  fi

  if ! mv -fT -- "$temp_dir/$plain_filename" "$plain_file"; then
    printf -- "${MSG[common.write_failed]}\n" "$RED$plain_file$WHITE" >&2
    return 1
  fi
  printf -- "${MSG[archive.decrypted]}\n" "$GREEN$plain_file$WHITE"
  if [[ -n "$companion_plain" ]]; then
    if [[ -e "$companion_plain" || -L "$companion_plain" ]]; then
      printf -- "${MSG[archive.companion_kept]}\n" "$YELLOW$companion_plain$WHITE"
    elif ! mv -fT -- "$temp_dir/$companion_filename" "$companion_plain"; then
      printf -- "${MSG[archive.companion_save_failed]}\n" "$RED$companion_plain$WHITE" >&2
      return 1
    else
      printf -- "${MSG[archive.companion_saved]}\n" "$GREEN$companion_plain$WHITE"
    fi
  fi
  printf '\n%s\n' "${MSG[archive.remove_plain]}"
)

function extract() {
  local file="$1"
  local restore_site_path="${2:-}"
  local decrypt_identity="${3:-}"
  local encrypted_companion="${4:-}"
  local filename logical_filename tar_archive=""
  filename="$(basename "$file")"
  logical_filename="$filename"
  if [[ -n "$decrypt_identity" && "$logical_filename" == *.age ]]; then
    logical_filename="${logical_filename%.age}"
  fi
  local ext="${logical_filename##*.}"
  local base="${logical_filename%.*}"

  # Уточняем расширение
  if [[ "$logical_filename" == *.sql.gz ]]; then
    ext="sql.gz"
    base="${logical_filename%.sql.gz}"
  elif [[ "$logical_filename" == *.tar.gz ]]; then
    ext="tar.gz"
    base="${logical_filename%.tar.gz}"
  elif [[ "$logical_filename" == *.gz ]]; then
    ext="gz"
    base="${logical_filename%.gz}"
  elif [[ "$logical_filename" == *.zip ]]; then
    ext="zip"
    base="${logical_filename%.zip}"
  fi

  # Снимаем только конечную метку времени RISH, сохраняя подчёркивания в имени.
  local db_guess="$base"
  if [[ "$base" =~ ^(.+)_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}(-[0-9]{2}(-[0-9]{9})?)?$ ]]; then
    db_guess="${BASH_REMATCH[1]}"
  fi

  # Список действий
  local options=()
  if is_cron_archive "$logical_filename"; then
    options+=("restore_cron::${MSG[archive.restore_cron]}")
  fi
  if [[ "$ext" == "tar.gz" ]]; then
    local restore_site_label="${MSG[archive.restore_site]}"
    # SQL внутри архива проверяем после выбора восстановления.
    if restore_site_find_sql_file "$file" "$decrypt_identity" "$encrypted_companion" >/dev/null; then
      restore_site_label="${MSG[archive.restore_site_db]}"
    fi
    options+=("restore_site::$(printf -- "$restore_site_label" "$db_guess")")
    options+=("restore_folder::$(printf -- "${MSG[archive.restore_folder]}" "$db_guess")")
  elif [[ "$ext" == "sql.gz" || "$ext" == "sql" ]]; then
    if [[ -n "$decrypt_identity" ]]; then
      if [[ "$encrypted_companion" == *.tar.gz.age && -f "$encrypted_companion" ]]; then
        tar_archive="$encrypted_companion"
      fi
    else
      tar_archive="${file%.sql*}.tar.gz"
    fi
    if [[ -n "$tar_archive" && -f "$tar_archive" ]]; then
      options+=("restore_site_from_sql::$(printf -- "${MSG[archive.restore_site_db]}" "$db_guess")")
    fi
    options+=("restore_db_auto::$(printf -- "${MSG[archive.restore_db]}" "$db_guess")")
    options+=("restore_db_custom::${MSG[archive.restore_custom]}")
    if [[ "$ext" == "sql" ]]; then
      if ! prepare_archive_crypto_for_path "$file"; then
        printf '%s\n' "${MSG[archive.plain_only]}"
      fi
      local file_label
      printf -v file_label -- "${MSG[archive.file]}" "$filename"
      if ((${#ARCHIVE_CRYPTO_POLICIES[@]} > 0)); then
        options+=("archive_file_crypto::$(printf -- "${MSG[archive.encrypted]}" "$file_label")")
      fi
      options+=("archive_file::$file_label")
    fi
    [[ "$ext" == "sql.gz" ]] && options+=("unpack_sql::$(printf -- "${MSG[archive.unpack_sql]}" "$logical_filename")")
  elif [[ "$ext" == "gz" ]]; then
    options+=("unpack_gz::$(printf -- "${MSG[archive.unpack_file]}" "$logical_filename")")
  elif [[ "$ext" == "zip" ]]; then
    options+=("restore_zip_folder::$(printf -- "${MSG[archive.unpack_zip]}" "$filename")")
  fi
  options+=("exit::${MSG[common.exit]}")

  # Отображаемые строки
  local menu_items=()
  for item in "${options[@]}"; do
    menu_items+=("${item#*::}")
  done

  vertical_menu "current" 1 0 40 "${menu_items[@]}"
  local choice=$?

  if [[ $choice -eq 255 || "${options[$choice]%%::*}" == "exit" ]]; then
    printf '%s\n' "${MSG[common.action_cancelled]}"
    return
  fi

  local action="${options[$choice]%%::*}"

  case "$action" in
    restore_cron) restore_cron "$file" "$decrypt_identity" ;;
    restore_folder) restore_folder "$file" "$db_guess" "manual" "$decrypt_identity" ;;
    restore_site) restore_site "$file" "$db_guess" "$restore_site_path" "$decrypt_identity" "$encrypted_companion" ;;
    restore_db_auto) restore_db_auto "$file" "$db_guess" "$decrypt_identity" ;;
    restore_db_custom) restore_db_custom "$file" "$db_guess" "$decrypt_identity" ;;
    archive_file_crypto)
      select_archive_crypto || return 1
      archive_file "$file"
      ;;
    archive_file)
      ARCHIVE_USE_CRYPTO=0
      archive_file "$file"
      ;;
    restore_zip_folder) restore_folder "$file" "$db_guess" zip ;;
    unpack_sql|unpack_gz)
      local out_file
      out_file="$(dirname -- "$file")/${logical_filename%.gz}"
      printf -- "${MSG[archive.unpacking]}\n" "$GREEN$filename$WHITE" "$GREEN${out_file##*/}$WHITE"
      if ! archive_write "$out_file" unpack_gzip_stream "$file" "$decrypt_identity"; then
        printf -- "${MSG[archive.unpack_failed]}\n" "$RED$filename$WHITE" >&2
        return 1
      fi
      printf -- "${MSG[archive.unpacked]}\n" "$GREEN${out_file##*/}$WHITE"
      ;;
    restore_site_from_sql)
      restore_site "$tar_archive" "$db_guess" "$restore_site_path" "$decrypt_identity" "$file"
      ;;
  esac
}

# Удалённый вход подготавливает только источник. Проверка, создание сайта,
# распаковка, владелец, импорт БД и настройка CMS выполняются в restore_site.
restore_remote_site() (
  local remote_name="$1" source_user="$2" date_dir="$3" source_site="$4" snapshot_ts="$5"
  local archive_kind="$6" encrypted="$7" has_sql="$8" target_hint="${9:-}"
  local work_root restore_workdir="" restore_keydir="" identity="" command_name
  local -A remote_restore_source=()
  umask 077
  trap '[[ -z "$restore_workdir" ]] || rm -rf -- "$restore_workdir"; [[ -z "$restore_keydir" ]] || rm -rf -- "$restore_keydir"' EXIT
  trap 'exit 130' INT
  trap 'exit 129' HUP
  trap 'exit 143' TERM
  if [[ "$archive_kind" != full ]]; then
    printf '%s\n' "${MSG[archive.remote_files]}" >&2
    return 1
  fi
  for command_name in rclone tar gzip sha256sum stat df realpath; do
    command -v "$command_name" >/dev/null 2>&1 || {
      printf -- "${MSG[common.command_missing]}\n" "$command_name" >&2
      return 1
    }
  done
  source "${SCRIPT_DIR}/scripts/backup_restore.sh" || return 1
  server="${server:-backup_server}"
  if [[ "${backup_min_free_mib:-}" =~ ^[0-9]{1,7}$ ]]; then
    RISH_RESTORE_RESERVE_BYTES=$((10#$backup_min_free_mib * 1048576))
  fi
  work_root="${DIR_BACKUP:-/tmp}"
  work_root="$(realpath -e -- "$work_root" 2>/dev/null)" || work_root=/tmp
  [[ -d "$work_root" ]] || work_root=/tmp
  restore_workdir="$(mktemp -d -- "${work_root}/.rish-restore.XXXXXXXXXX")" || {
    printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2
    return 1
  }
  printf -- "${MSG[archive.remote_checking]}\n" "$GREEN${source_site}_$snapshot_ts$WHITE"
  rish_restore_prepare_snapshot "$remote_name" "$source_user" "$date_dir" "$source_site" \
    "$snapshot_ts" "$archive_kind" "$encrypted" "$has_sql" "$restore_workdir" || return 1
  if [[ "$encrypted" == 1 ]]; then
    backup_crypto_available || { printf -- "${MSG[common.command_missing]}\n" age >&2; return 1; }
    restore_keydir="$(mktemp -d /run/rish-age-key.XXXXXX)" || {
      printf -- "${MSG[archive.key_dir_failed]}\n" "${RED}/run$WHITE" >&2
      return 1
    }
    identity="$restore_keydir/unlocked-private-key.txt"
    prepare_archive_identity "$restore_keydir" "$identity" || return 1
  fi
  remote_restore_source=(['kind']=remote ['tar']="$RISH_RESTORE_LOGICAL_NAME" ['identity']="$identity"
    ['tar_manifest']="$RISH_RESTORE_TAR_MANIFEST" ['sql_manifest']="$RISH_RESTORE_SQL_MANIFEST"
    ['remote']="$RISH_RESTORE_REMOTE_PATH" ['workdir']="$restore_workdir" ['user']="$source_user" ['root']="$source_site"
    ['target_hint']="$target_hint")
  if [[ -n "$RISH_RESTORE_SQL_MANIFEST" ]]; then
    remote_restore_source['sql']="$RISH_RESTORE_SQL_NAME"
    # shellcheck disable=SC2034
    remote_restore_source['sql_identity']="$identity"
  fi
  restore_site "$RISH_RESTORE_LOGICAL_NAME" "$source_site" "" "$identity" "" remote_restore_source
)

# Если скрипт вызван напрямую — запускаем функцию
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  RISH_LANG=ru
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || exit 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" || exit 1
  rish_load_messages common || exit 1
  rish_load_messages archive || exit 1

  if [[ "${1:-}" == "--no-dereference" ]]; then
    shift
  fi
  if [[ "${1:-}" == --restore-remote ]]; then
    shift
    if [[ "$#" -ne 9 ]]; then
      printf '%s\n' "${MSG[common.parts.invalid_options]}" >&2
      exit 1
    fi
    restore_remote_site "$@"
    exit $?
  fi
  requested_action=""
  if [[ "${1:-}" == "--restore-cron" ]]; then
    requested_action="restore_cron"
    shift
  fi
  if [[ $# -ne 2 || -z "$1" || -z "$2" || "$1" == */* ]]; then
    if [[ "$requested_action" == restore_cron ]]; then
      printf -- "${MSG[archive.cron_usage]}\n" "${0##*/}" >&2
    else
      printf -- "${MSG[archive.usage]}\n" "${0##*/}" >&2
    fi
    exit 1
  fi
  fullpath="$2/$1"

  if [[ "$requested_action" == "restore_cron" ]]; then
    if [[ ! -f "$fullpath" ]]; then
      printf -- "${MSG[common.file_missing]}\n" "$RED$fullpath$WHITE" >&2
      restore_status=1
    else
      if [[ "$1" == *.age ]] && is_cron_archive "${1%.age}"; then
        decrypt_age_archive "$fullpath" "restore_cron"
      else
        restore_cron "$fullpath"
      fi
      restore_status=$?
    fi
    vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
    exit "$restore_status"
  elif [[ -f "$fullpath" ]]; then
    filename="$(basename "$fullpath")"
    case "$filename" in
      *.age)
        decrypt_age_archive "$fullpath"
        ;;
      *.gz|*.sql|*.zip)
        extract "$fullpath"
        ;;
      *)
        archive "$2" "$1"
        ;;
    esac
  else
    archive "$2" "$1"
  fi

  operation_status=$?
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  exit "$operation_status"
fi
