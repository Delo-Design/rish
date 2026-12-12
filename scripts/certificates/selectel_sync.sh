#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034

umask 077

SELECTEL_SYNC_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || { return 1 2>/dev/null || exit 1; }
RISH_HOME="${RISH_HOME:-$(cd -- "$SELECTEL_SYNC_SCRIPT_DIR/../.." && pwd -P)}"
SELECTEL_CERTIFICATE_SCRIPT="${RISH_HOME}/scripts/certificates/selectel.sh"
SELECTEL_SYNC_SERVICE="rish-selectel-certificates-sync.service"
SELECTEL_SYNC_TIMER="rish-selectel-certificates-sync.timer"
SELECTEL_SYNC_SYSTEMD_DIR="/etc/systemd/system"
declare -a SELECTEL_SYNC_CHANGED_ZONES=()
declare -a SELECTEL_SYNC_CHANGED_STORAGE_DIRS=()
declare -a SELECTEL_SYNC_CHANGED_METADATA_FILES=()
declare -a SELECTEL_SYNC_CHANGED_BACKUP_DIRS=()
declare -a SELECTEL_SYNC_PENDING_ZONES=()
declare -a SELECTEL_SYNC_PENDING_STORAGE_DIRS=()
declare -a SELECTEL_SYNC_PENDING_METADATA_FILES=()
declare -a SELECTEL_SYNC_PENDING_ITEM_DIRS=()
SELECTEL_SYNC_RUN_DIR=""
SELECTEL_SYNC_ROLLBACK_ARMED=0
SELECTEL_SYNC_RELOAD_ATTEMPTED=0

if [[ ! -f "$SELECTEL_CERTIFICATE_SCRIPT" ]]; then
  SELECTEL_CERTIFICATE_SCRIPT="${SELECTEL_SYNC_SCRIPT_DIR}/selectel.sh"
fi
if [[ ! -f "$SELECTEL_CERTIFICATE_SCRIPT" ]]; then
  RISH_LANG=ru
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" >/dev/null || { return 1 2>/dev/null || exit 1; }
  fi
  source "$RISH_HOME/scripts/i18n.sh" && rish_load_messages common &&
    printf -- "${MSG[common.file_missing]}\n" "$SELECTEL_CERTIFICATE_SCRIPT" >&2
  return 1 2>/dev/null || exit 1
fi

source "$SELECTEL_CERTIFICATE_SCRIPT" && rish_load_messages selectel_sync || { return 1 2>/dev/null || exit 1; }

selectel_sync_log() {
  local template="$1"
  shift
  printf -- "[RISH Selectel] $template\n" "$@"
}

selectel_sync_template_dir() {
  local template_dir="${RISH_HOME}/templates/systemd"

  if [[ ! -d "$template_dir" ]]; then
    template_dir="${SELECTEL_SYNC_SCRIPT_DIR}/../../templates/systemd"
  fi
  printf '%s' "$template_dir"
}

selectel_sync_enable() {
  local template_dir

  selectel_cert_require_commands install systemctl || return 1
  template_dir="$(selectel_sync_template_dir)"
  if [[ ! -f "${template_dir}/${SELECTEL_SYNC_SERVICE}" ||
    ! -f "${template_dir}/${SELECTEL_SYNC_TIMER}" ]]; then
    printf '%s\n' "${MSG[selectel_sync.templates_missing]}" >&2
    return 1
  fi

  install -m 644 -o root -g root \
    "${template_dir}/${SELECTEL_SYNC_SERVICE}" \
    "${SELECTEL_SYNC_SYSTEMD_DIR}/${SELECTEL_SYNC_SERVICE}" || return 1
  install -m 644 -o root -g root \
    "${template_dir}/${SELECTEL_SYNC_TIMER}" \
    "${SELECTEL_SYNC_SYSTEMD_DIR}/${SELECTEL_SYNC_TIMER}" || return 1
  systemctl daemon-reload || return 1
  systemctl enable --now "$SELECTEL_SYNC_TIMER" || return 1

  printf '%s\n' "${MSG[selectel_sync.enabled]}"
  systemctl list-timers "$SELECTEL_SYNC_TIMER" --no-pager
}

selectel_sync_disable() {
  selectel_cert_require_commands systemctl || return 1

  systemctl disable --now "$SELECTEL_SYNC_TIMER" || return 1
  printf '%s\n' "${MSG[selectel_sync.disabled]}"
}

selectel_sync_validate_vhost_metadata_links() {
  local vhost_file
  local fullchain_file
  local storage_dir
  local zone
  local metadata_file
  local metadata_fullchain
  local status=0

  for vhost_file in /etc/httpd/conf.d/*-selectel-ssl.conf; do
    [[ -f "$vhost_file" ]] || continue
    selectel_cert_is_owned_vhost "$vhost_file" || continue

    fullchain_file="$(selectel_cert_apache_directive_value "$vhost_file" SSLCertificateFile)"
    if [[ "$fullchain_file" != "${RISH_SELECTEL_CERT_STORAGE_DIR}/"*/fullchain.pem ]]; then
      selectel_sync_log "${MSG[selectel_sync.invalid_path]}" "$vhost_file"
      status=1
      continue
    fi

    storage_dir="${fullchain_file%/fullchain.pem}"
    zone="${storage_dir#"${RISH_SELECTEL_CERT_STORAGE_DIR}/"}"
    if ! validate_domain "$zone" ||
      [[ "$storage_dir" != "$(selectel_cert_storage_dir "$zone")" ]]; then
      selectel_sync_log "${MSG[selectel_sync.invalid_zone]}" "$vhost_file"
      status=1
      continue
    fi

    metadata_file="$(selectel_cert_metadata_file "$zone")"
    if ! selectel_cert_is_owned_metadata "$metadata_file"; then
      selectel_sync_log "${MSG[selectel_sync.missing_link]}" "$vhost_file" "$metadata_file"
      status=1
      continue
    fi

    metadata_fullchain="$(
      unset SELECTEL_CERT_ZONE SELECTEL_CERT_FULLCHAIN
      source "$metadata_file" >/dev/null 2>&1 || exit 1
      [[ "${SELECTEL_CERT_ZONE:-}" == "$zone" ]] || exit 1
      printf '%s' "${SELECTEL_CERT_FULLCHAIN:-}"
    )" || {
      selectel_sync_log "${MSG[selectel_sync.unverified_link]}" "$vhost_file" "$metadata_file"
      status=1
      continue
    }
    if [[ "$metadata_fullchain" != "$fullchain_file" ]]; then
      selectel_sync_log "${MSG[selectel_sync.other_link]}" "$vhost_file" "$metadata_file"
      status=1
    fi
  done

  return "$status"
}

selectel_sync_installed_bundle_needs_update() {
  local storage_dir="$1"
  local fullchain_file="$2"
  local private_key_file="$3"
  local current_version="$4"
  local current_knox_cert_id="$5"
  local remote_version="$6"
  local remote_knox_cert_id="$7"
  local certificate_fingerprint
  local key_fingerprint

  [[ "$current_version" == "$remote_version" ]] || return 0
  [[ "$current_knox_cert_id" == "$remote_knox_cert_id" ]] || return 0
  [[ -s "${storage_dir}/cert.pem" &&
    -s "${storage_dir}/chain.pem" &&
    -s "$fullchain_file" &&
    -s "$private_key_file" ]] || return 0
  openssl x509 -in "${storage_dir}/cert.pem" -checkend 604800 -noout >/dev/null 2>&1 || return 0
  openssl verify -partial_chain -trusted "$storage_dir/chain.pem" "$storage_dir/cert.pem" >/dev/null 2>&1 || return 0
  # Apache читает весь комплект. Старые версии RISH добавляли пустую строку между частями.
  cmp -s <(awk 'NF' "$storage_dir/cert.pem" "$storage_dir/chain.pem") <(awk 'NF' "$fullchain_file") || return 0
  certificate_fingerprint="$(selectel_cert_public_key_fingerprint certificate "${storage_dir}/cert.pem")" || return 0
  key_fingerprint="$(selectel_cert_public_key_fingerprint private_key "$private_key_file")" || return 0
  [[ -n "$certificate_fingerprint" && "$certificate_fingerprint" == "$key_fingerprint" ]] || return 0

  return 1
}

selectel_sync_restore_bundle() {
  local backup_dir="$1"
  local storage_dir="$2"
  local metadata_file="$3"
  local status=0

  selectel_cert_restore_file "${backup_dir}/cert.pem" "${storage_dir}/cert.pem" || status=1
  selectel_cert_restore_file "${backup_dir}/chain.pem" "${storage_dir}/chain.pem" || status=1
  selectel_cert_restore_file "${backup_dir}/fullchain.pem" "${storage_dir}/fullchain.pem" || status=1
  selectel_cert_restore_file "${backup_dir}/privkey.pem" "${storage_dir}/privkey.pem" || status=1
  selectel_cert_restore_file "${backup_dir}/metadata.conf" "$metadata_file" || status=1
  return "$status"
}

selectel_sync_prepare_bundle() {
  local metadata_file="$1"
  local run_dir="$2"
  local result_index="$3"
  local zone
  local dns_config
  local certificate_id
  local current_version
  local current_knox_cert_id
  local storage_dir
  local fullchain_file
  local private_key_file
  local list_file
  local certificate_json
  local status
  local remote_version
  local remote_knox_cert_id
  local item_dir
  local vhost_file
  local -a vhost_files=()
  local -a vhost_names=()

  if ! selectel_cert_is_owned_metadata "$metadata_file"; then
    selectel_sync_log "${MSG[selectel.foreign]}" "$metadata_file"
    return 1
  fi

  unset \
    SELECTEL_CERT_ZONE \
    SELECTEL_DNS_CONFIG \
    SELECTEL_CERT_ID \
    SELECTEL_KNOX_CERT_ID \
    SELECTEL_CERT_VERSION \
    SELECTEL_CERT_DIRECTORY \
    SELECTEL_CERT_FULLCHAIN \
    SELECTEL_CERT_PRIVATE_KEY
  source "$metadata_file" >/dev/null 2>&1 || {
    selectel_sync_log "${MSG[selectel.read_failed]}" "$metadata_file"
    return 1
  }

  zone="${SELECTEL_CERT_ZONE:-}"
  dns_config="${SELECTEL_DNS_CONFIG:-}"
  certificate_id="${SELECTEL_CERT_ID:-}"
  current_version="${SELECTEL_CERT_VERSION:-0}"
  current_knox_cert_id="${SELECTEL_KNOX_CERT_ID:-}"
  storage_dir="${SELECTEL_CERT_DIRECTORY:-}"
  fullchain_file="${SELECTEL_CERT_FULLCHAIN:-}"
  private_key_file="${SELECTEL_CERT_PRIVATE_KEY:-}"

  if ! validate_domain "$zone" ||
    [[ "$metadata_file" != "$(selectel_cert_metadata_file "$zone")" ]] ||
    [[ -L "$storage_dir" || "$storage_dir" != "$(selectel_cert_storage_dir "$zone")" ]] ||
    [[ "$fullchain_file" != "${storage_dir}/fullchain.pem" ]] ||
    [[ "$private_key_file" != "${storage_dir}/privkey.pem" ]] ||
    [[ -z "$certificate_id" || -z "$dns_config" ]]; then
    selectel_sync_log "${MSG[selectel_sync.invalid_metadata]}" "$metadata_file"
    return 1
  fi

  selectel_cert_collect_other_references "$fullchain_file" '' vhost_files || return 1
  if ((${#vhost_files[@]} == 0)); then
    selectel_sync_log "${MSG[selectel_sync.no_vhost]}" "$zone"
    return 0
  fi
  for vhost_file in "${vhost_files[@]}"; do
    selectel_cert_check_shared_vhost "$vhost_file" "$fullchain_file" || return 1
  done
  if [[ ! -f "$dns_config" ]]; then
    selectel_sync_log "${MSG[selectel_sync.credentials_missing]}" "$zone" "$dns_config"
    return 1
  fi

  unset \
    DNS_PROVIDER \
    SELECTEL_USERNAME \
    SELECTEL_PASSWORD \
    SELECTEL_ACCOUNT_ID \
    SELECTEL_PROJECT_NAME \
    SELECTEL_TOKEN \
    SELECTEL_TOKEN_EXPIRES_EPOCH
  source "$dns_config" >/dev/null 2>&1 || {
    selectel_sync_log "${MSG[selectel_sync.credentials_read]}" "$zone"
    return 1
  }
  if [[ "${DNS_PROVIDER:-}" != "selectel" ||
    -z "${SELECTEL_USERNAME:-}" ||
    -z "${SELECTEL_PASSWORD:-}" ||
    -z "${SELECTEL_ACCOUNT_ID:-}" ||
    -z "${SELECTEL_PROJECT_NAME:-}" ]]; then
    selectel_sync_log "${MSG[selectel_sync.credentials_incomplete]}" "$zone"
    return 1
  fi

  SELECTEL_CERT_ZONE="$zone"
  SELECTEL_CERT_DNS_CONFIG="$dns_config"
  DNS_DOMAIN="$zone"
  load_provider selectel || return 1
  provider_auth || {
    selectel_sync_log "${MSG[selectel_sync.auth_failed]}" "$zone"
    return 1
  }

  item_dir="${run_dir}/item-${result_index}"
  mkdir -p "$item_dir" || return 1
  list_file="${item_dir}/certificates.json"
  selectel_cert_list_to_file "$list_file" || {
    selectel_sync_log "${MSG[selectel_sync.list_failed]}" "$zone"
    return 1
  }
  if ! certificate_json="$(jq -ec --arg certificate_id "$certificate_id" '
      select(.items | type == "array") |
      first(.items[] | select(((.id // "") | tostring) == $certificate_id)) // {}
    ' "$list_file" 2>/dev/null)"; then
    selectel_sync_log "${MSG[selectel.invalid_list]}"
    return 1
  fi
  if [[ "$certificate_json" == '{}' ]]; then
    selectel_sync_log "${MSG[selectel_sync.not_found]}" "$certificate_id" "$zone"
    return 1
  fi

  status="$(jq -r '(.status // "") | tostring | ascii_upcase' <<< "$certificate_json")"
  case "$status" in
    ACTIVE|RENEWING|ISSUED)
      ;;
    *)
      selectel_sync_log "${MSG[selectel_sync.unavailable]}" "$certificate_id" "$zone" "${status:-${MSG[common.unknown]}}"
      return 1
      ;;
  esac
  remote_version="$(jq -r '(.version // 0) | tostring' <<< "$certificate_json")"
  remote_knox_cert_id="$(jq -r '.knox_cert_id // empty' <<< "$certificate_json")"
  if [[ -z "$remote_knox_cert_id" ]]; then
    selectel_sync_log "${MSG[selectel_sync.missing_id]}" "$certificate_id" "$zone"
    return 1
  fi

  for vhost_file in "${vhost_files[@]}"; do
    if ! selectel_cert_collect_vhost_names "$vhost_file" vhost_names ||
      ((${#vhost_names[@]} == 0)) ||
      ! selectel_cert_json_covers_names "$certificate_json" vhost_names; then
      selectel_sync_log "${MSG[selectel_sync.names_mismatch]}" "$certificate_id" "$vhost_file"
      return 1
    fi
  done

  if ! selectel_sync_installed_bundle_needs_update \
    "$storage_dir" \
    "$fullchain_file" \
    "$private_key_file" \
    "$current_version" \
    "$current_knox_cert_id" \
    "$remote_version" \
    "$remote_knox_cert_id"; then
    selectel_sync_log "${MSG[selectel_sync.current]}" "$zone"
    return 0
  fi

  selectel_sync_log "${MSG[selectel_sync.checking]}" "$zone"
  selectel_cert_download "$certificate_json" "${vhost_files[0]}" "$item_dir" || {
    selectel_sync_log "${MSG[selectel_sync.download_failed]}" "$zone"
    return 1
  }
  for vhost_file in "${vhost_files[@]:1}"; do
    selectel_cert_validate_download \
      "${item_dir}/cert.pem" \
      "${item_dir}/chain.pem" \
      "${item_dir}/privkey.pem" \
      "$vhost_file" \
      "$certificate_json" || {
      selectel_sync_log "${MSG[selectel_sync.invalid_download]}" "$zone" "$vhost_file"
      return 1
    }
  done
  selectel_cert_write_metadata "$certificate_json" "$zone" "$storage_dir" "${item_dir}/metadata.conf" || return 1

  SELECTEL_SYNC_PENDING_ZONES+=("$zone")
  SELECTEL_SYNC_PENDING_STORAGE_DIRS+=("$storage_dir")
  SELECTEL_SYNC_PENDING_METADATA_FILES+=("$metadata_file")
  SELECTEL_SYNC_PENDING_ITEM_DIRS+=("$item_dir")
}

selectel_sync_install_prepared_bundles() {
  local index
  local zone
  local storage_dir
  local metadata_file
  local item_dir
  local backup_dir

  for ((index = 0; index < ${#SELECTEL_SYNC_PENDING_ZONES[@]}; index++)); do
    zone="${SELECTEL_SYNC_PENDING_ZONES[$index]}"
    storage_dir="${SELECTEL_SYNC_PENDING_STORAGE_DIRS[$index]}"
    metadata_file="${SELECTEL_SYNC_PENDING_METADATA_FILES[$index]}"
    item_dir="${SELECTEL_SYNC_PENDING_ITEM_DIRS[$index]}"
    backup_dir="${SELECTEL_SYNC_RUN_DIR}/backup-${index}"

    mkdir -p "$backup_dir" || return 1
    selectel_cert_backup_file "${storage_dir}/cert.pem" "${backup_dir}/cert.pem" &&
      selectel_cert_backup_file "${storage_dir}/chain.pem" "${backup_dir}/chain.pem" &&
      selectel_cert_backup_file "${storage_dir}/fullchain.pem" "${backup_dir}/fullchain.pem" &&
      selectel_cert_backup_file "${storage_dir}/privkey.pem" "${backup_dir}/privkey.pem" &&
      selectel_cert_backup_file "$metadata_file" "${backup_dir}/metadata.conf" || {
        selectel_sync_log "${MSG[selectel_sync.backup_failed]}" "$zone"
        return 1
      }

    # Обработчик сигнала учитывает комплект только после регистрации всех путей отката.
    SELECTEL_SYNC_CHANGED_STORAGE_DIRS+=("$storage_dir")
    SELECTEL_SYNC_CHANGED_METADATA_FILES+=("$metadata_file")
    SELECTEL_SYNC_CHANGED_BACKUP_DIRS+=("$backup_dir")
    SELECTEL_SYNC_CHANGED_ZONES+=("$zone")
    SELECTEL_SYNC_ROLLBACK_ARMED=1

    mkdir -p "$storage_dir" || {
      selectel_sync_log "${MSG[selectel_sync.directory_failed]}" "$zone"
      return 1
    }
    chmod 700 "$RISH_SELECTEL_CERT_STORAGE_DIR" "$storage_dir" 2>/dev/null || true
    install -m 644 -o root -g root "${item_dir}/cert.pem" "${storage_dir}/cert.pem" &&
      install -m 644 -o root -g root "${item_dir}/chain.pem" "${storage_dir}/chain.pem" &&
      install -m 644 -o root -g root "${item_dir}/fullchain.pem" "${storage_dir}/fullchain.pem" &&
      install -m 600 -o root -g root "${item_dir}/privkey.pem" "${storage_dir}/privkey.pem" &&
      install -m 600 -o root -g root "${item_dir}/metadata.conf" "$metadata_file" || {
        selectel_sync_log "${MSG[selectel_sync.install_failed]}" "$zone"
        return 1
      }

    if command -v restorecon >/dev/null 2>&1; then
      restorecon -R "$storage_dir" >/dev/null 2>&1 || true
    fi
  done
}

selectel_sync_rollback_all() {
  local index
  local status=0

  for ((index = ${#SELECTEL_SYNC_CHANGED_ZONES[@]} - 1; index >= 0; index--)); do
    selectel_sync_restore_bundle \
      "${SELECTEL_SYNC_CHANGED_BACKUP_DIRS[$index]}" \
      "${SELECTEL_SYNC_CHANGED_STORAGE_DIRS[$index]}" \
      "${SELECTEL_SYNC_CHANGED_METADATA_FILES[$index]}" || status=1
  done
  if ((status != 0)); then
    selectel_sync_log "${MSG[selectel.rollback_failed]}"
    return 1
  fi
  if ((SELECTEL_SYNC_RELOAD_ATTEMPTED)) && ! { apachectl configtest && systemctl reload httpd; }; then
    selectel_sync_log "${MSG[selectel_sync.reload_restore_failed]}"
    return 1
  fi
  SELECTEL_SYNC_ROLLBACK_ARMED=0
}

selectel_sync_finish_run() {
  # Не прерываем восстановление повторным сигналом. Копии удаляем только после полного отката.
  trap '' INT TERM HUP
  if ((SELECTEL_SYNC_ROLLBACK_ARMED)) && ! selectel_sync_rollback_all; then
    selectel_sync_log "${MSG[selectel.backups_kept]}" "$SELECTEL_SYNC_RUN_DIR"
  else
    rm -rf -- "$SELECTEL_SYNC_RUN_DIR"
  fi
  SELECTEL_SYNC_RUN_DIR=""
  trap - INT TERM HUP
}

selectel_sync_abort() {
  trap '' INT TERM HUP
  selectel_sync_log "${MSG[selectel_sync.interrupted]}"
  if ((SELECTEL_SYNC_ROLLBACK_ARMED)); then
    selectel_sync_log "${MSG[selectel_sync.restoring]}"
  fi
  selectel_sync_finish_run
  exit 1
}

selectel_sync_run() {
  local run_dir
  local metadata_file
  local status=0
  local result_index=0
  local lock_fd

  selectel_cert_require_commands \
    apachectl \
    cmp \
    curl \
    flock \
    install \
    jq \
    openssl \
    sha256sum \
    systemctl || return 1

  exec {lock_fd}> "$RISH_SELECTEL_CERT_LOCK_FILE" || {
    selectel_sync_log "${MSG[selectel.lock_open_failed]}" "$RISH_SELECTEL_CERT_LOCK_FILE"
    return 1
  }
  if ! flock -n "$lock_fd"; then
    exec {lock_fd}>&-
    selectel_sync_log "${MSG[selectel_sync.lock_busy]}"
    return 0
  fi

  run_dir="$(mktemp -d)" || {
    selectel_sync_log "${MSG[common.temp_dir_failed]}"
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    return 1
  }
  SELECTEL_SYNC_RUN_DIR="$run_dir"
  SELECTEL_SYNC_CHANGED_ZONES=()
  SELECTEL_SYNC_CHANGED_STORAGE_DIRS=()
  SELECTEL_SYNC_CHANGED_METADATA_FILES=()
  SELECTEL_SYNC_CHANGED_BACKUP_DIRS=()
  SELECTEL_SYNC_PENDING_ZONES=()
  SELECTEL_SYNC_PENDING_STORAGE_DIRS=()
  SELECTEL_SYNC_PENDING_METADATA_FILES=()
  SELECTEL_SYNC_PENDING_ITEM_DIRS=()
  SELECTEL_SYNC_ROLLBACK_ARMED=0
  SELECTEL_SYNC_RELOAD_ATTEMPTED=0
  trap selectel_sync_abort INT TERM HUP

  selectel_sync_validate_vhost_metadata_links || status=1
  for metadata_file in "$RISH_SELECTEL_CERT_CONFIG_DIR"/*.conf; do
    [[ -f "$metadata_file" ]] || continue
    ((++result_index))
    selectel_sync_prepare_bundle "$metadata_file" "$run_dir" "$result_index" || status=1
  done
  if ((result_index == 0)); then
    if ((status == 0)); then
      selectel_sync_log "${MSG[selectel_sync.none]}"
    else
      selectel_sync_log "${MSG[selectel_sync.metadata_missing]}"
    fi
  fi

  if ((${#SELECTEL_SYNC_PENDING_ZONES[@]} > 0)); then
    if ! selectel_sync_install_prepared_bundles; then
      if ((SELECTEL_SYNC_ROLLBACK_ARMED)); then
        selectel_sync_log "${MSG[selectel_sync.restoring]}"
      fi
      status=1
    elif ! apachectl configtest; then
      selectel_sync_log "${MSG[selectel.config_failed]}"
      status=1
    else
      SELECTEL_SYNC_RELOAD_ATTEMPTED=1
      if ! systemctl reload httpd; then
        selectel_sync_log "${MSG[selectel.reload_failed]}"
        status=1
      else
        SELECTEL_SYNC_ROLLBACK_ARMED=0
        selectel_sync_log "${MSG[selectel_sync.updated]}" "${SELECTEL_SYNC_CHANGED_ZONES[*]}"
      fi
    fi
  fi

  selectel_sync_finish_run
  flock -u "$lock_fd"
  exec {lock_fd}>&-
  return "$status"
}

main() {
  local command="${1:-run}" status=0

  case "$command" in
    run)
      selectel_sync_run
      ;;
    enable)
      selectel_sync_enable
      ;;
    disable)
      selectel_sync_disable
      ;;
    status)
      selectel_cert_require_commands systemctl || return 1
      systemctl is-enabled "$SELECTEL_SYNC_TIMER" || status=1
      systemctl is-active "$SELECTEL_SYNC_TIMER" || status=1
      systemctl list-timers "$SELECTEL_SYNC_TIMER" --no-pager || status=1
      return "$status"
      ;;
    *)
      printf -- "${MSG[common.unknown_command]}\n" "$command" >&2
      return 1
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
