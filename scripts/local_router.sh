#!/bin/bash
RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
CONFIG_FILE="$RISH_HOME/rish_config.sh"
unset RISH_LANG
if [[ ! -f "$CONFIG_FILE" ]]; then
    touch "$CONFIG_FILE" || exit 1
fi
# shellcheck source=/dev/null
source "$CONFIG_FILE" || exit 1
source "$RISH_HOME/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages local_router || exit 1
source "$RISH_HOME/windows.sh" || exit 1

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
WHITE=$'\033[0m'
clear

# Функция для запроса логина и пароля у пользователя
request_credentials() {
    printf '%s\n' "${MSG[local_router.login]}"
    read -r -e ROUTER_LOGIN
    if [ -z "$ROUTER_LOGIN" ]; then
        printf '%s\n' "${MSG[local_router.login_empty]}"
        exit 1
    fi
    # Сохраняем начало ввода, чтобы стереть и перенесённые строки пароля.
    printf '%s\n\e7' "${MSG[local_router.password]}"
    IFS= read -r -e ROUTER_PASSWORD
    printf '\e8\e[0J'
}

# Функция для проверки доступности IP-адреса роутера
check_router_ip() {
    if ping -c 1 -W 5 "$1" &> /dev/null; then
        return 0
    else
        return 1
    fi
}

# Проверяем, задан ли ROUTER_IP в конфигурационном файле
if [ -z "$ROUTER_IP" ]; then
    DEFAULT_ROUTER_IP=$(ip route | grep default | awk '{print $3}')
    if [ -z "$DEFAULT_ROUTER_IP" ]; then
        DEFAULT_ROUTER_IP="192.168.1.1"
        printf -- "${MSG[local_router.ip_default]}\n" "$YELLOW$DEFAULT_ROUTER_IP$WHITE"
    fi
    printf '%s\n' "${MSG[local_router.ip_prompt]}"
    read -r -e -i "$DEFAULT_ROUTER_IP" ROUTER_IP
    sed -i '/^ROUTER_IP=/d' "$CONFIG_FILE"
    echo "ROUTER_IP=\"$ROUTER_IP\"" >> "$CONFIG_FILE"
fi

# Проверяем доступность существующего ROUTER_IP
if ! check_router_ip "$ROUTER_IP"; then
    printf -- "${MSG[local_router.unreachable]}\n" "$RED$ROUTER_IP$WHITE"
    printf '%s\n' "${MSG[local_router.retry_ip]}"
    echo
    DEFAULT_ROUTER_IP=$(ip route | grep default | awk '{print $3}')
    if [ -z "$DEFAULT_ROUTER_IP" ]; then
        DEFAULT_ROUTER_IP="192.168.1.1"
    fi
    printf '%s\n' "${MSG[local_router.ip_prompt]}"
    read -r -e -i "$DEFAULT_ROUTER_IP" ROUTER_IP
    sed -i '/^ROUTER_IP=/d' "$CONFIG_FILE"
    echo "ROUTER_IP=\"$ROUTER_IP\"" >> "$CONFIG_FILE"
    if ! check_router_ip "$ROUTER_IP"; then
        echo
        printf -- "${MSG[local_router.unreachable]}\n" "$RED$ROUTER_IP$WHITE"
        printf '%s\n' "${MSG[local_router.check_connection]}"
        echo
        vertical_menu current 2 0 5 "${MSG[common.press_enter]}"
        exit 1
    fi
fi

printf -- "${MSG[local_router.ip]}\n" "$GREEN$ROUTER_IP$WHITE"

# Директория для хранения временных файлов
WORK_DIR="$RISH_HOME"
COOKIE_JAR="$WORK_DIR/cookies.txt"
HEADER_FILE="$WORK_DIR/headers.txt"
RESPONSE_FILE="$WORK_DIR/response.txt"
DELETE_RESPONSE_FILE="$WORK_DIR/delete_response.txt"

# Функция для аутентификации
authenticate() {
    # Получаем актуальный challenge и realm
    curl -s -D "$HEADER_FILE" -o /dev/null -c "$COOKIE_JAR" "http://$ROUTER_IP/auth"
    TOKEN=$(awk -F': ' '/X-NDM-Challenge:/ {print $2}' "$HEADER_FILE" | tr -d '\r')
    REALM=$(awk -F': ' '/X-NDM-Realm:/ {print $2}' "$HEADER_FILE" | tr -d '\r')
    [ -z "$REALM" ] && REALM="Keenetic"

    # Обновляем переменные из конфига (очищаем текущие значения)
    unset ROUTER_LOGIN MD5_HASH REALM_SAVED
    # shellcheck source=/dev/null
    [ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

    # Проверяем, что ВСЕ поля есть и md5 соответствует актуальному realm
    if [ -z "$ROUTER_LOGIN" ] || [ -z "$MD5_HASH" ] || [ -z "$REALM_SAVED" ] || [ "$REALM_SAVED" != "$REALM" ]; then
        request_credentials
        MD5_HASH=$(echo -n "$ROUTER_LOGIN:$REALM:$ROUTER_PASSWORD" | openssl md5 | awk '{print $2}')
        # Обновляем только при полной информации
        sed -i '/^MD5_HASH=/d' "$CONFIG_FILE"
        sed -i '/^ROUTER_LOGIN=/d' "$CONFIG_FILE"
        sed -i '/^REALM_SAVED=/d' "$CONFIG_FILE"
        echo "ROUTER_LOGIN=\"$ROUTER_LOGIN\"" >> "$CONFIG_FILE"
        echo "MD5_HASH=\"$MD5_HASH\"" >> "$CONFIG_FILE"
        echo "REALM_SAVED=\"$REALM\"" >> "$CONFIG_FILE"
      curl -s -D "$HEADER_FILE" -o /dev/null -c "$COOKIE_JAR" "http://$ROUTER_IP/auth"
      TOKEN=$(awk -F': ' '/X-NDM-Challenge:/ {print $2}' "$HEADER_FILE" | tr -d '\r')
      REALM=$(awk -F': ' '/X-NDM-Realm:/ {print $2}' "$HEADER_FILE" | tr -d '\r')
      [ -z "$REALM" ] && REALM="Keenetic"

    fi

    PASSWORD_HASH=$(echo -n "$TOKEN$MD5_HASH" | openssl sha256 | awk '{print $2}')
    AUTH_DATA=$(printf '{"login":"%s","password":"%s"}' "$ROUTER_LOGIN" "$PASSWORD_HASH")
    response=$(curl -s -o /dev/null -w "%{http_code}" -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
        -X POST "http://$ROUTER_IP/auth" \
        -H "Content-Type: application/json" \
        -d "$AUTH_DATA")

    if [ "$response" -eq 200 ]; then
        return 0
    else
        printf -- "${MSG[local_router.auth_failed]}\n" "$RED$response$WHITE"
        printf '%s\n' "${MSG[local_router.retry_login]}"
        sed -i '/^MD5_HASH=/d' "$CONFIG_FILE"
        sed -i '/^ROUTER_LOGIN=/d' "$CONFIG_FILE"
        sed -i '/^REALM_SAVED=/d' "$CONFIG_FILE"
        authenticate
    fi
}

# --- Save Keenetic configuration (NDMS3) ---
save_config() {
  local url="http://$ROUTER_IP/rci/system/configuration/save"
  local code

  code=$(curl --connect-timeout 10 -m 10 -s -o /dev/null -w "%{http_code}" \
    -b "$COOKIE_JAR" -X POST "$url" \
    -H "Content-Type: application/json" -d "{}")

  if [ "$code" -eq 401 ]; then
    printf '%s\n' "${MSG[local_router.session_expired]}"
    authenticate
    code=$(curl --connect-timeout 10 -m 10 -s -o /dev/null -w "%{http_code}" \
      -b "$COOKIE_JAR" -X POST "$url" \
      -H "Content-Type: application/json" -d "{}")
  fi

  if [ "$code" -eq 200 ]; then
    printf -- "${MSG[local_router.saved]}\n" "$GREEN" "$WHITE"
  else
    printf -- "${MSG[local_router.save_failed]}\n" "$RED$code$WHITE"
  fi
}



add_domain() {
    local domain="$1"
    local ip_address="$2"
    ADD_URL="http://$ROUTER_IP/rci/ip/host/"
    ADD_DATA=$(printf '{"domain":"%s","address":"%s"}' "$domain" "$ip_address")
    RESPONSE_CODE=$(curl --connect-timeout 10 -m 10 -s -o "$RESPONSE_FILE" -w "%{http_code}" -b "$COOKIE_JAR" \
        -X POST "$ADD_URL" \
        -H "Content-Type: application/json" \
        -d "$ADD_DATA")

    if [ "$RESPONSE_CODE" -eq 401 ]; then
        printf '%s\n' "${MSG[local_router.session_expired]}"
        authenticate
        RESPONSE_CODE=$(curl --connect-timeout 10 -m 10 -s -o "$RESPONSE_FILE" -w "%{http_code}" -b "$COOKIE_JAR" \
            -X POST "$ADD_URL" \
            -H "Content-Type: application/json" \
            -d "$ADD_DATA")
    fi

    if [ "$RESPONSE_CODE" -eq 200 ]; then
        printf -- "${MSG[local_router.added]}\n" "$GREEN$domain$WHITE" "$GREEN$ip_address$WHITE"
        save_config
    else
        printf -- "${MSG[local_router.add_failed]}\n" "$domain" "$RED$RESPONSE_CODE$WHITE"
        cat "$RESPONSE_FILE"
    fi
    rm -f "$RESPONSE_FILE"
}

delete_domain() {
    DELETE_URL="http://$ROUTER_IP/rci/ip/host/?domain=$selected_domain"
    RESPONSE_CODE=$(curl -s -o "$DELETE_RESPONSE_FILE" -w "%{http_code}" -b "$COOKIE_JAR" \
        -X DELETE "$DELETE_URL")

    if [ "$RESPONSE_CODE" -eq 401 ]; then
        printf '%s\n' "${MSG[local_router.session_expired]}"
        authenticate
        RESPONSE_CODE=$(curl -s -o "$DELETE_RESPONSE_FILE" -w "%{http_code}" -b "$COOKIE_JAR" \
            -X DELETE "$DELETE_URL")
    fi

    if [ "$RESPONSE_CODE" -eq 200 ]; then
        printf -- "${MSG[local_router.deleted]}\n" "$GREEN$selected_domain$WHITE"
        save_config
    else
        printf -- "${MSG[local_router.delete_failed]}\n" "$selected_domain" "$RED$RESPONSE_CODE$WHITE"
        cat "$DELETE_RESPONSE_FILE"
    fi
    rm -f "$DELETE_RESPONSE_FILE"
}

while true
do
  authenticate
  RESPONSE_CODE=$(curl -s -o "$RESPONSE_FILE" -w "%{http_code}" -b "$COOKIE_JAR" "http://$ROUTER_IP/rci/show/running-config")

  if [ "$RESPONSE_CODE" -eq 401 ]; then
      printf '%s\n' "${MSG[local_router.session_expired]}"
      authenticate
      RESPONSE_CODE=$(curl -s -o "$RESPONSE_FILE" -w "%{http_code}" -b "$COOKIE_JAR" "http://$ROUTER_IP/rci/show/running-config")
  fi

  if [[ "$RESPONSE_CODE" != 200 ]]; then
      printf -- "${MSG[local_router.list_failed]}\n" "$RED$RESPONSE_CODE$WHITE"
      rm -f "$RESPONSE_FILE"
      vertical_menu current 2 0 5 "${MSG[common.press_enter]}"
      exit 1
  fi
  RESPONSE_CONTENT=$(<"$RESPONSE_FILE")
  rm -f "$RESPONSE_FILE"

  messages=$(printf '%s\n' "$RESPONSE_CONTENT" | sed -n '/"message": \[/,/^[[:space:]]*\]/p' | sed -E '1d;$d;s/^[[:space:]]*"//;s/",?$//')
  mapfile -t array < <(echo "$messages" | grep "^ip host" | tr -d '\r')
  echo
  printf '%s\n' "${MSG[local_router.choose]}" "${MSG[local_router.exit_hint]}"
  echo

  record_menu=("${MSG[local_router.add]}")
  record_domains=()
  if (( ${#array[@]} )); then
    max_length=0
    unset domains_ips
    declare -A domains_ips
    for line in "${array[@]}"; do
        read -r _ _ domain ip <<< "$line"
        domains_ips["$domain"]="$ip"
        domain_length=${#domain}
        if (( domain_length > max_length )); then
            max_length=$domain_length
        fi
    done

    # Выбор записи зависит от индекса, а не от текста строки меню.
    mapfile -t record_domains < <(printf '%s\n' "${!domains_ips[@]}" | sort)
    for domain in "${record_domains[@]}"; do
        printf -v formatted_line '%-*s %s' "$max_length" "$domain" "${domains_ips[$domain]}"
        record_menu+=("$formatted_line")
    done
  fi

  vertical_menu current 2 30 30 "${record_menu[@]}"
  choice=$?
  if (( choice > 254 )); then
      exit
  fi

  if (( choice == 0 )); then
    conf_dir="/etc/httpd/conf.d"
    domain_files=()
    for file in "$conf_dir"/*.conf; do
        [[ -f "$file" ]] || continue
        filename=$(basename "$file")
        if [[ "$filename" == "userdir.conf" || "$filename" == "welcome.conf" || "$filename" == "ssl.conf" || \
              "$filename" == "README" || "$filename" == "000-default.conf" || "$filename" == "000-default-ssl.conf" ]]; then
            continue
        fi
        if [[ "$filename" == php*php.conf ]]; then
            continue
        fi
        if [[ "$filename" == *-ssl.conf ]]; then
            continue
        fi
        if [[ "$filename" == autoindex.conf ]]; then
            continue
        fi
        domain="${filename%.conf}"
        domain_files+=("$domain")
    done

    sorted_domains=()
    if (( ${#domain_files[@]} )); then
        mapfile -t sorted_domains < <(printf '%s\n' "${domain_files[@]}" | sort)
    else
        printf '%s! %s\n' "$YELLOW${MSG[common.warning]}$WHITE" "${MSG[local_router.no_sites]}"
        printf '%s\n' "${MSG[local_router.site_hint]}"
        echo
    fi

    printf '%s\n' "${MSG[local_router.choose_domain]}" "${MSG[local_router.exit_hint]}"
    vertical_menu current 2 30 30 "${MSG[local_router.manual]}" "${sorted_domains[@]}"
    choice=$?
    if (( choice > 254 )); then
        exit
    fi

    if (( choice == 0 )); then
        printf '%s\n' "${MSG[local_router.domain_prompt]}"
        read -r -e selected_domain
        selected_domain=$(echo "$selected_domain" | xargs)
        if [ -z "$selected_domain" ]; then
            printf '%s\n' "${MSG[local_router.domain_empty]}"
            vertical_menu current 2 0 5 "${MSG[common.press_enter]}"
            exit 1
        fi
    else
        selected_domain="${sorted_domains[choice - 1]}"
    fi

    ip_address=$(hostname -I | awk '{print $1}')

    echo
    printf -- "${MSG[local_router.preview]}\n" "$GREEN$selected_domain$WHITE" "$GREEN$ip_address$WHITE"
    echo
    printf -v add_one -- "${MSG[local_router.add_one]}" "$selected_domain"
    printf -v add_www -- "${MSG[local_router.add_www]}" "$selected_domain" "www.$selected_domain"
    vertical_menu current 2 0 5 "$add_one" "$add_www" "${MSG[common.cancel]}"
    choice=$?
    case "$choice" in
    0)
      add_domain "$selected_domain" "$ip_address"
      ;;
    1)
      add_domain "$selected_domain" "$ip_address"
      add_domain "www.$selected_domain" "$ip_address"
      ;;
    *)
      ;;
    esac
  else
    selected_domain="${record_domains[choice - 1]}"

    echo
    printf -- "${MSG[local_router.confirm_delete]}\n" "$RED$selected_domain$WHITE"
    echo
    if vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"
    then
      delete_domain
    fi
  fi

  rm -f "$COOKIE_JAR" "$HEADER_FILE"
  echo
done
