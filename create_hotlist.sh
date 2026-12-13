#!/usr/bin/env bash

rish_hotlist_entry() {
  local path="$1" label
  # Формат подписи берём из каталога, путь для перехода задаёт RISH.
  # shellcheck disable=SC2059
  printf -v label -- "$2" "${@:3}"
  printf 'ENTRY "%s – %s" URL "%s"\n' "$label" "$path" "$path"
}

function create_hotlist() (
  local hotlist_file="${1:-${HOME}/.config/mc/hotlist}"
  local RISH_HOME="${RISH_HOME:-$(dirname -- "${BASH_SOURCE[0]}")}"
  local installed
  local installed_versions
  local fpm_binary
  local max_site_name_length=0
  local sites
  local site_entry
  local site_label
  local site_name
  local site_padding
  local site_path
  local site_user
  local users
  local user

  # При вызове вне меню читаем язык из того же конфига RISH.
  if ! declare -F rish_load_messages >/dev/null; then
    unset RISH_LANG
    if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
      # shellcheck source=/dev/null
      source "$RISH_HOME/rish_config.sh" || return 1
    fi
    # shellcheck source=scripts/i18n.sh
    source "$RISH_HOME/scripts/i18n.sh" || return 1
  fi
  rish_load_messages hotlist || return 1

  mkdir -p "$(dirname "$hotlist_file")"
  # Проверка закладок сравнивает порядок URL, независимо от локали сеанса MC или SSH.
  mapfile -t sites < <(find "/var/www" -mindepth 3 -maxdepth 3 -type d -path "/var/www/*/www/*" -printf '%f\t%p\n' | LC_ALL=en_US.UTF-8 sort)
  for site_entry in "${sites[@]}"; do
    site_name="${site_entry%%$'\t'*}"
    if (( ${#site_name} > max_site_name_length )); then
      max_site_name_length=${#site_name}
    fi
  done
  printf 'GROUP "%s"\n' "${MSG[hotlist.sites]}" >"$hotlist_file"
  for site_entry in "${sites[@]}"; do
    site_name="${site_entry%%$'\t'*}"
    site_path="${site_entry#*$'\t'}"
    site_user="${site_path#/var/www/}"
    site_user="${site_user%%/*}"
    printf -v site_padding "%*s" "$((max_site_name_length - ${#site_name}))" ""
    site_padding="${site_padding// / }"
    site_label="${site_name}${site_padding} (${site_user})"
    printf 'ENTRY "%s" URL "%s"\n' "$site_label" "$site_path" >>"$hotlist_file"
  done
  {
    echo 'ENDGROUP'
    echo 'ENTRY "/etc" URL "/etc"'
    rish_hotlist_entry /root/rish RISH
    if [[ -d /root/rish/credentials && ! -L /root/rish/credentials ]]; then
      rish_hotlist_entry /root/rish/credentials "${MSG[hotlist.credentials]}"
    fi
    rish_hotlist_entry /etc/ssh/authorized_keys "${MSG[hotlist.sftp_keys]}"
    rish_hotlist_entry /var/www "${MSG[hotlist.users]}"
    rish_hotlist_entry /etc/httpd/conf.d "${MSG[hotlist.apache]}"
    printf 'GROUP "%s"\n' "${MSG[hotlist.php]}"
  } >>"$hotlist_file"
  mapfile -t installed_versions < <(
    shopt -s nullglob
    for fpm_binary in /opt/remi/php[0-9][0-9]/root/usr/sbin/php-fpm; do
      [[ -x "$fpm_binary" ]] || continue
      echo "$fpm_binary" | grep -oE 'php[0-9]{2}' | head -n 1
    done | sort -r | uniq
    shopt -u nullglob
  )
  for installed in "${installed_versions[@]}"; do
    rish_hotlist_entry "/etc/opt/remi/$installed/php-fpm.d" "${MSG[hotlist.php_pools]}" "$installed" >>"$hotlist_file"
    rish_hotlist_entry "/etc/opt/remi/$installed" "${MSG[hotlist.php_ini]}" "$installed" >>"$hotlist_file"
  done
  echo "ENDGROUP" >>"$hotlist_file"
  mapfile -t users < <(find "/var/www" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | grep -vE "^(cgi-bin|html)$" | LC_ALL=en_US.UTF-8 sort)
  for user in "${users[@]}"; do
    rish_hotlist_entry "/var/www/$user/www" "${MSG[hotlist.user_sites]}" "$user" >>"$hotlist_file"
  done
)
