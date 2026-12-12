#!/usr/bin/env bash
# shellcheck disable=SC2155

function describe_site_certificate_file() {
  local certificate="$1"
  local letsencrypt_live="/etc/letsencrypt/live"
  local selectel_storage="/etc/pki/tls/rish/selectel"
  local identity

  if [[ ! -f "$certificate" ]]; then
    printf 'certificate\tmissing\n'
  elif [[ "${certificate%/*/*}" == "$letsencrypt_live" &&
      ( "${certificate##*/}" == fullchain.pem || "${certificate##*/}" == cert.pem ) ]]; then
    printf 'certificate\tletsencrypt\n'
  elif [[ "$certificate" == "$selectel_storage/"* ]]; then
    printf 'certificate\tselectel\n'
  elif ! { identity=$(timeout -s KILL 2s openssl x509 -in "$certificate" -noout \
      -subject -issuer -nameopt sep_multiline,utf8); } 2>/dev/null; then
    printf 'certificate\tunreadable\n'
  else
    awk '
      /^(subject|issuer)=/ {
        key = substr($0, 1, index($0, "=") - 1)
        names[key] = substr($0, length(key) + 2)
        next
      }
      /^[ \t]/ && key != "" {
        names[key] = names[key] "\n" $0
        if (key == "issuer") {
          if (sub(/^[ \t]*O[ \t]*=[ \t]*/, "")) organization = $0
          else if (sub(/^[ \t]*CN[ \t]*=[ \t]*/, "")) common_name = $0
        }
        next
      }
      { key = "" }
      END {
        if (names["issuer"] == "") print "certificate\tunknown_issuer"
        else if (names["issuer"] == names["subject"]) print "certificate\tself_signed"
        else if (organization != "") print "certificate\tissuer\t" organization
        else if (common_name != "") print "certificate\tissuer\t" common_name
        else print "certificate\tunknown_issuer"
      }
    ' <<< "$identity"
  fi
}

function describe_site_apache_records() {
  local site="${1,,}" server_root="/etc/httpd"
  local config records row
  local -a configs=() other_configs=()

  mapfile -d '' -t configs < <(
    LC_ALL=C
    shopt -s dotglob
    # Keep the primary configuration first, then the remaining names in byte order.
    for config in "$server_root"/conf.d/*.conf; do
      [[ -f "$config" && -r "$config" ]] || continue
      if [[ "${config##*/}" == "$site.conf" ]]; then
        printf '%s\0' "$config"
      else
        other_configs+=("$config")
      fi
    done
    if ((${#other_configs[@]})); then
      printf '%s\0' "${other_configs[@]}"
    fi
  )
  ((${#configs[@]})) || return 0

  records=$(awk -v site="$site" -v server_root="$server_root" '
    # Split directive arguments, keeping quoted paths and stopping at unquoted comments.
    function read_arguments(text, values,    i, ch, quote, word, started, count) {
      count = 0
      for (i = 1; i <= length(text); i++) {
        ch = substr(text, i, 1)
        if (ch == quote) {
          quote = ""
        } else if (ch == "\\" && quote != "\047") {
          if (++i > length(text)) return 0
          ch = substr(text, i, 1)
          if (quote == "\"" && ch != "\"" && ch != "\\") word = word "\\"
          word = word ch
          started = 1
        } else if (quote != "") {
          word = word ch
        } else if (ch == "\"" || ch == "\047") {
          quote = ch
          started = 1
        } else if (ch == "#") {
          break
        } else if (ch == " " || ch == "\t") {
          if (started) values[++count] = word
          word = ""
          started = 0
        } else {
          word = word ch
          started = 1
        }
      }
      if (quote != "") return 0
      if (started) values[++count] = word
      return count
    }

    function domain_key(name) {
      sub(/\.+$/, "", name)
      return tolower(name)
    }

    function queue_certificate(path,    parts, length_parts, i, root, relative_path) {
      if (path !~ /^\//) path = server_root "/" path
      root = (path ~ /^\/\/([^\/]|$)/ ? "//" : "/")
      length_parts = split(path, parts, "/")
      for (i = 1; i <= length_parts; i++) {
        if (parts[i] == "" || parts[i] == ".") continue
        relative_path = relative_path (relative_path == "" ? "" : "/") parts[i]
      }
      path = root relative_path
      if (path in seen_files) return
      seen_files[path] = 1
      certificate_files[++file_count] = path
    }

    function read_vhost_line(line,    lower, key, values, count, i, alias_key) {
      lower = tolower(line)
      if (!in_vhost && match(lower, /^[ \t]*<virtualhost[ \t]+[^>]+>/)) {
        # RISH HTTPS vhosts can inherit SSLEngine from the server.
        has_https_address = (substr(lower, 1, RLENGTH - 1) ~ /:443([[:space:]]|$)/)
        name = ssl_engine = ""
        alias_count = certificate_count = alias_matches = 0
        in_vhost = 1
      } else if (in_vhost && lower ~ /^[ \t]*<\/virtualhost[ \t]*>/) {
        if (name == site || name == www_site || alias_matches) {
          for (i = 1; i <= alias_count; i++) {
            alias_key = domain_key(aliases[i])
            if (alias_key == site || alias_key in seen_aliases) continue
            seen_aliases[alias_key] = 1
            printf "alias\t%s\n", aliases[i]
          }
          if (ssl_engine == "on" || (ssl_engine != "off" && has_https_address)) {
            for (i = 1; i <= certificate_count; i++) queue_certificate(certificates[i])
          }
        }
        in_vhost = 0
      } else if (in_vhost && match(lower, /^[ \t]*(servername|serveralias|sslengine|sslcertificatefile)[ \t]+/)) {
        key = substr(lower, 1, RLENGTH)
        count = read_arguments(substr(line, RLENGTH + 1), values)
        if (!count) return
        gsub(/[ \t]/, "", key)
        if (key == "servername") {
          sub(/^.*:\/\//, "", values[1])
          sub(/:.*/, "", values[1])
          name = domain_key(values[1])
        } else if (key == "serveralias") {
          for (i = 1; i <= count; i++) {
            # Some locales omit non-breaking Unicode spaces from [:space:].
            if (values[i] == "" || values[i] ~ /[[:space:][:cntrl:]]/ ||
                index(values[i], "\302\240") || index(values[i], "\342\200\207") ||
                index(values[i], "\342\200\257")) continue
            alias_key = domain_key(values[i])
            if (alias_key == site || alias_key == www_site) alias_matches = 1
            aliases[++alias_count] = values[i]
          }
        } else if (key == "sslengine") {
          ssl_engine = tolower(values[1])
        } else {
          certificates[++certificate_count] = values[1]
        }
      }
    }

    BEGIN {
      RS = "\r\n|\r|\n"
      www_site = "www." site
      for (file_index = 1; file_index < ARGC; file_index++) {
        in_vhost = 0
        continuation = ""
        while ((getline line < ARGV[file_index]) > 0) {
          if (sub(/\\$/, "", line)) {
            continuation = continuation line
            continue
          }
          read_vhost_line(continuation line)
          continuation = ""
        }
        if (continuation != "") read_vhost_line(continuation)
        close(ARGV[file_index])
      }
      for (i = 1; i <= file_count; i++) printf "file\t%s\n", certificate_files[i]
      exit
    }
  ' "${configs[@]}") || return

  while IFS= read -r row; do
    case "$row" in
      alias$'\t'*) printf '%s\n' "$row" ;;
      file$'\t'*) describe_site_certificate_file "${row#*$'\t'}" ;;
    esac
  done <<< "$records"
}

function describe_site_apache() {
  local records row detail label
  local -A seen_labels=()

  # Keep the existing two-column CLI output with one row per displayed label.
  records=$(describe_site_apache_records "$1") || return
  while IFS= read -r row; do
    case "$row" in
      alias$'\t'*) printf '%s\n' "$row" ;;
      certificate$'\t'*)
        detail="${row#*$'\t'}"
        case "${detail%%$'\t'*}" in
          missing) label="${MSG[site.cert.missing]}" ;;
          letsencrypt) label="Let’s Encrypt" ;;
          selectel) label="Selectel" ;;
          unreadable) label="${MSG[site.cert.unreadable]}" ;;
          unknown_issuer) label="${MSG[site.cert.unknown_issuer]}" ;;
          self_signed) label="${MSG[site.cert.self_signed]}" ;;
          issuer) label="${detail#*$'\t'}" ;;
          *) continue ;;
        esac
        [[ -z "${seen_labels[$label]+seen}" ]] || continue
        seen_labels["$label"]=1
        printf 'certificate\t%s\n' "$label"
        ;;
    esac
  done <<< "$records"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" && "${1:-}" == "--describe-site" ]]; then
  [[ $# == 2 ]] || exit 1
  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
  RISH_LANG=ru
  # Reserve stdout for the alias and certificate records.
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" >/dev/null || exit 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" >/dev/null || exit 1
  rish_load_messages site_manager >/dev/null || exit 1
  describe_site_apache "$2"
  exit $?
fi

# При клонировании уже загружены настройки, windows.sh и переводы мастера сайта.
if [[ "${BASH_SOURCE[0]}" == "$0" ]] || ! declare -F rish_load_messages >/dev/null; then
  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || { return 1 2>/dev/null || exit 1; }
  RISH_LANG=ru
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || { return 1 2>/dev/null || exit 1; }
  fi
  source "$RISH_HOME/scripts/i18n.sh" || { return 1 2>/dev/null || exit 1; }
  source "$RISH_HOME/windows.sh" || { return 1 2>/dev/null || exit 1; }
fi
rish_load_messages common && rish_load_messages apache &&
  rish_load_messages site_manager && rish_load_messages certs || { return 1 2>/dev/null || exit 1; }

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

# В меню, аргументах Certbot и SAN самоподписанного сертификата нужен один список.
certificate_domains() {
  local vhost="$1" fallback="$2" domains
  local -n primary_ref="$3" aliases_ref="$4"
  domains="$(awk -v fallback="$fallback" '
    function name(value) {
      gsub(/^["\047]|["\047]$/, "", value)
      sub(/^[^:]+:\/\//, "", value)
      sub(/:[0-9]+$/, "", value)
      sub(/\.$/, "", value)
      return tolower(value)
    }
    tolower($1) == "<virtualhost" && ++blocks > 1 { exit }
    tolower($1) == "servername" && NF > 1 { primary = name($2) }
    tolower($1) == "serveralias" {
      for (i = 2; i <= NF && $i !~ /^#/; i++) {
        value = name($i)
        if (value ~ /^[a-z0-9_][a-z0-9_.-]*$/ && !seen[value]++) aliases[++count] = value
      }
    }
    END {
      if (primary == "") primary = name(fallback)
      if (primary !~ /^[a-z0-9_][a-z0-9_.-]*$/) exit 1
      print primary
      for (i = 1; i <= count; i++) if (aliases[i] != primary) print aliases[i]
    }
  ' "$vhost")" || {
    printf -- "${MSG[certs.no_site]}\n" "${RED}$fallback${WHITE}" >&2
    return 1
  }
  local -a names=()
  mapfile -t names <<< "$domains"
  # Обе ссылки возвращают значения в переменные вызывающей функции.
  # shellcheck disable=SC2034
  primary_ref="${names[0]}"
  # shellcheck disable=SC2034
  aliases_ref=("${names[@]:1}")
}

function self_signed_cert_exists_for_site() {
  local site_name="$1"
  local key_file="/etc/pki/tls/private/${site_name}.key"
  local cert_file="/etc/pki/tls/certs/${site_name}.crt"
  local ssl_conf="/etc/httpd/conf.d/${site_name}-ssl.conf"

  [[ -f "$key_file" || -f "$cert_file" || -f "$ssl_conf" ]]
}

function selectel_certificate_sites() {
  local site_name
  local vhost_file
  declare -A seen_sites=()

  for vhost_file in /etc/httpd/conf.d/*-selectel-ssl.conf; do
    [[ -f "$vhost_file" ]] || continue
    site_name="${vhost_file##*/}"
    if selectel_certificate_is_configured_for_site "${site_name%-selectel-ssl.conf}"; then
      site_name="$(apache_vhost_directive_value "$vhost_file" ServerName)"
      [[ -n "$site_name" ]] || site_name="${vhost_file##*/}"
      site_name="${site_name%-selectel-ssl.conf}"
      if [[ -z "${seen_sites[${site_name,,}]:-}" ]]; then
        printf '%s\n' "$site_name"
        seen_sites["${site_name,,}"]=1
      fi
    fi
  done
}

function format_certificate_sites() {
  local limit=5
  local index
  local result=""
  local -a sites=("$@")

  for ((index = 0; index < ${#sites[@]} && index < limit; index++)); do
    [[ -z "$result" ]] || result+=", "
    result+="${sites[$index]}"
  done
  if ((${#sites[@]} > limit)); then
    result+=", $(printf -- "${MSG[certs.more]}" "$((${#sites[@]} - limit))")"
  fi
  printf '%s' "$result"
}

function selectel_certificate_is_configured_for_site() {
  local site_name="$1"
  local vhost_file="/etc/httpd/conf.d/${site_name}-selectel-ssl.conf"
  local storage_prefix="/etc/pki/tls/rish/selectel/"

  [[ -f "$vhost_file" ]] || return 1
  grep -Fqx '# Managed by RISH Selectel certificate integration.' "$vhost_file" || return 1
  awk -v storage_prefix="$storage_prefix" '
    {gsub(/^["\047]|["\047]$/, "", $2)}
    tolower($1)=="sslcertificatefile" && index($2, storage_prefix)==1 {certificate=1}
    tolower($1)=="sslcertificatekeyfile" && index($2, storage_prefix)==1 {private_key=1}
    END {exit !(certificate && private_key)}
  ' "$vhost_file"
}

function self_signed_certificate_is_configured_for_site() {
  local site_name="$1"
  local vhost_file="/etc/httpd/conf.d/${site_name}-ssl.conf"
  local certificate_file="/etc/pki/tls/certs/${site_name}.crt"
  local private_key_file="/etc/pki/tls/private/${site_name}.key"

  [[ -f "$vhost_file" ]] || return 1
  awk -v certificate_file="$certificate_file" -v private_key_file="$private_key_file" '
    {gsub(/^["\047]|["\047]$/, "", $2)}
    tolower($1)=="sslcertificatefile" && $2==certificate_file {certificate=1}
    tolower($1)=="sslcertificatekeyfile" && $2==private_key_file {private_key=1}
    END {exit !(certificate && private_key)}
  ' "$vhost_file"
}

# Удаляем файл целиком, поэтому в нём не должно быть других сайтов или пар ключей.
certs_check_ssl_vhost() {
  local file="$1" site="$2"
  if ! awk -v site="$site" '
    tolower($1) == "<virtualhost" {
      if (++blocks != 1 || $0 !~ /:443([[:space:]]|>)/) exit 1
      inside = 1
    }
    tolower($1) ~ /^<\/virtualhost>?$/ { closed++; inside = 0 }
    inside && tolower($1) == "servername" {
      gsub(/^["\047]|["\047]$/, "", $2)
      sub(/^[^:]+:\/\//, "", $2)
      sub(/:[0-9]+$/, "", $2)
      sub(/\.$/, "", $2)
      if (++names != 1 || tolower($2) != tolower(site)) exit 1
    }
    inside && tolower($1) == "sslcertificatefile" { certs++ }
    inside && tolower($1) == "sslcertificatekeyfile" { keys++ }
    END { if (blocks != 1 || closed != 1 || inside || names != 1 || certs != 1 || keys != 1) exit 1 }
  ' "$file"; then
    printf -- "${MSG[certs.ambiguous_vhost]}\n" "${YELLOW}$file${WHITE}" "${YELLOW}$site${WHITE}" >&2
    return 1
  fi
}

function apache_vhost_directive_value() {
  local vhost_file="$1"
  local directive="$2"

  awk -v directive="$directive" '
    tolower($1)==tolower(directive) {gsub(/^["\047]|["\047]$/, "", $2); print $2; exit}
  ' "$vhost_file"
}

function certbot_certificate_is_configured_for_site() {
  local site_name="$1"
  local vhost_file="/etc/httpd/conf.d/${site_name}-le-ssl.conf"
  local fullchain_file
  local private_key_file
  local lineage_dir
  local lineage_name

  [[ -f "$vhost_file" ]] || return 1
  fullchain_file="$(apache_vhost_directive_value "$vhost_file" SSLCertificateFile)"
  private_key_file="$(apache_vhost_directive_value "$vhost_file" SSLCertificateKeyFile)"
  [[ "$fullchain_file" == /etc/letsencrypt/live/*/fullchain.pem ]] || return 1

  lineage_dir="${fullchain_file%/fullchain.pem}"
  lineage_name="${lineage_dir#/etc/letsencrypt/live/}"
  [[ -n "$lineage_name" && "$lineage_name" != */* && "$lineage_name" != . && "$lineage_name" != .. ]] || return 1
  [[ "$private_key_file" == "${lineage_dir}/privkey.pem" ]]
}

function certbot_certificate_sites() {
  local site_name
  local vhost_file
  local fullchain_file
  local private_key_file
  local lineage_dir
  declare -A seen_sites=()

  for vhost_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$vhost_file" ]] || continue
    fullchain_file="$(apache_vhost_directive_value "$vhost_file" SSLCertificateFile)"
    private_key_file="$(apache_vhost_directive_value "$vhost_file" SSLCertificateKeyFile)"
    [[ "$fullchain_file" == /etc/letsencrypt/live/*/fullchain.pem ]] || continue
    lineage_dir="${fullchain_file%/fullchain.pem}"
    [[ "$private_key_file" == "${lineage_dir}/privkey.pem" ]] || continue

    site_name="$(apache_vhost_directive_value "$vhost_file" ServerName)"
    [[ -n "$site_name" ]] || site_name="${vhost_file##*/}"
    site_name="${site_name%.conf}"
    if [[ -z "${seen_sites[${site_name,,}]:-}" ]]; then
      printf '%s\n' "$site_name"
      seen_sites["${site_name,,}"]=1
    fi
  done
}

function print_configured_certificate_type() {
  local site_name="$1"
  local certificate_types_text
  local -a certificate_types=()

  if selectel_certificate_is_configured_for_site "$site_name"; then
    certificate_types+=("Selectel")
  fi
  if self_signed_certificate_is_configured_for_site "$site_name"; then
    certificate_types+=("${MSG[site.cert.self_signed]}")
  fi
  if certbot_certificate_is_configured_for_site "$site_name"; then
    certificate_types+=("Let’s Encrypt")
  fi

  if ((${#certificate_types[@]} == 0)); then
    printf '%s %s\n' "${MSG[site.certificate]}" "${YELLOW}${MSG[certs.not_configured]}${WHITE}"
  elif ((${#certificate_types[@]} == 1)); then
    certificate_types_text="${certificate_types[0]}"
    printf -- "${MSG[certs.configured]}\n" "${YELLOW}$certificate_types_text${WHITE}"
  else
    printf -v certificate_types_text '%s, ' "${certificate_types[@]}"
    certificate_types_text="${certificate_types_text%, }"
    printf -- "${MSG[certs.multiple]}\n" "${YELLOW}$certificate_types_text${WHITE}"
  fi
  echo
}

function run_selectel_certificate_command() {
  local selectel_certificate_script="$RISH_HOME/scripts/certificates/selectel.sh"
  if [[ ! -f "$selectel_certificate_script" ]]; then
    printf '%s\n' "${MSG[certs.selectel_missing]}" >&2
    return 1
  fi
  bash "$selectel_certificate_script" "$@"
}

function selectel_certificate_sync_is_ready() {
  local sync_timer="rish-selectel-certificates-sync.timer"

  command -v systemctl >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$sync_timer" 2>/dev/null &&
    systemctl is-active --quiet "$sync_timer" 2>/dev/null
}

# Пустой результат означает, что ссылок нет. Ошибка чтения запрещает замену или отзыв.
function find_other_vhost_certificate_reference() {
  local certificate_file="$1" private_key_file="$2" excluded_vhost="$3" vhost_file found
  local alternate=""
  if [[ "$certificate_file" == /etc/letsencrypt/live/*/fullchain.pem ]]; then
    alternate="${certificate_file%/*}/cert.pem"
  fi
  for vhost_file in /etc/httpd/conf.d/*.conf; do
    [[ -f "$vhost_file" && "$vhost_file" != "$excluded_vhost" ]] || continue
    if ! found="$(awk -v cert="$certificate_file" -v alt="$alternate" -v key="$private_key_file" '
      {gsub(/^["\047]|["\047]$/, "", $2)}
      tolower($1)=="sslcertificatefile" && ($2==cert || (alt!="" && $2==alt)) {print 1; exit}
      tolower($1)=="sslcertificatekeyfile" && $2==key {print 1; exit}
    ' "$vhost_file")"; then
      printf '%s\n' "${MSG[certs.references_failed]}" >&2
      return 1
    fi
    if [[ -n "$found" ]]; then
      printf '%s' "$vhost_file"
      return 0
    fi
  done
  return 0
}

certificate_is_exclusive() {
  local other_vhost
  other_vhost="$(find_other_vhost_certificate_reference "$@")" || return 1
  if [[ -n "$other_vhost" ]]; then
    printf -- "${MSG[certs.shared]}\n" "${YELLOW}$other_vhost${WHITE}" >&2
    return 1
  fi
}

function remove_selectel_certificate_for_site() {
  local site_name="$1"

  run_selectel_certificate_command remove-local "$site_name"
}

# Каждая операция выполняется в своей подоболочке. Временный каталог доступен только root.
certs_prepare_files() {
  local file
  for file in "$@"; do
    if [[ -L "$file" || ( -e "$file" && ! -f "$file" ) ]]; then
      printf -- "${MSG[certs.unsafe_file]}\n" "${RED}$file${WHITE}" >&2
      return 1
    fi
    if [[ -f "$file" ]] && ! cp -p -- "$file" "$cert_work/old-${file##*/}"; then
      printf -- "${MSG[common.backup_failed]}\n" "${RED}$file${WHITE}" >&2
      return 1
    fi
  done
}

certs_restore_files() {
  local reload="$1" file backup failed=0
  trap '' INT TERM HUP
  shift
  for file in "$@"; do
    backup="$cert_work/old-${file##*/}"
    if [[ -f "$backup" ]]; then
      if ! cp -p -- "$backup" "$file"; then
        printf -- "${MSG[common.restore_failed]}\n" "${RED}$file${WHITE}" >&2
        failed=1
      fi
    elif ! rm -f -- "$file"; then
      printf -- "${MSG[common.remove_file]}\n" "${RED}$file${WHITE}" >&2
      failed=1
    fi
  done
  if ((reload && !failed)) && ! { apachectl configtest && systemctl reload httpd; }; then
    failed=1
  fi
  if ((failed)); then
    trap - EXIT
    printf -- "${MSG[certs.restore_failed]}\n" "${YELLOW}$cert_work${WHITE}" >&2
    return 1
  fi
  printf '%s\n' "${MSG[certs.restored]}" >&2
}

certs_apply_files() {
  local action="$1" file backup mode reload_attempted=0
  local -a changed=()
  shift
  for file in "$@"; do
    backup="$cert_work/old-${file##*/}"
    if [[ -L "$file" ]] ||
      { [[ -f "$backup" ]] && ! cmp -s "$backup" "$file"; } ||
      [[ ! -f "$backup" && -e "$file" ]]; then
      printf -- "${MSG[certs.changed]}\n" "${YELLOW}$file${WHITE}" >&2
      return 1
    fi
  done

  trap 'certs_restore_files "$reload_attempted" "${changed[@]}"; exit 1' INT TERM HUP
  for file in "$@"; do
    # При перевыпуске проверяем неизменность SSL-конфигурации, но сохраняем все её настройки.
    if [[ "$action" == renew && "$file" == *.conf ]]; then continue; fi
    changed+=("$file")
    if [[ "$action" == remove ]]; then
      if ! rm -f -- "$file"; then
        printf -- "${MSG[common.remove_file]}\n" "${RED}$file${WHITE}" >&2
        certs_restore_files 0 "${changed[@]}"
        return 1
      fi
    else
      mode=644
      [[ "$file" != *.key ]] || mode=600
      if ! install -m "$mode" -- "$cert_work/${file##*/}" "$file"; then
        printf -- "${MSG[common.write_failed]}\n" "${RED}$file${WHITE}" >&2
        certs_restore_files 0 "${changed[@]}"
        return 1
      fi
    fi
  done

  if ! apachectl configtest; then
    printf '%s\n' "${MSG[apache.reload.config_error]}" >&2
    certs_restore_files 0 "${changed[@]}"
    return 1
  fi
  reload_attempted=1
  if ! systemctl reload httpd; then
    printf '%s\n' "${MSG[apache.reload.failed]}" >&2
    certs_restore_files 1 "${changed[@]}"
    return 1
  fi
  trap - INT TERM HUP
  printf -- "${MSG[apache.reload.success]}\n" "${GREEN}Apache${WHITE}"
}

function remove_self_signed_certificate_for_site() (
  local site_name="$1" cert_work other_vhost required_command
  local vhost_file="/etc/httpd/conf.d/${site_name}-ssl.conf"
  local certificate_file="/etc/pki/tls/certs/${site_name}.crt"
  local private_key_file="/etc/pki/tls/private/${site_name}.key"

  if ! self_signed_certificate_is_configured_for_site "$site_name"; then
    printf '%s\n' "${MSG[certs.no_self]}" >&2
    return 1
  fi
  certs_check_ssl_vhost "$vhost_file" "$site_name" || return 1
  for required_command in apachectl systemctl; do
    if ! command -v "$required_command" >/dev/null 2>&1; then
      printf -- "${MSG[common.command_missing]}\n" "${RED}$required_command${WHITE}" >&2
      return 1
    fi
  done

  cert_work="$(mktemp -d)" || { printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2; return 1; }
  trap 'rm -rf -- "$cert_work"' EXIT
  certs_prepare_files "$vhost_file" || return 1
  printf -- "${MSG[certs.remove_question]}\n" "${YELLOW}$site_name${WHITE}"
  printf '%s\n' "${MSG[certs.http_hint]}"
  vertical_menu current 2 0 38 "${MSG[certs.remove_button]}" "${MSG[common.cancel]}" || return 0

  other_vhost="$(find_other_vhost_certificate_reference "$certificate_file" "$private_key_file" "$vhost_file")" || return 1
  certs_apply_files remove "$vhost_file" || return 1
  if [[ -n "$other_vhost" ]]; then
    printf -- "${MSG[certs.shared_kept]}\n" "${YELLOW}$other_vhost${WHITE}"
  elif ! rm -f -- "$certificate_file" "$private_key_file"; then
    printf '%s\n' "${MSG[certs.remove_failed]}" >&2
    return 1
  fi
  printf -- "${MSG[certs.removed]}\n" "${GREEN}$site_name${WHITE}"
)

certbot_read_expiry() {
  local end_date end_timestamp now
  if ! end_date="$(openssl x509 -in "$1" -noout -enddate 2>/dev/null)" ||
    [[ "$end_date" != notAfter=* ]] ||
    ! end_timestamp="$(date -d "${end_date#notAfter=}" +%s 2>/dev/null)" ||
    ! now="$(date +%s)"; then
    printf -- "${MSG[certs.expiry_failed]}\n" "${YELLOW}$1${WHITE}" >&2
    return 1
  fi
  printf -v "$2" '%s' "$((end_timestamp <= now))"
}

function revoke_certbot_certificate_for_site() (
  local site_name="$1" fullchain_file private_key_file lineage_dir lineage_name
  local vhost_file="/etc/httpd/conf.d/${site_name}-le-ssl.conf"
  local certificate_file certificate_expired confirmation_label cert_work required_command
  local -a certbot_args=()

  if ! certbot_certificate_is_configured_for_site "$site_name"; then
    printf '%s\n' "${MSG[certs.no_certbot]}" >&2
    return 1
  fi
  certs_check_ssl_vhost "$vhost_file" "$site_name" || return 1
  for required_command in certbot apachectl systemctl openssl date; do
    if ! command -v "$required_command" >/dev/null 2>&1; then
      printf -- "${MSG[common.command_missing]}\n" "${YELLOW}$required_command${WHITE}" >&2
      return 1
    fi
  done
  fullchain_file="$(apache_vhost_directive_value "$vhost_file" SSLCertificateFile)"
  private_key_file="$(apache_vhost_directive_value "$vhost_file" SSLCertificateKeyFile)"
  lineage_dir="${fullchain_file%/fullchain.pem}"
  lineage_name="${lineage_dir##*/}"
  certificate_file="$lineage_dir/cert.pem"
  if [[ ! -f "$certificate_file" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "${YELLOW}$certificate_file${WHITE}" >&2
    return 1
  fi

  cert_work="$(mktemp -d)" || { printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2; return 1; }
  trap 'rm -rf -- "$cert_work"' EXIT
  certs_prepare_files "$vhost_file" || return 1
  if ! cp -p -- "$certificate_file" "$cert_work/confirmed.pem"; then
    printf -- "${MSG[common.backup_failed]}\n" "${RED}$certificate_file${WHITE}" >&2
    return 1
  fi
  certbot_read_expiry "$certificate_file" certificate_expired || return 1
  certificate_is_exclusive "$fullchain_file" "$private_key_file" "$vhost_file" || return 1

  if ((certificate_expired)); then
    printf -- "${MSG[certs.expired_question]}\n" "${YELLOW}$site_name${WHITE}"
    printf '%s\n' "${MSG[certs.expired_info]}"
    confirmation_label="${MSG[certs.expired_button]}"
  else
    printf -- "${MSG[certs.revoke_question]}\n" "${YELLOW}$site_name${WHITE}"
    confirmation_label="${MSG[certs.revoke_button]}"
  fi
  printf '%s\n' "${MSG[certs.http_hint]}"
  vertical_menu current 2 0 42 "$confirmation_label" "${MSG[common.cancel]}" || return 0

  # За время диалога Certbot мог обновить сертификат, а другой сайт — подключить его.
  if ! cmp -s "$cert_work/confirmed.pem" "$certificate_file"; then
    printf -- "${MSG[certs.changed]}\n" "${YELLOW}$certificate_file${WHITE}" >&2
    return 1
  fi
  certificate_is_exclusive "$fullchain_file" "$private_key_file" "$vhost_file" || return 1
  certs_apply_files remove "$vhost_file" || return 1
  if ! certbot_read_expiry "$certificate_file" certificate_expired; then
    certs_restore_files 1 "$vhost_file"
    return 1
  fi
  if ! cmp -s "$cert_work/confirmed.pem" "$certificate_file"; then
    printf -- "${MSG[certs.changed]}\n" "${YELLOW}$certificate_file${WHITE}" >&2
    certs_restore_files 1 "$vhost_file"
    return 1
  fi
  if ((certificate_expired)); then
    certbot_args=(delete --cert-name "$lineage_name" --non-interactive)
  else
    certbot_args=(revoke --cert-path "$certificate_file" --delete-after-revoke --non-interactive)
  fi

  if ! certbot "${certbot_args[@]}"; then
    if ((certificate_expired)); then
      printf '%s\n' "${MSG[certs.expired_failed]}" "${MSG[certs.http_only]}" >&2
    else
      printf '%s\n' "${MSG[certs.revoke_failed]}" "${MSG[certs.revoke_unknown]}" >&2
    fi
    if [[ -f "$certificate_file" ]]; then
      printf -- "${MSG[certs.retry]}\n" "${YELLOW}$lineage_dir${WHITE}" >&2
    else
      printf '%s\n' "${MSG[certs.check_log]}" >&2
    fi
    return 1
  fi

  if ((certificate_expired)); then
    printf -- "${MSG[certs.expired_removed]}\n" "${GREEN}$site_name${WHITE}"
  else
    printf -- "${MSG[certs.revoked]}\n" "${GREEN}$site_name${WHITE}"
  fi
)

function remove_configured_certificate_for_site() {
  local site_name="$1"
  local action
  local choice
  local -a actions=()
  local -a labels=()

  if selectel_certificate_is_configured_for_site "$site_name"; then
    actions+=("selectel")
    labels+=("${MSG[certs.remove_selectel]}")
  fi
  if self_signed_certificate_is_configured_for_site "$site_name"; then
    actions+=("self-signed")
    labels+=("${MSG[certs.remove_self]}")
  fi
  if certbot_certificate_is_configured_for_site "$site_name"; then
    actions+=("certbot")
    labels+=("${MSG[certs.remove_certbot]}")
  fi

  if ((${#actions[@]} == 0)); then
    printf -- "${MSG[certs.unsupported]}\n" "${YELLOW}$site_name${WHITE}"
    return 0
  fi

  if ((${#actions[@]} == 1)); then
    action="${actions[0]}"
  else
    printf -- "${MSG[certs.choose_remove]}\n" "${YELLOW}$site_name${WHITE}"
    choice=0
    vertical_menu current 2 0 52 "${labels[@]}" "${MSG[common.cancel]}" || choice=$?
    if ((choice == 255 || choice >= ${#actions[@]})); then
      return 0
    fi
    action="${actions[$choice]}"
  fi

  case "$action" in
    selectel)
      remove_selectel_certificate_for_site "$site_name"
      ;;
    self-signed)
      remove_self_signed_certificate_for_site "$site_name"
      ;;
    certbot)
      revoke_certbot_certificate_for_site "$site_name"
      ;;
  esac
}

function print_selectel_certificate_sync_warning() {
  local sync_service="rish-selectel-certificates-sync.service"
  local sync_timer="rish-selectel-certificates-sync.timer"
  local followup_message=""
  local sites_text
  local -a selectel_sites=()

  mapfile -t selectel_sites < <(selectel_certificate_sites)
  ((${#selectel_sites[@]} > 0)) || return 0

  if command -v systemctl >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$sync_timer" 2>/dev/null &&
    systemctl is-active --quiet "$sync_timer" 2>/dev/null &&
    ! systemctl is-failed --quiet "$sync_service" 2>/dev/null; then
    return
  fi

  if command -v systemctl >/dev/null 2>&1 &&
    systemctl is-failed --quiet "$sync_service" 2>/dev/null; then
    printf '%s\n' "${MSG[certs.sync_failed]}"
    printf -v followup_message -- "${MSG[common.details]}" "journalctl -u $sync_service"
  elif command -v systemctl >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$sync_timer" 2>/dev/null; then
    printf '%s\n' "${MSG[certs.sync_inactive]}"
  else
    printf '%s\n' "${MSG[certs.sync_off]}"
    followup_message="${MSG[certs.sync_hint]}"
  fi
  sites_text="$(format_certificate_sites "${selectel_sites[@]}")"
  printf -- "${MSG[certs.sync_sites]}\n" "${YELLOW}$sites_text${WHITE}"
  [[ -z "$followup_message" ]] || echo "$followup_message"
  echo
}

function print_certbot_certificate_renewal_warning() {
  local renew_service="certbot-renew.service"
  local renew_timer="certbot-renew.timer"
  local followup_message=""
  local sites_text
  local -a certbot_sites=()

  mapfile -t certbot_sites < <(certbot_certificate_sites)
  ((${#certbot_sites[@]} > 0)) || return 0

  if command -v certbot >/dev/null 2>&1 &&
    command -v systemctl >/dev/null 2>&1 &&
    systemctl cat "$renew_timer" >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$renew_timer" 2>/dev/null &&
    systemctl is-active --quiet "$renew_timer" 2>/dev/null &&
    ! systemctl is-failed --quiet "$renew_service" 2>/dev/null; then
    return
  fi

  if ! command -v certbot >/dev/null 2>&1; then
    printf -- "${MSG[certs.renew_missing]}\n" "${YELLOW}certbot${WHITE}"
  elif ! command -v systemctl >/dev/null 2>&1; then
    printf -- "${MSG[certs.renew_check]}\n" "${YELLOW}systemctl${WHITE}"
  elif ! systemctl cat "$renew_timer" >/dev/null 2>&1; then
    printf -- "${MSG[certs.renew_timer]}\n" "${YELLOW}$renew_timer${WHITE}"
  elif systemctl is-failed --quiet "$renew_service" 2>/dev/null; then
    printf '%s\n' "${MSG[certs.renew_failed]}"
    printf -v followup_message -- "${MSG[common.details]}" "journalctl -u $renew_service"
  elif systemctl is-enabled --quiet "$renew_timer" 2>/dev/null; then
    printf '%s\n' "${MSG[certs.renew_inactive]}"
  else
    printf '%s\n' "${MSG[certs.renew_off]}"
    printf -v followup_message -- "${MSG[certs.renew_hint]}" "systemctl enable --now $renew_timer"
  fi
  sites_text="$(format_certificate_sites "${certbot_sites[@]}")"
  printf -- "${MSG[certs.renew_sites]}\n" "${YELLOW}$sites_text${WHITE}"
  printf '%s\n' "${MSG[certs.renew_attention]}"
  [[ -z "$followup_message" ]] || echo "$followup_message"
  echo
}

render_self_signed_vhost() {
  local vhost="$1" key_file="$2" cert_file="$3"
  awk -v key="$key_file" -v cert="$cert_file" '
    tolower($1) == "<virtualhost" {
      if (++blocks > 1 || !sub(/:80[[:space:]]*>/, ":443>")) exit 1
    }
    tolower($1) == "serversignature" { signature = tolower($2) }
    tolower($0) ~ /^[[:space:]]*<\/virtualhost[[:space:]]*>/ {
      if (signature != "off") print "ServerSignature Off"
      print "SSLCertificateFile " cert
      print "SSLCertificateKeyFile " key
      closed++
    }
    {print}
    END {if (blocks != 1 || closed != 1) exit 1}
  ' "$vhost"
}

function create_self_signed_cert_for_site() (
  local site_name="$1" server_name cert_work choice=0 action=install
  local vhost="/etc/httpd/conf.d/${site_name}.conf"
  local key_file="/etc/pki/tls/private/${site_name}.key"
  local cert_file="/etc/pki/tls/certs/${site_name}.crt"
  local ssl_conf="/etc/httpd/conf.d/${site_name}-ssl.conf"
  local i=1 domain
  local -a aliases=()

  if [[ -z "$site_name" || "$site_name" == */* || ! -f "$vhost" ]]; then
    printf -- "${MSG[certs.no_site]}\n" "${RED}$site_name${WHITE}" >&2
    return 1
  fi
  if [[ -f "$ssl_conf" ]]; then
    if ! self_signed_certificate_is_configured_for_site "$site_name"; then
      printf -- "${MSG[certs.foreign]}\n" "${YELLOW}$ssl_conf${WHITE}" >&2
      return 1
    fi
    certs_check_ssl_vhost "$ssl_conf" "$site_name" || return 1
    action=renew
    vhost="$ssl_conf"
  fi

  cert_work="$(mktemp -d)" || { printf '%s\n' "${MSG[common.temp_dir_failed]}" >&2; return 1; }
  trap 'rm -rf -- "$cert_work"' EXIT
  certs_prepare_files "$key_file" "$cert_file" "$ssl_conf" || return 1
  if self_signed_cert_exists_for_site "$site_name"; then
    printf -- "${MSG[certs.existing]}\n" "${GREEN}$site_name${WHITE}"
    [[ ! -f "$cert_file" ]] || printf -- "  ${MSG[certs.certificate]}\n" "${YELLOW}$cert_file${WHITE}"
    [[ ! -f "$key_file" ]] || printf -- "  ${MSG[certs.key]}\n" "${YELLOW}$key_file${WHITE}"
    [[ ! -f "$ssl_conf" ]] || printf -- "  ${MSG[certs.vhost]}\n" "${YELLOW}${ssl_conf##*/}${WHITE}"
    vertical_menu current 2 0 38 "${MSG[certs.reissue]}" "${MSG[certs.keep]}" "${MSG[common.exit]}" || choice=$?
    case "$choice" in
      0) ;;
      1) printf '%s\n' "${MSG[certs.kept]}"; return 0 ;;
      *) printf '%s\n' "${MSG[certs.cancelled]}"; return 0 ;;
    esac
  fi

  certificate_is_exclusive "$cert_file" "$key_file" "$ssl_conf" || return 1
  certificate_domains "$vhost" "$site_name" server_name aliases || return 1
  if [[ "$action" == install ]] && ! render_self_signed_vhost "$vhost" "$key_file" "$cert_file" >"$cert_work/${ssl_conf##*/}"; then
    printf -- "${MSG[certs.invalid_vhost]}\n" "${YELLOW}$vhost${WHITE}" >&2
    return 1
  fi

  if ! {
    printf '%s\n' '[req]' 'distinguished_name = req_distinguished_name' 'x509_extensions = v3_req' \
      'prompt = no' '[req_distinguished_name]' "CN = $server_name" '[v3_req]' \
      'keyUsage = critical, digitalSignature, keyAgreement' 'extendedKeyUsage = serverAuth' \
      'subjectAltName = @alt_names' '[alt_names]'
    for domain in "$server_name" "${aliases[@]}"; do
      printf 'DNS.%s = %s\n' "$i" "$domain"
      i=$((i + 1))
    done
  } >"$cert_work/openssl.cnf"; then
    printf -- "${MSG[common.write_failed]}\n" "${RED}$cert_work/openssl.cnf${WHITE}" >&2
    return 1
  fi

  printf -- "${MSG[certs.create]}\n" "${GREEN}$site_name${WHITE}"
  if ! openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "$cert_work/${key_file##*/}" -out "$cert_work/${cert_file##*/}" \
    -sha256 -days 3650 -subj "/CN=$server_name" -config "$cert_work/openssl.cnf" \
    2>"$cert_work/openssl.log"; then
    printf -- "${MSG[certs.create_failed]}\n" "${RED}$site_name${WHITE}" >&2
    if [[ -s "$cert_work/openssl.log" ]]; then
      printf '  %s\n' 'OpenSSL:' >&2
      sed 's/^/  /' "$cert_work/openssl.log" >&2
    fi
    return 1
  fi

  certs_apply_files "$action" "$key_file" "$cert_file" "$ssl_conf" || return 1
  printf -- "${MSG[certs.created]}\n" "${GREEN}$site_name${WHITE}"
)

certs() {
  RISH_CERTS_EXIT_WITHOUT_PAUSE=0
  clear
  local site_name="$1" server_name alias action choice=0
  local vhost="/etc/httpd/conf.d/${site_name}.conf"
  local -a aliases=() certificate_menu_actions=() certificate_menu_items=()
  local -a installed_selectel_sites=()
  local has_configured_certificate=0 uses_selectel_certificate=0 has_self_signed=0

  printf -- "${MSG[certs.title]}\n\n" "${GREEN}$site_name${WHITE}"
  if [[ -z "$site_name" || "$site_name" == */* || ! -f "$vhost" ]]; then
    printf -- "${MSG[certs.no_site]}\n" "${RED}$site_name${WHITE}" >&2
    return 1
  fi
  if self_signed_certificate_is_configured_for_site "$site_name"; then
    has_configured_certificate=1
    has_self_signed=1
    vhost="/etc/httpd/conf.d/${site_name}-ssl.conf"
  fi
  certificate_domains "$vhost" "$site_name" server_name aliases || return 1

  printf '%s\n%s\n\n%s\n' "${MSG[certs.domain]}" "${GREEN}$server_name${WHITE}" "${MSG[site.aliases]}"
  if ((${#aliases[@]} == 0)); then
    printf '%s\n' '—'
  else
    for alias in "${aliases[@]}"; do
      if [[ "$alias" == *".$server_name" ]]; then
        printf '%s.%s\n' "${alias%."$server_name"}" "${GREEN}$server_name${WHITE}"
      else
        printf '%s\n' "$alias"
      fi
    done
  fi
  echo

  print_configured_certificate_type "$site_name"
  print_selectel_certificate_sync_warning
  print_certbot_certificate_renewal_warning

  mapfile -t installed_selectel_sites < <(selectel_certificate_sites)
  if selectel_certificate_is_configured_for_site "$site_name"; then
    has_configured_certificate=1
    uses_selectel_certificate=1
  fi
  if certbot_certificate_is_configured_for_site "$site_name"; then
    has_configured_certificate=1
  fi

  if ((has_configured_certificate == 0)); then
    if command -v certbot >/dev/null 2>&1; then
      certificate_menu_items+=(
        "$(printf -- "${MSG[certs.menu_www]}" "$site_name" "$site_name")"
        "$(printf -- "${MSG[certs.menu_site]}" "$site_name")"
        "$(printf -- "${MSG[certs.menu_aliases]}" "$server_name")"
      )
      certificate_menu_actions+=(certbot-www certbot-site certbot-aliases)
    else
      printf '%s\n\n' "${MSG[certs.certbot_unavailable]}"
    fi
    certificate_menu_items+=("${MSG[certs.menu_self]}" "${MSG[certs.menu_selectel]}")
    certificate_menu_actions+=(self-signed selectel-install)
  elif ((uses_selectel_certificate)); then
    certificate_menu_items+=("${MSG[certs.menu_reinstall]}")
    certificate_menu_actions+=(selectel-install)
  fi

  if ((${#installed_selectel_sites[@]})); then
    if selectel_certificate_sync_is_ready; then
      certificate_menu_items+=("${MSG[certs.sync_disable]}")
      certificate_menu_actions+=(selectel-sync-disable)
    else
      certificate_menu_items+=("${MSG[certs.sync_enable]}")
      certificate_menu_actions+=(selectel-sync-enable)
    fi
  fi
  if ((has_configured_certificate)); then
    certificate_menu_items+=("$(printf -- "${MSG[certs.menu_remove]}" "$site_name")")
    certificate_menu_actions+=(remove)
  fi
  if ((has_self_signed)); then
    certificate_menu_items+=("${MSG[certs.menu_reissue]}")
    certificate_menu_actions+=(self-signed)
  fi
  certificate_menu_items+=("${MSG[common.exit]}")
  certificate_menu_actions+=(exit)

  vertical_menu current 2 0 6 "${certificate_menu_items[@]}" || choice=$?
  if ((choice == 255 || choice >= ${#certificate_menu_actions[@]})); then
    RISH_CERTS_EXIT_WITHOUT_PAUSE=1
    return 0
  fi
  action="${certificate_menu_actions[$choice]}"

  case "$action" in
  certbot-www)
    certbot --apache -d "$site_name" -d "www.${site_name}"
    ;;
  certbot-site)
    certbot --apache -d "$site_name"
    ;;
  certbot-aliases)
    local -a args=(-d "$server_name")
    for alias in "${aliases[@]}"; do
      args+=(-d "$alias")
    done
    certbot --apache "${args[@]}"
    ;;
  self-signed)
    create_self_signed_cert_for_site "$site_name"
    ;;
  selectel-install)
    run_selectel_certificate_command install "$site_name"
    ;;
  selectel-sync-enable)
    run_selectel_certificate_command sync-enable
    ;;
  selectel-sync-disable)
    run_selectel_certificate_command sync-disable
    ;;
  remove)
    remove_configured_certificate_for_site "$site_name"
    ;;
  exit)
    RISH_CERTS_EXIT_WITHOUT_PAUSE=1
    return 0
    ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  certs_status=0
  certs "${1:-}" || certs_status=$?
  if [[ "${RISH_CERTS_EXIT_WITHOUT_PAUSE:-0}" != 1 ]]; then
    vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
  fi
  exit "$certs_status"
fi
