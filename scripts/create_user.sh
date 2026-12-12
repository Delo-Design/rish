#!/usr/bin/env bash

# This module is sourced by ri.sh and scripts/user_management.sh.
# shellcheck disable=SC2154
check_user_dirs_exist() {
  local count=0
  local dir
  local name

  for dir in /var/www/*/; do
    [[ -d "$dir" ]] || continue
    name="$(basename "$dir")"
    case "$name" in
    cgi-bin|html)
      continue
      ;;
    *)
      count=$((count + 1))
      ;;
    esac
  done

  ((count > 0))
}

rollback_failed_user_creation() {
  local user="$1"
  local home_existed="$2"
  local user_root_existed="$3"
  local authorized_keys_file_existed="$4"
  local private_group_existed="$5"
  local mariadb_user_created="$6"
  local credentials_created="$7"
  local authorized_keys_file="/etc/ssh/authorized_keys/${user}"
  local group_members
  local rollback_failed=0

  if [[ ! "$user" =~ ^[a-z0-9]+$ ]]; then
    printf '%s\n' "${MSG[create.rollback.invalid]}"
    return 1
  fi

  printf -- "${MSG[create.rollback.start]}\n" "$user"

  if ((credentials_created)); then
    if ! remove_user_credentials "$user"; then
      printf -- "${MSG[create.rollback.credentials]}\n" "${RED}${user}${WHITE}"
      rollback_failed=1
    fi
  fi

  if ((mariadb_user_created)); then
    if ! mariadb -e "DROP USER IF EXISTS '${user}'@'localhost';"; then
      printf -- "${MSG[create.rollback.database]}\n" "${RED}'${user}'@'localhost'${WHITE}"
      rollback_failed=1
    fi
  fi

  if ((!authorized_keys_file_existed)); then
    if ! rm -f -- "$authorized_keys_file"; then
      printf -- "${MSG[create.rollback.keys]}\n" "${RED}${authorized_keys_file}${WHITE}"
      rollback_failed=1
    fi
  fi

  if id "$user" >/dev/null 2>&1; then
    if id -nG apache 2>/dev/null | tr ' ' '\n' | grep -Fxq "$user"; then
      if ! gpasswd -d apache "$user" >/dev/null 2>&1; then
        printf -- "${MSG[create.rollback.membership]}\n" "${RED}apache${WHITE}" "${RED}${user}${WHITE}"
        rollback_failed=1
      fi
    fi

    if ((home_existed)); then
      userdel "$user" >/dev/null 2>&1 || true
    else
      userdel --remove "$user" >/dev/null 2>&1 || true
    fi
    if id "$user" >/dev/null 2>&1; then
      printf -- "${MSG[create.rollback.linux]}\n" "${RED}${user}${WHITE}"
      rollback_failed=1
    fi
  fi

  if ((!private_group_existed)) && getent group "$user" >/dev/null 2>&1; then
    group_members="$(getent group "$user" | awk -F: '{print $4}')"
    if [[ -z "$group_members" ]]; then
      if ! groupdel "$user" >/dev/null 2>&1; then
        printf -- "${MSG[create.rollback.group]}\n" "${RED}${user}${WHITE}"
        rollback_failed=1
      fi
    else
      printf -- "${MSG[create.rollback.group_members]}\n" "${RED}${user}${WHITE}" "$group_members"
      rollback_failed=1
    fi
  fi

  if ((!user_root_existed)); then
    if ! rm -rf -- "/var/www/${user}"; then
      printf -- "${MSG[create.rollback.directory]}\n" "${RED}/var/www/${user}${WHITE}"
      rollback_failed=1
    fi
  fi

  if ! create_hotlist; then
    printf -- "${MSG[create.rollback.hotlist]}\n" "${RED}hotlist${WHITE}"
    rollback_failed=1
  fi

  if ((rollback_failed)); then
    printf -- "${MSG[create.rollback.incomplete]}\n" "${RED}${user}${WHITE}"
    return 1
  fi

  printf -- "${MSG[create.rollback.done]}\n" "${GREEN}${user}${WHITE}"
  return 0
}

fail_user_creation() {
  local stage="$1"
  shift

  printf -- "${MSG[create.failed]}\n" "${RED}${stage}${WHITE}"
  rollback_failed_user_creation "$@" || true
  return 1
}

is_valid_site_email() {
  local email="$1"
  local local_part
  local domain
  local label
  local top_level_domain
  local -a domain_labels=()

  ((${#email} <= 254)) || return 1
  [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || return 1

  local_part="${email%%@*}"
  domain="${email#*@}"
  ((${#local_part} <= 64 && ${#domain} <= 253)) || return 1
  [[ "$local_part" != .* && "$local_part" != *. && "$local_part" != *..* ]] || return 1
  [[ "$domain" == *.* && "$domain" != .* && "$domain" != *. && "$domain" != *..* ]] || return 1

  IFS='.' read -r -a domain_labels <<<"$domain"
  for label in "${domain_labels[@]}"; do
    ((${#label} <= 63)) || return 1
    [[ "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done

  top_level_domain="${domain_labels[${#domain_labels[@]} - 1]}"
  [[ "$top_level_domain" =~ ^([A-Za-z]{2,63}|[Xx][Nn]--[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)$ ]]
}

print_created_user_credentials() {
  local user="$1"
  local sftp_password="$2"
  local database_password="$3"
  local site_login="$4"
  local site_password="$5"
  local credentials_file="$6"
  local terminal_columns="${COLUMNS:-80}"
  local content_width=48
  local framed=1
  local i line label chunk offset label_length padding label_width=0
  # Each row is a label/value pair. Add color only after measuring plain text.
  local -a rows=(
    "${MSG[create.save]}" ""
    "" ""
    "SFTP" ""
    "${MSG[common.login]}" "$user"
    "${MSG[common.password]}" "$sftp_password"
    "" ""
    "MariaDB" ""
    "${MSG[common.host]}" "localhost"
    "${MSG[common.login]}" "$user"
    "${MSG[common.password]}" "$database_password"
    "" ""
    "${MSG[create.administrator]}" ""
    "${MSG[create.email]}" "$site_login"
    "${MSG[common.password]}" "$site_password"
    "" ""
    "${MSG[create.file]}" ""
    "" "$credentials_file"
  )

  if [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
    terminal_columns="$(tput cols 2>/dev/null)" || terminal_columns="${COLUMNS:-80}"
  fi
  [[ "$terminal_columns" =~ ^[1-9][0-9]{0,3}$ ]] || terminal_columns=80

  for ((i = 0; i < ${#rows[@]}; i += 2)); do
    if [[ -n "${rows[i + 1]}" ]] && ((${#rows[i]} > label_width)); then
      label_width=${#rows[i]}
    fi
  done
  for ((i = 0; i < ${#rows[@]}; i += 2)); do
    if [[ -n "${rows[i + 1]}" ]]; then
      label="${rows[i]}"
      if [[ -n "$label" ]]; then
        printf -v padding '%*s' "$((label_width - ${#label} + 1))" ''
        rows[i]="  $label:$padding"
      else
        rows[i]="  "
      fi
    fi
    line="${rows[i]}${rows[i + 1]}"
    if ((${#line} > content_width)); then
      content_width=${#line}
    fi
  done

  # Leave the last terminal column free to avoid automatic line wrapping.
  if ((terminal_columns < 8)); then
    framed=0
    content_width=$((terminal_columns - 1))
    ((content_width > 0)) || content_width=1
  elif ((content_width > terminal_columns - 5)); then
    content_width=$((terminal_columns - 5))
  fi

  if ((framed)); then
    printf '┌'
    repl '─' "$((content_width + 2))"
    printf '┐\n'
  fi

  for ((i = 0; i < ${#rows[@]}; i += 2)); do
    label="${rows[i]}"
    line="${label}${rows[i + 1]}"
    offset=0
    while true; do
      chunk="${line:offset:content_width}"
      label_length=$((${#label} - offset))
      ((label_length >= 0)) || label_length=0
      if ((label_length > ${#chunk})); then
        label_length=${#chunk}
      fi

      if ((framed)); then
        printf '│ '
      fi
      printf '%s' "${chunk:0:label_length}"
      if ((label_length < ${#chunk})); then
        printf '%b%s%b' "$GREEN" "${chunk:label_length}" "$WHITE"
      fi
      if ((framed)); then
        padding=$((content_width - ${#chunk}))
        printf '%*s │\n' "$padding" ''
      else
        printf '\n'
      fi

      offset=$((offset + content_width))
      ((offset < ${#line})) || break
    done
  done

  if ((framed)); then
    printf '└'
    repl '─' "$((content_width + 2))"
    printf '┘\n'
  fi
  printf '\n%s\n' "${MSG[create.sftp]}"
  printf -- "${MSG[create.public_keys]}\n" "${GREEN}/etc/ssh/authorized_keys/${user}${WHITE}"
  return 0
}

CreateUser() {
  local NAME
  local default_username="$1"  # Получаем первый параметр, переданный в функцию
  local credentials_file stage
  local home_existed=0
  local user_root_existed=0
  local authorized_keys_file_existed=0
  local private_group_existed=0
  local mariadb_user_created=0
  local credentials_created=0
  local -a rollback_args=()
  # try to create user

  printf '%s%s\n\n' "$WHITE" "${MSG[create.title]}"
  while true; do
    printf -- "${MSG[create.name_hint]}\n" okna40
    printf '%s%s%s' "$WHITE" "${MSG[create.name_prompt]}" "$GREEN"
    if [[ -z "$default_username" ]]; then
      read -r -e -p " " NAME  # Не задаем значение по умолчанию, если параметр пустой
    else
      read -r -e -p " " -i "$default_username" NAME  # Используем переданный параметр как значение по умолчанию
    fi

    if [[ -z "$NAME" || "$NAME" == "EXIT" || "$NAME" == "exit" ]]; then
      echo -e "${WHITE}"
      if ! check_user_dirs_exist; then
        printf '%s\n' "${MSG[create.first_required]}"
        continue
      fi
      echo -e "${WHITE}"
      return 0
    fi

    NAME="${NAME,,}"
    if [[ ! "$NAME" =~ ^[a-z][a-z0-9]*$ ]]; then
      printf '%s%s\n' "$WHITE" "${MSG[create.invalid_name]}"
      continue
    fi

    if [[ "$NAME" == "html" ]]; then
      printf -- "${WHITE}${MSG[create.reserved]}\n" "${RED}html${WHITE}"
      continue
    fi

    printf -- "${WHITE}${MSG[create.confirm]}\n" "${VIOLET}${NAME}${WHITE}"
    if vertical_menu "current" 2 0 5 "${MSG[common.create]}" "${MSG[create.rename]}"
    then
      if id -u "${NAME}" >/dev/null 2>&1
      then
        printf -- "${WHITE}${MSG[create.exists]}\n" "${LRED}${NAME}${WHITE}"
      else
        break
      fi
    fi
  done

  if  [[ ${NAME} == "EXIT" ]] || [[ ${NAME} == "exit" ]]
  then
    echo -e "${WHITE}"
    return 0
  else
    printf '\n%s%s\n' "$WHITE" "${MSG[create.administrator]}"
  fi
  while true; do
    printf '%b' "$GREEN"
    read -r -e -i "info@${NAME}.com" \
      -p $'\001\033[0m\002'"${MSG[create.email]}: "$'\001\033[0;32m\002' DEFAULTSITEACCOUNT
    printf '%b' "$WHITE"
    if [[ -z "$DEFAULTSITEACCOUNT" ]] || is_valid_site_email "$DEFAULTSITEACCOUNT"; then
      break
    fi

    printf -- "${WHITE}${MSG[create.invalid_email]}\n" "${RED}${DEFAULTSITEACCOUNT}${WHITE}"
    printf -- "${MSG[create.email_hint]}\n" name@example.com
  done

  if id -u "${NAME}" >/dev/null 2>&1
  then
    printf -- "${WHITE}${MSG[create.exists]}\n" "${LRED}${NAME}${WHITE}"
    return 1
  fi

  [[ -e "/home/${NAME}" || -L "/home/${NAME}" ]] && home_existed=1
  [[ -e "/var/www/${NAME}" || -L "/var/www/${NAME}" ]] && user_root_existed=1
  [[ -e "/etc/ssh/authorized_keys/${NAME}" || -L "/etc/ssh/authorized_keys/${NAME}" ]] && authorized_keys_file_existed=1
  getent group "$NAME" >/dev/null 2>&1 && private_group_existed=1
  credentials_file="$(rish_credentials_file "$NAME")" || return 1
  if [[ -e "$credentials_file" || -L "$credentials_file" ]]; then
    printf -- "${MSG[credentials.file_exists]}\n" "${RED}${credentials_file}${WHITE}"
    return 1
  fi
  rollback_args=("$NAME" "$home_existed" "$user_root_existed" \
    "$authorized_keys_file_existed" "$private_group_existed" "$mariadb_user_created" "$credentials_created")

  printf -- "\n${MSG[create.creating]}\n" "${GREEN}${NAME}${WHITE}"
  if ! useradd -s /sbin/nologin "$NAME"; then
    fail_user_creation "${MSG[create.stage.linux]}" "${rollback_args[@]}"
    return 1
  fi

  pass=$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 16 | xargs)
  if ((${#pass} != 16)); then
    fail_user_creation "${MSG[create.stage.sftp_password]}" "${rollback_args[@]}"
    return 1
  fi
  if ! printf '%s:%s\n' "$NAME" "$pass" | chpasswd; then
    fail_user_creation "${MSG[create.stage.set_password]}" "${rollback_args[@]}"
    return 1
  fi

  pass2=$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 16 | xargs)
  if ((${#pass2} != 16)); then
    fail_user_creation "${MSG[create.stage.database_password]}" "${rollback_args[@]}"
    return 1
  fi
  pass3=$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 16 | xargs)
  if ((${#pass3} != 16)); then
    fail_user_creation "${MSG[create.stage.site_password]}" "${rollback_args[@]}"
    return 1
  fi

  if [[ -z ${DEFAULTSITEACCOUNT} ]]
  then
    DEFAULTSITEACCOUNT="info@${NAME}.com"
  fi

  if ! write_user_credentials "$NAME" "$pass" "$pass2" "$DEFAULTSITEACCOUNT" "$pass3"; then
    printf -v stage -- "${MSG[create.stage.credentials]}" "$credentials_file"
    fail_user_creation "$stage" "${rollback_args[@]}"
    return 1
  fi
  credentials_created=1
  rollback_args=("$NAME" "$home_existed" "$user_root_existed" \
    "$authorized_keys_file_existed" "$private_group_existed" "$mariadb_user_created" "$credentials_created")

  if ! usermod -aG sftp "$NAME"; then
    fail_user_creation "${MSG[create.stage.sftp_group]}" "${rollback_args[@]}"
    return 1
  fi
  if ! usermod -aG "$NAME" apache; then
    printf -v stage -- "${MSG[create.stage.apache_group]}" "$NAME"
    fail_user_creation "$stage" "${rollback_args[@]}"
    return 1
  fi

  if ! install -d -m 750 -o root -g "$NAME" "/var/www/${NAME}" ||
    ! install -d -m 755 -o "$NAME" -g "$NAME" "/var/www/${NAME}/www" ||
    ! install -d -m 755 -o "$NAME" -g "$NAME" "/var/www/${NAME}/logs" ||
    ! install -d -m 755 -o "$NAME" -g "$NAME" "/var/www/${NAME}/session" ||
    ! install -d -m 755 -o "$NAME" -g "$NAME" "/var/www/${NAME}/wsdlcache" ||
    ! install -d -m 755 -o "$NAME" -g "$NAME" "/var/www/${NAME}/tmp"; then
    fail_user_creation "${MSG[create.stage.directories]}" "${rollback_args[@]}"
    return 1
  fi

  if ! ensure_sftp_authorized_keys_file "${NAME}"; then
    fail_user_creation "${MSG[create.stage.keys]}" "${rollback_args[@]}"
    return 1
  fi
  # Удаляем конфигурацию php по умолчанию (это файлы типа php74-php.conf)
  find /etc/httpd/conf.d -type f -name 'php[0-9][0-9]-php.conf' -exec rm -f {} +

  if ! create_hotlist; then
    fail_user_creation "${MSG[create.stage.hotlist]}" "${rollback_args[@]}"
    return 1
  fi

  if mariadb  -e "CREATE USER '${NAME}'@'localhost' IDENTIFIED BY '${pass2}';"
  then
    mariadb_user_created=1
  else
    printf -- "${MSG[create.database_error]}\n" "${RED}${NAME}${WHITE}"
    fail_user_creation "${MSG[create.stage.database]}" "${rollback_args[@]}"
    return 1
  fi

  printf -- "\n${MSG[create.created]}\n\n" "${GREEN}${NAME}${WHITE}"
  print_created_user_credentials "$NAME" "$pass" "$pass2" "$DEFAULTSITEACCOUNT" "$pass3" "$credentials_file"

  return 0
}
