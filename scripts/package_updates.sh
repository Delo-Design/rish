#!/usr/bin/env bash

RISH_HOME="${RISH_HOME:-/root/rish}"

GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'

RISH_LANG=ru
if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
  RISH_LANG="$(source "$RISH_HOME/rish_config.sh" >/dev/null && printf '%s' "$RISH_LANG")" || exit 1
fi
source "$RISH_HOME/scripts/i18n.sh" || exit 1
for section in common update apache package_updates; do
  rish_load_messages "$section" || exit 1
done
source "$RISH_HOME/windows.sh" || exit 1
source "$RISH_HOME/php_helpers.sh" || exit 1

PrintMessage() {
  printf -- "${MSG[$1]}\n" "${@:2}"
}

printf -v PHP_TITLE -- "${MSG[update.check_package]}" PHP
printf -v APACHE_TITLE -- "${MSG[update.check_package]}" Apache
printf -v MARIADB_TITLE -- "${MSG[update.check_package]}" MariaDB

PACKAGE_UPDATES_FROM_SUMMARY=0
[[ "${2:-}" == --from-summary ]] && PACKAGE_UPDATES_FROM_SUMMARY=1
PACKAGE_UPDATES_INSTALLED=0
PACKAGE_UPDATES=()
APACHE_UPDATE_PACKAGES=("httpd*" "mod_ssl" "mod_http2" "openssl" "openssl-libs")
MARIADB_UPDATE_PACKAGES=("MariaDB-*" "galera" "galera-[0-9]*")

PackageMatchesPattern() {
  local package="$1" pattern
  shift
  for pattern in "$@"; do
    # Правая часть сравнения должна работать как шаблон RPM.
    # shellcheck disable=SC2053
    [[ "$package" == $pattern ]] && return 0
  done
  return 1
}

PrintPackageUpdates() {
  local update_line
  local package_name
  local package_version
  local package_repo
  local version_main
  local version_suffix

  for update_line in "$@"; do
    read -r package_name package_version package_repo <<< "$update_line"
    version_main="$package_version"
    version_suffix=""
    if [[ "$package_version" == *.el* ]]; then
      version_main="${package_version%%.el*}"
      version_suffix="${package_version#"$version_main"}"
    fi
    printf '  %s %s%s %s\n' "$package_name" "$GREEN$version_main$WHITE" "$version_suffix" "$package_repo"
  done
}

CheckApacheConfig() {
  local configtest_output
  local configtest_status

  configtest_output="$(apachectl configtest 2>&1)"
  configtest_status=$?
  printf '%s\n' "$configtest_output"

  if grep -q 'AH01882' <<< "$configtest_output"; then
    PrintMessage packages.apache.ssl "${RED}mod_ssl$WHITE"
    return 1
  fi

  if ((configtest_status != 0)); then
    PrintMessage packages.apache.invalid "$RED" "$WHITE"
    return 1
  fi
}

ReadServicesNeedingRestart() {
  local -n services_ref="$1"
  local services_output
  local service_name
  local diagnostics_output
  local diagnostics_file
  local status
  local -A seen_services=()
  local -a unrecognized_lines=()

  services_ref=()

  if ! command -v needs-restarting >/dev/null 2>&1; then
    echo
    PrintMessage common.command_missing "${YELLOW}needs-restarting$WHITE"
    PrintMessage packages.services.failed
    return 1
  fi

  if ! diagnostics_file="$(mktemp /tmp/rish-needs-restarting.XXXXXX)"; then
    echo
    PrintMessage common.temp_file_failed
    PrintMessage packages.services.failed
    return 1
  fi

  services_output="$(needs-restarting -s 2>"$diagnostics_file")"
  status=$?
  diagnostics_output="$(cat "$diagnostics_file")" || status=1
  rm -f "$diagnostics_file"

  if [[ -n "$diagnostics_output" ]]; then
    echo
    PrintMessage packages.services.diagnostics "${YELLOW}needs-restarting$WHITE"
    printf '%s\n' "$diagnostics_output"
    if ((status == 0)); then
      PrintMessage packages.services.incomplete "${YELLOW}needs-restarting -s$WHITE"
    fi
  fi

  if ((status != 0)); then
    echo
    PrintMessage packages.services.failed
    if [[ -n "$services_output" ]]; then
      printf '%s\n' "$services_output"
    fi
    return 1
  fi

  if [[ -z "$services_output" ]]; then
    echo
    if [[ -n "$diagnostics_output" ]]; then
      PrintMessage packages.services.empty needs-restarting
    else
      PrintMessage packages.services.none
    fi
    return 1
  fi

  while IFS= read -r service_name; do
    [[ -n "$service_name" ]] || continue
    # В systemctl передаём только точные имена служб, без шаблонов.
    if [[ "$service_name" =~ ^[-A-Za-z0-9_.:@\\]+\.service$ ]]; then
      if [[ -z "${seen_services[$service_name]:-}" ]]; then
        services_ref+=("$service_name")
        seen_services["$service_name"]=1
      fi
    else
      unrecognized_lines+=("$service_name")
    fi
  done <<< "$services_output"

  if ((${#unrecognized_lines[@]} > 0)); then
    echo
    PrintMessage packages.services.unrecognized
    printf '%s\n' "${unrecognized_lines[@]}"
    PrintMessage packages.services.incomplete "${YELLOW}needs-restarting -s$WHITE"
  fi
  if ((${#services_ref[@]} == 0)); then
    echo
    PrintMessage packages.services.empty needs-restarting
    return 1
  fi

  echo
  PrintMessage packages.services.restart
  for service_name in "${services_ref[@]}"; do
    printf '  %s\n' "$YELLOW$service_name$WHITE"
  done
  return 0
}

RestartPendingService() {
  local service_name="$1" fpm_binary

  # Список needs-restarting общий для всех обновлений, в том числе после неудачного configtest.
  case "$service_name" in
    httpd.service)
      if ! CheckApacheConfig; then
        PrintMessage apache.restart.config_error
        return 1
      fi
      ;;
    php[0-9][0-9]-php-fpm.service|php-fpm.service)
      fpm_binary=/usr/sbin/php-fpm
      if [[ "$service_name" != php-fpm.service ]]; then
        fpm_binary="/opt/remi/${service_name%-php-fpm.service}/root/usr/sbin/php-fpm"
      fi
      if ! "$fpm_binary" -t; then
        PrintMessage common.fpm.invalid "${RED}${service_name}${WHITE}"
        return 1
      fi
      ;;
  esac

  PrintMessage packages.services.restarting "${YELLOW}${service_name}${WHITE}"
  if ! systemctl try-restart -- "$service_name"; then
    PrintMessage packages.services.restart_failed "${RED}${service_name}${WHITE}"
  elif systemctl is-active --quiet -- "$service_name"; then
    PrintMessage packages.services.restarted "${GREEN}${service_name}${WHITE}"
  else
    PrintMessage packages.services.inactive "${YELLOW}${service_name}${WHITE}"
  fi
}

SelectAndRestartService() {
  local -a services=("$@")
  local -a items=()
  local page_start=0 page_end previous_index next_index back_index choice

  while true; do
    # vertical_menu возвращает индекс в коде завершения, 255 используется для Esc.
    page_end=$((page_start + 250))
    ((page_end <= ${#services[@]})) || page_end=${#services[@]}
    items=("${services[@]:page_start:page_end-page_start}")
    previous_index=-1
    next_index=-1
    if ((page_start > 0)); then
      previous_index=${#items[@]}
      items+=("${MSG[common.previous_page]}")
    fi
    if ((page_end < ${#services[@]})); then
      next_index=${#items[@]}
      items+=("${MSG[common.next_page]}")
    fi
    back_index=${#items[@]}
    items+=("${MSG[common.back]}")

    vertical_menu current 2 12 5 "default=$back_index" "${items[@]}"
    choice=$?
    if ((choice == 255 || choice == back_index || choice >= ${#items[@]})); then
      return 1
    elif ((choice == previous_index)); then
      page_start=$((page_start - 250))
    elif ((choice == next_index)); then
      page_start=$page_end
    else
      RestartPendingService "${services[page_start+choice]}"
      return 0
    fi
  done
}

PromptServicesRestart() {
  local service_name

  PrintMessage packages.services.warning
  while true; do
    vertical_menu current 2 0 5 default=2 "${MSG[packages.services.restart_all]}" \
      "${MSG[packages.services.select]}" "${MSG[common.skip]}"
    case $? in
      0)
        for service_name in "$@"; do
          RestartPendingService "$service_name"
        done
        return 0
        ;;
      1)
        SelectAndRestartService "$@" && return 0
        ;;
      *) return 1 ;;
    esac
  done
}

ReportServicesNeedingRestart() {
  local -a services=()

  while ReadServicesNeedingRestart services; do
    if [[ -t 0 && -t 1 ]] && PromptServicesRestart "${services[@]}"; then
      PrintMessage packages.services.recheck
    else
      PrintMessage packages.services.later
      return 0
    fi
  done
  return 0
}

ReportRebootRequired() {
  local reboot_output
  local diagnostics_output
  local diagnostics_file
  local status
  local reboot_result="unknown"
  local unknown="$YELLOW${MSG[common.undetermined]}$WHITE"

  echo
  if ! command -v needs-restarting >/dev/null 2>&1; then
    PrintMessage common.command_missing "${YELLOW}needs-restarting$WHITE"
    PrintMessage packages.reboot.unknown "$unknown"
    return 0
  fi

  if ! diagnostics_file="$(mktemp /tmp/rish-reboot-check.XXXXXX)"; then
    PrintMessage common.temp_file_failed
    PrintMessage packages.reboot.unknown "$unknown"
    return 0
  fi

  reboot_output="$(LC_ALL=C LANGUAGE=C needs-restarting -r 2>"$diagnostics_file")"
  status=$?
  if ! diagnostics_output="$(cat "$diagnostics_file")"; then
    rm -f "$diagnostics_file"
    PrintMessage packages.reboot.read_failed
    PrintMessage packages.reboot.unknown "$unknown"
    return 0
  fi
  rm -f "$diagnostics_file"

  # Код 1 также возвращается при ошибках DNF, поэтому проверяем текст результата.
  if [[ -z "$diagnostics_output" ]]; then
    if ((status == 0)) \
      && grep -Fxq 'Reboot should not be necessary.' <<< "$reboot_output" \
      && ! grep -Fxq 'Reboot is required to fully utilize these updates.' <<< "$reboot_output"; then
      reboot_result="not_required"
    elif ((status == 1)) \
      && grep -Fxq 'Reboot is required to fully utilize these updates.' <<< "$reboot_output" \
      && ! grep -Fxq 'Reboot should not be necessary.' <<< "$reboot_output"; then
      reboot_result="required"
    fi
  fi

  case "$reboot_result" in
    not_required)
      PrintMessage packages.reboot.no "$GREEN" "$WHITE"
      ;;
    required)
      if bash "${RISH_HOME}/rish_check.sh" --check-boot; then
        PrintMessage packages.reboot.yes "$YELLOW" "$WHITE" "${YELLOW}reboot${WHITE}"
      else
        PrintMessage packages.reboot.unknown "$unknown"
      fi
      ;;
    *)
      PrintMessage packages.reboot.diagnostics "${YELLOW}needs-restarting -r$WHITE" "$status"
      [[ -z "$reboot_output" ]] || printf '%s\n' "$reboot_output"
      [[ -z "$diagnostics_output" ]] || printf '%s\n' "$diagnostics_output"
      PrintMessage packages.reboot.unknown "$unknown"
      ;;
  esac
  return 0
}

ReportKernelBootSelection() {
  local running_kernel default_kernel grub_environment next_entry

  echo
  running_kernel="$(uname -r 2>/dev/null)"
  PrintMessage common.kernel_running "${running_kernel:-${MSG[common.undetermined]}}"

  if default_kernel="$(grubby --default-kernel 2>/dev/null)" && [[ "$default_kernel" == /boot/vmlinuz-?* ]]; then
    PrintMessage common.kernel_default "${default_kernel#/boot/vmlinuz-}"
  else
    PrintMessage common.kernel_default "${MSG[common.undetermined]}"
  fi

  if grub_environment="$(grub2-editenv - list 2>/dev/null)"; then
    next_entry="$(sed -n 's/^next_entry=//p' <<< "$grub_environment")"
    if [[ -n "$next_entry" ]]; then
      PrintMessage packages.kernel.once "$next_entry"
    fi
  fi
}

FindPackageUpdates() {
  local title="$1"
  shift
  local -a packages=("$@")

  PACKAGE_UPDATES=()

  printf '\n%s\n' "$GREEN$title$WHITE"
  if [[ "${#packages[@]}" -eq 0 ]]; then
    PrintMessage packages.no_packages
    return 0
  fi

  PrintMessage packages.checking
  QueryPackageUpdates check-update "${packages[@]}" || return 1
  if ((!PACKAGE_UPDATES_FROM_SUMMARY || ${#PACKAGE_UPDATES[@]})) || [[ ! -t 0 || ! -t 1 ]]; then
    return 0
  fi

  echo
  vertical_menu current 2 0 5 default=0 "${MSG[common.return_to_summary]}" "${MSG[packages.refresh]}"
  case $? in
    1)
      PrintMessage packages.refreshing
      QueryPackageUpdates --refresh check-update "${packages[@]}"
      ;;
    *)
      # Пользователь уже выбрал возврат к сводке или нажал Esc.
      return 10
      ;;
  esac
}

QueryPackageUpdates() {
  local check_output
  local check_output_file
  local -a statuses

  if ! check_output_file="$(mktemp /tmp/rish-package-update.XXXXXX)"; then
    PrintMessage common.temp_file_failed
    return 1
  fi
  dnf "$@" 2>&1 \
    | tee "$check_output_file" \
    | awk 'NF == 0 || ! /^[[:alnum:]_.:+-]+\.[[:alnum:]_]+[[:space:]]/ {print}'
  statuses=("${PIPESTATUS[@]}")
  if ((statuses[1] || statuses[2] || (statuses[0] != 0 && statuses[0] != 100))) \
    || ! check_output="$(cat "$check_output_file")"; then
    rm -f "$check_output_file"
    PrintMessage packages.check_failed
    return 1
  fi
  rm -f "$check_output_file"
  if ((statuses[0] == 0)); then
    PrintMessage packages.none
    return 0
  fi

  mapfile -t PACKAGE_UPDATES < <(awk 'NF >= 3 && /^[[:alnum:]_.:+-]+\.[[:alnum:]_]+[[:space:]]/ {print $1 " " $2 " " $3}' <<< "$check_output")
  if [[ "${#PACKAGE_UPDATES[@]}" -eq 0 ]]; then
    PrintMessage packages.unreadable
    return 1
  fi

  echo
  PrintMessage packages.available
  PrintPackageUpdates "${PACKAGE_UPDATES[@]}"
}

CheckPackageUpdates() {
  local title="$1"
  shift
  local -a packages=("$@")

  PACKAGE_UPDATES_INSTALLED=0
  FindPackageUpdates "$title" "${packages[@]}" || return "$?"
  [[ "${#PACKAGE_UPDATES[@]}" -gt 0 ]] || return 0

  echo
  PrintMessage packages.confirm
  if ! vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    PrintMessage packages.cancelled
    return 0
  fi

  echo
  PrintMessage packages.installing
  if dnf update -y "${packages[@]}"; then
    PACKAGE_UPDATES_INSTALLED=1
    echo
    PrintMessage packages.complete "$GREEN" "$WHITE"
    PrintMessage packages.fix
    if ! bash "${RISH_HOME}/rish_check.sh" fix; then
      PrintMessage packages.fix_failed "$YELLOW" "$WHITE"
    fi
    return 0
  else
    PrintMessage packages.failed "$RED" "$WHITE"
    return 1
  fi
}

PromptApacheRestart() {
  echo
  PrintMessage packages.apache.installed "${GREEN}Apache$WHITE"
  PrintMessage packages.apache.restart
  PrintMessage packages.apache.warning
  PrintMessage packages.apache.confirm
  if ! vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    PrintMessage packages.apache.deferred
    return 0
  fi

  echo
  PrintMessage packages.apache.check "${GREEN}apachectl configtest$WHITE"
  if ! CheckApacheConfig; then
    PrintMessage apache.restart.config_error
    return 1
  fi

  PrintMessage apache.restart.starting
  PrintMessage packages.apache.restarting "${GREEN}systemctl restart httpd$WHITE"
  if systemctl restart httpd; then
    PrintMessage apache.restart.success "${GREEN}Apache$WHITE"
  else
    PrintMessage apache.restart.failed
    return 1
  fi
}

GetPhpUpdatePackages() {
  local -n result_ref="$1"
  local installed_packages php_version

  if ! installed_packages="$(rpm -qa --qf '%{NAME}\n')"; then
    PrintMessage packages.list_failed PHP >&2
    return 1
  fi

  while IFS= read -r php_version; do
    result_ref+=("${php_version}-*")
  done < <(get_installed_php_versions)

  if grep -qE '^php[0-9]{2}-php-pecl-imagick-im7' <<< "$installed_packages"; then
    result_ref+=("ImageMagick7-*")
  fi
  if grep -qE '^php[0-9]{2}-php-pecl-imagick-im6' <<< "$installed_packages"; then
    result_ref+=("ImageMagick6-*")
  fi
}

CheckPhpUpdates() {
  local -a packages=()

  GetPhpUpdatePackages packages || return "$?"
  CheckPackageUpdates "$PHP_TITLE" "${packages[@]}" || return "$?"
  if [[ "$PACKAGE_UPDATES_INSTALLED" -eq 1 ]]; then
    ReportServicesNeedingRestart
  fi
}

CheckApacheUpdates() {
  local restart_status=0

  CheckPackageUpdates "$APACHE_TITLE" "${APACHE_UPDATE_PACKAGES[@]}" || return "$?"
  if [[ "$PACKAGE_UPDATES_INSTALLED" -eq 1 ]]; then
    if ! PromptApacheRestart; then
      restart_status=1
    fi
    ReportServicesNeedingRestart
    ReportRebootRequired
    return "$restart_status"
  fi
}

ReportCriticalComponentUpdates() {
  local menu_item="$1" critical_packages="$2" package
  local -a matches=()
  shift 2

  while IFS= read -r package; do
    if PackageMatchesPattern "$package" "$@"; then
      matches+=("$package")
    fi
  done <<< "$critical_packages"

  if ((${#matches[@]})); then
    echo
    PrintMessage packages.critical.component "$menu_item"
    printf '  %s\n' "${matches[@]}"
  fi
}

ReadCriticalAdvisories() (
  local transcript_file
  local -a statuses

  if ! transcript_file="$(mktemp /tmp/rish-critical-advisories.XXXXXX)"; then
    PrintMessage common.temp_file_failed >&2
    exit 1
  fi
  trap 'rm -f -- "$transcript_file"' EXIT

  LC_ALL=C LANGUAGE=C dnf --refresh --color=never --debuglevel=2 --errorlevel=3 \
    --setopt=disable_excludes= updateinfo list --updates --sec-severity=Critical 2>&1 \
    | tee -- "$transcript_file" >&2
  statuses=("${PIPESTATUS[@]}")

  if grep -Fq 'Ignoring repositories:' "$transcript_file"; then
    PrintMessage packages.critical.incomplete >&2
  fi
  ((statuses[0] == 0)) || exit "${statuses[0]}"
  ((statuses[1] == 0)) || exit "${statuses[1]}"
  cat -- "$transcript_file"
)

CheckCriticalUpdates() {
  local advisories critical_packages pattern
  local -a php_packages=() exclusions=()

  echo
  PrintMessage packages.critical.check
  GetPhpUpdatePackages php_packages || return "$?"
  advisories="$(ReadCriticalAdvisories)" || return "$?"
  # Приглашение DNF может оказаться на той же строке, что и первый бюллетень.
  critical_packages="$(awk 'NF >= 3 && $(NF - 1) == "Critical/Sec." {
    package = $NF
    if (sub(/-[^-]+-[^-]+$/, "", package) && !seen[package]++) print package
  }' <<< "$advisories")" || return "$?"

  ReportCriticalComponentUpdates "$PHP_TITLE" "$critical_packages" "${php_packages[@]}"
  ReportCriticalComponentUpdates "$APACHE_TITLE" "$critical_packages" "${APACHE_UPDATE_PACKAGES[@]}"
  ReportCriticalComponentUpdates "$MARIADB_TITLE" "$critical_packages" "${MARIADB_UPDATE_PACKAGES[@]}"

  for pattern in "${php_packages[@]}" "${APACHE_UPDATE_PACKAGES[@]}" "${MARIADB_UPDATE_PACKAGES[@]}"; do
    exclusions+=("--exclude=$pattern")
  done

  echo
  PrintMessage packages.critical.dependency
  dnf upgrade-minimal --sec-severity=Critical \
    --setopt=disable_excludes= --setopt=assumeyes=False --setopt=assumeno=False --setopt=defaultyes=False \
    "${exclusions[@]}" || return "$?"

  ReportServicesNeedingRestart
  ReportRebootRequired
  ReportKernelBootSelection
}

ReadMariaDbVersion() {
  local result
  local version
  local sql_check

  if ! result="$(mariadb --protocol=socket -uroot --connect-timeout=5 -NBe 'SELECT VERSION(); SELECT 1;')"; then
    PrintMessage packages.db.sql_failed >&2
    return 1
  fi
  version="${result%%$'\n'*}"
  sql_check="${result#*$'\n'}"
  if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ || "$sql_check" != "1" ]]; then
    PrintMessage packages.db.sql_unexpected >&2
    return 1
  fi
  printf '%s\n' "$version"
}

StartMariaDbAfterUpdate() {
  local expected_branch="$1"
  local version

  PrintMessage common.service_starting MariaDB
  if ! systemctl start mariadb || ! systemctl is-active --quiet mariadb; then
    PrintMessage common.service_start_failed "${RED}MariaDB${WHITE}"
    PrintMessage common.check_status 'systemctl status mariadb --no-pager -l'
    return 1
  fi
  if ! version="$(ReadMariaDbVersion)"; then
    PrintMessage packages.db.sql_error "$RED" "$WHITE"
    return 1
  fi
  if [[ "$version" != "$expected_branch".* ]]; then
    PrintMessage packages.db.unexpected_version "$version" "$expected_branch"
    return 1
  fi
  PrintMessage packages.db.running "${GREEN}${version}${WHITE}"
}

StartApacheAfterMariaDbUpdate() {
  PrintMessage packages.db.apache_config_check
  CheckApacheConfig || return 1
  PrintMessage common.service_starting Apache
  if ! systemctl start httpd || ! systemctl is-active --quiet httpd; then
    PrintMessage common.service_start_failed "${RED}Apache${WHITE}"
    PrintMessage common.check_status 'systemctl status httpd --no-pager -l'
    return 1
  fi
  PrintMessage packages.db.apache_started "$GREEN" "$WHITE"
}

CheckMariaDbPackageBranch() {
  local expected_branch="$1"
  local package_name="$2"
  local package_version="${3#*:}"
  local candidate_branch

  [[ "$package_name" == MariaDB-* ]] || return 0
  if [[ ! "$package_version" =~ ^([0-9]+\.[0-9]+)\.[0-9]+ ]]; then
    PrintMessage packages.db.candidate_unknown "$package_name" "$package_version"
    return 1
  fi
  candidate_branch="${BASH_REMATCH[1]}"
  if [[ "$candidate_branch" != "$expected_branch" ]]; then
    PrintMessage packages.db.candidate_mismatch "$RED" "$WHITE" "$package_name" "${YELLOW}${package_version}${WHITE}" "${YELLOW}${candidate_branch}${WHITE}"
    PrintMessage packages.db.current_branch "${GREEN}${expected_branch}${WHITE}"
    return 1
  fi
}

CheckMariaDbUpdates() (
  local installed_output
  local installed_version=""
  local installed_branch
  local running_version
  local target_version=""
  local package_name
  local package_version
  local package_repo
  local package_arch
  local expected_package
  local update_line
  local download_dir=""
  local downloaded_output
  local config_path
  local apache_config_output
  local config_line
  local restart_required=0
  local apache_restart_required=0
  local status
  local -a packages=()
  local -a update_packages=()
  local -a config_paths=()
  local -a package_files=()
  local -A prepared_packages=()

  # После начала остановки возвращаем службу в работу и при ошибке или прерывании.
  # Ловушки изолированы от режимов обновления PHP и Apache.
  RestoreMariaDbOnExit() {
    status=$?
    if ((restart_required || apache_restart_required)); then
      PrintMessage packages.db.restore_services
      if StartMariaDbAfterUpdate "$installed_branch"; then
        if ((apache_restart_required)); then
          if ! StartApacheAfterMariaDbUpdate && ((status == 0)); then status=1; fi
        fi
      else
        if ((apache_restart_required)); then
          PrintMessage packages.db.apache_left_stopped
        fi
        ((status != 0)) || status=1
      fi
    fi
    [[ -z "$download_dir" ]] || rm -rf -- "$download_dir"
    exit "$status"
  }
  trap RestoreMariaDbOnExit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  if ! installed_output="$(rpm -qa --qf '%{NAME}.%{ARCH} %{VERSION}\n')"; then
    PrintMessage packages.list_failed MariaDB
    return 1
  fi
  while read -r package_name package_version; do
    if PackageMatchesPattern "${package_name%.*}" "${MARIADB_UPDATE_PACKAGES[@]}"; then
      packages+=("$package_name")
      if [[ "$package_name" == MariaDB-server.* ]]; then
        installed_version="$package_version"
      fi
    fi
  done <<< "$installed_output"

  if [[ -z "$installed_version" ]]; then
    PrintMessage packages.db.server_missing
    return 1
  fi
  if [[ ! "$installed_version" =~ ^([0-9]+\.[0-9]+)\.[0-9]+ ]]; then
    PrintMessage packages.db.branch_unknown "$installed_version"
    return 1
  fi
  installed_branch="${BASH_REMATCH[1]}"
  PrintMessage packages.db.installed "${GREEN}${installed_version}${WHITE}" "${GREEN}${installed_branch}${WHITE}"

  FindPackageUpdates "$MARIADB_TITLE" "${packages[@]}" || return "$?"
  [[ "${#PACKAGE_UPDATES[@]}" -gt 0 ]] || return 0

  for update_line in "${PACKAGE_UPDATES[@]}"; do
    read -r package_name package_version package_repo <<< "$update_line"
    if ! PackageMatchesPattern "${package_name%.*}" "${MARIADB_UPDATE_PACKAGES[@]}"; then
      PrintMessage packages.db.unexpected_package "$package_name"
      return 1
    fi
    CheckMariaDbPackageBranch "$installed_branch" "$package_name" "$package_version" || return 1
    if [[ "$package_name" == MariaDB-server.* ]]; then
      target_version="${package_version#*:}"
      target_version="${target_version%-*}"
    fi
    package_arch="${package_name##*.}"
    [[ "$package_version" == *:* ]] || package_version="0:${package_version}"
    # Устанавливаем именно проверенные версии, даже если метаданные обновятся.
    update_packages+=("${package_name%.*}-${package_version}.${package_arch}")
  done

  if ! systemctl is-active --quiet mariadb || ! running_version="$(ReadMariaDbVersion)"; then
    PrintMessage packages.db.sql_required
    return 1
  fi
  if [[ ! "$running_version" =~ ^([0-9]+\.[0-9]+)\. || "${BASH_REMATCH[1]}" != "$installed_branch" ]]; then
    PrintMessage packages.db.running_mismatch "$running_version" "$installed_branch"
    return 1
  fi

  echo
  if [[ -n "$target_version" ]]; then
    PrintMessage packages.db.versions "${GREEN}${installed_version}${WHITE}" "${GREEN}${target_version}${WHITE}"
  else
    PrintMessage packages.db.unchanged "${GREEN}${installed_version}${WHITE}"
    PrintMessage packages.db.related_packages
  fi
  PrintMessage packages.db.branch "${GREEN}${installed_branch}${WHITE}"
  echo
  PrintMessage packages.db.backup
  PrintMessage packages.db.backup_required
  echo
  PrintMessage packages.db.config_backups
  printf '  %s\n' "${YELLOW}/etc/my.cnf.bak${WHITE}" "${YELLOW}/etc/my.cnf.d/*.cnf.bak${WHITE}"
  PrintMessage packages.db.overwrite "$YELLOW" "$WHITE"
  echo
  PrintMessage packages.db.downtime
  PrintMessage packages.db.will_stop
  PrintMessage packages.db.sites_offline "$YELLOW" "$WHITE"
  echo
  PrintMessage packages.confirm
  if ! vertical_menu "current" 2 0 5 default=1 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    PrintMessage packages.cancelled
    return 0
  fi

  shopt -s nullglob
  for config_path in /etc/my.cnf /etc/my.cnf.d/*.cnf; do
    if [[ -f "$config_path" ]]; then
      config_paths+=("$config_path")
    elif [[ -e "$config_path" || -L "$config_path" ]]; then
      PrintMessage common.config_read_failed "${YELLOW}${config_path}${WHITE}"
      PrintMessage packages.cancelled
      return 1
    fi
  done
  if [[ "${#config_paths[@]}" -eq 0 ]]; then
    PrintMessage packages.db.config_missing
    return 1
  fi
  for config_path in "${config_paths[@]}"; do
    if ! cp -aL --remove-destination --no-target-directory -- "$config_path" "${config_path}.bak"; then
      PrintMessage common.write_failed "${YELLOW}${config_path}.bak${WHITE}"
      PrintMessage packages.cancelled
      return 1
    fi
    PrintMessage packages.db.saved "${GREEN}${config_path}.bak${WHITE}"
  done

  if ! download_dir="$(mktemp -d /tmp/rish-mariadb-packages.XXXXXX)"; then
    PrintMessage common.temp_dir_failed
    return 1
  fi
  PrintMessage packages.db.download
  if ! dnf update --downloadonly --destdir="$download_dir" -y --best --setopt=obsoletes=False --setopt=strict=True "${update_packages[@]}"; then
    PrintMessage packages.db.download_failed
    return 1
  fi
  package_files=("$download_dir/"*.rpm)
  if [[ "${#package_files[@]}" -eq 0 ]]; then
    PrintMessage packages.db.rpm_missing
    return 1
  fi
  if ! downloaded_output="$(rpm -qp --qf '%{NAME} %{EPOCHNUM}:%{VERSION}-%{RELEASE} %{ARCH}\n' "${package_files[@]}")"; then
    PrintMessage packages.db.rpm_check_failed
    return 1
  fi
  while read -r package_name package_version package_arch; do
    CheckMariaDbPackageBranch "$installed_branch" "$package_name" "$package_version" || return 1
    prepared_packages["${package_name}-${package_version}.${package_arch}"]=1
  done <<< "$downloaded_output"
  # Успех DNF не гарантирует, что отсутствующие точные версии не были пропущены.
  for expected_package in "${update_packages[@]}"; do
    if [[ -z "${prepared_packages[$expected_package]:-}" ]]; then
      PrintMessage packages.db.package_missing "${YELLOW}${expected_package}${WHITE}"
      PrintMessage packages.db.still_running
      return 1
    fi
  done

  if systemctl is-active --quiet httpd; then
    echo
    PrintMessage packages.db.apache_check
    if apache_config_output="$(CheckApacheConfig)"; then
      while IFS= read -r config_line; do
        [[ -z "$config_line" || "$config_line" == "Syntax OK" ]] || printf '  %s\n' "$config_line"
      done <<< "$apache_config_output"
      PrintMessage packages.db.configuration "${GREEN}OK${WHITE}"
    else
      PrintMessage packages.db.configuration "${RED}${MSG[common.error]}${WHITE}"
      printf '%s\n' "$apache_config_output"
      return 1
    fi
    echo
    PrintMessage packages.db.stopping
    apache_restart_required=1
    printf '  Apache:  '
    if ! systemctl stop httpd || systemctl is-active --quiet httpd; then
      printf '%s\n' "${RED}${MSG[packages.db.stop_failed]}${WHITE}"
      PrintMessage packages.db.stop_unconfirmed Apache
      return 1
    fi
    printf '%s\n' "${YELLOW}${MSG[apache.state.inactive]}${WHITE}"
  else
    echo
    PrintMessage packages.db.stopping
    printf '  Apache:  %s\n' "${MSG[common.not_running]}"
  fi
  restart_required=1
  printf '  MariaDB: '
  if ! systemctl stop mariadb || systemctl is-active --quiet mariadb; then
    printf '%s\n' "${RED}${MSG[packages.db.stop_failed]}${WHITE}"
    PrintMessage packages.db.stop_unconfirmed MariaDB
    return 1
  fi
  printf '%s\n' "${YELLOW}${MSG[packages.db.mariadb_stopped]}${WHITE}"
  echo
  PrintMessage packages.db.install
  echo
  # Репозитории отключены: в транзакцию входят только проверенные RPM и установленные зависимости.
  if ! dnf --disablerepo='*' upgrade -y --best --setopt=obsoletes=False --setopt=strict=True --setopt=localpkg_gpgcheck=True "${package_files[@]}"; then
    PrintMessage packages.failed "$RED" "$WHITE"
    return 1
  fi
  StartMariaDbAfterUpdate "$installed_branch" || return 1
  restart_required=0
  if ((apache_restart_required)); then
    StartApacheAfterMariaDbUpdate || return 1
    apache_restart_required=0
  fi
  PrintMessage packages.db.complete "$GREEN" "$WHITE"
  ReportServicesNeedingRestart
)

case "${1:-}" in
  php)
    CheckPhpUpdates
    ;;
  apache)
    CheckApacheUpdates
    ;;
  mariadb)
    CheckMariaDbUpdates
    ;;
  critical)
    CheckCriticalUpdates
    ;;
  *)
    printf '%s: %s php|apache|mariadb|critical\n' "${MSG[common.usage]}" "$0"
    exit 1
    ;;
esac
