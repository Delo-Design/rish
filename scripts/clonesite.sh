#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2029

RISH_HOME="${RISH_HOME:-/root/rish}"

# shellcheck source=create_site.sh
source "${RISH_HOME}/create_site.sh" || { return 1 2>/dev/null || exit 1; }
rish_load_messages clonesite || { return 1 2>/dev/null || exit 1; }

GREEN="${GREEN:-$'\033[0;32m'}"
RED="${RED:-$'\033[0;31m'}"
WHITE="${WHITE:-$'\033[0m'}"
YELLOW="${YELLOW:-$'\033[0;33m'}"
CURSORUP="${CURSORUP:-$'\033[1A'}"
ERASEUNTILLENDOFLINE="${ERASEUNTILLENDOFLINE:-$'\033[K'}"

CLONE_TMP_DIR=""
CLONE_USE_EXCLUDES=0
CLONE_EXCLUDE_DIRS=()

function cleanup_clone_tmp_dir() {
  if [[ -n "$CLONE_TMP_DIR" && -d "$CLONE_TMP_DIR" ]]; then
    rm -rf "$CLONE_TMP_DIR"
  fi
}

function add_clone_server() {
  clear
  local regex="^[a-zA-Z0-9]+([-\.][a-zA-Z0-9]+)*(\.[a-zA-Z]{2,})?$|^[a-zA-Z0-9]+$"
  local ip_address=""
  local server_name=""

  while true; do
    printf '%s\n' "${MSG[clone.adding]}"
    read -r -e -p "${MSG[clone.address]} " ip_address || return 1
    if [[ -z "$ip_address" ]]; then
      echo -e -n "${WHITE}${CURSORUP}${ERASEUNTILLENDOFLINE}"
      return 1
    fi

    # shellcheck disable=SC2016
    if timeout 5 bash -c ':</dev/tcp/$1/22' _ "$ip_address" 2>/dev/null; then
      printf -- "${MSG[clone.reachable]}\n" "$GREEN$ip_address$WHITE"
      break
    fi

    printf -- "${MSG[clone.unreachable]}\n" "$RED$ip_address$WHITE"
  done

  echo
  printf '%s\n' "${MSG[clone.name_hint]}"
  printf '%s\n' "${MSG[clone.local_name]}"
  printf '%s\n' "${MSG[clone.name_chars]}"
  read -r -e -p "${MSG[clone.name]} " server_name || return 1
  while true; do
    if [[ -z "$server_name" ]]; then
      echo -e -n "${WHITE}${CURSORUP}${ERASEUNTILLENDOFLINE}"
      return 1
    fi
    if [[ "$server_name" =~ $regex ]]; then
      if awk -v name="$server_name" 'tolower($1) == "host" && tolower($2) == tolower(name) { found=1 } END { exit !found }' "$HOME/.ssh/config"; then
        printf -- "${MSG[clone.host_exists]}\n" "$RED$server_name$WHITE"
        read -r -e -p " " server_name || return 1
        continue
      fi
      break
    fi
    printf -- "${MSG[clone.name_invalid]}\n" "$RED$server_name$WHITE"
    read -r -e -p " " server_name || return 1
  done

  local comment
  comment="$(hostname)"
  printf '%s' "${MSG[clone.comment]}$GREEN"
  read -r -e -p " " -i "$comment" comment || { printf '%s\n' "$WHITE"; return 1; }
  printf '%s\n' "$WHITE"

  local key="$HOME/.ssh/${server_name}-key" public_key
  if [[ -e "$key" || -e "$key.pub" ]]; then
    printf -- "${MSG[clone.key_exists]}\n" "$YELLOW$key$WHITE"
    return 1
  fi
  if ! ssh-keygen -q -t ed25519 -C "$comment" -f "$key" -N '' ||
    ! IFS= read -r public_key < "$key.pub" || [[ -z "$public_key" ]]; then
    printf -- "${MSG[clone.key_failed]}\n" "$RED$server_name$WHITE" >&2
    return 1
  fi
  if ! {
    echo
    echo "Host ${server_name}"
    echo "    Hostname ${ip_address}"
    echo "    User root"
    echo "    Compression yes"
    echo "    IdentityFile ~/.ssh/${server_name}-key"
  } >> "$HOME/.ssh/config"; then
    printf -- "${MSG[common.write_failed]}\n" "$RED$HOME/.ssh/config$WHITE" >&2
    return 1
  fi

  printf '%s\n' "${MSG[clone.install_key]}"
  printf "%secho %q >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys%s\n" "$GREEN" "$public_key" "$WHITE"
  printf '%s\n' "${MSG[clone.key_done]}"
}

function select_clone_server() {
  local count choice
  local -a servers=()

  if [[ ! -f "$HOME/.ssh/config" ]] && { ! mkdir -p "$HOME/.ssh" || ! touch "$HOME/.ssh/config"; }; then
    printf -- "${MSG[common.write_failed]}\n" "$RED$HOME/.ssh/config$WHITE" >&2
    return 1
  fi

  while true; do
    mapfile -t servers < <(awk 'tolower($1) == "host" && NF > 1 && $2 != "*" { print $2 }' "$HOME/.ssh/config" | sort)
    count="${#servers[@]}"
    servers+=("${MSG[clone.add_server]}" "${MSG[common.exit]}")

    printf '%s\n' "${MSG[clone.choose_server]}"
    vertical_menu "current" 2 0 40 "${servers[@]}"
    choice=$?
    if (( choice == 255 )); then
      return 1
    fi
    if (( choice < count )); then
      CLONE_SOURCE_HOST="${servers[$choice]}"
      return 0
    fi
    if (( choice == count + 1 )); then
      return 1
    fi
    add_clone_server
  done
}

function check_clone_ssh_access() {
  local host="$1"

  printf -- "${MSG[clone.checking]}\n" "$GREEN$host$WHITE"
  if ssh -q -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=5 "$host" 'exit 0'; then
    return 0
  fi

  printf -- "${MSG[clone.ssh_failed]}\n" "$RED$host$WHITE"
  printf '%s\n' "${MSG[clone.ssh_direct]}"
  return 1
}

function remote_shell_quote() {
  printf '%q' "$1"
}

function format_document_root_label() {
  local document_root="$1"

  if [[ -z "$document_root" ]]; then
    printf '%s' "${MSG[common.site_root]}"
  else
    printf '/%s' "${document_root#/}"
  fi
}

function format_php_label() {
  local php_label="$1"
  local php_full_version="$2"

  if [[ -n "$php_label" && -n "$php_full_version" ]]; then
    printf '%s / %s' "$php_label" "$php_full_version"
  elif [[ -n "$php_label" ]]; then
    printf '%s' "$php_label"
  elif [[ -n "$php_full_version" ]]; then
    printf '%s' "$php_full_version"
  else
    printf '%s' "${MSG[common.unknown]}"
  fi
}

function print_clone_box() {
  local -a box_lines=()

  build_clone_box_lines box_lines "$@"
  printf '%s\n' "${box_lines[@]}"
}

function build_clone_box_lines() {
  local result_var="$1"
  local title="$2"
  shift 2
  # shellcheck disable=SC2034
  local -n result_ref="$result_var"

  local -a lines=() line_widths=()
  local content_width=40
  local title_text=" ${title} "
  local title_len=${#title_text}
  local border_width
  local top_fill_len
  local line visible_line line_width pad_len line_index=0
  local top_fill
  local bottom_fill

  for line in "$@"; do
    visible_line="${line//"$GREEN"/}"
    visible_line="${visible_line//"$WHITE"/}"
    line_width=${#visible_line}
    line_widths+=("$line_width")
    if (( line_width > content_width )); then
      content_width=$line_width
    fi
  done
  if (( title_len > content_width + 2 )); then
    content_width=$((title_len - 2))
  fi

  border_width=$((content_width + 2))
  top_fill_len=$((border_width - title_len))

  printf -v top_fill '%*s' "$top_fill_len" ''
  printf -v bottom_fill '%*s' "$border_width" ''
  lines+=("┌${title_text}${top_fill// /─}┐")

  for line in "$@"; do
    pad_len=$((content_width - line_widths[line_index]))
    printf -v line '│ %s%*s │' "$line" "$pad_len" ''
    lines+=("$line")
    line_index=$((line_index + 1))
  done

  lines+=("└${bottom_fill// /─}┘")
  # shellcheck disable=SC2034
  result_ref=("${lines[@]}")
}

function print_clone_boxes_side_by_side() {
  local -n left_lines_ref="$1"
  local -n right_lines_ref="$2"
  local left_width=${#left_lines_ref[0]}
  local gap="  "
  local arrow="-------->"
  local arrow_space
  local terminal_columns="${COLUMNS:-0}"
  local needed_columns
  local i middle_index connector

  printf -v arrow_space '%*s' "${#arrow}" ''
  needed_columns=$((left_width + ${#gap} + ${#arrow} + ${#gap} + ${#right_lines_ref[0]}))
  if [[ "$terminal_columns" =~ ^[0-9]+$ ]] && (( terminal_columns > 0 && needed_columns > terminal_columns )); then
    printf '%s\n' "${left_lines_ref[@]}"
    echo
    printf '%s\n' "${right_lines_ref[@]}"
    return
  fi

  middle_index=$((${#left_lines_ref[@]} / 2))
  for i in "${!left_lines_ref[@]}"; do
    if (( i == middle_index )); then
      connector="${gap}${arrow}${gap}"
    else
      connector="${gap}${arrow_space}${gap}"
    fi
    printf '%s%s%s\n' "${left_lines_ref[$i]}" "$connector" "${right_lines_ref[$i]}"
  done
}

function print_source_summary_box() {
  local -a source_lines=()

  build_source_summary_box_lines source_lines
  printf '%s\n' "${source_lines[@]}"
}

function build_source_summary_box_lines() {
  local result_var="$1"
  local db_label="${MSG[common.none]}"

  if [[ "$CLONE_REMOTE_HAS_DB" == "1" ]]; then
    db_label="$CLONE_REMOTE_SITE"
  fi

  build_clone_box_lines "$result_var" "${MSG[clone.source]}" \
    "$(printf -- "${MSG[common.site]}" "$GREEN$CLONE_REMOTE_SITE$WHITE") ($CLONE_REMOTE_USER)" \
    "DocumentRoot: $(format_document_root_label "$CLONE_REMOTE_DOCUMENT_ROOT_REL")" \
    "PHP: $(format_php_label "$CLONE_REMOTE_PHP_VERSION" "$CLONE_REMOTE_PHP_FULL_VERSION")" \
    "$(printf -- "${MSG[common.database]}" "$db_label")"
}

function print_target_summary_box() {
  local php_label="$1"
  local php_full_version="$2"
  local -a target_lines=()

  build_target_summary_box_lines target_lines "$php_label" "$php_full_version"
  printf '%s\n' "${target_lines[@]}"
}

function build_target_summary_box_lines() {
  local result_var="$1"
  local php_label="$2"
  local php_full_version="$3"

  local db_label="${MSG[common.none]}"
  if [[ "$CLONE_REMOTE_HAS_DB" == 1 ]]; then
    db_label="$CLONE_LOCAL_SITE"
  fi
  build_clone_box_lines "$result_var" "${MSG[clone.target]}" \
    "$(printf -- "${MSG[common.site]}" "$GREEN$CLONE_LOCAL_SITE$WHITE") ($CLONE_LOCAL_USER)" \
    "DocumentRoot: $(format_document_root_label "$CLONE_REMOTE_DOCUMENT_ROOT_REL")" \
    "PHP: $(format_php_label "$php_label" "$php_full_version")" \
    "$(printf -- "${MSG[common.database]}" "$db_label")"
}

function print_target_database_summary_box() {
  local -a target_lines=()

  build_target_database_summary_box_lines target_lines
  printf '%s\n' "${target_lines[@]}"
}

function build_target_database_summary_box_lines() {
  local result_var="$1"

  build_clone_box_lines "$result_var" "${MSG[clone.target]}" \
    "$(printf -- "${MSG[common.site]}" "$GREEN$CLONE_LOCAL_SITE$WHITE") ($CLONE_LOCAL_USER)" \
    "DocumentRoot: -" \
    "PHP: -" \
    "$(printf -- "${MSG[common.database]}" "$CLONE_LOCAL_SITE")"
}

function print_clone_summary_pair() {
  local php_label="$1"
  local php_full_version="$2"
  local mode="${3:-site}"
  # shellcheck disable=SC2034
  local -a source_lines=()
  # shellcheck disable=SC2034
  local -a target_lines=()

  build_source_summary_box_lines source_lines
  if [[ "$mode" == "database" ]]; then
    build_target_database_summary_box_lines target_lines
  else
    build_target_summary_box_lines target_lines "$php_label" "$php_full_version"
  fi
  print_clone_boxes_side_by_side source_lines target_lines
}

function get_local_php_full_version() {
  local php_label="$1"
  local php_bin="/opt/remi/${php_label}/root/usr/bin/php"

  [[ -x "$php_bin" ]] || return 1
  "$php_bin" -r 'echo PHP_VERSION;' 2>/dev/null
}

function get_remote_php_full_version() {
  local host="$1"
  local php_label="$2"

  [[ -n "$php_label" ]] || return 1
  ssh "$host" "php_bin=/opt/remi/$(remote_shell_quote "$php_label")/root/usr/bin/php; [ -x \"\$php_bin\" ] && \"\$php_bin\" -r 'echo PHP_VERSION;'"
}

function select_remote_site() {
  local host="$1"
  local choice
  local max_site_name_length=0
  local site_entry
  local site_name
  local site_padding
  local site_user
  local -a menu_items=()
  local -a sites=()
  local -a site_names=()
  local -a site_users=()

  printf -- "${MSG[clone.list_sites]}\n" "$GREEN$host$WHITE"
  local listing
  if ! listing="$(ssh "$host" 'for site in /var/www/*/www/*; do
      [ -d "$site" ] || continue
      case "$(basename "$site")" in 000-default) continue ;; esac
      user="${site#/var/www/}"
      user="${user%%/*}"
      printf "%s\t%s\n" "$(basename "$site")" "$user"
    done')"; then
    printf -- "${MSG[clone.list_failed]}\n" "$RED$host$WHITE" >&2
    return 1
  fi
  if [[ -z "$listing" ]]; then
    printf -- "${MSG[clone.no_sites]}\n" "$YELLOW$host$WHITE"
    return 1
  fi
  mapfile -t sites < <(sort <<< "$listing")

  for site_entry in "${sites[@]}"; do
    site_name="${site_entry%%$'\t'*}"
    site_user="${site_entry#*$'\t'}"
    site_names+=("$site_name")
    site_users+=("$site_user")
    if (( ${#site_name} > max_site_name_length )); then
      max_site_name_length=${#site_name}
    fi
  done

  for choice in "${!site_names[@]}"; do
    site_name="${site_names[$choice]}"
    site_user="${site_users[$choice]}"
    printf -v site_padding "%*s" "$((max_site_name_length - ${#site_name}))" ""
    menu_items+=("${site_name}${site_padding}  (${site_user})")
  done

  vertical_menu "current" 2 20 40 "${menu_items[@]}"
  choice=$?
  if (( choice == 255 )); then
    return 1
  fi

  CLONE_REMOTE_SITE="${site_names[$choice]}"
  if ! validate_site_name "$CLONE_REMOTE_SITE"; then
    printf -- "${MSG[clone.invalid_folder]}\n" "$RED$CLONE_REMOTE_SITE$WHITE"
    return 1
  fi
  CLONE_REMOTE_USER="${site_users[$choice]}"
  CLONE_REMOTE_SITE_ROOT="/var/www/${CLONE_REMOTE_USER}/www/${CLONE_REMOTE_SITE}"
}

function read_vhost_php_version() {
  grep -oE '/var/opt/remi/php[0-9]{2}/run/php-fpm/' "$1" | grep -oE 'php[0-9]{2}' | head -n 1
}

function inspect_remote_site() {
  local host="$1"
  local site="$2"
  local user="$3"
  local remote_script
  local line value
  local vhost_file=""
  local document_root=""
  local site_root="/var/www/${user}/www/${site}"
  local inspect_output

  remote_script="$(
    declare -f rish_read_vhost_document_roots read_vhost_php_version || exit 1
    cat <<'RISH_REMOTE_CLONE_INSPECT'
site="$1"
user="$2"
site_root="/var/www/${user}/www/${site}"
vhost_file=""
document_root=""
for f in /etc/httpd/conf.d/"${site}".conf /etc/httpd/conf.d/"${site}"-ssl.conf /etc/httpd/conf.d/"${site}"-le-ssl.conf /etc/httpd/conf.d/*.conf; do
  [ -f "$f" ] || continue
  if document_root="$(rish_read_vhost_document_roots "$site" --inherit "$f")"; then
    vhost_file="$f"
    document_root="${document_root%%$'\n'*}"
    break
  fi
done
php_version=""
ssl_files=""
if [ -n "$vhost_file" ]; then
  php_version="$(read_vhost_php_version "$vhost_file")"
  ssl_files="$(awk '$1 ~ /^SSLCertificate(File|KeyFile|ChainFile)$/ { print $2 }' "$vhost_file" | paste -sd "," -)"
fi
has_db=0
if ! db="$(mariadb -N -e "SHOW DATABASES LIKE '${site}'" 2>/dev/null)"; then
  has_db=error
elif [[ "$db" == "$site" ]]; then
  has_db=1
fi
printf "site_root=%s\n" "$site_root"
printf "vhost_file=%s\n" "$vhost_file"
printf "document_root=%s\n" "$document_root"
printf "php_version=%s\n" "$php_version"
printf "has_db=%s\n" "$has_db"
printf "ssl_files=%s\n" "$ssl_files"
RISH_REMOTE_CLONE_INSPECT
  )" || return 1

  CLONE_REMOTE_DOCUMENT_ROOT_REL=""
  CLONE_REMOTE_PHP_VERSION=""
  CLONE_REMOTE_PHP_FULL_VERSION=""
  CLONE_REMOTE_HAS_DB=""
  CLONE_REMOTE_SSL_FILES=""

  if ! inspect_output="$(ssh "$host" "bash -s -- $(remote_shell_quote "$site") $(remote_shell_quote "$user")" <<< "$remote_script")"; then
    printf -- "${MSG[clone.inspect_failed]}\n" "$RED$site$WHITE" "$RED$host$WHITE"
    return 1
  fi

  while IFS= read -r line; do
    [[ "$line" == *=* ]] || continue
    value="${line#*=}"
    case "${line%%=*}" in
      site_root) site_root="$value" ;;
      vhost_file) vhost_file="$value" ;;
      document_root) document_root="$value" ;;
      php_version) CLONE_REMOTE_PHP_VERSION="$value" ;;
      has_db) CLONE_REMOTE_HAS_DB="$value" ;;
      ssl_files) CLONE_REMOTE_SSL_FILES="$value" ;;
    esac
  done <<< "$inspect_output"

  if [[ "$CLONE_REMOTE_HAS_DB" != 1 && "$CLONE_REMOTE_HAS_DB" != 0 ]]; then
    printf -- "${MSG[clone.remote_db_failed]}\n" "$RED$site$WHITE" "$RED$host$WHITE" >&2
    return 1
  fi

  if [[ -z "$vhost_file" ]]; then
    printf -- "${MSG[clone.no_vhost]}\n" "$YELLOW$site$WHITE"
    CLONE_REMOTE_DOCUMENT_ROOT_REL=""
  elif [[ -z "$document_root" ]]; then
    printf -- "${MSG[create_site.unknown_root]}\n" "$RED$vhost_file$WHITE"
    return 1
  elif [[ "$document_root" == "$site_root" ]]; then
    CLONE_REMOTE_DOCUMENT_ROOT_REL=""
  elif [[ "$document_root" == "$site_root/"* ]]; then
    CLONE_REMOTE_DOCUMENT_ROOT_REL="${document_root#"$site_root"/}"
  else
    printf '%s\n' "${MSG[clone.outside]}"
    printf '  %s: %s\n' "${MSG[common.site_root]}" "$YELLOW$site_root$WHITE"
    printf '  DocumentRoot: %s\n' "$RED$document_root$WHITE"
    printf '%s\n' "${MSG[clone.inside_only]}"
    return 1
  fi

  if ! CLONE_REMOTE_DOCUMENT_ROOT_REL="$(normalize_relative_document_root "$CLONE_REMOTE_DOCUMENT_ROOT_REL")"; then
    return 1
  fi

  if [[ -n "$CLONE_REMOTE_PHP_VERSION" ]]; then
    CLONE_REMOTE_PHP_FULL_VERSION="$(get_remote_php_full_version "$host" "$CLONE_REMOTE_PHP_VERSION")"
  fi

  echo
  print_source_summary_box
}

function default_local_site_name() {
  local remote_site="$1"

  if [[ "${LocalServer:-false}" == "true" ]]; then
    if [[ "$remote_site" == *.* ]]; then
      printf '%s.test' "${remote_site%.*}"
    else
      printf '%s.test' "$remote_site"
    fi
  else
    printf '%s' "$remote_site"
  fi
}

function select_local_user() {
  local choice
  local -a users=()

  echo
  printf '%s\n' "${MSG[clone.choose_user]}"
  mapfile -t users < <(find /var/www -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | grep -Ev '^(cgi-bin|html)$' | sort)
  if (( ${#users[@]} == 0 )); then
    printf -- "${MSG[clone.no_users]}\n" "$RED/var/www$WHITE"
    return 1
  fi

  vertical_menu "current" 2 20 40 "${users[@]}"
  choice=$?
  if (( choice == 255 )); then
    return 1
  fi
  CLONE_LOCAL_USER="${users[$choice]}"
}

function confirm_local_site_name() {
  local proposed="$1"
  local site_name="$proposed"

  while true; do
    printf '%s\n%s' "${MSG[clone.confirm_name]}" "$GREEN"
    read -r -e -i "$site_name" site_name || site_name=""
    printf '%s\n' "$WHITE"

    if [[ -z "$site_name" ]]; then
      return 1
    fi
    site_name="${site_name,,}"

    if [[ "$site_name" =~ [А-Яа-яЁё] ]]; then
      local punycode_input

      punycode_input="$(idn2 --quiet "$site_name" 2>/dev/null)"
      if [[ -n "$punycode_input" && "$punycode_input" != "$site_name" ]]; then
        printf '%s  --->  %s\n' "$GREEN$site_name$WHITE" "$GREEN$punycode_input$WHITE"
        site_name="$punycode_input"
      fi
    fi

    if validate_site_name "$site_name"; then
      break
    fi

    printf -- "${MSG[create_site.invalid]}\n" "$RED$site_name$WHITE"
    printf -- "${MSG[clone.retry_name]}\n" "${YELLOW}Enter$WHITE"
  done

  CLONE_LOCAL_SITE="$site_name"
}

function check_clone_target_directory() {
  local directory="$1" first_entry
  if [[ -L "$directory" || ( -e "$directory" && ! -d "$directory" ) ]]; then
    printf -- "${MSG[common.directory_unavailable]}\n" "$RED$directory$WHITE" >&2
    return 1
  fi
  [[ -d "$directory" ]] || return 0
  if ! first_entry="$(find "$directory" -mindepth 1 -print -quit)"; then
    printf -- "${MSG[common.directory_unavailable]}\n" "$RED$directory$WHITE" >&2
    return 1
  fi
  [[ -z "$first_entry" ]] || handle_non_empty_target_site_root "$directory"
}

function handle_non_empty_target_site_root() {
  local site_root="$1"
  local target_action

  printf -- "${MSG[clone.not_empty]}\n" "$YELLOW$site_root$WHITE"
  vertical_menu "current" 2 0 44 \
    "${MSG[clone.clear]}" "${MSG[clone.overwrite]}" "${MSG[common.exit]}"
  target_action=$?

  case "$target_action" in
    0)
      if ! find "$site_root" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; then
        printf -- "${MSG[common.clear_failed]}\n" "$RED$site_root$WHITE"
        return 1
      fi
      CLONE_TARGET_CLEARED=1
      ;;
    1)
      ;;
    *)
      printf '%s\n' "${MSG[clone.stopped]}"
      return 1
      ;;
  esac
}

function get_local_vhost_php_version() {
  local site_name="$1"
  local conf_file="/etc/httpd/conf.d/${site_name}.conf"

  [[ -f "$conf_file" ]] || return 1
  read_vhost_php_version "$conf_file"
}

function check_existing_vhost_php_available() {
  local site_name="$1"
  local php_label
  local php_fpm_bin

  php_label="$(get_local_vhost_php_version "$site_name")"
  if [[ -z "$php_label" ]]; then
    printf -- "${MSG[clone.php_unknown]}\n" "$YELLOW$site_name.conf$WHITE"
    return 1
  fi

  php_fpm_bin="/opt/remi/${php_label}/root/usr/sbin/php-fpm"
  if [[ ! -x "$php_fpm_bin" ]]; then
    printf -- "${MSG[clone.fpm_missing]}\n" "$GREEN$(format_site_name_label "$site_name")$WHITE" "$YELLOW$php_label$WHITE"
    printf -- "${MSG[clone.install_php]}\n" "$YELLOW$php_label$WHITE"
    return 1
  fi
}

function offer_local_self_signed_ssl() {
  local site_name="$1" script="$RISH_HOME/scripts/certs.sh"

  printf '\n'
  # shellcheck source=scripts/certs.sh
  if [[ ! -r "$script" ]] || ! source "$script"; then
    printf -- "${MSG[common.load_failed]}\n" "${RED}$script${WHITE}" >&2
    return 1
  fi

  if ! self_signed_cert_exists_for_site "$site_name"; then
    printf -- "${MSG[certs.clone_question]}\n" "${GREEN}$(format_site_name_label "$site_name")${WHITE}"
    if ! vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
      printf '%s\n' "${MSG[certs.clone_skipped]}"
      return 0
    fi
  fi

  if ! create_self_signed_cert_for_site "$site_name"; then
    printf '%s\n' "${MSG[certs.clone_failed]}" >&2
    return 1
  fi
}

function can_use_existing_target_site() {
  local site_name="$1"
  local site_root="$2"
  local expected_document_root="$3"
  local conf_file="/etc/httpd/conf.d/${site_name}.conf"
  local document_root

  if [[ ! -f "$conf_file" ]]; then
    return 1
  fi

  if ! document_root="$(rish_read_vhost_document_roots "$site_name" --inherit "$conf_file")" || [[ -z "$document_root" ]]; then
    printf -- "${MSG[create_site.unknown_root]}\n" "$RED$conf_file$WHITE"
    return 1
  fi
  document_root="${document_root%%$'\n'*}"

  if [[ "$document_root" != "$expected_document_root" ]]; then
    printf '%s\n' "${MSG[clone.root_mismatch]}"
    printf -- "${MSG[clone.expected]}\n" "$YELLOW$expected_document_root$WHITE"
    printf 'DocumentRoot: %s\n' "$RED$document_root$WHITE"
    return 1
  fi

  check_existing_vhost_php_available "$site_name" || return 1

  check_clone_target_directory "$site_root" || return 1

  if [[ ! -d "$site_root" ]]; then
    printf -- "${MSG[clone.make_root]}\n" "$GREEN$site_root$WHITE"
    if ! mkdir -p "$site_root"; then
      printf -- "${MSG[create_site.folder_failed]}\n" "$RED$site_root$WHITE"
      return 1
    fi
  fi

}

function select_clone_php_version() {
  select_site_php_version CLONE_LOCAL_PHP "$1"
}

function select_clone_php_mode() {
  CLONE_PHP_MODE="ondemand"
  [[ ! -f "/etc/opt/remi/${CLONE_LOCAL_PHP}/php-fpm.d/${CLONE_LOCAL_USER}.conf" ]] || return 0
  select_site_php_mode "$CLONE_LOCAL_USER" CLONE_PHP_MODE
}

function normalize_clone_exclude_dir() {
  local value="$1"

  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  [[ -n "$value" ]] || return 1
  while [[ "$value" == ./* ]]; do
    value="${value#./}"
  done
  if [[ -z "$value" || "$value" == /* || "$value" == *//* || "/$value/" == *"/./"* || "/$value/" == *"/../"* ]]; then
    printf -- "${MSG[clone.invalid_exclude]}\n" "$RED$value$WHITE" >&2
    return 2
  fi
  value="${value%/}"
  if [[ ! "$value" =~ ^[A-Za-z0-9._@+/-]+$ ]]; then
    printf -- "${MSG[clone.bad_chars]}\n" "$RED$value$WHITE" >&2
    printf -- "${MSG[clone.allowed_chars]}\n" "$YELLOW. _ - + @ /$WHITE" >&2
    return 2
  fi

  printf '%s' "$value"
}

function save_clone_archive_exclude() {
  local exclude_input="$1"
  local config_file="${RISH_HOME}/rish_config.sh"
  local exclude_line

  printf -v exclude_line 'ARCHIVE_EXCLUDE=%q' "$exclude_input"

  if [[ -f "$config_file" ]] && grep -q "^ARCHIVE_EXCLUDE=" "$config_file"; then
    sed -i "s|^ARCHIVE_EXCLUDE=.*|${exclude_line}|" "$config_file"
  else
    echo "$exclude_line" >> "$config_file"
  fi
}

function select_clone_exclude_dirs() {
  local default_exclude="${ARCHIVE_EXCLUDE:-}"
  local exclude_input
  local excl
  local normalized
  local -a exclude_arr=()
  local normalized_input
  local invalid_exclude

  while true; do
    printf '%s\n' "${MSG[clone.examples]}"
    printf -- "${MSG[clone.example]}\n" Joomla "${YELLOW}administrator/cache,administrator/logs,cache,tmp$WHITE"
    printf -- "${MSG[clone.example]}\n" "Joomla + YOOtheme" "${YELLOW}administrator/cache,administrator/logs,cache,tmp,templates/yootheme/cache$WHITE"
    printf -- "${MSG[clone.example]}\n" "Joomla + Akeeba" "${YELLOW}administrator/cache,administrator/logs,cache,tmp,administrator/components/com_akeeba/backup$WHITE"
    echo
    printf '%s\n%s' "${MSG[clone.folders]}" "$YELLOW"
    read -r -e -i "$default_exclude" exclude_input || { printf '%s\n' "$WHITE"; return 1; }
    printf '%s\n' "$WHITE"

    CLONE_EXCLUDE_DIRS=()
    invalid_exclude=0
    IFS=',' read -ra exclude_arr <<< "$exclude_input"
    for excl in "${exclude_arr[@]}"; do
      normalized="$(normalize_clone_exclude_dir "$excl")"
      case "$?" in
        0) CLONE_EXCLUDE_DIRS+=("$normalized") ;;
        1) ;;
        *)
          CLONE_EXCLUDE_DIRS=()
          invalid_exclude=1
          break
          ;;
      esac
    done

    if [[ "$invalid_exclude" == "1" ]]; then
      echo
      continue
    fi

    if (( ${#CLONE_EXCLUDE_DIRS[@]} > 0 )); then
      local IFS=','
      normalized_input="${CLONE_EXCLUDE_DIRS[*]}"
      if ! save_clone_archive_exclude "$normalized_input"; then
        printf -- "${MSG[common.write_failed]}\n" "$RED$RISH_HOME/rish_config.sh$WHITE" >&2
        return 1
      fi
      return 0
    fi

    CLONE_USE_EXCLUDES=0
    printf '%s\n' "${MSG[clone.empty_exclude]}"
    return 0
  done
}

function append_remote_args_from_array() {
  local result_var="$1"
  shift
  local -n args_ref="$result_var"
  local arg
  local quoted

  for arg in "$@"; do
    quoted="$(remote_shell_quote "$arg")"
    args_ref+=" ${quoted}"
  done
}

function copy_site_files() {
  local host="$1"
  local remote_site_root="$2"
  local local_site_root="$3"
  local local_user="$4"
  local size_bytes
  local size_mb
  local remote_root_quoted
  local local_site_name
  local remote_du_exclude_args=""
  local remote_tar_exclude_args=""
  local -a du_exclude_args=()
  local -a tar_exclude_args=()
  local -a transfer_status=()
  local remote_tar_status
  local excl

  echo
  local_site_name="$(basename -- "$local_site_root")"
  printf -- "${MSG[clone.copying]}\n" "$GREEN$local_site_name$WHITE"
  remote_root_quoted="$(remote_shell_quote "$remote_site_root")"

  if [[ "${CLONE_USE_EXCLUDES:-0}" == "1" && ${#CLONE_EXCLUDE_DIRS[@]} -gt 0 ]]; then
    printf '%s\n' "${MSG[clone.skipping]}"
    for excl in "${CLONE_EXCLUDE_DIRS[@]}"; do
      printf ' %s\n' "$YELLOW$excl$WHITE"
      du_exclude_args+=("--exclude=${remote_site_root}/${excl}/*")
      du_exclude_args+=("--exclude=${remote_site_root}/${excl}/.*")
      tar_exclude_args+=("--exclude=./${excl}/*")
      tar_exclude_args+=("--exclude=./${excl}/.*")
    done
    echo
    append_remote_args_from_array remote_du_exclude_args "${du_exclude_args[@]}"
    append_remote_args_from_array remote_tar_exclude_args "${tar_exclude_args[@]}"
  fi

  size_bytes="$(ssh "$host" "du -sb${remote_du_exclude_args} ${remote_root_quoted} 2>/dev/null | awk '{print \$1}'")"
  if [[ "$size_bytes" =~ ^[0-9]+$ ]]; then
    size_mb=$(( (size_bytes + 1024 * 1024 - 1) / (1024 * 1024) ))
    printf -- "${MSG[clone.size]}\n" "$YELLOW$size_mb MiB$WHITE"
  else
    printf '%s\n' "${MSG[clone.size_unknown]}"
  fi

  if command -v pv >/dev/null 2>&1 && [[ "$size_bytes" =~ ^[0-9]+$ ]]; then
    if ssh -C "$host" "tar -C ${remote_root_quoted}${remote_tar_exclude_args} -cf - ." | pv -s "$size_bytes" | tar -C "$local_site_root" -xf -; then
      transfer_status=("${PIPESTATUS[@]}")
    else
      transfer_status=("${PIPESTATUS[@]}")
    fi
    remote_tar_status="${transfer_status[0]}"
    if (( (remote_tar_status != 0 && remote_tar_status != 1) || transfer_status[1] != 0 || transfer_status[2] != 0 )); then
      printf '%s\n' "${MSG[clone.transfer_failed]}"
      return 1
    fi
  else
    if ! command -v pv >/dev/null 2>&1; then
      printf -- "${MSG[clone.no_pv]}\n" "${YELLOW}pv$WHITE"
    fi
    printf '%s\n' "${MSG[clone.wait]}"
    if ssh -C "$host" "tar -C ${remote_root_quoted}${remote_tar_exclude_args} -cf - ." | tar -C "$local_site_root" -xf -; then
      transfer_status=("${PIPESTATUS[@]}")
    else
      transfer_status=("${PIPESTATUS[@]}")
    fi
    remote_tar_status="${transfer_status[0]}"
    if (( (remote_tar_status != 0 && remote_tar_status != 1) || transfer_status[1] != 0 )); then
      printf '%s\n' "${MSG[clone.transfer_failed]}"
      return 1
    fi
  fi

  if (( remote_tar_status == 1 )); then
    printf '%s\n' "${MSG[clone.changed]}"
    printf '%s\n' "${MSG[clone.incomplete]}"
  fi

  if ! chown -R "${local_user}:${local_user}" "$local_site_root"; then
    printf -- "${MSG[common.owner_failed]}\n" "$RED$local_user:$local_user$WHITE" "$RED$local_site_root$WHITE"
    return 1
  fi
  printf -- "${MSG[clone.copied]}\n" "$GREEN$local_site_root$WHITE"
}

function clone_database() {
  local host="$1"
  local remote_db="$2"
  local local_db="$3"
  local local_user="$4"
  local dump_file="${CLONE_TMP_DIR}/${remote_db}.sql.gz"
  local remote_dump_command

  echo
  printf -- "${MSG[clone.db_copying]}\n" "$GREEN$remote_db$WHITE" "$YELLOW$host$WHITE" "$GREEN$local_db$WHITE"
  remote_dump_command="mariadb-dump --extended-insert --single-transaction --quick --routines --events --triggers --quote-names --order-by-primary --hex-blob $(remote_shell_quote "$remote_db") | sed -E '1{/999999.*sandbox/d;}; /^[/][*]M?![0-9]+ SET (@OLD_)?NOTE_VERBOSITY[ =]/d' | gzip -c"
  if ! ssh "$host" "bash -o pipefail -c $(remote_shell_quote "$remote_dump_command")" > "$dump_file"; then
    printf -- "${MSG[clone.dump_failed]}\n" "$RED$remote_db$WHITE"
    return 1
  fi
  # Проверяем весь поток до создания базы и выдачи прав.
  if ! (set -o pipefail; gzip -dc -- "$dump_file" | { IFS= read -r -N 1 && cat >/dev/null; }); then
    printf -- "${MSG[common.db_dump_invalid]}\n" "$RED$(basename "$dump_file")$WHITE" >&2
    return 1
  fi

  if ! create_database_for_user "$local_db" "$local_user"; then
    return 1
  fi
  import_database_file "$dump_file" "$local_db"
}

function clone_site_validate_flag() {
  local name="$1"
  local value="$2"

  if [[ "$value" != "0" && "$value" != "1" ]]; then
    printf -- "${MSG[common.invalid_parameter]}\n" "$name" "$RED$value$WHITE"
    return 1
  fi
}

function clone_site_validate_core_params() {
  CLONE_REMOTE_DOCUMENT_ROOT_REL="$(normalize_relative_document_root "${CLONE_REMOTE_DOCUMENT_ROOT_REL:-}")" || return 1

  clone_site_validate_flag "CLONE_COPY_FILES" "${CLONE_COPY_FILES:-1}" || return 1
  clone_site_validate_flag "CLONE_COPY_DB" "${CLONE_COPY_DB:-1}" || return 1
  clone_site_validate_flag "CLONE_REQUIRE_DB" "${CLONE_REQUIRE_DB:-0}" || return 1
  clone_site_validate_flag "CLONE_CREATE_SITE" "${CLONE_CREATE_SITE:-1}" || return 1
  clone_site_validate_flag "CLONE_REUSE_EXISTING_TARGET" "${CLONE_REUSE_EXISTING_TARGET:-1}" || return 1
  clone_site_validate_flag "CLONE_RESTART_PHP_FPM" "${CLONE_RESTART_PHP_FPM:-1}" || return 1
  clone_site_validate_flag "CLONE_UPDATE_HOTLIST" "${CLONE_UPDATE_HOTLIST:-1}" || return 1

  if [[ "${CLONE_COPY_FILES:-1}" == "0" && "${CLONE_COPY_DB:-1}" == "0" ]]; then
    printf -- "${MSG[clone.nothing]}\n" "${RED}CLONE_COPY_FILES=0$WHITE" "${RED}CLONE_COPY_DB=0$WHITE"
    return 1
  fi

  if [[ "${CLONE_COPY_DB:-1}" == "1" ]]; then
    if [[ -z "${CLONE_REMOTE_HAS_DB+x}" || -z "$CLONE_REMOTE_HAS_DB" ]]; then
      printf -- "${MSG[common.parameter_missing]}\n" "${RED}CLONE_REMOTE_HAS_DB$WHITE"
      return 1
    fi
    clone_site_validate_flag "CLONE_REMOTE_HAS_DB" "$CLONE_REMOTE_HAS_DB" || return 1
  fi

  clone_site_validate_flag CLONE_RELOAD_APACHE "${CLONE_RELOAD_APACHE:-1}" || return 1

  if [[ -z "${CLONE_SOURCE_HOST:-}" ]]; then
    printf -- "${MSG[common.parameter_missing]}\n" "${RED}CLONE_SOURCE_HOST$WHITE"
    return 1
  fi

  if ! validate_site_name "${CLONE_REMOTE_SITE:-}"; then
    printf -- "${MSG[clone.invalid_source]}\n" "$RED${CLONE_REMOTE_SITE:-}$WHITE"
    return 1
  fi

  if [[ -z "${CLONE_REMOTE_USER:-}" ]]; then
    printf -- "${MSG[common.parameter_missing]}\n" "${RED}CLONE_REMOTE_USER$WHITE"
    return 1
  fi

  if [[ "${CLONE_COPY_FILES:-1}" == "1" ]]; then
    if [[ -z "${CLONE_REMOTE_SITE_ROOT:-}" ]]; then
      printf -- "${MSG[common.parameter_missing]}\n" "${RED}CLONE_REMOTE_SITE_ROOT$WHITE"
      return 1
    fi
    if [[ "$CLONE_REMOTE_SITE_ROOT" != "/var/www/${CLONE_REMOTE_USER}/www/${CLONE_REMOTE_SITE}" ]]; then
      printf -- "${MSG[clone.invalid_root]}\n" "$RED$CLONE_REMOTE_SITE_ROOT$WHITE"
      printf -- "${MSG[clone.expected]}\n" "$YELLOW/var/www/$CLONE_REMOTE_USER/www/$CLONE_REMOTE_SITE$WHITE"
      return 1
    fi
  fi

  if [[ -z "${CLONE_LOCAL_USER:-}" ]]; then
    printf -- "${MSG[common.parameter_missing]}\n" "${RED}CLONE_LOCAL_USER$WHITE"
    return 1
  fi

  if ! validate_site_name "${CLONE_LOCAL_SITE:-}"; then
    printf -- "${MSG[clone.invalid_target]}\n" "$RED${CLONE_LOCAL_SITE:-}$WHITE"
    return 1
  fi

  if [[ ! -d "/var/www/${CLONE_LOCAL_USER}" ]]; then
    printf -- "${MSG[clone.user_missing]}\n" "$RED$CLONE_LOCAL_USER$WHITE"
    return 1
  fi

  if [[ "${CLONE_PHP_MODE:-ondemand}" != "ondemand" && "${CLONE_PHP_MODE:-ondemand}" != "dynamic" ]]; then
    printf "${MSG[site_php.invalid_mode]}\n" "${RED}${CLONE_PHP_MODE:-ondemand}${WHITE}"
    return 1
  fi
}

function clone_site_check_remote_source() {
  local remote_root_quoted

  check_clone_ssh_access "$CLONE_SOURCE_HOST" || return 1

  if [[ "${CLONE_COPY_FILES:-1}" == "1" ]]; then
    remote_root_quoted="$(remote_shell_quote "$CLONE_REMOTE_SITE_ROOT")"
    if ! ssh "$CLONE_SOURCE_HOST" "[ -d ${remote_root_quoted} ]"; then
      printf -- "${MSG[clone.root_missing]}\n" "$RED$CLONE_SOURCE_HOST$WHITE" "$RED$CLONE_REMOTE_SITE_ROOT$WHITE"
      return 1
    fi
  fi
}

function clone_site_prepare_target() {
  CLONE_LOCAL_PATH="/var/www/${CLONE_LOCAL_USER}/www"
  CLONE_LOCAL_SITE_ROOT="${CLONE_LOCAL_PATH}/${CLONE_LOCAL_SITE}"
  CLONE_EXPECTED_DOCUMENT_ROOT="$CLONE_LOCAL_SITE_ROOT"
  CLONE_USE_EXISTING_TARGET=0
  CLONE_TARGET_PHP_LABEL=""
  CLONE_TARGET_PHP_FULL_VERSION=""

  if [[ -n "$CLONE_REMOTE_DOCUMENT_ROOT_REL" ]]; then
    CLONE_EXPECTED_DOCUMENT_ROOT="${CLONE_LOCAL_SITE_ROOT}/${CLONE_REMOTE_DOCUMENT_ROOT_REL}"
  fi

  if [[ "${CLONE_COPY_FILES:-1}" != "1" ]]; then
    CLONE_TARGET_PREPARED=1
    return 0
  fi

  if [[ -e "/etc/httpd/conf.d/${CLONE_LOCAL_SITE}.conf" ]]; then
    printf -- "${MSG[clone.vhost_exists]}\n" "$YELLOW$CLONE_LOCAL_SITE.conf$WHITE"
    if [[ "${CLONE_REUSE_EXISTING_TARGET:-1}" != "1" ]]; then
      printf '%s\n' "${MSG[clone.reuse_disabled]}"
      return 1
    fi
    if can_use_existing_target_site "$CLONE_LOCAL_SITE" "$CLONE_LOCAL_SITE_ROOT" "$CLONE_EXPECTED_DOCUMENT_ROOT"; then
      CLONE_USE_EXISTING_TARGET=1
      CLONE_TARGET_PHP_LABEL="$(get_local_vhost_php_version "$CLONE_LOCAL_SITE")"
      CLONE_TARGET_PHP_FULL_VERSION="$(get_local_php_full_version "$CLONE_TARGET_PHP_LABEL")"
    else
      return 1
    fi
  elif [[ "${CLONE_CREATE_SITE:-1}" != "1" ]]; then
    printf -- "${MSG[clone.vhost_missing]}\n" "$RED/etc/httpd/conf.d/$CLONE_LOCAL_SITE.conf$WHITE"
    printf '%s\n' "${MSG[clone.creation_disabled]}"
    return 1
  else
    # До возможной очистки папки пользователь ещё может отменить выбор PHP.
    site_php_user "$CLONE_LOCAL_PATH" CLONE_LOCAL_USER || return 1
    if [[ "${1:-}" == interactive ]]; then
      select_clone_php_version "$CLONE_REMOTE_PHP_VERSION" || return 1
      select_clone_php_mode || return 1
    fi
    check_site_php_installation "${CLONE_LOCAL_PHP:-}" || return 1
    check_clone_target_directory "$CLONE_LOCAL_SITE_ROOT" || return 1
  fi

  CLONE_TARGET_PREPARED=1
}

function clone_site_create_or_reuse_target() {
  if [[ "${CLONE_COPY_FILES:-1}" != "1" ]]; then
    return 0
  fi

  CLONE_TARGET_CREATED=0

  if [[ "$CLONE_USE_EXISTING_TARGET" -eq 1 ]]; then
    return 0
  fi

  echo
  printf "${MSG[create_site.creating]}\n" "${GREEN}$(format_site_name_label "$CLONE_LOCAL_SITE")${WHITE}"
  if ! create_site_core "$CLONE_LOCAL_SITE" "$CLONE_LOCAL_PATH" "$CLONE_LOCAL_PHP" "$CLONE_REMOTE_DOCUMENT_ROOT_REL" "$CLONE_PHP_MODE" "$CLONE_RESTART_PHP_FPM" "$CLONE_RELOAD_APACHE" "$CLONE_UPDATE_HOTLIST"; then
    printf -- "${MSG[clone.create_failed]}\n" "$RED$CLONE_LOCAL_SITE$WHITE"
    return 1
  fi
  CLONE_TARGET_CREATED=1
}

function clone_site_core() {
  local rc=0
  local created_tmp_dir=0
  local target_prepared

  : "${CLONE_COPY_FILES:=1}"
  : "${CLONE_COPY_DB:=1}"
  : "${CLONE_REQUIRE_DB:=0}"
  : "${CLONE_CREATE_SITE:=1}"
  : "${CLONE_REUSE_EXISTING_TARGET:=1}"
  : "${CLONE_PHP_MODE:=ondemand}"
  : "${CLONE_RESTART_PHP_FPM:=1}"
  : "${CLONE_RELOAD_APACHE:=1}"
  : "${CLONE_UPDATE_HOTLIST:=1}"
  : "${CLONE_TARGET_PREPARED:=0}"
  if [[ "$CLONE_TARGET_PREPARED" != "1" ]]; then
    CLONE_TARGET_CREATED=0
    CLONE_TARGET_CLEARED=0
  fi

  target_prepared="$CLONE_TARGET_PREPARED"
  CLONE_TARGET_PREPARED=0
  clone_site_validate_flag "CLONE_TARGET_PREPARED" "$target_prepared" || return 1

  clone_site_validate_core_params || return 1
  if [[ "$CLONE_COPY_DB" == 1 && "$CLONE_REMOTE_HAS_DB" != 1 && ( "$CLONE_REQUIRE_DB" == 1 || "$CLONE_COPY_FILES" != 1 ) ]]; then
    printf -- "${MSG[clone.no_db]}\n" "$YELLOW$CLONE_REMOTE_SITE$WHITE" >&2
    return 1
  fi
  clone_site_check_remote_source || return 1

  if [[ "$target_prepared" != "1" ]]; then
    clone_site_prepare_target || return 1
  fi

  if [[ "$CLONE_COPY_DB" == "1" && -z "$CLONE_TMP_DIR" ]]; then
    CLONE_TMP_DIR="$(mktemp -d /tmp/rish-clone.XXXXXX)" || {
      printf '%s\n' "${MSG[common.temp_dir_failed]}"
      CLONE_TARGET_PREPARED=0
      return 1
    }
    created_tmp_dir=1
  fi

  if ! clone_site_create_or_reuse_target; then
    rc=1
  fi

  if [[ "$rc" -eq 0 && "$CLONE_COPY_FILES" == "1" ]]; then
    if ! copy_site_files "$CLONE_SOURCE_HOST" "$CLONE_REMOTE_SITE_ROOT" "$CLONE_LOCAL_SITE_ROOT" "$CLONE_LOCAL_USER"; then
      printf -- "${MSG[clone.copy_failed]}\n" "$YELLOW$CLONE_LOCAL_SITE$WHITE"
      printf -- "${MSG[clone.check_target]}\n" "$YELLOW$CLONE_LOCAL_SITE_ROOT$WHITE" "$YELLOW/etc/httpd/conf.d/$CLONE_LOCAL_SITE.conf$WHITE"
      rc=1
    fi
  fi

  if [[ "$rc" -eq 0 && "$CLONE_COPY_DB" == "1" ]]; then
    if [[ "$CLONE_REMOTE_HAS_DB" == "1" ]]; then
      if ! clone_database "$CLONE_SOURCE_HOST" "$CLONE_REMOTE_SITE" "$CLONE_LOCAL_SITE" "$CLONE_LOCAL_USER"; then
        if [[ "$CLONE_COPY_FILES" == "1" ]]; then
          printf '%s\n' "${MSG[clone.partial]}"
        fi
        rc=1
      fi
    else
      printf -- "${MSG[clone.files_only]}\n" "$YELLOW$CLONE_REMOTE_SITE$WHITE"
    fi
  fi

  if [[ "$rc" -eq 0 && "$CLONE_COPY_FILES" == "1" ]]; then
    if ! fix_site_configuration "$CLONE_LOCAL_PATH" "$CLONE_LOCAL_SITE"; then
      printf -- "${MSG[joomla_configuration.clone_failed]}\n" "$YELLOW$CLONE_LOCAL_SITE$WHITE" >&2
      rc=1
    elif [[ "${LocalServer:-false}" == "true" ]]; then
      offer_local_self_signed_ssl "$CLONE_LOCAL_SITE" || rc=1
    elif [[ -n "$CLONE_REMOTE_SSL_FILES" ]]; then
      echo
      printf '%s\n' "${MSG[clone.ssl_skipped]}"
    fi
  fi

  if [[ "$created_tmp_dir" -eq 1 ]]; then
    cleanup_clone_tmp_dir
    CLONE_TMP_DIR=""
  fi
  CLONE_TARGET_PREPARED=0

  if [[ "$rc" -eq 0 ]]; then
    echo
    if [[ "$CLONE_COPY_FILES" == "1" ]]; then
      if [[ "$CLONE_TARGET_CREATED" == "1" ]]; then
        printf -- "${MSG[clone.created]}\n" "$GREEN$(format_site_name_label "$CLONE_LOCAL_SITE")$WHITE" "$YELLOW$CLONE_LOCAL_SITE.conf$WHITE"
      elif [[ "$CLONE_USE_EXISTING_TARGET" -eq 1 ]]; then
        printf -- "${MSG[clone.reused]}\n" "$GREEN$(format_site_name_label "$CLONE_LOCAL_SITE")$WHITE" "$YELLOW$CLONE_LOCAL_SITE.conf$WHITE"
      fi
      if [[ "$CLONE_TARGET_CLEARED" == "1" ]]; then
        printf -- "${MSG[clone.cleared]}\n" "$GREEN$(format_site_name_label "$CLONE_LOCAL_SITE")$WHITE"
      fi
      printf -- "${MSG[clone.site_done]}\n" "$GREEN$(format_site_name_label "$CLONE_LOCAL_SITE")$WHITE"
    else
      printf -- "${MSG[clone.db_done]}\n" "$GREEN$CLONE_LOCAL_SITE$WHITE"
    fi
  fi

  return "$rc"
}

# Проверяем назначение до возможной очистки папки сайта.
function confirm_clone_database() {
  local rc=0
  if [[ "$CLONE_REMOTE_HAS_DB" != 1 ]]; then
    return 0
  fi
  if ((${#CLONE_LOCAL_SITE} > 64)); then
    printf -- "${MSG[common.db_name_long]}\n" "$RED$CLONE_LOCAL_SITE$WHITE" >&2
    return 1
  fi
  db_exists "$CLONE_LOCAL_SITE" || rc=$?
  case "$rc" in
    0)
      printf -- "${MSG[clone.db_confirm]}\n" "$YELLOW$CLONE_LOCAL_SITE$WHITE" "$YELLOW$CLONE_LOCAL_USER$WHITE"
      vertical_menu current 2 0 5 "${MSG[common.no]}" "${MSG[common.yes]}" || rc=$?
      if ((rc != 1)); then
        printf '%s\n' "${MSG[common.action_cancelled]}"
        return 1
      fi
      ;;
    1) return 0 ;;
    *)
      printf -- "${MSG[common.db_check_failed]}\n" "$RED$CLONE_LOCAL_SITE$WHITE" >&2
      return 1
      ;;
  esac
}

function clone_site_interactive() {
  local mode="${1:-}"
  local proposed_site
  local target_php_label
  local target_php_full_version

  if [[ "$mode" == "Mysql" ]]; then
    printf '%s\n' "${MSG[clone.db_mode]}"
  fi

  select_clone_server || return 1
  check_clone_ssh_access "$CLONE_SOURCE_HOST" || return 1
  select_remote_site "$CLONE_SOURCE_HOST" || return 1
  inspect_remote_site "$CLONE_SOURCE_HOST" "$CLONE_REMOTE_SITE" "$CLONE_REMOTE_USER" || return 1
  if [[ "$mode" == Mysql && "$CLONE_REMOTE_HAS_DB" != 1 ]]; then
    printf -- "${MSG[clone.no_db]}\n" "$YELLOW$CLONE_REMOTE_SITE$WHITE" >&2
    return 1
  fi
  select_local_user || return 1

  proposed_site="$(default_local_site_name "$CLONE_REMOTE_SITE")"
  confirm_local_site_name "$proposed_site" || return 1
  confirm_clone_database || return 1

  CLONE_COPY_FILES=1
  CLONE_COPY_DB=1
  CLONE_REQUIRE_DB=0
  CLONE_CREATE_SITE=1
  CLONE_REUSE_EXISTING_TARGET=1
  CLONE_RESTART_PHP_FPM=1
  CLONE_RELOAD_APACHE=1
  CLONE_UPDATE_HOTLIST=1
  CLONE_TARGET_PREPARED=0
  CLONE_TARGET_CREATED=0
  CLONE_TARGET_CLEARED=0
  CLONE_USE_EXCLUDES=0
  CLONE_EXCLUDE_DIRS=()

  echo
  if [[ "$mode" == "Mysql" ]]; then
    CLONE_COPY_FILES=0
    CLONE_COPY_DB=1
    CLONE_REQUIRE_DB=1
    CLONE_CREATE_SITE=0
    clone_site_prepare_target || return 1
    clear
    print_clone_summary_pair "" "" "database"
    clone_site_core
    return $?
  fi

  if [[ "$mode" == "Exclude" ]]; then
    CLONE_USE_EXCLUDES=1
    select_clone_exclude_dirs || return 1
  fi

  clone_site_prepare_target interactive || return 1

  if [[ "$CLONE_USE_EXISTING_TARGET" -eq 0 ]]; then
    target_php_label="$CLONE_LOCAL_PHP"
    target_php_full_version="$(get_local_php_full_version "$CLONE_LOCAL_PHP")"
  else
    target_php_label="$CLONE_TARGET_PHP_LABEL"
    target_php_full_version="$CLONE_TARGET_PHP_FULL_VERSION"
  fi

  clear
  print_clone_summary_pair "$target_php_label" "$target_php_full_version"

  clone_site_core
}

function CloneSite() {
  local rc

  clear
  CLONE_TMP_DIR="$(mktemp -d /tmp/rish-clone.XXXXXX)" || {
    printf '%s\n' "${MSG[common.temp_dir_failed]}"
    return 1
  }

  clone_site_interactive "$@"
  rc=$?
  cleanup_clone_tmp_dir
  CLONE_TMP_DIR=""
  return "$rc"
}

function clone_site_menu() {
  local choice rc=0

  clear
  printf '%s\n' "${MSG[clone.menu]}"
  vertical_menu current 2 0 45 "${MSG[clone.full]}" "${MSG[clone.exclude]}" "${MSG[clone.db_only]}" "${MSG[common.exit]}"
  choice=$?
  case "$choice" in
    0) CloneSite || rc=$? ;;
    1) CloneSite "Exclude" || rc=$? ;;
    2) CloneSite "Mysql" || rc=$? ;;
    *) return 0 ;;
  esac
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  clone_site_menu
fi
