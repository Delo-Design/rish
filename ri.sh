#!/usr/bin/env bash
#set -euo pipefail
#IFS=$'\n\t'

SCRIPTVERSION='1.0.1'
GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
LRED=$'\033[1;31m'
VIOLET=$'\033[0;35m'
WHITE=$'\033[0m'
YELLOW=$'\033[0;33m'
CURSORUP='\033[1A'
ERASEUNTILLENDOFLINE='\033[K'

RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
export RISH_HOME

# Совместимость с прежним запуском управления через ri.sh.
if grep -q "MYSQLPASS" ~/.bashrc 2>/dev/null; then
  exec bash "${RISH_HOME}/scripts/server_management.sh"
fi

# До проверки CPU читаем существующие настройки, не создавая файлов.
cd "${RISH_HOME}" || exit 1
config_file="/root/rish/rish_config.sh"
RISH_LANG=ru
if [[ -f "$config_file" ]]; then
  # shellcheck source=/dev/null
  source "$config_file" || exit 1
fi
source "${RISH_HOME}/scripts/i18n.sh" || exit 1
rish_load_messages common || exit 1
rish_load_messages installer || exit 1
rish_load_messages server_management || exit 1

RISH_CPU_ARCH=""
RISH_CPU_MODEL=""
RISH_CPU_ISA_LEVEL=""
RISH_CPU_REQUIRES_V3=0

rish_read_os_release() {
  local release_file="$1" key value
  RISH_OS_ID=""
  RISH_OS_ID_LIKE=""
  OS_VERSION=""

  [[ -r "$release_file" ]] || return 1
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    value="${value//[\"\']/}"
    case "$key" in
      ID) RISH_OS_ID="$value" ;;
      ID_LIKE) RISH_OS_ID_LIKE="$value" ;;
      VERSION_ID) OS_VERSION="${value%%.*}" ;;
    esac
  done < "$release_file" || return 1
  [[ -n "$RISH_OS_ID" && "$OS_VERSION" =~ ^[0-9]+$ ]]
}

rish_print_cpu_info() {
  local level_color="$GREEN"
  local level="${RISH_CPU_ISA_LEVEL:-${MSG[server.info.unknown]}}"

  if [[ -z "$RISH_CPU_ISA_LEVEL" ]]; then
    level_color="$YELLOW"
  elif ((RISH_CPU_REQUIRES_V3)) && [[ "$RISH_CPU_ISA_LEVEL" != "x86-64-v3" && "$RISH_CPU_ISA_LEVEL" != "x86-64-v4" ]]; then
    level_color="$RED"
  fi

  printf -- "${MSG[server.info.cpu]}\n" "${GREEN}${RISH_CPU_MODEL:-${MSG[server.info.unknown]}}${WHITE}"
  printf -- "${MSG[server.info.arch]}\n" "$GREEN$RISH_CPU_ARCH$WHITE"
  if [[ "$RISH_CPU_ARCH" == "x86_64" ]]; then
    if [[ "$RISH_CPU_ISA_LEVEL" == x86-64 ]]; then
      printf -v level -- "${MSG[installer.cpu.baseline]}" "$RISH_CPU_ISA_LEVEL"
    fi
    printf -- "${MSG[installer.cpu.level]}\n" "$level_color$level$WHITE"
    if ((RISH_CPU_REQUIRES_V3)); then
      printf -- "${MSG[installer.cpu.required]}\n" EL10 "${GREEN}x86-64-v3${WHITE}"
    fi
  fi
}

rish_check_cpu_compatibility() {
  local loader loader_help level

  RISH_CPU_REQUIRES_V3=0
  RISH_CPU_ISA_LEVEL=""
  if ! RISH_CPU_ARCH="$(uname -m)" || [[ -z "$RISH_CPU_ARCH" ]]; then
    printf '%s\n' "${MSG[installer.cpu.arch_failed]}"
    return 1
  fi
  RISH_CPU_MODEL="$(awk '/^model name[[:space:]]*:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' /proc/cpuinfo 2>/dev/null)"

  if [[ "$RISH_CPU_ARCH" == "x86_64" ]]; then
    if [[ "$OS_VERSION" == "10" ]]; then
      case " $RISH_OS_ID $RISH_OS_ID_LIKE " in
        *" rhel "*|*" almalinux "*|*" rocky "*|*" centos "*|*" ol "*)
          RISH_CPU_REQUIRES_V3=1
          ;;
      esac
    fi

    for loader in /lib64/ld-linux-x86-64.so.2 /usr/lib64/ld-linux-x86-64.so.2; do
      [[ -x "$loader" ]] || continue
      if loader_help="$(LC_ALL=C "$loader" --help 2>/dev/null)" &&
        [[ "$loader_help" == *"Subdirectories of glibc-hwcaps directories"* ]]; then
        RISH_CPU_ISA_LEVEL="x86-64"
        for level in 4 3 2; do
          if [[ "$loader_help" == *"x86-64-v${level} (supported"* ]]; then
            RISH_CPU_ISA_LEVEL="x86-64-v${level}"
            break
          fi
        done
        break
      fi
    done
  fi

  rish_print_cpu_info
  if ((RISH_CPU_REQUIRES_V3)) && [[ "$RISH_CPU_ISA_LEVEL" != "x86-64-v3" && "$RISH_CPU_ISA_LEVEL" != "x86-64-v4" ]]; then
    echo
    if [[ -z "$RISH_CPU_ISA_LEVEL" ]]; then
      printf -- "${MSG[installer.cpu.check_failed]}\n" x86-64-v3 glibc
    else
      printf -- "${MSG[installer.cpu.unsupported]}\n" "${RED}x86-64-v3${WHITE}"
    fi
    printf -- "${MSG[installer.cpu.packages]}\n" EL10 x86-64-v3
    printf -- "${MSG[installer.cpu.mariadb]}\n" x86-64-v2
    echo
    printf -- "${MSG[installer.cpu.advice]}\n" 'AlmaLinux 9' x86-64-v3
    printf '%s\n' "${MSG[installer.cpu.stopped]}"
    return 1
  fi
  return 0
}

if ! rish_read_os_release /etc/os-release && ! rish_read_os_release /usr/lib/os-release; then
  printf -- "${MSG[installer.os.release_failed]}\n" os-release
  exit 1
fi

# Проверка CPU должна выполняться до создания конфигов и записи состояния шагов.
if ! rish_check_cpu_compatibility; then
  exit 1
fi

# Проверяем существование файла
if [ ! -f "$config_file" ]; then
    # Создаем файл, если он не существует
    touch "$config_file"
fi

# Функция для добавления переменной и комментария, если они отсутствуют в конфиге
add_var_if_not_exists() {
    local var_name="$1"
    local var_value="$2"
    if grep -P "^\s*${var_name}\s*=" "$config_file" > /dev/null 2>&1; then
        return 0
    elif [[ $? != 1 ]]; then
        return 1
    fi
    if [[ -s "$config_file" && -n "$(tail -c 1 "$config_file")" ]]; then
        var_value="\n${var_value}"
    fi
    echo -e "$var_value" >> "$config_file"
}

add_var_if_not_exists "RISH_LANG" "RISH_LANG=ru"

SYSTEM_UPDATE_MARKER="/run/rish/system-update-performed"
EARLY_REBOOT_REASONS=()

rish_load_messages steps || exit 1
source scripts/steps.sh || exit 1
if ! initialize_completed_steps true; then
  exit 1
fi

# Как при первом запуске backup2.sh, даже если RISH обновят раньше.
if ! add_var_if_not_exists "keepmonthly" "#сколько предыдущих месяцев хранить по одной резервной копии\nkeepmonthly=6"; then
  printf -- "${MSG[common.config_add_failed]}\n" keepmonthly "$config_file" >&2
  exit 1
fi

source windows.sh
source scripts/server_common.sh
source php_multi_install.sh
source php_helpers.sh
rish_load_messages mariadb || exit 1
rish_load_messages mariadb_install || exit 1
source scripts/mariadb_install.sh
source create_hotlist.sh
rish_load_messages swap || exit 1
source scripts/create_swapfile.sh
source scripts/ssh_authentication.sh
source scripts/cron_access.sh
source scripts/user_credentials.sh
source scripts/create_user.sh
source scripts/dns_management.sh
rish_load_messages apache || exit 1
rish_load_messages package_updates || exit 1
rish_load_messages install_rclone || exit 1
rish_load_messages epel || exit 1
source scripts/install_rclone.sh
source scripts/epel.sh

if ! rish_initialize_split_screen "${MSG[server.terminal.size_error]}"; then
  exit 1
fi

if ! check_step "$RISH_DNS_MANAGEMENT_MIGRATION_STEP"; then
  rish_dns_management_migrate_legacy_state
  dns_migration_status=$?
  case "$dns_migration_status" in
    0)
      mark_step_completed "$RISH_DNS_MANAGEMENT_MIGRATION_STEP"
      ;;
    2)
      printf -- "${MSG[server.dns_conflict]}\n" "${YELLOW}${RISH_DNS_RUNTIME_DIR}${WHITE}" \
        "${YELLOW}${RISH_DNS_LEGACY_DISABLED_DIR}${WHITE}"
      printf '%s\n' "${MSG[server.dns_choose]}"
      ;;
    *)
      printf '%s\n' "${MSG[server.dns_migration_error]}" >&2
      exit 1
      ;;
  esac
fi

if (( lines < 40 || columns < 140 )); then
  echo
  printf '%s\n' "${MSG[server.terminal.small]}"
  printf -- "${MSG[server.terminal.recommended]}\n" "${YELLOW}140x40${WHITE}"
  printf '%s\n' "${MSG[server.terminal.warning]}"
  echo
  if vertical_menu current 2 0 5 "${MSG[installer.terminal.stop]}" "${MSG[server.terminal.continue]}"; then
    printf -- "${MSG[installer.terminal.resume]}\n" "${GREEN}/root/rish/ri.sh${WHITE}"
    exit 1
  fi
fi

rish_draw_split_screen

if [[ -s "${RISH_HOME}/version" ]]; then
  RISH_VERSION=$(tr -d '\r' < "${RISH_HOME}/version" | awk '{$1=$1; print; exit}')
fi

if [[ -n "${RISH_VERSION:-}" ]]; then
  printf -- "${MSG[server.info.version]}\n" "$GREEN$RISH_VERSION$WHITE"
else
  printf -- "${MSG[server.info.version]}\n" "$YELLOW${MSG[server.info.version_unknown]}$WHITE"
fi

if command -v lsb_release >/dev/null 2>&1; then
  CURRENT_OS=$(lsb_release -d -s)
elif [[ -f /etc/system-release ]]; then
  CURRENT_OS=$(head -1 /etc/system-release)
elif [[ -f /etc/issue ]]; then
  CURRENT_OS=$(head -2 /etc/issue)
else
  printf '%s\n' "${MSG[installer.os.unknown]}"
  exit 1
fi
printf -- "${MSG[server.info.linux]}\n" "$GREEN$CURRENT_OS$WHITE"

if [[ -f /etc/redhat-release ]] || grep -q 'ID_LIKE=.*rhel' /etc/os-release 2>/dev/null; then
  printf -- "${MSG[installer.os.family]}\n" RHEL
else
  printf -- "${MSG[installer.os.unsupported]}\n" RHEL
  exit 1
fi

rish_print_cpu_info

InstallOptional() {
    local package="$1"

    if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
        Up
        printf -- "${MSG[common.package.present]}\n" "${GREEN}${package}${WHITE}"
        Down
        return 0
    fi

    Up
    printf -- "${MSG[common.package.optional]}\n" "${GREEN}${package}${WHITE}"
    Down
    if yum -y install "$package" && command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
        Up
        printf -- "${MSG[common.package.installed]}\n" "${GREEN}${package}${WHITE}"
        Down
        return 0
    fi

    Up
    printf -- "${MSG[common.package.age_unavailable]}\n" "${YELLOW}${package}${WHITE}"
    Down
    return 1
}

GetRebootStatus() {
  if ! command -v needs-restarting >/dev/null 2>&1; then
    return 2
  fi

  needs-restarting -r >/dev/null 2>&1
  case "$?" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

PromptInstallerReboot() {
  local installer=/root/rish/ri.sh

  printf '%s\n' "$installer" >> /root/.bash_history
  printf -- "${MSG[installer.reboot.resume]}\n" "$GREEN$installer$WHITE"
  printf -- "${MSG[installer.reboot.history]}\n" "${GREEN}↑${WHITE}" "$GREEN$installer$WHITE"
  Down
  printf '%s\n' "${MSG[installer.reboot.confirm]}"
  if vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
    printf '%s\n' "${MSG[installer.reboot.starting]}"
    reboot
  else
    RemoveRim
    printf '%s\n' "${MSG[common.reboot_manually]}" "${GREEN}reboot${WHITE}"
    printf -- "${MSG[installer.reboot.resume]}\n" "$GREEN$installer$WHITE"
  fi
  exit 0
}

CheckRebootRequired() {
  local reboot_status

  printf '%s ' "${MSG[installer.reboot.checking]}"
  GetRebootStatus
  reboot_status=$?

  case "$reboot_status" in
    0)
      printf '%s\n' "$GREEN${MSG[installer.reboot.unneeded]}$WHITE"
      return 0
      ;;
    1)
      printf '%s\n' "$YELLOW${MSG[common.reboot_required]}$WHITE"
      PromptInstallerReboot
      ;;
    *)
      printf '%s\n' "$YELLOW${MSG[common.check_failed]}$WHITE"
      return 0
      ;;
  esac
}

RequestEarlyRebootIfNeeded() {
  local reboot_status
  local reason

  GetRebootStatus
  reboot_status=$?
  case "$reboot_status" in
    0)
      if [[ -e "$SYSTEM_UPDATE_MARKER" ]] && ! rm -f -- "$SYSTEM_UPDATE_MARKER"; then
        printf -- "${MSG[common.remove_file]}\n" "$RED$SYSTEM_UPDATE_MARKER$WHITE"
        RemoveRim
        exit 1
      fi
      ;;
    1)
      EARLY_REBOOT_REASONS+=("${MSG[installer.reboot.updates]}")
      ;;
    2)
      if [[ -f "$SYSTEM_UPDATE_MARKER" ]]; then
        EARLY_REBOOT_REASONS+=("${MSG[installer.reboot.uncertain]}")
      else
        printf -- "${MSG[installer.reboot.check_failed]}\n" "${YELLOW}needs-restarting${WHITE}"
      fi
      ;;
  esac

  ((${#EARLY_REBOOT_REASONS[@]} > 0)) || return 0

  echo
  printf '%s\n' "${MSG[installer.reboot.required]}"
  echo
  for reason in "${EARLY_REBOOT_REASONS[@]}"; do
    printf '  - %s\n' "$reason"
  done
  echo
  PromptInstallerReboot
}

GetSELinuxState() {
  local state=""
  local enforce_value=""

  if command -v getenforce >/dev/null 2>&1; then
    state="$(getenforce 2>/dev/null || true)"
    case "$state" in
      Enforcing|Permissive|Disabled)
        printf '%s\n' "$state"
        return 0
        ;;
    esac
  fi

  if [[ -r /sys/fs/selinux/enforce ]]; then
    enforce_value="$(< /sys/fs/selinux/enforce)"
    case "$enforce_value" in
      1) echo "Enforcing" ;;
      0) echo "Permissive" ;;
      *) return 1 ;;
    esac
  else
    echo "Disabled"
  fi
}

OpenFirewall() {
  # Проверка наличия и состояния firewalld
  if ! command -v firewall-cmd >/dev/null 2>&1 || ! systemctl is-active --quiet firewalld; then
    printf -- "${MSG[installer.firewall.inactive]}\n" "${YELLOW}firewalld${WHITE}"
    Install firewalld
    Down
    systemctl enable --now firewalld
    Up
  fi

  Down
  local ZoneName changed
  ZoneName="$(firewall-cmd --get-default-zone)"
  changed=0

  # 1) Если сервис ispmanager существует — выключаем его в этой зоне
  if firewall-cmd --get-services | grep -qw ispmanager; then
    # Удалить из permanent при наличии
    if firewall-cmd --permanent --zone="$ZoneName" --query-service=ispmanager >/dev/null 2>&1; then
      printf -- "${MSG[common.firewall.remove]}\n" "${YELLOW}ispmanager${WHITE}" "$ZoneName" permanent
      firewall-cmd --permanent --zone="$ZoneName" --remove-service=ispmanager
      changed=1
    fi
    # Попробовать убрать из runtime (если там был)
    if ! firewall-cmd --zone="$ZoneName" --remove-service=ispmanager >/dev/null 2>&1; then
      printf -- "${MSG[installer.firewall.runtime_failed]}\n" "${YELLOW}ispmanager${WHITE}" "$ZoneName"
    fi
  fi

  # 2) Гарантировать, что http/https открыты (permanent)
  if ! firewall-cmd --permanent --zone="$ZoneName" --query-service=http  >/dev/null 2>&1; then
    firewall-cmd --permanent --zone="$ZoneName" --add-service=http
    changed=1
  fi
  if ! firewall-cmd --permanent --zone="$ZoneName" --query-service=https >/dev/null 2>&1; then
    firewall-cmd --permanent --zone="$ZoneName" --add-service=https
    changed=1
  fi

  # 3) Применить изменения при необходимости
  if [ "$changed" -eq 1 ]; then
    printf -- "${MSG[installer.firewall.apply]}\n" "${GREEN}firewalld${WHITE}"
    firewall-cmd --reload
  fi

  Up

  # 4) Итоговый статус
  if firewall-cmd --zone="$ZoneName" --query-service=http >/dev/null 2>&1 \
    && firewall-cmd --zone="$ZoneName" --query-service=https >/dev/null 2>&1; then
    printf -- "${MSG[installer.firewall.open]}\n" "${GREEN}HTTP${WHITE}" "${GREEN}HTTPS${WHITE}" "$ZoneName"
  else
    printf -- "${MSG[installer.firewall.unconfirmed]}\n" "${YELLOW}HTTP${WHITE}" "${YELLOW}HTTPS${WHITE}" "$ZoneName"
  fi
  # Сообщение о состоянии ispmanager (для наглядности)
  if firewall-cmd --zone="$ZoneName" --query-service=ispmanager >/dev/null 2>&1; then
    printf -- "${MSG[installer.firewall.active]}\n" "${YELLOW}ispmanager${WHITE}" "$ZoneName"
  else
    printf -- "${MSG[installer.firewall.closed]}\n" "${GREEN}ispmanager${WHITE}" "$ZoneName"
  fi
}

StopInstallation() {
  RemoveRim
  printf '%s\n' "${MSG[installer.stopped]}"
  printf -- "${MSG[installer.terminal.resume]}\n" "${GREEN}/root/rish/ri.sh${WHITE}"
  exit 0
}

printf '%s\n' "${GREEN}${MSG[server.info.memory]}${WHITE}"
free -m
echo

printf '%s\n' "${GREEN}${MSG[server.info.disk]}${WHITE}"
df -h -P -l -x tmpfs -x devtmpfs
echo

if ! grep -q "MYSQLPASS" ~/.bashrc; then
  # На сервере с уже подключённым EPEL OpenH264 может понадобиться до шага 900.
  if ! check_step 975 && ! rish_configure_openh264_mirror; then
    printf '%s\n' "${MSG[epel.openh264.install_continues]}"
  fi

  STEP=200
  if ! check_step "$STEP"; then
    Install dnf-utils
    mark_step_completed "$STEP"
  fi

  STEP=300
  if ! check_step "$STEP"; then
    printf '%s ' "${MSG[packages.checking]}"
    dnf check-update >/dev/null
    check_update_status=$?
    if ((check_update_status == 0)); then
      printf '%s\n' "${MSG[packages.none]}"
    elif ((check_update_status == 100)); then
      Down
      echo
      printf '%s\n' "${MSG[packages.confirm]}" "${MSG[installer.update.recommend]}"
      vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}" "${MSG[common.exit]}"
      ret=$?
      if ((ret > 1)); then
        exit 1
      fi
      if ((ret == 0)); then
        ((upperY--))
        Up
        echo
        printf '%s%b\n' "${MSG[packages.installing]}" "$ERASEUNTILLENDOFLINE"
        Down
        if ! install -d -m 700 /run/rish || ! install -m 600 /dev/null "$SYSTEM_UPDATE_MARKER"; then
          RemoveRim
          printf -- "${MSG[common.file_create_failed]}\n" "$RED$SYSTEM_UPDATE_MARKER$WHITE"
          printf '%s\n' "${MSG[installer.update.not_started]}"
          printf -- "${MSG[common.rerun_installer]}\n" "${GREEN}/root/rish/ri.sh${WHITE}"
          exit 1
        fi
        if ! dnf update -y; then
          RemoveRim
          printf -- "${MSG[packages.failed]}\n" "$RED" "$WHITE"
          printf -- "${MSG[common.rerun_installer]}\n" "${GREEN}/root/rish/ri.sh${WHITE}"
          exit 1
        fi
      fi
      Up
    else
      RemoveRim
      printf '%s\n' "${MSG[packages.check_failed]}"
      printf -- "${MSG[common.rerun_installer]}\n" "${GREEN}/root/rish/ri.sh${WHITE}"
      exit 1
    fi
    mark_step_completed "$STEP"
  fi
  STEP=400
  if ! check_step "$STEP"; then
    Install langpacks-en glibc-all-langpacks
    mark_step_completed "$STEP"
  fi
fi


if ! grep -q "MYSQLPASS" ~/.bashrc; then
  # we think that it is the first run of the script
  STEP=500
  if ! check_step "$STEP"; then
    if localectl status | grep -q UTF-8; then
      echo
      printf -- "${MSG[installer.locale.current]}\n" "${GREEN}UTF-8${WHITE}"
    else
      if ! localectl set-locale LANG=en_US.UTF-8; then
        printf -- "${MSG[installer.locale.failed]}\n" "${RED}UTF-8${WHITE}"
        RemoveRim
        exit 1
      fi
      echo
      printf -- "${MSG[installer.locale.configured]}\n" "${GREEN}UTF-8${WHITE}"
    fi
    mark_step_completed "$STEP"
  fi

  STEP=600
  if ! check_step "$STEP"; then
    if ! SELINUX_STATE="$(GetSELinuxState)"; then
      printf '%s\n' "${MSG[installer.selinux.state_failed]}"
      RemoveRim
      exit 1
    fi

    case "$SELINUX_STATE" in
      Enforcing|Permissive)
        if [[ ! -f /etc/selinux/config || -L /etc/selinux/config ]]; then
          printf -- "${MSG[installer.selinux.config_invalid]}\n" "${RED}/etc/selinux/config${WHITE}"
          RemoveRim
          exit 1
        fi
        if grep -Eq '^[[:space:]]*SELINUX=' /etc/selinux/config; then
          if ! sed -i 's/^[[:space:]]*SELINUX=.*/SELINUX=disabled/' /etc/selinux/config; then
            printf -- "${MSG[installer.selinux.configure_failed]}\n" "${RED}/etc/selinux/config${WHITE}"
            RemoveRim
            exit 1
          fi
        elif ! printf '\nSELINUX=disabled\n' >> /etc/selinux/config; then
          printf -- "${MSG[installer.selinux.configure_failed]}\n" "${RED}/etc/selinux/config${WHITE}"
          RemoveRim
          exit 1
        fi
        if ! grep -qx 'SELINUX=disabled' /etc/selinux/config; then
          printf -- "${MSG[installer.selinux.verify_failed]}\n" "${RED}/etc/selinux/config${WHITE}"
          RemoveRim
          exit 1
        fi
        echo
        printf -- "${MSG[installer.selinux.mode]}\n" "$YELLOW$SELINUX_STATE$WHITE"
        printf '%s\n' "${MSG[installer.selinux.pending]}"
        EARLY_REBOOT_REASONS+=("${MSG[installer.reboot.selinux]}")
        ;;
      Disabled)
        mark_step_completed "$STEP"
        ;;
    esac
  fi

  RequestEarlyRebootIfNeeded

  STEP=700
  if ! check_step "$STEP"; then
    Down
    create_swapfile
    ret=$?
    if ((ret == 255)); then
      StopInstallation
    elif ((ret != 0)); then
      Up
      printf -- "${MSG[swap.failed]}\n" "${RED}swap${WHITE}"
      printf -- "${MSG[common.rerun_installer]}\n" "${GREEN}/root/rish/ri.sh${WHITE}"
      Down
      RemoveRim
      exit 1
    fi
    Up
    mark_step_completed "$STEP"
  fi

  STEP=800
  Down
  if ! check_step "$STEP"; then
    printf '%s\n' "${MSG[installer.type.choose]}"
    printf -- "${MSG[installer.type.production_info]}\n" "$GREEN${MSG[installer.type.production]}$WHITE"
    printf -- "${MSG[installer.type.local_info]}\n" "$YELLOW${MSG[installer.type.local]}$WHITE"
    printf -- "  ${MSG[installer.type.clone]}\n" "${GREEN}.test${WHITE}"
    printf -- "  ${MSG[installer.type.xdebug]}\n" "${GREEN}Xdebug${WHITE}"
    printf -- "  ${MSG[installer.type.network]}\n" MC
    echo
    while true; do
      vertical_menu current 2 0 5 "${MSG[installer.type.production]}" "${MSG[installer.type.local]}" "${MSG[common.exit]}"
      ret=$?
      if ((ret > 1)); then
        StopInstallation
      fi
      if ((ret == 1)); then
        printf '%s\n' "${MSG[installer.type.warning]}"
        printf -- "${MSG[installer.type.clone]}\n" "${GREEN}.test${WHITE}"
        echo
        printf '%s\n' "${MSG[installer.type.confirm]}"
        if ! vertical_menu current 2 0 5 "${MSG[installer.type.confirm_local]}" "${MSG[installer.type.back]}"; then
          echo
          continue
        fi
        LocalServer=true
        server_type="$YELLOW${MSG[installer.type.local]}$WHITE"
      else
        LocalServer=false
        server_type="$GREEN${MSG[installer.type.production]}$WHITE"
      fi
      break
    done

    add_var_if_not_exists "LocalServer" "LocalServer=$LocalServer"
    Up
    printf -- "${MSG[installer.type.selected]}\n" "$server_type"
    Down
    mark_step_completed "$STEP"
  fi

  STEP=900
  if ! check_step "$STEP"; then
    Install mc
    Install cronie
    Install idn2
    if [[ "$RISH_OS_ID" != "fedora" ]]; then
      Install epel-release
    fi
    Install wget
    Install tar
    Install glibc-gconv-extra
    Install logrotate
    mark_step_completed "$STEP"
  fi

  STEP=925
  if ! check_step "$STEP"; then
    Down
    if ! rish_ensure_system_logrotate; then
      Up
      printf '%s\n' "${MSG[common.logrotate.failed]}" >&2
      printf -- "${MSG[common.rerun_installer]}\n" "${GREEN}/root/rish/ri.sh${WHITE}" >&2
      Down
      RemoveRim
      exit 1
    fi
    mark_step_completed "$STEP" || exit 1
  fi

  STEP=975
  if ! check_step "$STEP"; then
    if rish_configure_openh264_mirror; then
      mark_step_completed "$STEP"
    else
      printf '%s\n' "${MSG[epel.openh264.install_continues]}" "${MSG[epel.openh264.retry_install]}"
    fi
  fi

  STEP=1000
  if ! check_step "$STEP"; then
    if InstallOptional age; then
      mark_step_completed "$STEP"
    fi
  fi

  STEP=1100
  if ! check_step "$STEP"; then
    Install pv
    mark_step_completed "$STEP"
  fi

  STEP=1200
  if ! check_step "$STEP"; then
    printf -- "${MSG[common.cron.restrict]}\n" "${YELLOW}root${WHITE}"
    if configure_cron_allow; then
      mark_step_completed "$STEP"
    else
      printf -- "${MSG[common.cron.failed]}\n" "$RED$RISH_CRON_ALLOW_FILE$WHITE"
      RemoveRim
      exit 1
    fi
  fi

  apache_packages_step=1300
  apache_packages_step_pending=0
  if ! check_step "$apache_packages_step"; then
    Install --ensure-latest httpd mod_ssl mod_http2 openssl openssl-libs
    Up
    httpd -v
    echo
    Down
    apache_packages_step_pending=1
  fi

  apache_certificate_step=1400
  apache_certificate_step_pending=0
  if ! check_step "$apache_certificate_step"; then
    Up
    printf -- "${MSG[installer.apache.certificate]}\n" "${GREEN}10${WHITE}"
    Down
    openssl req -new -days 3650 -x509 \
      -subj "/C=RU/ST=Moscow/L=Springfield/O=Dis/CN=www.example.com" \
      -nodes -out /etc/pki/tls/certs/localhost.crt \
      -keyout /etc/pki/tls/private/localhost.key
    apache_certificate_step_pending=1
  fi

  if ((apache_packages_step_pending == 1 || apache_certificate_step_pending == 1)); then
    apache_configtest_output="$(apachectl configtest 2>&1)"
    apache_configtest_status=$?
    printf '%s\n' "$apache_configtest_output"
    if ((apache_configtest_status != 0)); then
      RemoveRim
      printf -- "${MSG[packages.apache.invalid]}\n" "$RED" "$WHITE"
      printf '%s\n' "${MSG[installer.stopped]}"
      exit 1
    fi
    if grep -q 'AH01882' <<< "$apache_configtest_output"; then
      RemoveRim
      printf -- "${MSG[packages.apache.ssl]}\n" "${RED}mod_ssl${WHITE}"
      printf '%s\n' "${MSG[installer.stopped]}"
      exit 1
    fi

    if ((apache_packages_step_pending == 1)); then
      mark_step_completed "$apache_packages_step"
    fi
    if ((apache_certificate_step_pending == 1)); then
      mark_step_completed "$apache_certificate_step"
    fi
  fi

  Down
  STEP=1500
  if ! check_step "$STEP"; then
    sed -i "/^Protocols .*$/d" /etc/httpd/conf.d/ssl.conf
    sed -i "s|Listen 443 https.*$|Listen 443 https\nProtocols h2 http/1.1|" /etc/httpd/conf.d/ssl.conf
    mark_step_completed "$STEP"
  fi
  STEP=1600
  if ! check_step "$STEP"; then
    systemctl enable httpd
    echo
    systemctl start httpd
    echo
    mark_step_completed "$STEP"
  fi

  STEP=1700
  if ! check_step "$STEP"; then
    rm -f /etc/httpd/conf.d/autoindex.conf && mark_step_completed "$STEP"
  fi

  Up

  STEP=1800
  if ! check_step "$STEP"; then
    if ! chown root:root /var/www; then
      RemoveRim
      printf -- "${MSG[common.owner_failed]}\n" root:root "${RED}/var/www${WHITE}" >&2
      exit 1
    fi
    if ! chmod 751 /var/www; then
      RemoveRim
      printf -- "${MSG[common.mode_failed]}\n" 751 "${RED}/var/www${WHITE}" >&2
      exit 1
    fi
    mark_step_completed "$STEP"
  fi

  STEP=1900
  if ! check_step "$STEP"; then
    configure_httpd_tmpfiles_override || {
      RemoveRim
      printf -- "${MSG[common.tmpfiles.failed]}\n" "${RED}/var/www${WHITE}" >&2
      exit 1
    }
    mark_step_completed "$STEP"
  fi

  STEP=2000
  if ! check_step "$STEP"; then
    OpenFirewall
    mark_step_completed "$STEP"
  fi

  STEP=2100
  if ! check_step "$STEP"; then
    if ! ${LocalServer}; then
      # Проверяем наличие службы cockpit
      if firewall-cmd --get-services | grep -qw cockpit; then
        Down
        printf -- "${MSG[installer.cockpit.confirm]}\n" "${YELLOW}Cockpit${WHITE}"
        printf '%s\n' "${MSG[installer.cockpit.hint]}"
        if vertical_menu current 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
          ZoneName="$(firewall-cmd --get-default-zone)"
          if firewall-cmd --get-zones | grep -qw "$ZoneName"; then
            firewall-cmd --zone="${ZoneName}" --remove-service=cockpit --permanent
            firewall-cmd --reload
          else
            printf -- "${MSG[installer.cockpit.zone_missing]}\n" "$YELLOW$ZoneName$WHITE" Cockpit
          fi
        fi
        Up
      else
        printf -- "${MSG[installer.cockpit.missing]}\n" "${YELLOW}cockpit${WHITE}"
      fi
    fi
    mark_step_completed "$STEP"
  fi

  STEP=2200
  if ! check_step "$STEP"; then
    printf -- "${MSG[installer.apache.heartbeat]}\n" "${GREEN}lbmethod_heartbeat_module${WHITE}"
    sed -i "s/LoadModule lbmethod_heartbeat_module/#LoadModule lbmethod_heartbeat_module/" /etc/httpd/conf.modules.d/00-proxy.conf
    sed -i "s/##/#/" /etc/httpd/conf.modules.d/00-proxy.conf
    mark_step_completed "$STEP"
  fi
  STEP=2300
  if ! check_step "$STEP"; then
    if [[ ! -f "${RISH_HOME}/templates/apache-noindex.html" ]]; then
      install -m 644 "${RISH_HOME}/templates/default-apache-noindex.html" "${RISH_HOME}/templates/apache-noindex.html" || exit 1
    fi
    install -D -m 644 "${RISH_HOME}/templates/apache-noindex.html" /usr/share/httpd/noindex/index.html || exit 1
    if ! check_step 2400; then
      mark_step_completed 2400
    fi
    mark_step_completed "$STEP"
  fi
  STEP=2500
  if ! check_step "$STEP"; then
    if systemctl status httpd.service -l --no-pager -n 3 | grep "Could not"; then
      printf -- "${MSG[installer.apache.server_name]}\n" ServerName "${GREEN}localhost${WHITE}"
      sed -i "s|#ServerName .*$|ServerName localhost|" /etc/httpd/conf/httpd.conf
      systemctl restart httpd.service
    fi
    mark_step_completed "$STEP"
  fi
  STEP=2600
  if ! check_step "$STEP"; then
    printf -- "${MSG[packages.apache.restarting]}\n" "${GREEN}apachectl restart${WHITE}"
    Down
    apachectl restart
    Up
    mark_step_completed "$STEP"
  fi

  STEP=2700
  if ! check_step "$STEP"; then
    Install htop
    mark_step_completed "$STEP"
  fi

  if ! rish_load_messages common || ! rish_load_messages php_install; then
    RemoveRim
    exit 1
  fi

  printf -v remi_install -- "${MSG[php.install.installer.remi]}" "${GREEN}Remi Collet${WHITE}"
  printf -v remi_failed -- "${MSG[php.install.installer.remi_failed]}" "${RED}Remi Collet${WHITE}"
  STEP=2800
  if ! check_step "$STEP"; then
    printf '%s\n' "$remi_install"
    Down
    if [[ "$RISH_OS_ID" == "fedora" ]]; then
      dnf install -y "https://rpms.remirepo.net/fedora/remi-release-${OS_VERSION}.rpm"
      dnf config-manager --set-enabled remi
    else
      if ! dnf install -y "https://rpms.remirepo.net/enterprise/remi-release-${OS_VERSION}.rpm"
      then
        printf '%s\n' "$remi_failed"
        exit 1
      fi
    fi
    Up
    mark_step_completed "$STEP"
  fi

  STEP=2900
  php_setup_needed=1
  if check_step "$STEP"; then
    php_installed_versions_need_setup
    php_setup_status=$?
    case "$php_setup_status" in
      0) ;;
      1) php_setup_needed=0 ;;
      *)
        printf '%s\n' "${MSG[php.install.installer.check_failed]}"
        exit 1
        ;;
    esac
  fi
  if ((php_setup_needed)); then
    printf -- "${MSG[php.install.title]}\n" "${GREEN}PHP${WHITE}"
    Down
    printf -- "${MSG[php.install.loading]}\n" "${GREEN}PHP${WHITE}"
    if ! php_multi_install; then
      Up
      printf -- "${MSG[php.install.installer.failed]}\n" "${RED}PHP${WHITE}"
      printf -- "${MSG[common.rerun_installer]}\n" "/root/rish/ri.sh"
      Down
      exit 1
    fi
  fi

  # Проверяем PHP и при повторном запуске, даже если старый установщик уже отметил шаг выполненным.
  Down
  if ! php_verify_installed_versions; then
    Up
    printf -- "${MSG[php.install.installer.verify_failed]}\n" "${RED}PHP${WHITE}"
    printf -- "${MSG[common.rerun_installer]}\n" "/root/rish/ri.sh"
    Down
    exit 1
  fi
  Up
  if ! check_step 3000; then
    mark_step_completed 3000
  fi
  if ! check_step "$STEP"; then
    mark_step_completed "$STEP"
    printf -- "${MSG[php.install.installer.complete]}\n" "${GREEN}PHP${WHITE}"
  fi

  Down

  STEP=3100
  if ! check_step "$STEP"; then
    sed -i "s/^#compress/compress/" /etc/logrotate.conf

    if ! grep -q "daily" /etc/logrotate.d/httpd; then
      sed -i "s/missingok/missingok\n    daily/" /etc/logrotate.d/httpd
    fi

    if ! grep -q "/var/www/*/logs/*log" /etc/logrotate.d/httpd; then
      echo "/var/www/*/logs/*log {" >>/etc/logrotate.d/httpd
      echo " missingok" >>/etc/logrotate.d/httpd
      echo " daily" >>/etc/logrotate.d/httpd
      echo " maxsize 50M" >>/etc/logrotate.d/httpd
      echo " notifempty" >>/etc/logrotate.d/httpd
      echo " sharedscripts" >>/etc/logrotate.d/httpd
      echo " delaycompress" >>/etc/logrotate.d/httpd
      echo " postrotate" >>/etc/logrotate.d/httpd
      echo "  /bin/systemctl reload httpd.service > /dev/null 2>/dev/null || true" >>/etc/logrotate.d/httpd
      echo " endscript" >>/etc/logrotate.d/httpd
      echo "}" >>/etc/logrotate.d/httpd
    fi
    mark_step_completed "$STEP"
  fi

  STEP=3200
  if ! check_step "$STEP"; then
    Up
    printf '%s\n' "${MSG[installer.timezone.setup]}"
    Down
    current_timezone="$(readlink -f /etc/localtime 2>/dev/null)"
    current_timezone="${current_timezone#/usr/share/zoneinfo/}"
    if [[ -z "$current_timezone" || "$current_timezone" == "/etc/localtime" ]]; then
      current_timezone="$(timedatectl show -p Timezone --value 2>/dev/null)"
    fi

    timezone_ids=(Europe/Moscow Asia/Almaty Europe/Kyiv Europe/Berlin Europe/London)
    printf -v timezone_moscow -- "${MSG[installer.timezone.moscow]}" "${timezone_ids[0]}"
    printf -v timezone_astana -- "${MSG[installer.timezone.astana]}" "${timezone_ids[1]}"
    printf -v timezone_kyiv -- "${MSG[installer.timezone.kyiv]}" "${timezone_ids[2]}"
    printf -v timezone_berlin -- "${MSG[installer.timezone.berlin]}" "${timezone_ids[3]}"
    printf -v timezone_london -- "${MSG[installer.timezone.london]}" "${timezone_ids[4]}"
    printf -v timezone_keep -- "${MSG[installer.timezone.keep]}" "${current_timezone:-${MSG[server.info.unknown]}}"

    printf '%s\n' "${MSG[installer.timezone.choose]}"
    vertical_menu current 2 0 45 "$timezone_moscow" "$timezone_astana" "$timezone_kyiv" \
      "$timezone_berlin" "$timezone_london" "$timezone_keep"
    timezone_choice=$?
    if ((timezone_choice < ${#timezone_ids[@]})); then
      ln -sfn "/usr/share/zoneinfo/${timezone_ids[$timezone_choice]}" /etc/localtime
    fi
    Up
    date
    Down
    mark_step_completed "$STEP"
  fi

  STEP=3300
  if ! check_step "$STEP"; then
    Install unzip
    mark_step_completed "$STEP"
  fi

  STEP=3400
  if ! check_step "$STEP"; then
    Install jq
    if ! install_rclone; then
      Up
      printf -- "${MSG[common.package.verify_failed]}\n" "${RED}rclone${WHITE}" >&2
      printf -- "${MSG[common.rerun_installer]}\n" "${GREEN}/root/rish/ri.sh${WHITE}" >&2
      Down
      RemoveRim
      exit 1
    fi
    Up
    printf -- "${MSG[common.package.installed]}\n" "${GREEN}$(rclone version | sed -n '1p')${WHITE}"
    Down
    mark_step_completed "$STEP"
    if ! check_step 3500; then
      mark_step_completed 3500
    fi
  fi

  STEP=3600
  if ! check_step "$STEP"; then
    Install bind-utils
    mark_step_completed "$STEP"
  fi

  STEP=3700
  if ! check_step "$STEP"; then
    cd /var/www/html || exit 1

    Up
    printf -- "${MSG[installer.apache.default_host]}\n" "${GREEN}000-default${WHITE}"
    Down
    if [[ ! -d 000-default ]]; then
      mkdir 000-default
    else
      printf -- "${MSG[installer.apache.directory_exists]}\n" "${GREEN}000-default${WHITE}"
    fi

    install -m 644 "${RISH_HOME}/templates/000-default.conf" /etc/httpd/conf.d/000-default.conf
    install -m 644 "${RISH_HOME}/templates/000-default-ssl.conf" /etc/httpd/conf.d/000-default-ssl.conf

    apachectl restart || {
      printf '%s\n' "${MSG[apache.restart.failed]}" "${MSG[installer.stopped]}"
      RemoveRim
      exit 1
    }

    mark_step_completed "$STEP"
  fi

  pass=$(tr -dc A-Za-z0-9 </dev/urandom | head -c 16 | xargs)
  MYSQLPASS=${pass}

  STEP=3800
  if ! check_step "$STEP"; then
    cd ~ || exit 1
    if ! grep -q "EDITOR" ~/.bashrc; then
      echo "export EDITOR=mcedit" >>~/.bashrc
    fi
    mark_step_completed "$STEP"
  fi

  STEP=3900
  if ! check_step "$STEP"; then
    if ! grep -q '^export KEYBOARD_KEY_TIMEOUT_US=' ~/.bashrc; then
      echo "export KEYBOARD_KEY_TIMEOUT_US=100000" >>~/.bashrc
    fi
    mark_step_completed "$STEP"
  fi

  STEP=4000
  if ! check_step "$STEP"; then
    Up
    echo
    printf -- "${MSG[mariadb.install.repo]}\n" "${GREEN}MariaDB${WHITE}"
    Down
    cd /etc/yum.repos.d/ || exit 1

    mariadb_versions=(10.11 11.4 11.8 12.3)
    mariadb_support_until=(2028-02-16 2029-05-29 2028-06-04 2029-06-12)
    mariadb_default=1
    mariadb_menu=()
    echo
    printf -- "${MSG[mariadb.install.lts]}\n" "${GREEN}MariaDB${WHITE}"
    for i in "${!mariadb_versions[@]}"; do
      release="${mariadb_versions[i]}"
      mariadb_menu+=("MariaDB $release")
      if ((i == mariadb_default)); then
        release="$GREEN$release$WHITE"
      fi
      printf -- "${MSG[mariadb.install.support]}\n" "$release" "${mariadb_support_until[i]}"
    done
    echo
    printf '%s\n' "${MSG[mariadb.install.choose]}"
    while true; do
      Maria_Version_Custom=0
      vertical_menu current 2 0 10 "default=$mariadb_default" "${mariadb_menu[@]}" "${MSG[mariadb.install.manual]}"
      choice=$?
      if ((choice < ${#mariadb_versions[@]})); then
        Maria_Version="${mariadb_versions[choice]}"
      elif ((choice == ${#mariadb_versions[@]})); then
        Maria_Version_Custom=1
        printf -- "${MSG[mariadb.install.prompt]} %s" "${GREEN}X.Y${WHITE}" "$GREEN"
        read -r -e Maria_Version
        printf '%s' "$WHITE"
        if [[ -z "$Maria_Version" ]]; then
          continue
        fi
        if [[ ! "$Maria_Version" =~ ^[0-9]+\.[0-9]+$ ]]; then
          printf -- "${MSG[mariadb.install.invalid]}\n" "${YELLOW}X.Y${WHITE}" "${GREEN}12.2${WHITE}"
          continue
        fi
      else
        continue
      fi

      printf -- "${MSG[common.mariadb_version]}\n" "$GREEN$Maria_Version$WHITE"

      if ! timeout --kill-after=5s 90s bash /root/rish/scripts/mariadb_repo_setup.sh --mariadb-server-version="${Maria_Version}" --skip-maxscale
      then
        if ((Maria_Version_Custom)); then
          printf -- "${MSG[mariadb.install.unavailable]}\n" "$RED$Maria_Version$WHITE"
          continue
        fi
        {
          echo "[mariadb]"
          echo "name = MariaDB"
          echo "# rpm.mariadb.org is a dynamic mirror if your preferred mirror goes offline. See https://mariadb.org/mirrorbits/ for details."
          echo "# baseurl = https://rpm.mariadb.org/${Maria_Version}/rhel/\$releasever/\$basearch"
          echo "baseurl = https://mirror.docker.ru/mariadb/yum/${Maria_Version}/rhel/\$releasever/\$basearch"
          echo "module_hotfixes = 1"
          echo "# gpgkey = https://rpm.mariadb.org/RPM-GPG-KEY-MariaDB"
          echo "gpgkey = https://mirror.docker.ru/mariadb/yum/RPM-GPG-KEY-MariaDB"
          echo "gpgcheck = 1"
        } >mariadb.repo
      fi
      break
    done
    mark_step_completed "$STEP"
  fi

  STEP=4100
  if ! check_step "$STEP"; then
    Up
    echo
    printf -- "${MSG[common.package.install]}\n" "${GREEN}MariaDB${WHITE}"
    Down
    if mariadb_install; then
      mark_step_completed "$STEP"
    else
      Up
      printf -- "${MSG[common.package.verify_failed]}\n" "${RED}MariaDB${WHITE}"
      printf '%s\n' "${MSG[installer.stopped]}"
      Down
      exit 1
    fi
  fi

  STEP=4200
  if ! check_step "$STEP"; then
    Up
    echo
    Down
    echo -e "Установить ${GREEN}certbot${WHITE} для получения SSL-сертификатов?"
    if vertical_menu "current" 2 0 5 "Да" "Нет"; then
      Install certbot python3-certbot-apache
      echo "───────────────────────────────────────"
      echo -e "Регистрация ${GREEN}аккаунта Let's Encrypt${WHITE}..."
      echo -e "Email не требуется, регистрация будет выполнена без него."
      echo "───────────────────────────────────────"
      if ! certbot register \
        --agree-tos \
        --register-unsafely-without-email \
        --non-interactive; then
        Up
        echo -e "Не удалось зарегистрировать ${RED}аккаунт Let's Encrypt${WHITE}."
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      if ! systemctl enable --now certbot-renew.timer; then
        Up
        echo -e "Не удалось включить или запустить ${RED}certbot-renew.timer${WHITE}."
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      Up
      echo -e "${GREEN}certbot-renew.timer${WHITE} включен и запущен."
      Down
    fi
    mark_step_completed "$STEP"
  fi

  STEP=4300
  if ! check_step "$STEP"; then
    Up
    echo -e "Проверяем почтовую службу ${GREEN}Postfix${WHITE}."
    Down
    postfix_unit_files=""
    # Запрос по имени возвращает ненулевой код и при отсутствии службы.
    if ! postfix_unit_files="$(systemctl list-unit-files --type=service --no-legend --no-pager 2>&1)"; then
      Up
      echo -e "Не удалось проверить наличие почтовой службы ${RED}Postfix${WHITE}."
      printf '%s\n' "$postfix_unit_files"
      echo -e "Повторите проверку вручную: ${YELLOW}systemctl list-unit-files --type=service --no-pager${WHITE}"
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi
    if grep -q '^postfix\.service[[:space:]]' <<<"$postfix_unit_files"; then
      if ! systemctl disable --now postfix.service; then
        Up
        echo -e "Не удалось остановить или отключить ${RED}Postfix${WHITE}."
        echo -e "Проверьте состояние службы: ${YELLOW}systemctl status postfix --no-pager -l${WHITE}"
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      Up
      echo -e "Почтовая служба ${GREEN}Postfix остановлена и отключена${WHITE}."
      Down
    else
      Up
      echo -e "Почтовая служба ${GREEN}Postfix не установлена${WHITE} — отключать нечего."
      Down
    fi
    mark_step_completed "$STEP"
  fi

  STEP=4400
  if ! check_step "$STEP"; then
    Up
    echo
    echo -e "Настраиваем автоматический перезапуск ${GREEN}Apache${WHITE} после непредвиденной остановки."
    echo -e "В таком случае systemd запустит службу снова через ${GREEN}3 минуты${WHITE}."
    Down
    if ! install -d -m 755 /etc/systemd/system/httpd.service.d; then
      Up
      echo -e "Не удалось создать каталог настроек службы ${RED}Apache${WHITE}."
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi
    if ! cat >/etc/systemd/system/httpd.service.d/local.conf <<EOF
[Service]
Restart=always
RestartSec=180
EOF
    then
      Up
      echo -e "Не удалось сохранить настройки автоматического перезапуска ${RED}Apache${WHITE}."
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi

    if ! systemctl daemon-reload; then
      Up
      echo -e "Не удалось применить настройки службы ${RED}Apache${WHITE}: команда systemctl daemon-reload завершилась ошибкой."
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi

    if [[ "$(systemctl show httpd.service --property=Restart --value 2>/dev/null)" != "always" ]]; then
      Up
      echo -e "Не удалось подтвердить политику автоматического перезапуска ${RED}Apache${WHITE}."
      echo -e "Проверьте настройки: ${YELLOW}systemctl cat httpd --no-pager${WHITE}"
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi

    if systemctl is-active --quiet httpd.service; then
      Up
      echo -e "Автоматический перезапуск ${GREEN}Apache настроен${WHITE}."
      echo -e "Служба ${GREEN}Apache уже работает${WHITE}; перезапуск не требуется."
      Down
    else
      Up
      echo -e "Служба ${YELLOW}Apache сейчас не работает${WHITE}. Запускаем её."
      Down
      if ! systemctl start httpd.service; then
        Up
        echo -e "Не удалось запустить службу ${RED}Apache${WHITE}."
        echo -e "Проверьте состояние службы: ${YELLOW}systemctl status httpd --no-pager -l${WHITE}"
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      if ! systemctl is-active --quiet httpd.service; then
        Up
        echo -e "Команда запуска завершилась, но служба ${RED}Apache не перешла в рабочее состояние${WHITE}."
        echo -e "Проверьте состояние службы: ${YELLOW}systemctl status httpd --no-pager -l${WHITE}"
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      Up
      echo -e "Служба ${GREEN}Apache запущена${WHITE}."
      echo -e "Автоматический перезапуск ${GREEN}Apache настроен${WHITE}."
      Down
    fi
    mark_step_completed "$STEP"
  fi

  STEP=4500
  if ! check_step "$STEP"; then
    Up
    echo
    echo -e "Настраиваем автоматический перезапуск ${GREEN}MariaDB${WHITE} после непредвиденной остановки."
    echo -e "В таком случае systemd запустит службу снова через ${GREEN}3 минуты${WHITE}."
    Down
    if ! install -d -m 755 /etc/systemd/system/mariadb.service.d; then
      Up
      echo -e "Не удалось создать каталог настроек службы ${RED}MariaDB${WHITE}."
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi
    if ! cat >/etc/systemd/system/mariadb.service.d/local.conf <<EOF
[Service]
Restart=always
RestartSec=180
EOF
    then
      Up
      echo -e "Не удалось сохранить настройки автоматического перезапуска ${RED}MariaDB${WHITE}."
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi

    if ! systemctl daemon-reload; then
      Up
      echo -e "Не удалось применить настройки службы ${RED}MariaDB${WHITE}: команда systemctl daemon-reload завершилась ошибкой."
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi

    if [[ "$(systemctl show mariadb.service --property=Restart --value 2>/dev/null)" != "always" ]]; then
      Up
      echo -e "Не удалось подтвердить политику автоматического перезапуска ${RED}MariaDB${WHITE}."
      echo -e "Проверьте настройки: ${YELLOW}systemctl cat mariadb --no-pager${WHITE}"
      echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
      Down
      RemoveRim
      exit 1
    fi

    if systemctl is-active --quiet mariadb.service; then
      Up
      echo -e "Автоматический перезапуск ${GREEN}MariaDB настроен${WHITE}."
      echo -e "Служба ${GREEN}MariaDB уже работает${WHITE}; перезапуск не требуется."
      Down
    else
      Up
      echo -e "Служба ${YELLOW}MariaDB сейчас не работает${WHITE}. Запускаем её."
      Down
      if ! systemctl start mariadb.service; then
        Up
        echo -e "Не удалось запустить службу ${RED}MariaDB${WHITE}."
        echo -e "Проверьте состояние службы: ${YELLOW}systemctl status mariadb --no-pager -l${WHITE}"
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      if ! systemctl is-active --quiet mariadb.service; then
        Up
        echo -e "Команда запуска завершилась, но служба ${RED}MariaDB не перешла в рабочее состояние${WHITE}."
        echo -e "Проверьте состояние службы: ${YELLOW}systemctl status mariadb --no-pager -l${WHITE}"
        echo -e "После устранения причины повторно запустите ${GREEN}/root/rish/ri.sh${WHITE}."
        Down
        RemoveRim
        exit 1
      fi
      Up
      echo -e "Служба ${GREEN}MariaDB запущена${WHITE}."
      echo -e "Автоматический перезапуск ${GREEN}MariaDB настроен${WHITE}."
      Down
    fi
    mark_step_completed "$STEP"
  fi

  RemoveRim

  STEP=4600
  if ! check_step "$STEP"; then
    mkdir -p ~/.config/mc
    cd "${RISH_HOME}" || exit 1
    bash "${RISH_HOME}/scripts/mc_menu.sh" || exit 1
    mark_step_completed "$STEP"
  fi

  if ! rish_load_messages ssh; then
    RemoveRim
    exit 1
  fi

  STEP=4700
  if ! check_step "$STEP"; then
    effective_settings=""
    password_authentication=""

    if [[ $(getent group sftp) ]]; then
      echo ""
    else
      groupadd sftp || exit 1
    fi

    effective_settings="$(get_effective_ssh_authentication)" || effective_settings=""
    read -r password_authentication _ <<<"$effective_settings"
    if [[ "$password_authentication" != "yes" && "$password_authentication" != "no" ]]; then
      printf -- "${MSG[ssh.install.auth_failed]}\n" "${RED}PasswordAuthentication${WHITE}"
      printf '%s\n' "${MSG[ssh.install.sftp_stopped]}"
      exit 1
    fi

    printf -- "${MSG[ssh.install.sftp_write]}\n" "$RISH_SSH_CONFIG_FILE"
    if ! configure_ssh_password_authentication "$password_authentication"; then
      printf -- "${MSG[ssh.install.sftp_failed]}\n" "${RED}SFTP${WHITE}"
      exit 1
    fi
    mark_step_completed "$STEP"
    if ! check_step 4800; then
      mark_step_completed 4800
    fi

  fi

  STEP=4900
  if ! check_step "$STEP"; then
    rish_load_messages create_user || exit 1
    rish_load_messages user_credentials || exit 1
    printf '\n\n%s\n%s\n' "${MSG[create.install.intro]}" "${MSG[create.install.name_hint]}"

    if CreateUser "siteuser"; then
      mark_step_completed "$STEP"
      if ! legacy_user_credentials_exist && ! check_step 5000; then
        mark_step_completed 5000
      fi
    else
      printf '%s\n' "${MSG[create.install.failed]}" >&2
      exit 1
    fi
  fi

  STEP=5100
  if ! check_step "$STEP"; then
    printf -- "${MSG[ssh.install.add_key]}\n\n" "$YELLOW" "$WHITE"
    printf '%s\n' "${MSG[ssh.install.generate]}" "${MSG[ssh.install.copy]}" "${MSG[ssh.install.show]}"
    if vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
      clear
      ssh-keygen -t ed25519 -C "rish-key" -f "/root/.ssh/rish-key" -N '' >/dev/null 2>&1
      cat "/root/.ssh/rish-key"
      cat "/root/.ssh/rish-key.pub" >>/root/.ssh/authorized_keys 2>/dev/null
      echo
      echo
      printf '%s\n' "${VIOLET}${MSG[common.warning]}!${WHITE}"
      printf '%s\n' "${MSG[ssh.install.copy_all]}" "${MSG[ssh.install.newline]}" "${MSG[ssh.install.invalid_key]}"
      echo
      printf '%s\n' "${MSG[ssh.install.clear_hint]}" "${MSG[ssh.install.key_files]}"
      vertical_menu "current" 2 0 5 nomouse "${MSG[ssh.install.clear]}"
      rm -f /root/.ssh/rish-key /root/.ssh/rish-key.pub
      clear
      printf -- "${MSG[ssh.install.reconnect]}\n" "$VIOLET" "$WHITE"
      printf -- "${MSG[ssh.install.keep_open]}\n" "$VIOLET" "$WHITE"
    else
      printf -- "${MSG[ssh.install.manual]}\n" "${GREEN}mcedit /root/.ssh/authorized_keys${WHITE}"
    fi
    mark_step_completed "$STEP"
  fi

  STEP=5200
  if ! check_step "$STEP"; then
    echo
    printf -- "${MSG[ssh.install.recommend]}\n" "${GREEN}SSH${WHITE}"
    printf '%s\n' "${MSG[ssh.install.vnc]}"
    printf -- "${MSG[ssh.install.disable_question]}\n" "$VIOLET" "$WHITE"
    if vertical_menu "current" 2 0 5 "${MSG[common.yes]}" "${MSG[common.no]}"; then
      printf '%b' "$CURSORUP"
      if configure_ssh_password_authentication no; then
        printf -- "${MSG[ssh.disabled]}%b\n" "$GREEN" "$WHITE" "$ERASEUNTILLENDOFLINE"
        printf -- "${MSG[ssh.install.keys_only]}\n" "${GREEN}${RISH_SFTP_AUTHORIZED_KEYS_DIR}${WHITE}"
        mark_step_completed "$STEP"
        if ! check_step 4800; then
          mark_step_completed 4800
        fi
      else
        printf -- "${MSG[ssh.config.apply_failed]}\n" "${RED}SSH${WHITE}"
        printf '%s\n' "${MSG[common.install_failed]}"
        printf -- "${MSG[common.rerun_installer]}\n" "/root/rish/ri.sh"
        RemoveRim
        exit 1
      fi
    else
      printf '%b' "$CURSORUP"
      if configure_ssh_password_authentication yes; then
        printf -- "${MSG[ssh.enabled]}%b\n" "$YELLOW" "$WHITE" "$ERASEUNTILLENDOFLINE"
        printf '%s\n' "${MSG[ssh.install.sftp_password]}"
        mark_step_completed "$STEP"
        if ! check_step 4800; then
          mark_step_completed 4800
        fi
      else
        printf -- "${MSG[ssh.config.apply_failed]}\n" "${RED}SSH${WHITE}"
        printf '%s\n' "${MSG[common.install_failed]}"
        printf -- "${MSG[common.rerun_installer]}\n" "/root/rish/ri.sh"
        RemoveRim
        exit 1
      fi
    fi
  fi

  STEP=5300
  if ! check_step "$STEP"; then
    # Для совместимости с postupdate
    mark_step_completed "$STEP"
  fi

  STEP=5400
  if ! check_step "$STEP"; then
    CheckRebootRequired
    mark_step_completed "$STEP"
  fi

  STEP=5600
  if ! check_step "$STEP"; then
    # При новой установке резервное копирование CRON уже доступно.
    mark_step_completed "$STEP"
  fi

  STEP=5500
  if ! check_step "$STEP"; then
    echo -e "Конфигурирование сервера ${GREEN}завершено${WHITE}."
    echo
    echo -e "Введите ${GREEN}mc${WHITE}, чтобы запустить Midnight Commander."
    echo -e "Затем нажмите ${GREEN}F2${WHITE}, чтобы открыть меню RISH и выбрать нужное действие."
    echo
    if ! grep -q "MYSQLPASS" ~/.bashrc; then
      # Устанавливаем признак выполненной настройки сервера
      echo "export MYSQLPASS="${SCRIPTVERSION} >>~/.bashrc
      export MYSQLPASS=${SCRIPTVERSION}
    fi
    vertical_menu "current" 2 0 5 "Нажмите Enter"
    mark_step_completed "$STEP"
  fi

fi
