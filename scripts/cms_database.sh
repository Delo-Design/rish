#!/usr/bin/env bash

# Each adapter supplies detect, inspect and update; the database menu is CMS-neutral.
CMS_DATABASE_ADAPTERS=(joomla)
CMS_DATABASE_PATHS=()
CMS_DATABASE_TYPES=()
CMS_DATABASE_PHP_BINS=()
CMS_DATABASE_NAMES=()
CMS_DATABASE_USERS=()
CMS_DATABASE_HOSTS=()
CMS_DATABASE_HASHES=()
CMS_DATABASE_SITE_NAMES=()
CMS_DATABASE_MANUAL_PATHS=()
CMS_DATABASE_MANUAL_NAMES=()
CMS_DATABASE_MANUAL_REASONS=()
CMS_DATABASE_MANUAL_HOSTS=()
CMS_DATABASE_MANUAL_DATABASES=()
CMS_DATABASE_NO_DATABASE_PATHS=()
CMS_DATABASE_NO_DATABASE_NAMES=()
CMS_DATABASE_NO_DATABASE_DATABASES=()
CMS_DATABASE_AFFECTED_DATABASES=()
CMS_DATABASE_WARNINGS=0

source "${RISH_HOME}/php_helpers.sh"
source "${RISH_HOME}/scripts/site_helpers.sh"

cms_database_joomla_detect() {
  local document_root="$1" site_root="${1%/*}" bound_root
  local manifest="administrator/manifests/files/joomla.xml"

  if [[ -f "$document_root/configuration.php" && -f "$document_root/$manifest" ]]; then
    printf '%s\n' "$document_root"
    return 0
  fi

  [[ "$site_root" =~ ^/var/www/[^/]+/www/[^/]+ &&
    -f "$site_root/configuration.php" && -f "$site_root/$manifest" ]] || return 1
  bound_root="$(rish_joomla_root_from_public_directory "$site_root" "$document_root")" || return 1
  [[ "$bound_root" == "$site_root" ]] || return 1
  printf '%s\n' "$site_root"
}

cms_database_joomla_label() {
  printf '%s' "${MSG[cms_database.joomla_update]}"
}

cms_database_joomla_name() {
  printf '%s' 'Joomla'
}

cms_database_joomla_inspect() {
  local config="$1/configuration.php" php_bin="$2" line key value literal checksum
  local property_re="^[[:blank:]]*(public|var)[[:blank:]]+[$](db|user|host)[[:blank:]]*=[[:blank:]]*('([^'\\\\]|\\\\.)*'|\"([^\"\\\\]|\\\\.)*\")[[:blank:]]*;.*$"
  local -A values=()

  [[ -f "$config" && ! -L "$config" && -r "$config" ]] || return 1
  checksum="$(sha256sum < "$config")" || return 1
  "$php_bin" -n -l < "$config" >/dev/null 2>&1 || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ $property_re ]] || continue
    key="${BASH_REMATCH[2]}"
    literal="${BASH_REMATCH[3]}"
    [[ -z "${values[$key]+present}" ]] || return 1
    value="${literal:1:${#literal}-2}"
    if [[ "${literal:0:1}" == "'" ]]; then
      value="${value//\\\'/\'}"
      value="${value//\\\\/\\}"
    else
      [[ "$value" != *\\* && "$value" != *'$'* ]] || return 1
    fi
    [[ -n "$value" && "$value" != *[[:cntrl:]]* ]] || return 1
    values["$key"]="$value"
  done < "$config"
  [[ -n "${values[db]:-}" && -n "${values[user]:-}" && -n "${values[host]:-}" ]] || return 1
  [[ "$(sha256sum < "$config")" == "$checksum" ]] || return 1
  printf '%s\t%s\t%s\t%s\n' "${values[db]}" "${values[user]}" "${values[host]}" "${checksum%% *}"
}

cms_database_joomla_update() (
  local site_path="$1" php_bin="$2" fingerprint="$3" config="$1/configuration.php"
  local password literal line ending matches=0 config_fd temporary="" backup_temporary=""
  local password_re="^([[:blank:]]*(public|var)[[:blank:]]+[$]password[[:blank:]]*=[[:blank:]]*)('([^'\\\\]|\\\\.)*'|\"([^\"\\\\]|\\\\.)*\")([[:blank:]]*;.*)$"

  trap 'rm -f -- "$temporary" "$backup_temporary"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  if IFS= read -r -d '' password || [[ -z "$password" || "$password" == *[[:cntrl:]]* ]]; then
    printf '%s\n' "${MSG[cms_database.password_invalid]}" >&2
    return 1
  fi
  [[ -f "$config" && ! -L "$config" ]] || return 1
  exec {config_fd}< "$config" || return 1
  if ! flock -n "$config_fd"; then
    printf '%s\n' "${MSG[cms_database.config_busy]}" >&2
    return 1
  fi
  if [[ ! "$fingerprint" =~ ^[a-f0-9]{64}$ || "$(sha256sum < "$config")" != "$fingerprint  -" ]]; then
    printf '%s\n' "${MSG[cms_database.config_changed]}" >&2
    return 1
  fi
  temporary="$(mktemp --suffix=.php -- "$site_path/.rish-configuration.XXXXXX")" || return 1
  backup_temporary="$(mktemp --suffix=.php -- "$site_path/.rish-configuration.XXXXXX")" || return 1
  if ! chown --reference="$config" -- "$temporary" "$backup_temporary" ||
    ! chmod 600 -- "$temporary" "$backup_temporary"; then
    printf '%s\n' "${MSG[cms_database.temp_permissions]}" >&2
    return 1
  fi

  literal="${password//\\/\\\\}"
  literal="'${literal//\'/\\\'}'"
  # Copy all other bytes, including CRLF and a missing final newline, unchanged.
  while :; do
    ending=$'\n'
    IFS= read -r line || ending=""
    [[ -n "$line$ending" ]] || break
    if [[ "$line" =~ $password_re ]]; then
      matches=$((matches + 1))
      line="${BASH_REMATCH[1]}${literal}${BASH_REMATCH[6]}"
    fi
    if ! printf '%s%s' "$line" "$ending"; then
      printf '%s\n' "${MSG[cms_database.temp_write_failed]}" >&2
      return 1
    fi
    [[ -n "$ending" ]] || break
  done < "$config" > "$temporary"
  if ((matches != 1)); then
    printf -- "${MSG[cms_database.password_field]}\n" "\$password" >&2
    return 1
  fi
  if ! "$php_bin" -n -l < "$temporary" >/dev/null 2>&1; then
    printf '%s\n' "${MSG[cms_database.syntax_error]}" >&2
    return 1
  fi
  if ! cp -- "$config" "$backup_temporary" ||
    ! chmod 0400 -- "$backup_temporary" ||
    ! chmod --reference="$config" -- "$temporary"; then
    printf '%s\n' "${MSG[cms_database.backup_prepare_failed]}" >&2
    return 1
  fi
  if [[ -e /sys/fs/selinux/enforce ]] &&
    ! chcon --reference="$config" -- "$temporary" "$backup_temporary"; then
    printf '%s\n' "${MSG[cms_database.selinux_failed]}" >&2
    return 1
  fi
  if [[ "$(sha256sum < "$config")" != "$fingerprint  -" ]]; then
    printf '%s\n' "${MSG[cms_database.config_changed]}" >&2
    return 1
  fi
  if ! mv -fT -- "$backup_temporary" "$config.bak.php"; then
    printf '%s\n' "${MSG[cms_database.backup_failed]}" >&2
    return 1
  fi
  backup_temporary=""
  if [[ "$(sha256sum < "$config")" != "$fingerprint  -" ]] || ! mv -fT -- "$temporary" "$config"; then
    printf '%s\n' "${MSG[cms_database.replace_failed]}" >&2
    return 1
  fi
  temporary=""
)

cms_database_has_affected_database() {
  local wanted_database="$1" db_name

  for db_name in "${CMS_DATABASE_AFFECTED_DATABASES[@]}"; do
    [[ "$db_name" == "$wanted_database" ]] && return 0
  done
  return 1
}

cms_database_mapped_database() {
  local wanted_path="$1" mapping_path db_name matched_path="" matched_database="" ambiguous=0
  local mapping_file="${SITE_DATABASES_FILE:-${RISH_HOME}/site_databases}"

  [[ -e "$mapping_file" || -L "$mapping_file" ]] || return 1
  [[ -f "$mapping_file" && -r "$mapping_file" ]] || return 2
  while IFS=';' read -r mapping_path db_name || [[ -n "$mapping_path$db_name" ]]; do
    [[ -n "$mapping_path" && "$mapping_path" != \#* && -n "$db_name" ]] || continue
    mapping_path="$(realpath -e -- "${mapping_path%/}" 2>/dev/null)" || continue
    if [[ "$wanted_path" == "$mapping_path" || "$wanted_path" == "$mapping_path/"* ]]; then
      if ((${#mapping_path} > ${#matched_path})); then
        matched_path="$mapping_path"
        matched_database="$db_name"
        ambiguous=0
      elif [[ "$mapping_path" == "$matched_path" && "$db_name" != "$matched_database" ]]; then
        ambiguous=1
      fi
    fi
  done < "$mapping_file" || return 2
  ((ambiguous == 0)) || return 2
  [[ -n "$matched_path" ]] || return 1
  printf '%s' "$matched_database"
}

cms_database_add_manual_site() {
  CMS_DATABASE_MANUAL_PATHS+=("$1")
  CMS_DATABASE_MANUAL_NAMES+=("$2")
  CMS_DATABASE_MANUAL_REASONS+=("$3")
  CMS_DATABASE_MANUAL_HOSTS+=("${4:-}")
  CMS_DATABASE_MANUAL_DATABASES+=("${5:-}")
  CMS_DATABASE_WARNINGS=$((CMS_DATABASE_WARNINGS + 1))
}

cms_database_print_site() {
  local site_name="$1" site_path="$2" site_name_color=$'\033[1;36m'

  if [[ -n "$site_name" ]]; then
    printf '  %s\n' "$site_name_color$site_name$WHITE"
    printf -- "    ${MSG[common.path]}\n" "$GREEN$site_path$WHITE"
  else
    printf '  %s\n' "$GREEN$site_path$WHITE"
  fi
}

cms_database_print_manual_sites() {
  local i

  printf '%s\n' "$YELLOW${MSG[cms_database.manual_sites]}$WHITE"
  for i in "${!CMS_DATABASE_MANUAL_PATHS[@]}"; do
    cms_database_print_site "${CMS_DATABASE_MANUAL_NAMES[$i]}" "${CMS_DATABASE_MANUAL_PATHS[$i]}"
    if [[ -n "${CMS_DATABASE_MANUAL_DATABASES[$i]:-}" ]]; then
      printf -- "    ${MSG[cms_database.rish_name]}\n" "$GREEN${CMS_DATABASE_MANUAL_DATABASES[$i]}$WHITE"
    fi
    if [[ -n "${CMS_DATABASE_MANUAL_HOSTS[$i]:-}" ]]; then
      printf -- "    ${MSG[cms_database.db_host]}\n" "$GREEN${CMS_DATABASE_MANUAL_HOSTS[$i]}$WHITE"
    fi
    printf -- "    ${MSG[common.reason]}\n" "${CMS_DATABASE_MANUAL_REASONS[$i]}"
  done
}

cms_database_print_sites_without_database() {
  local i

  printf '%s\n' "${MSG[cms_database.no_database]}"
  for i in "${!CMS_DATABASE_NO_DATABASE_PATHS[@]}"; do
    cms_database_print_site "${CMS_DATABASE_NO_DATABASE_NAMES[$i]}" "${CMS_DATABASE_NO_DATABASE_PATHS[$i]}"
    printf -- "    ${MSG[common.db_missing]}\n" "$GREEN${CMS_DATABASE_NO_DATABASE_DATABASES[$i]}$WHITE"
  done
  printf '%s\n' "${MSG[cms_database.check_scope]}"
}

cms_database_find_sites() {
  local wanted_user="$1" affected_databases="${2:-}"
  local conf_file document_roots site_path site_name site_domain config_path php_bin adapter metadata
  local db_name db_user db_host fingerprint candidate detected mapped_database mapping_status site_database database_found
  local local_database_list="" local_database_status=0
  local -A seen=()
  local -A seen_configs=()
  local -A seen_databases=()

  CMS_DATABASE_PATHS=()
  CMS_DATABASE_TYPES=()
  CMS_DATABASE_PHP_BINS=()
  CMS_DATABASE_NAMES=()
  CMS_DATABASE_USERS=()
  CMS_DATABASE_HOSTS=()
  CMS_DATABASE_HASHES=()
  CMS_DATABASE_SITE_NAMES=()
  CMS_DATABASE_MANUAL_PATHS=()
  CMS_DATABASE_MANUAL_NAMES=()
  CMS_DATABASE_MANUAL_REASONS=()
  CMS_DATABASE_MANUAL_HOSTS=()
  CMS_DATABASE_MANUAL_DATABASES=()
  CMS_DATABASE_NO_DATABASE_PATHS=()
  CMS_DATABASE_NO_DATABASE_NAMES=()
  CMS_DATABASE_NO_DATABASE_DATABASES=()
  CMS_DATABASE_AFFECTED_DATABASES=()
  CMS_DATABASE_WARNINGS=0

  while IFS= read -r db_name; do
    [[ -n "$db_name" && -z "${seen_databases[$db_name]:-}" ]] || continue
    CMS_DATABASE_AFFECTED_DATABASES+=("$db_name")
    seen_databases["$db_name"]=1
  done <<< "$affected_databases"

  for conf_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$conf_file" ]] || continue
    site_name="$(awk 'tolower($1) == "servername" {
      name = tolower($2)
      gsub(/^["\047]|["\047]$/, "", name)
      sub(/^[^:]+:\/\//, "", name)
      sub(/:[0-9]+$/, "", name)
      sub(/\.$/, "", name)
      print name
      exit
    }' "$conf_file")"
    document_roots="$(rish_read_vhost_document_roots "$site_name" --inherit "$conf_file")" || document_roots=""
    if [[ -z "$document_roots" ]]; then
      document_roots="$(awk '$1 == "DocumentRoot" { gsub(/^"|"$/, "", $2); print $2; exit }' "$conf_file")"
    fi
    site_path="${document_roots%%$'\n'*}"
    [[ "$site_path" == /* ]] || continue
    site_path="$(realpath -e -- "$site_path" 2>/dev/null)" || continue
    [[ "$site_path" =~ ^/var/www/[^/]+/www/([^/]+)(/|$) && -d "$site_path" ]] || continue
    site_domain="${BASH_REMATCH[1]}"
    [[ -z "${seen[$site_path]:-}" ]] || continue
    seen["$site_path"]=1
    candidate=0
    [[ "$site_path/" == "/var/www/$wanted_user/www/"* ]] && candidate=1
    mapping_status=0
    mapped_database="$(cms_database_mapped_database "$site_path")" || mapping_status=$?
    if ((mapping_status == 0)) && cms_database_has_affected_database "$mapped_database"; then
      candidate=1
    fi
    detected=0

    for adapter in "${CMS_DATABASE_ADAPTERS[@]}"; do
      config_path="$("cms_database_${adapter}_detect" "$site_path")" || continue
      detected=1
      [[ -z "${seen_configs[$config_path]:-}" ]] || break
      php_bin="$(get_site_php_bin "$site_name" 2>/dev/null)" || php_bin=""
      # Отдельный HTTPS-vhost может быть объявлен с ServerName www.<домен>.
      if [[ -z "$php_bin" && "$site_name" != "$site_domain" ]] &&
        validate_site_name "$site_domain" &&
        php_bin="$(get_site_php_bin "$site_domain" 2>/dev/null)"; then
        site_name="$site_domain"
      fi
      if [[ -z "$php_bin" ]]; then
        if ((candidate)); then
          cms_database_add_manual_site "$config_path" "$site_name" \
            "${MSG[cms_database.php_missing]}"
        fi
        break
      fi
      if ! metadata="$("cms_database_${adapter}_inspect" "$config_path" "$php_bin" 2>/dev/null)"; then
        if ((candidate)); then
          cms_database_add_manual_site "$config_path" "$site_name" \
            "${MSG[cms_database.config_unreadable]}"
        fi
        break
      fi
      IFS=$'\t' read -r db_name db_user db_host fingerprint <<< "$metadata"
      if [[ -z "$db_name" || -z "$db_user" || -z "$db_host" || -z "$fingerprint" ]]; then
        if ((candidate)); then
          cms_database_add_manual_site "$config_path" "$site_name" \
            "${MSG[cms_database.settings_unreadable]}"
        fi
        break
      fi
      [[ "$db_user" == "$wanted_user" ]] || continue
      seen_configs["$config_path"]=1
      if [[ "$db_host" != "localhost" ]]; then
        cms_database_add_manual_site "$config_path" "$site_name" \
          "${MSG[cms_database.host_unconfirmed]}" "$db_host"
        break
      fi
      CMS_DATABASE_PATHS+=("$config_path")
      CMS_DATABASE_TYPES+=("$adapter")
      CMS_DATABASE_PHP_BINS+=("$php_bin")
      CMS_DATABASE_NAMES+=("$db_name")
      CMS_DATABASE_USERS+=("$db_user")
      CMS_DATABASE_HOSTS+=("$db_host")
      CMS_DATABASE_HASHES+=("$fingerprint")
      CMS_DATABASE_SITE_NAMES+=("$site_name")
      break
    done
    if ((detected == 0 && candidate)); then
      if ((mapping_status > 1)); then
        cms_database_add_manual_site "$site_path" "$site_name" \
          "${MSG[cms_database.mapping_failed]}"
        continue
      fi
      if ((mapping_status == 0)); then
        site_database="$mapped_database"
      else
        site_database="$site_domain"
      fi
      # A failed query must never turn into an empty list of existing databases.
      if ((local_database_status == 0)); then
        if local_database_list="$(mariadb --batch --raw --skip-column-names \
          -e 'SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA;' 2>/dev/null)"; then
          local_database_status=1
        else
          local_database_status=2
        fi
      fi
      if ((local_database_status == 2)); then
        cms_database_add_manual_site "$site_path" "$site_name" \
          "$(printf -- "${MSG[common.db_check_failed]}" "$site_database")" '' "$site_database"
        continue
      fi
      database_found=0
      while IFS= read -r db_name; do
        if [[ "$db_name" == "$site_database" ]]; then
          database_found=1
          break
        fi
      done <<< "$local_database_list"
      if ((database_found)); then
        cms_database_add_manual_site "$site_path" "$site_name" \
          "${MSG[cms_database.unsupported]}" '' "$site_database"
      else
        CMS_DATABASE_NO_DATABASE_PATHS+=("$site_path")
        CMS_DATABASE_NO_DATABASE_NAMES+=("$site_name")
        CMS_DATABASE_NO_DATABASE_DATABASES+=("$site_database")
      fi
    fi
  done
  return 0
}

cms_database_show_sites() {
  local i adapter

  printf '\n%s\n%s' "${MSG[cms_database.intro]}" "${MSG[cms_database.supported]}"
  for adapter in "${CMS_DATABASE_ADAPTERS[@]}"; do
    printf ' %s' "$GREEN$("cms_database_${adapter}_name")$WHITE"
  done
  printf '\n\n'
  if ((${#CMS_DATABASE_PATHS[@]} == 0)); then
    printf '%s\n' "${MSG[cms_database.no_sites]}"
  else
    printf '%s\n' "${MSG[cms_database.auto_sites]}"
    for i in "${!CMS_DATABASE_PATHS[@]}"; do
      cms_database_print_site "${CMS_DATABASE_SITE_NAMES[$i]}" "${CMS_DATABASE_PATHS[$i]}"
      printf -- "    ${MSG[common.database]}\n" "$GREEN${CMS_DATABASE_NAMES[$i]}$WHITE"
    done
  fi
  if ((${#CMS_DATABASE_MANUAL_PATHS[@]} > 0)); then
    printf '\n'
    cms_database_print_manual_sites
  fi
  if ((${#CMS_DATABASE_NO_DATABASE_PATHS[@]} > 0)); then
    printf '\n'
    cms_database_print_sites_without_database
  fi
  printf '\n%s\n%s\n' "${MSG[cms_database.unsupported_hint]}" "${MSG[cms_database.manual_hint]}"
}

cms_database_offer_updates() {
  local password="$1" adapter i choice label update_error db_name count_color status_label status_color
  local updated=0 skipped=0 failed=0
  local -a indices=()
  local -a updated_indices=() not_updated_indices=() not_updated_reasons=() not_updated_statuses=() missing_databases=()
  local -A successful_databases=()

  for adapter in "${CMS_DATABASE_ADAPTERS[@]}"; do
    indices=()
    for i in "${!CMS_DATABASE_TYPES[@]}"; do
      [[ "${CMS_DATABASE_TYPES[$i]}" == "$adapter" ]] && indices+=("$i")
    done
    ((${#indices[@]} > 0)) || continue
    label="$("cms_database_${adapter}_label")"
    printf -- "\n${MSG[cms_database.update_sites]}\n" "$GREEN$("cms_database_${adapter}_name")$WHITE"
    for i in "${indices[@]}"; do
      cms_database_print_site "${CMS_DATABASE_SITE_NAMES[$i]}" "${CMS_DATABASE_PATHS[$i]}"
    done
    printf '\n'
    vertical_menu "current" 2 0 5 "$label" "${MSG[common.skip]}"
    choice=$?
    for i in "${indices[@]}"; do
      if ((choice != 0)); then
        not_updated_indices+=("$i")
        not_updated_reasons+=("${MSG[cms_database.skip_reason]}")
        not_updated_statuses+=(skipped)
        skipped=$((skipped + 1))
      elif update_error="$(printf '%s' "$password" | "cms_database_${adapter}_update" \
        "${CMS_DATABASE_PATHS[$i]}" "${CMS_DATABASE_PHP_BINS[$i]}" "${CMS_DATABASE_HASHES[$i]}" \
        "${CMS_DATABASE_USERS[$i]}" "${CMS_DATABASE_NAMES[$i]}" "${CMS_DATABASE_HOSTS[$i]}" 2>&1)"; then
        updated_indices+=("$i")
        successful_databases["${CMS_DATABASE_NAMES[$i]}"]=1
        updated=$((updated + 1))
      else
        not_updated_indices+=("$i")
        not_updated_reasons+=("${update_error:-${MSG[cms_database.write_failed]}}")
        not_updated_statuses+=(failed)
        failed=$((failed + 1))
      fi
    done
  done

  printf '\n%s\n' "${MSG[cms_database.updated_sites]}"
  if ((${#updated_indices[@]} == 0)); then
    printf '  %s\n' "${MSG[common.none]}"
  else
    for i in "${updated_indices[@]}"; do
      cms_database_print_site "${CMS_DATABASE_SITE_NAMES[$i]}" "${CMS_DATABASE_PATHS[$i]}"
    done
  fi

  printf '\n%s\n' "${MSG[cms_database.not_updated]}"
  if ((${#not_updated_indices[@]} == 0)); then
    printf '  %s\n' "${MSG[common.none]}"
  else
    for i in "${!not_updated_indices[@]}"; do
      cms_database_print_site "${CMS_DATABASE_SITE_NAMES[${not_updated_indices[$i]}]}" \
        "${CMS_DATABASE_PATHS[${not_updated_indices[$i]}]}"
      if [[ "${not_updated_statuses[$i]}" == failed ]]; then
        status_label="${MSG[common.error]}"
        status_color="$RED"
      else
        status_label="${MSG[cms_database.skipped]}"
        status_color="$YELLOW"
      fi
      printf '    %s: %s\n' "${MSG[common.status]}" "$status_color$status_label$WHITE"
      printf -- "    ${MSG[common.reason]}\n" "${not_updated_reasons[$i]}"
    done
  fi

  if ((${#CMS_DATABASE_MANUAL_PATHS[@]} > 0)); then
    printf '\n'
    cms_database_print_manual_sites
  fi
  if ((${#CMS_DATABASE_NO_DATABASE_PATHS[@]} > 0)); then
    printf '\n'
    cms_database_print_sites_without_database
  fi

  printf '\n%s\n' "${MSG[cms_database.summary]}"
  printf -- "  ${MSG[cms_database.updated_count]}\n" "$GREEN$updated$WHITE"
  count_color="$GREEN"
  ((skipped > 0)) && count_color="$YELLOW"
  printf -- "  ${MSG[cms_database.skipped_count]}\n" "$count_color$skipped$WHITE"
  count_color="$GREEN"
  ((failed > 0)) && count_color="$RED"
  printf -- "  ${MSG[cms_database.failed_count]}\n" "$count_color$failed$WHITE"
  count_color="$GREEN"
  ((${#CMS_DATABASE_MANUAL_PATHS[@]} > 0)) && count_color="$YELLOW"
  printf -- "  ${MSG[cms_database.manual_count]}\n" "$count_color${#CMS_DATABASE_MANUAL_PATHS[@]}$WHITE"
  if ((${#CMS_DATABASE_NO_DATABASE_PATHS[@]} > 0)); then
    printf -- "  ${MSG[cms_database.no_database_count]}\n" "$GREEN${#CMS_DATABASE_NO_DATABASE_PATHS[@]}$WHITE"
  fi

  for db_name in "${CMS_DATABASE_AFFECTED_DATABASES[@]}"; do
    [[ -n "${successful_databases[$db_name]:-}" ]] || missing_databases+=("$db_name")
  done
  printf '\n%s\n' "${MSG[cms_database.missing_updates]}"
  if ((${#missing_databases[@]} == 0)); then
    printf '  %s\n' "${MSG[common.none]}"
  else
    for db_name in "${missing_databases[@]}"; do
      printf '  %s\n' "$GREEN$db_name$WHITE"
    done
  fi

  if ((skipped + failed + ${#CMS_DATABASE_MANUAL_PATHS[@]} + ${#missing_databases[@]} > 0)); then
    printf '\n%s\n' "$YELLOW${MSG[cms_database.manual_required]}$WHITE"
    if ((skipped + failed > 0)); then
      printf '%s\n' "${MSG[cms_database.manual_update]}"
    fi
    if ((${#CMS_DATABASE_MANUAL_PATHS[@]} + ${#missing_databases[@]} > 0)); then
      printf '%s\n' "${MSG[cms_database.check_account]}" "${MSG[cms_database.update_account]}"
    fi
    printf '%s\n' "${MSG[cms_database.access_warning]}"
    return 1
  fi
  return 0
}
