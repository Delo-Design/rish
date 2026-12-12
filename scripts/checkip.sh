#!/bin/bash

# Запрашиваем сертификат по адресу, с которого ответил сайт, с его именем в SNI.
checkip_certificate() {
    local domain="$1" address="$2" certificate hostname expires end now
    [[ "$address" != *:* ]] || address="[$address]"
    certificate="$(timeout -k 1s 5s openssl s_client -servername "$domain" \
      -connect "$address:443" </dev/null 2>/dev/null)" || return 1
    [[ -n "$certificate" ]] || return 1
    hostname="$(openssl x509 -noout -checkhost "$domain" <<< "$certificate" 2>/dev/null)" || :
    [[ -n "$hostname" ]] || return 1

    # Код возврата -checkhost может быть 0 и при несовпадении имени.
    if [[ "$hostname" == "Hostname $domain does match certificate" ]]; then
        scheme_color="$GREEN"
    else
        scheme_color="$RED"
    fi

    expires="$(openssl x509 -noout -enddate <<< "$certificate" 2>/dev/null)" || return 1
    [[ "$expires" == notAfter=?* ]] || return 1
    end="$(date -d "${expires#notAfter=}" +%s 2>/dev/null)" || return 1
    now="$(date +%s)" || return 1
    if ((end <= now)); then
        ssl_days="${MSG[checkip.expired]}"
    else
        ssl_days=$(((end - now) / 86400))
    fi
}

checkip_number() {
  local number="$1" suffix=""
  while ((${#number} > 3)); do
    suffix=" ${number: -3}$suffix"
    number="${number:0:-3}"
  done
  printf '%s%s' "$number" "$suffix"
}

checkip_size() {
  local size
  if size="$(du -sm "$1" 2>/dev/null)" && [[ "$size" =~ ^([0-9]+)[[:space:]] ]]; then
    checkip_number "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

checkip_php_code() {
    [[ -f "$1" && -r "$1" ]] || return 0
    # Удаляем комментарии, сохраняя строковые литералы; PHP не выполняется.
    awk '
      BEGIN { single_quote = sprintf("%c", 39) }
      {
        code = ""
        started_in_string = (quote != "")
        for (pos = 1; pos <= length($0); pos++) {
          char = substr($0, pos, 1)
          next_char = substr($0, pos + 1, 1)
          if (block_comment) {
            if (char == "*" && next_char == "/") {
              block_comment = 0
              pos++
            }
            continue
          }
          if (quote != "") {
            code = code char
            if (escaped) escaped = 0
            else if (char == "\\") escaped = 1
            else if (char == quote) quote = ""
            continue
          }
          if (char == "/" && next_char == "*") {
            block_comment = 1
            code = code " "
            pos++
            continue
          }
          if ((char == "/" && next_char == "/") || char == "#") break
          code = code char
          if (char == single_quote || char == "\"") quote = char
        }
        if (!started_in_string) {
          sub(/^[[:space:]]*<\?php[[:space:]]*/, "", code)
          print code
        }
      }
    ' "$1" 2>/dev/null
}

checkip_php_string() {
    local php_file=$1
    local prefix=$2
    local suffix=$3
    local literal
    literal=$(checkip_php_code "$php_file" |
      sed -nE \
        -e "s@^[[:space:]]*${prefix}[[:space:]]*'([^']*)'[[:space:]]*${suffix}[[:space:]]*;.*@found:\\1@p" \
        -e "s@^[[:space:]]*${prefix}[[:space:]]*\"([^\"]*)\"[[:space:]]*${suffix}[[:space:]]*;.*@found:\\1@p" |
      head -n 1)
    [[ "$literal" == found:* ]] || return 1
    printf '%s' "${literal#found:}"
}

checkip_document_root() {
    local vhost_file=$1
    local site_directory=$2
    local document_root canonical_site joomla_root
    [[ -f "$vhost_file" && -r "$vhost_file" ]] || return 1
    document_root=$(awk '
      tolower($1) == "documentroot" {
        sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "")
        if ($0 ~ /^"/) {
          sub(/^"/, "")
          sub(/".*$/, "")
        } else {
          sub(/[[:space:]].*$/, "")
        }
        print
        exit
      }
    ' "$vhost_file") || return 1
    [[ "$document_root" == /* ]] || return 1
    canonical_site=$(cd -P -- "$site_directory" 2>/dev/null && pwd -P) || return 1
    document_root=$(cd -P -- "$document_root" 2>/dev/null && pwd -P) || return 1
    [[ -d "$document_root" ]] || return 1
    [[ "$document_root" == "$canonical_site" || "$document_root" == "$canonical_site/"* ]] || return 1
    # У Joomla с отдельным public манифест остаётся в корне сайта.
    if [[ "$document_root" != "$canonical_site" && -f "$canonical_site/administrator/manifests/files/joomla.xml" ]] &&
      joomla_root="$(rish_joomla_root_from_public_directory "$canonical_site" "$document_root")" &&
      [[ "$joomla_root" == "$canonical_site" ]]; then
        document_root="$joomla_root"
    fi
    printf '%s\n' "$document_root"
}

get_cms_info() {
    local site_root=$1
    local cms_name=""
    local cms_version=""
    if [[ -f "$site_root/administrator/manifests/files/joomla.xml" ]]; then
        cms_name="Joomla"
        cms_version=$(sed -nE 's@.*<version>[[:space:]]*([^<[:space:]]+)[[:space:]]*</version>.*@\1@p' \
          "$site_root/administrator/manifests/files/joomla.xml" 2>/dev/null | head -n 1)
    elif [[ -f "$site_root/wp-includes/version.php" ]]; then
        cms_name="WordPress"
        cms_version=$(checkip_php_string "$site_root/wp-includes/version.php" '\$wp_version[[:space:]]*=' '') || cms_version=""
    elif [[ -f "$site_root/bitrix/modules/main/classes/general/version.php" ]]; then
        cms_name="Bitrix"
        local bitrix_version_file="$site_root/bitrix/modules/main/classes/general/version.php"
        cms_version=$(checkip_php_string "$bitrix_version_file" "define[[:space:]]*\\([[:space:]]*['\"]SM_VERSION['\"][[:space:]]*," '\)') ||
          cms_version=$(checkip_php_string "$bitrix_version_file" 'const[[:space:]]+SM_VERSION[[:space:]]*=' '') || cms_version=""
    elif [[ -f "$site_root/core/docs/version.inc.php" || -f "$site_root/config.core.php" ]]; then
        cms_name="MODX"
        local core_path="$site_root/core/"
        local core_config="$site_root/config.core.php"
        local core_define="define[[:space:]]*\\([[:space:]]*['\"]MODX_CORE_PATH['\"][[:space:]]*,"
        local core_const='const[[:space:]]+MODX_CORE_PATH[[:space:]]*='
        if grep -Eq "^[[:space:]]*($core_define|$core_const)" < <(checkip_php_code "$core_config"); then
            core_path=""
            local core_style core_prefix core_suffix core_base relative_core
            for core_style in define const; do
                if [[ "$core_style" == define ]]; then
                    core_prefix=$core_define
                    core_suffix='\)'
                else
                    core_prefix=$core_const
                    core_suffix=''
                fi
                core_path=$(checkip_php_string "$core_config" "$core_prefix" "$core_suffix") || core_path=""
                [[ -n "$core_path" ]] && break
                # Поддерживаем также штатные пути относительно config.core.php.
                for core_base in 'dirname[[:space:]]*\([[:space:]]*__FILE__[[:space:]]*\)' '__DIR__'; do
                    relative_core=$(checkip_php_string "$core_config" "${core_prefix}[[:space:]]*${core_base}[[:space:]]*\\." "$core_suffix") || relative_core=""
                    if [[ "$relative_core" == /* ]]; then
                        core_path="$site_root$relative_core"
                        break
                    fi
                done
                [[ -n "$core_path" ]] && break
            done
        fi
        if [[ "$core_path" == /* && "$core_path" != *'$'* && "$core_path" != *'\'* ]]; then
            local modx_file="$core_path/docs/version.inc.php"
            local modx_major modx_minor modx_patch
            cms_version=$(checkip_php_string "$modx_file" "\\\$v\\[['\"]version['\"]\\][[:space:]]*=" '') || cms_version=""
            modx_major=$(checkip_php_string "$modx_file" "\\\$v\\[['\"]major_version['\"]\\][[:space:]]*=" '') || modx_major=""
            modx_minor=$(checkip_php_string "$modx_file" "\\\$v\\[['\"]minor_version['\"]\\][[:space:]]*=" '') || modx_minor=""
            if modx_patch=$(checkip_php_string "$modx_file" "\\\$v\\[['\"]patch_level['\"]\\][[:space:]]*=" '') &&
              [[ "$cms_version" =~ ^[0-9]+$ && "$modx_major" =~ ^[0-9]+$ && "$modx_minor" =~ ^[0-9]+$ && "$modx_patch" =~ ^[A-Za-z0-9._-]*$ ]]; then
                cms_version="$cms_version.$modx_major.$modx_minor"
                [[ -z "$modx_patch" ]] || cms_version+="-$modx_patch"
            else
                cms_version=""
            fi
        fi
    fi
    if [[ -z "$cms_name" ]]; then
        printf '%s' '-'
    elif [[ "$cms_version" =~ ^[0-9]+(\.[0-9]+)+([A-Za-z0-9.+_-]*)$ ]]; then
        printf '%s %s' "$cms_name" "$cms_version"
    else
        printf '%s ?' "$cms_name"
    fi
}

# Ширину считаем по видимому тексту до добавления цвета.
checkip_row() {
  local number="$1" address="$2" ip="$3" days="$4" cms="$5" php="$6" size="$7"
  local display="${8:-$address}" ip_color="" padding=$((address_width - ${#address}))
  [[ -n "$server_ip" && "$ip" == "$server_ip" ]] && ip_color="$GREEN"

  # Длинное имя оставляем целиком. Для IPv6 и длинной версии CMS даём место во второй строке.
  printf '%3s %s' "$number" "$display"
  if ((padding < 0 || ${#ip} > 15 || ${#cms} > 16)); then
    printf '\n'
    padding=$((address_width + 4))
    if ((${#ip} > 15)); then padding=$((padding - ${#ip} + 15)); fi
    if ((${#cms} > 16)); then padding=$((padding - ${#cms} + 16)); fi
    if ((padding < 0)); then padding=0; fi
  fi
  printf '%*s │ %s%-15s%s │ %*s%s │ %-16s │ %4s │ %*s%s\n' \
    "$padding" '' "$ip_color" "$ip" "$WHITE" "$((9 - ${#days}))" '' "$days" \
    "$cms" "$php" "$((11 - ${#size}))" '' "$size"
}

checkip_site() {
  local number="$1" path="$2" conf="$3" size="$4"
  local domain="${path##*/}" name protocol scheme="" scheme_color="" display ip="-" remote_ip ssl_days="-"
  local cms_root cms="-" php="-" version
  name="$domain"
  if [[ "$domain" == *xn--* ]]; then
    name="$(idn2 -d "$domain" 2>/dev/null)" || name="$domain"
  fi

  # Проверяем только ответ на HEAD без авторизации. Ошибка сертификата не должна
  # скрывать доступный HTTPS-сайт и срок его сертификата.
  display="$RED$name$WHITE"
  for protocol in https:// http://; do
    if remote_ip="$(timeout -k 1s 10s curl -q --noproxy '*' --connect-timeout 3 --max-time 8 \
      -s -k -I -o /dev/null -w '%{remote_ip}' "$protocol$domain" 2>/dev/null)" && [[ -n "$remote_ip" ]]; then
      ip="$remote_ip"
      scheme="$protocol"
      if [[ "$scheme" == https:// ]]; then
        checkip_certificate "$domain" "$ip" || :
      fi
      display="$scheme_color$scheme$WHITE$name"
      break
    fi
  done

  if cms_root="$(checkip_document_root "$conf" "$path")"; then
    cms="$(get_cms_info "$cms_root")"
  fi
  if version="$(get_site_php_version "$domain")"; then
    version="${version#php}"
    php="${version:0:1}.${version:1}"
  fi
  checkip_row "$number" "$scheme$name" "$ip" "$ssl_days" "$cms" "$php" "$size" "$display"
}

checkip_disk_usage() {
  local stats total available sites percent color
  if stats="$(df --output=size,avail -m /var/www 2>/dev/null)" &&
    read -r total available <<< "${stats##*$'\n'}" &&
    [[ "$total" =~ ^[1-9][0-9]*$ && "$available" =~ ^[0-9]+$ ]]; then
    percent=$((available * 100 / total))
    color="$GREEN"
    if ((percent < 15)); then
      color="$RED"
    elif ((percent < 30)); then
      color="$YELLOW"
    fi
    printf -- "${MSG[common.disk_total]}\n" "$(checkip_number "$total") ${MSG[common.mib]}"
    printf -- "${MSG[common.disk_free]}\n" "$color$(checkip_number "$available") ${MSG[common.mib]} ($percent%)$WHITE"
  else
    printf -- "${MSG[common.disk_stats_failed]}\n" /var/www >&2
  fi
  if sites="$(checkip_size /var/www)"; then
    sites+=" ${MSG[common.mib]}"
  else
    sites="${MSG[common.unknown]}"
  fi
  printf -- "${MSG[checkip.sites_size]}\n" "$sites"
}

CheckIP() (
  local RISH_HOME RISH_LANG=ru
  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || return 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages server_management || return 1
  rish_load_messages checkip || return 1
  source "$RISH_HOME/php_helpers.sh" || return 1
  source "$RISH_HOME/scripts/site_helpers.sh" || return 1
  if ! declare -F vertical_menu >/dev/null; then
    source "$RISH_HOME/windows.sh" || return 1
  fi

  local LC_ALL=C.UTF-8
  local server_ip user_dir path name conf size label columns address_width line
  local site_number=1
  clear
  printf '%s\n' "${MSG[checkip.legend]}"
  printf -- "${MSG[checkip.unreachable]}\n" "$RED${MSG[common.red]}$WHITE"
  printf -- "${MSG[checkip.local]}\n" "$GREEN${MSG[common.green]}$WHITE"
  printf -- "${MSG[checkip.other]}\n" "${MSG[common.white]}"
  printf -- "${MSG[checkip.mismatch]}\n\n" "${RED}https://$WHITE"

  server_ip="$(ip route get 1 2>/dev/null | awk '{for (i=1; i<NF; i++) if ($i=="src") {print $(i+1); exit}}')" || server_ip=""
  printf -- "${MSG[server.info.ip]}\n" "$GREEN${server_ip:-${MSG[common.unknown]}}$WHITE"

  read -r _ columns <<< "$(stty size 2>/dev/null)"
  [[ "$columns" =~ ^[1-9][0-9]*$ ]] || columns=120
  # Номер с отступом (4), пять разделителей (15), IP (15), SSL (9), CMS (16), PHP (4) и размер (11).
  address_width=$((columns - 74))
  if ((address_width < 1)); then address_width=1; fi
  printf -v line '%*s' "$columns" ''
  line="${line// /─}"
  printf '%s\n' "$line"
  printf -v label -- "${MSG[common.size_unit]}" "${MSG[common.mib]}"
  checkip_row '#' "${MSG[checkip.site]}" IP "${MSG[checkip.ssl_days]}" CMS PHP "$label"

  for user_dir in /var/www/*; do
    [[ -d "$user_dir/www" ]] || continue
    case "${user_dir##*/}" in cgi-bin|html) continue ;; esac
    printf '%s:\n' "$YELLOW${user_dir##*/}$WHITE"
    for path in "$user_dir"/www/*; do
      [[ -d "$path" ]] || continue
      name="${path##*/}"
      conf="/etc/httpd/conf.d/$name.conf"
      size="$(checkip_size "$path")" || size="-"
      if [[ -f "$conf" ]]; then
        checkip_site "$site_number" "$path" "$conf" "$size"
        site_number=$((site_number + 1))
      else
        printf -v label -- "${MSG[checkip.folder]}" "$name"
        checkip_row '' "$label" - - - - "$size"
      fi
    done
  done
  printf '%s\n' "$line"
  checkip_disk_usage
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}" || :
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  CheckIP
fi
