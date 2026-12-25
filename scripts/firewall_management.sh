#!/usr/bin/env bash

# Standalone firewalld management. Sourcing this file only defines functions.
RISH_FIREWALL_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1 2>/dev/null || exit 1
RISH_FW_ZONE=""
RISH_FW_LIST_ID=manual
RISH_FW_ATTACH_GATE=1
RISH_FW_LOCK_HELD=0
RISH_FW_GREEN=""
RISH_FW_YELLOW=""
RISH_FW_RED=""
RISH_FW_RESET=""
RISH_FW_SITE_NAME=""
RISH_FW_SITE_LOG=""
if [[ -t 1 ]]; then
  RISH_FW_GREEN=$'\033[0;32m'
  RISH_FW_YELLOW=$'\033[0;33m'
  RISH_FW_RED=$'\033[0;31m'
  RISH_FW_RESET=$'\033[0m'
fi

rish_fw_paths() {
  if [[ "${RISH_FIREWALL_TEST_MODE:-0}" == 1 ]]; then
    RISH_FW_STATE_DIR="${RISH_FIREWALL_STATE_DIR:?test state directory required}"
    RISH_FW_LIST_DIR="${RISH_FIREWALL_LIST_DIR:?test list directory required}"
    RISH_FW_LOCK_FILE="${RISH_FIREWALL_LOCK_FILE:-${RISH_FW_STATE_DIR}/lock}"
    RISH_FW_WHITELIST="${RISH_FIREWALL_WHITELIST_FILE:-${RISH_FW_LIST_DIR}/whitelist.txt}"
  else
    RISH_FW_STATE_DIR="/run/rish/firewall"
    RISH_FW_LIST_DIR="/etc/firewalld/blocklists"
    RISH_FW_LOCK_FILE="${RISH_FW_STATE_DIR}/lock"
    RISH_FW_WHITELIST="/etc/firewalld/rish-whitelist.txt"
  fi
  RISH_FW_LEDGER="${RISH_FW_STATE_DIR}/temporary.tsv"
  RISH_FW_SERVER_LOCK_FILE="${RISH_FW_STATE_DIR}/server-lock.tsv"
}

rish_fw_cmd() { command firewall-cmd "$@"; }
rish_fw_error() {
  local red="" reset="" message="$1"
  if (($# > 1)); then printf -v message -- "$1" "${@:2}"; fi
  if [[ -t 2 ]]; then red=$'\033[0;31m'; reset=$'\033[0m'; fi
  printf '%s%s:%s %s\n' "$red" "${MSG[common.error]}" "$reset" "$message" >&2
}

# These renderers are only for human-facing output, never saved/parsed values.
rish_fw_field() {
  printf '%s: %s%s%s\n' "$1" "${3:-$RISH_FW_GREEN}" "$2" "$RISH_FW_RESET"
}

rish_fw_ui_entries() {
  local entry
  if [[ -z "$1" ]]; then printf '  (%s)\n' "${MSG[common.list_empty]}"; return 0; fi
  while IFS= read -r entry; do
    [[ -z "$entry" ]] || printf '  %s%s%s\n' "$RISH_FW_GREEN" "$entry" "$RISH_FW_RESET"
  done <<<"$1"
}

rish_fw_shared_notice() {
  printf -- "${MSG[firewall.shared_notice]}\n" "$RISH_FW_YELLOW${1:-${MSG[firewall.shared_list]}}$RISH_FW_RESET"
}

# Only uncaptured actions use this helper; queries and parsed responses stay raw.
rish_fw_quiet() {
  local output rc
  output=$(rish_fw_cmd "$@" 2>&1); rc=$?
  if [[ -n "$output" && ( "$output" != success || "$rc" != 0 ) ]]; then
    printf '%s\n' "$output" >&2
  fi
  return "$rc"
}

rish_fw_check_config() {
  rish_fw_quiet --check-config || return $?
  printf -- "${MSG[firewall.config_ok]}\n" "${RISH_FW_GREEN}firewalld${RISH_FW_RESET}"
}

rish_fw_zone_fields() {
  local line value
  RISH_FW_ZONE_INTERFACES=""; RISH_FW_ZONE_SOURCES=""; RISH_FW_ZONE_SERVICES=""; RISH_FW_ZONE_PORTS=""
  RISH_FW_ZONE_FIELDS=" "
  while IFS= read -r line; do
    line=${line#"${line%%[![:space:]]*}"}
    value=${line#*:}; value=${value#"${value%%[![:space:]]*}"}
    case "$line" in
      interfaces:*) RISH_FW_ZONE_INTERFACES="$value"; RISH_FW_ZONE_FIELDS+="interfaces " ;;
      sources:*) RISH_FW_ZONE_SOURCES="$value"; RISH_FW_ZONE_FIELDS+="sources " ;;
      services:*) RISH_FW_ZONE_SERVICES="$value"; RISH_FW_ZONE_FIELDS+="services " ;;
      ports:*) RISH_FW_ZONE_PORTS="$value"; RISH_FW_ZONE_FIELDS+="ports " ;;
    esac
  done <<<"$1"
}

rish_fw_header() {
  local state state_rc color interfaces sources label
  state=$(rish_fw_cmd --state 2>&1); state_rc=$?
  color=$RISH_FW_YELLOW
  case "$state" in
    running) if [[ "$state_rc" == 0 ]]; then state="${MSG[common.running]}"; color=$RISH_FW_GREEN; fi ;;
    'not running') state="${MSG[common.not_running]}"; color=$RISH_FW_RED ;;
  esac
  printf -- "${MSG[firewall.title]}\n" "${RISH_FW_GREEN}firewalld${RISH_FW_RESET}"
  rish_fw_field "${MSG[common.status]}" "$state" "$color"
  color=$RISH_FW_GREEN; [[ -n "$RISH_FW_ZONE" ]] || color=$RISH_FW_YELLOW
  rish_fw_field "${MSG[firewall.zone]}" "${RISH_FW_ZONE:-${MSG[firewall.zone_none]}}" "$color"
  RISH_FW_HEADER_INFO=""; RISH_FW_HEADER_INFO_RC=1
  if [[ -n "$RISH_FW_ZONE" ]]; then
    RISH_FW_HEADER_INFO=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --list-all 2>/dev/null); RISH_FW_HEADER_INFO_RC=$?
    if [[ "$RISH_FW_HEADER_INFO_RC" == 0 ]]; then
      rish_fw_zone_fields "$RISH_FW_HEADER_INFO"
      interfaces=$RISH_FW_ZONE_INTERFACES; sources=$RISH_FW_ZONE_SOURCES
    else interfaces=""; sources=""; fi
    if [[ -n "$interfaces" ]]; then
      label="${MSG[common.interface]}"; [[ "$interfaces" != *' '* ]] || label="${MSG[common.interfaces]}"
      rish_fw_field "$label" "$interfaces"
    fi
    if [[ -n "$sources" ]]; then
      rish_fw_field "${MSG[firewall.sources]}" "$sources"
    fi
  fi
  rish_fw_server_lock_refresh
  rish_fw_server_lock_summary
}
rish_fw_now() {
  if [[ "${RISH_FIREWALL_TEST_MODE:-0}" == 1 && "${RISH_FIREWALL_NOW:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$RISH_FIREWALL_NOW"
  else
    date +%s
  fi
}

rish_fw_date() {
  python3 - "$1" <<'PY'
import datetime, sys
print(datetime.datetime.fromtimestamp(int(sys.argv[1])).astimezone().strftime('%d.%m.%Y %H:%M:%S %Z'))
PY
}

rish_fw_duration_label() {
  local seconds="$1"
  if [[ "$seconds" == permanent ]]; then printf '%s' "${MSG[common.permanent]}";
  elif ((seconds % 86400 == 0 && seconds >= 86400)); then printf -- "${MSG[common.days_short]}" "$((seconds / 86400))";
  elif ((seconds % 3600 == 0 && seconds >= 3600)); then printf -- "${MSG[common.hours_short]}" "$((seconds / 3600))";
  elif ((seconds % 60 == 0 && seconds >= 60)); then printf -- "${MSG[common.minutes_short]}" "$((seconds / 60))";
  else printf -- "${MSG[common.seconds_short]}" "$seconds"; fi
}

rish_fw_confirm() {
  printf '\n%s\n' "$1"
  vertical_menu current 2 0 32 default=0 "${MSG[common.cancel]}" "${MSG[common.continue]}"
  [[ $? == 1 ]]
}

rish_fw_require() {
  local tool
  [[ $EUID == 0 || "${RISH_FIREWALL_TEST_MODE:-0}" == 1 ]] || { rish_fw_error "${MSG[common.root_required]}"; return 1; }
  for tool in firewall-cmd python3 flock mktemp sort cmp diff stat; do
    command -v "$tool" >/dev/null 2>&1 || { rish_fw_error "${MSG[common.command_missing]}" "$tool"; return 1; }
  done
  rish_fw_paths || return 1
}

rish_fw_active() {
  rish_fw_cmd --state >/dev/null 2>&1 || {
    rish_fw_error "${MSG[firewall.inactive]}"
    return 1
  }
  [[ "$RISH_FW_ZONE" =~ ^[A-Za-z0-9_.-]+$ ]] || { rish_fw_error "${MSG[firewall.zone_required]}"; return 1; }
  rish_fw_cmd --get-zones | tr ' ' '\n' | grep -Fxq -- "$RISH_FW_ZONE" || {
    rish_fw_error "${MSG[firewall.zone_missing]}" "$RISH_FW_ZONE"; return 1;
  }
}

rish_fw_set_name() {
  local id="${RISH_FW_LIST_ID:-manual}"
  [[ "$id" =~ ^[a-z][a-z0-9_-]{0,15}$ && ( "$1" == 4 || "$1" == 6 ) ]] || return 2
  printf 'rish_%s_ipv%s\n' "$id" "$1"
}

rish_fw_list_path() {
  local id="${RISH_FW_LIST_ID:-manual}"
  [[ "$id" =~ ^[a-z][a-z0-9_-]{0,15}$ && ( "$1" == 4 || "$1" == 6 ) ]] || return 2
  if [[ "$id" == manual ]]; then
    printf '%s/manual-ipv%s.txt\n' "$RISH_FW_LIST_DIR" "$1"
  else
    printf '%s/%s/ipv%s.txt\n' "$RISH_FW_LIST_DIR" "$id" "$1"
  fi
}

# Validate every line before producing output; comments and empty lines are allowed.
# Python's ipaddress module is available in Python 3.6 and needs no extra package.
rish_fw_normalize() {
  python3 - "$1" "$2" "${3:-collapse}" "${MSG[common.line_one_network]}" "${MSG[firewall.network.zone_id]}" \
    "${MSG[common.line_invalid_network]}" "${MSG[firewall.network.forbidden]}" "${MSG[firewall.network.failed]}" <<'PY'
import ipaddress, sys
src, dst, mode, one_network, zone_id, invalid, forbidden, failed = sys.argv[1:]
networks = []
try:
    with open(src, encoding='utf-8-sig') as handle:
        for number, line in enumerate(handle, 1):
            value = line.split('#', 1)[0].strip()
            if not value:
                continue
            if len(value.split()) != 1:
                raise ValueError(one_network % number)
            if '%' in value:
                raise ValueError(zone_id % number)
            try:
                net = ipaddress.ip_network(value, strict=False)
            except ValueError:
                raise ValueError(invalid % number)
            loopback = ipaddress.ip_network('127.0.0.0/8' if net.version == 4 else '::1/128')
            if net.prefixlen == 0 or net.network_address.is_unspecified or net.overlaps(loopback):
                raise ValueError(forbidden % number)
            networks.append(net)
    result = []
    for version in (4, 6):
        selected = set(n for n in networks if n.version == version)
        result.extend(ipaddress.collapse_addresses(selected) if mode == 'collapse' else sorted(selected))
    with open(dst, 'w', encoding='utf-8') as handle:
        for net in result:
            handle.write(str(net) + '\n')
except (ValueError, OSError, UnicodeError) as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_network() {
  python3 - "$1" "${2:-block}" "${MSG[firewall.block.invalid]}" <<'PY'
import ipaddress, sys
try:
    if '%' in sys.argv[1]:
        raise ValueError()
    net = ipaddress.ip_network(sys.argv[1], strict=False)
    if sys.argv[2] != 'source':
        loopback = ipaddress.ip_network('127.0.0.0/8' if net.version == 4 else '::1/128')
        if net.prefixlen == 0 or net.network_address.is_unspecified or net.overlaps(loopback):
            raise ValueError()
    print(net)
except ValueError:
    print(sys.argv[3], file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_monitor_address() {
  python3 - "$1" "${MSG[firewall.monitor.invalid]}" "${MSG[firewall.monitor.interfaces_failed]}" \
    "${MSG[firewall.monitor.server_ip]}" <<'PY'
import ipaddress, subprocess, sys
value, invalid, interfaces_failed, server_ip = sys.argv[1:]

def normalized(address):
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is not None:
        return address.ipv4_mapped
    return address

try:
    if '%' in value:
        raise ValueError()
    address = normalized(ipaddress.ip_address(value))
    if address.is_loopback or address.is_unspecified or address.is_multicast or address.is_link_local:
        raise ValueError()
except ValueError:
    sys.exit(invalid)

try:
    output = subprocess.check_output(['ip', '-o', 'address', 'show'], universal_newlines=True)
    addresses = {normalized(ipaddress.ip_interface(fields[3]).ip)
                 for fields in (line.split() for line in output.splitlines())
                 if len(fields) >= 4 and fields[2] in ('inet', 'inet6')}
    if not addresses:
        raise ValueError()
except (OSError, subprocess.CalledProcessError, ValueError):
    sys.exit(interfaces_failed)

if address in addresses:
    sys.exit(server_ip)
print(address)
PY
}

# Preserve the editable document separately from its validated network snapshot.
# SOURCE is a dynamically scoped, internal transaction snapshot, never user input.
rish_fw_whitelist_read() {
  local target="$1" source_file
  rish_fw_paths || return 1
  source_file="${RISH_FW_WHITELIST_SOURCE:-$RISH_FW_WHITELIST}"
  if [[ -z "${RISH_FW_WHITELIST_SOURCE:-}" ]]; then
    rish_fw_secure_path "$source_file" || return 1
  fi
  [[ ! -e "$source_file" && ! -L "$source_file" ]] || [[ -f "$source_file" && ! -L "$source_file" ]] || return 1
  python3 - "$source_file" "$target" "${MSG[firewall.allowlist.large]}" "${MSG[common.line_one_network]}" \
    "${MSG[common.line_invalid_network]}" "${MSG[firewall.allowlist.mapped]}" "${MSG[firewall.allowlist.forbidden]}" \
    "${MSG[firewall.allowlist.limit]}" "${MSG[firewall.allowlist.failed]}" <<'PY'
import ipaddress, os, sys
source, target, too_large, one_network, invalid, mapped, forbidden, limit, failed = sys.argv[1:]
try:
    networks = set()
    if os.path.exists(source):
        with open(source, encoding='utf-8') as handle:
            document = handle.read(1048577)
        if len(document.encode('utf-8')) > 1048576:
            raise ValueError(too_large)
        for number, line in enumerate(document.splitlines(), 1):
            value = line.split('#', 1)[0].strip()
            if not value:
                continue
            if '%' in value or len(value.split()) != 1:
                raise ValueError(one_network % number)
            try:
                net = ipaddress.ip_network(value, strict=False)
            except ValueError:
                raise ValueError(invalid % number)
            if net.version == 6 and net.prefixlen < 96 and net.overlaps(ipaddress.ip_network('::ffff:0:0/96')):
                raise ValueError(mapped % number)
            if net.version == 6 and net.network_address.ipv4_mapped:
                if net.prefixlen < 96:
                    raise ValueError(mapped % number)
                net = ipaddress.ip_network((net.network_address.ipv4_mapped, net.prefixlen - 96), strict=False)
            loopback = ipaddress.ip_network('127.0.0.0/8' if net.version == 4 else '::1/128')
            if net.prefixlen == 0 or net.network_address.is_unspecified or net.overlaps(loopback) or net.is_multicast:
                raise ValueError(forbidden % number)
            networks.add(net)
            if len(networks) > 4096:
                raise ValueError(limit)
    result = []
    for family in (4, 6):
        result.extend(ipaddress.collapse_addresses(n for n in networks if n.version == family))
    with open(target, 'w', encoding='utf-8') as handle:
        for net in result:
            handle.write(str(net) + '\n')
except (OSError, UnicodeError, ValueError) as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
}

# Subtract ranges rather than accepting whitelist traffic ahead of port rules.
rish_fw_whitelist_filter() (
  local input="$1" output="$2" work
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_whitelist_read "$work/white" || return 1
  python3 - "$input" "$output" "$work/white" "${3:-}" "${MSG[firewall.allowlist.fragments]}" \
    "${MSG[firewall.allowlist.exclude_failed]}" <<'PY'
import bisect, ipaddress, sys
source, target, whitelist, mode, too_many, failed = sys.argv[1:]
try:
    with open(whitelist, encoding='utf-8') as handle:
        white = [ipaddress.ip_network(line.strip()) for line in handle if line.strip()]
    # Existing inet6 sets/journals may contain mapped addresses. Keep their
    # native family and subtract the IPv6 equivalents of protected IPv4 ranges.
    white.extend(ipaddress.ip_network((ipaddress.IPv6Address((0xffff << 32) | int(n.network_address)), n.prefixlen + 96))
                 for n in list(white) if n.version == 4)
    ranges = {}
    for family in (4, 6):
        nets = list(ipaddress.collapse_addresses(n for n in white if n.version == family))
        ranges[family] = ([int(n.network_address) for n in nets], [int(n.broadcast_address) for n in nets], nets)
    result, seen, additional = set(), set(), 0
    excluded, count = [], 0
    with open(source, encoding='utf-8') as handle:
        for line in handle:
            value = line.split('#', 1)[0].strip()
            if not value:
                continue
            net = ipaddress.ip_network(value, strict=False)
            if net in seen:
                continue
            seen.add(net)
            fragments = []
            starts, ends, nets = ranges[net.version]
            first, last = int(net.network_address), int(net.broadcast_address)
            index = bisect.bisect_left(ends, first)
            address_type = ipaddress.IPv4Address if net.version == 4 else ipaddress.IPv6Address
            while index < len(starts) and starts[index] <= last:
                if mode == 'preview':
                    # При пересечении двух CIDR меньшая сеть целиком входит в большую.
                    count += 1
                    if len(excluded) < 5:
                        match = net if net.prefixlen >= nets[index].prefixlen else nets[index]
                        excluded.append(str(match.network_address if match.num_addresses == 1 else match))
                if first < starts[index]:
                    fragments.extend(ipaddress.summarize_address_range(address_type(first), address_type(starts[index] - 1)))
                    if additional + max(0, len(fragments) - 1) > 8192:
                        raise ValueError(too_many)
                first = max(first, ends[index] + 1)
                index += 1
                if first > last:
                    break
            if first <= last:
                fragments.extend(ipaddress.summarize_address_range(address_type(first), address_type(last)))
            # Bound only fragmentation, not the size of an existing blocklist.
            additional += max(0, len(fragments) - 1)
            if additional > 8192:
                raise ValueError(too_many)
            result.update(fragments)
    with open(target, 'w', encoding='utf-8') as handle:
        for net in sorted(result, key=lambda n: (n.version, int(n.network_address), n.prefixlen)):
            handle.write(str(net) + '\n')
    if excluded:
        if count > len(excluded):
            excluded.append('… (+%d)' % (count - len(excluded)))
        print(', '.join(excluded))
except (OSError, UnicodeError, ValueError) as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
)

rish_fw_whitelist_guard_file() (
  local work
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_normalize "$1" "$work/before" preserve &&
    rish_fw_whitelist_filter "$work/before" "$work/after" || return 1
  cmp -s "$work/before" "$work/after" || {
    rish_fw_error "${MSG[firewall.allowlist.overlap]}"
    return 1
  }
)

rish_fw_whitelist_template() {
  local invalid_types edit_hint
  printf -v invalid_types -- "${MSG[firewall.allowlist.invalid_types]}" '%eth0'
  printf -v edit_hint -- "${MSG[firewall.allowlist.edit]}" "${MSG[firewall.menu.whitelist]}"
  cat <<TEXT
# ${MSG[firewall.allowlist.title]}
#
# ${MSG[firewall.allowlist.scope]}
# ${MSG[firewall.allowlist.restrictions]}
# ${MSG[firewall.allowlist.ports]}
#
# ${MSG[firewall.allowlist.line]}
# ${MSG[firewall.allowlist.subnet]}
# ${MSG[firewall.allowlist.comments]}
# ${MSG[firewall.allowlist.invalid_ranges]}
# $invalid_types
#
# ${MSG[firewall.allowlist.examples]}
# 203.0.113.10       # ${MSG[firewall.allowlist.example_ip]}
# 198.51.100.0/24    # ${MSG[firewall.allowlist.example_subnet]}
# 2001:db8::10       # ${MSG[firewall.allowlist.example_ipv6]}
#
# $edit_hint
# ${MSG[firewall.allowlist.save]}
# ${MSG[firewall.allowlist.check]}
# ${MSG[firewall.allowlist.remove]}
# ${MSG[firewall.allowlist.no_restore]}

TEXT
}

# The editable file is committed last. Every native change keeps an undo log;
# the same flock covers saving, imports, temporary bans and server isolation.
rish_fw_whitelist_apply() (
  local candidate="$1" expected="${2:-}" work ids id family mode path info state failed=0 rollback_failed=0
  local temporary_changed=0 isolation_changed=0 item
  local RISH_FW_LIST_ID RISH_FW_ATTACH_GATE=0 RISH_FW_WHITELIST_SOURCE
  local -a whitelist_changes=()
  rish_fw_active && rish_fw_lock || return 1
  rish_fw_secure_path "$RISH_FW_WHITELIST" || return 1
  [[ ! -e "$RISH_FW_WHITELIST" || -f "$RISH_FW_WHITELIST" ]] || { rish_fw_error "${MSG[common.file_unavailable]}" "$RISH_FW_WHITELIST"; return 1; }
  umask 077
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  : >"$work/old-document" || return 1
  if [[ -e "$RISH_FW_WHITELIST" ]]; then cp -- "$RISH_FW_WHITELIST" "$work/old-document" || return 1; fi
  if [[ -n "$expected" ]] && ! cmp -s "$expected" "$work/old-document"; then
    rish_fw_error "${MSG[firewall.allowlist.changed]}"
    return 1
  fi
  cp -- "$candidate" "$work/document" || return 1
  RISH_FW_WHITELIST_SOURCE="$work/old-document"
  if ! rish_fw_whitelist_read "$work/old-white" 2>"$work/old-error"; then
    # Repairing an invalid document is safe when isolation is off. With active
    # isolation its previous exceptions must remain recoverable for rollback.
    rish_fw_server_lock_refresh || return 1
    if [[ "$RISH_FW_SERVER_LOCK_STATE" != off ]]; then
      cat -- "$work/old-error" >&2
      rish_fw_error "${MSG[firewall.allowlist.repair]}"
      return 1
    fi
    : >"$work/old-white" || return 1
  fi
  RISH_FW_WHITELIST_SOURCE="$work/document"
  rish_fw_whitelist_read "$work/new-white" || return 1
  rish_fw_temporary_snapshot "$work/old-ledger" || return 1
  ids=$(rish_fw_list_ids) || return 1
  # Read all lists before the first mutation, including disabled/shared lists.
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    RISH_FW_LIST_ID="$id"
    for family in 4 6; do
      item="$work/$id-$family"
      mkdir -- "$item" || return 1
      for mode in runtime permanent; do
        info=$(rish_fw_ipset_info "$family" "$mode"); state=$?
        [[ "$state" == 0 || "$state" == 1 ]] || return 1
        printf '%s\n' "$state" >"$item/state-$mode" || return 1
        : >"$item/raw-$mode" || return 1
        if [[ "$state" == 0 ]]; then rish_fw_entries_from_info "$family" "$info" >"$item/raw-$mode" || return 1; fi
        rish_fw_normalize "$item/raw-$mode" "$item/$mode" preserve || return 1
      done
      if ! cmp -s "$item/state-runtime" "$item/state-permanent" || ! cmp -s "$item/runtime" "$item/permanent"; then
        rish_fw_error "${MSG[firewall.allowlist.list_mismatch]}" "$id" "$family"
        return 1
      fi
      rish_fw_whitelist_filter "$item/permanent" "$item/desired" || return 1
      path=$(rish_fw_list_path "$family") || return 1
      rish_fw_secure_path "$path" || return 1
      if [[ -e "$path" ]]; then
        [[ -f "$path" ]] && cp -- "$path" "$item/file" || return 1
        rish_fw_normalize "$path" "$item/file-normalized" preserve || return 1
        if [[ $(cat "$item/state-permanent") == 0 ]] && ! cmp -s "$item/file-normalized" "$item/permanent"; then
          rish_fw_error "${MSG[firewall.allowlist.file_mismatch]}" "$id" "$family"
          return 1
        fi
        rish_fw_whitelist_filter "$item/file-normalized" "$item/new-file" || return 1
      fi
    done
  done <<<"$ids"
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    RISH_FW_LIST_ID="$id"
    for family in 4 6; do
      item="$work/$id-$family"; path=$(rish_fw_list_path "$family") || { failed=1; break; }
      if ! cmp -s "$item/permanent" "$item/desired"; then
        whitelist_changes+=("$id/$family")
        rish_fw_permanent_apply "$family" "$item/desired" preserve "$item/undo" || { failed=1; break; }
      elif [[ -f "$item/file" ]] && ! cmp -s "$item/file-normalized" "$item/new-file"; then
        whitelist_changes+=("$id/$family")
        rish_fw_atomic_file "$item/new-file" "$path" || { failed=1; break; }
      fi
    done
    [[ "$failed" == 0 ]] || break
  done <<<"$ids"
  if [[ "$failed" == 0 ]]; then
    if rish_fw_temporary_whitelist_apply; then temporary_changed=1; else failed=1; fi
  fi
  if [[ "$failed" == 0 ]]; then
    if rish_fw_server_lock_whitelist_apply; then isolation_changed=1; else failed=1; fi
  fi
  if [[ "$failed" == 0 ]]; then
    rish_fw_atomic_file "$work/document" "$RISH_FW_WHITELIST" || failed=1
  fi
  if [[ "$failed" == 0 ]]; then
    rish_fw_ui_changed || true
    printf '%s\n' "${MSG[firewall.allowlist.saved]}"
    rish_fw_field "${MSG[common.file]}" "$RISH_FW_WHITELIST"
    return 0
  fi
  rish_fw_error "${MSG[firewall.allowlist.rollback]}"
  RISH_FW_WHITELIST_SOURCE="$work/old-white"
  if [[ "$isolation_changed" == 1 ]]; then rish_fw_server_lock_whitelist_apply || rollback_failed=1; fi
  if [[ "$temporary_changed" == 1 ]]; then rish_fw_temporary_restore "$work/old-ledger" || rollback_failed=1; fi
  local index
  for ((index=${#whitelist_changes[@]}-1; index>=0; index--)); do
    id="${whitelist_changes[index]%/*}"; family="${whitelist_changes[index]##*/}"
    RISH_FW_LIST_ID="$id"; item="$work/$id-$family"
    RISH_FW_OPERATION_SET=$(rish_fw_set_name "$family") || { rollback_failed=1; continue; }
    if [[ -f "$item/undo" ]]; then rish_fw_rollback_ops "$item/undo" || rollback_failed=1; fi
    path=$(rish_fw_list_path "$family") || { rollback_failed=1; continue; }
    if [[ -f "$item/file" ]]; then rish_fw_atomic_file "$item/file" "$path" || rollback_failed=1;
    else rm -f -- "$path" || rollback_failed=1; fi
    for mode in runtime permanent; do
      rish_fw_current_entries "$family" "$mode" >"$item/verify-raw" &&
        rish_fw_normalize "$item/verify-raw" "$item/verify" preserve &&
        cmp -s "$item/$mode" "$item/verify" || rollback_failed=1
    done
  done
  [[ "$rollback_failed" == 0 ]] || rish_fw_error "${MSG[firewall.allowlist.rollback_failed]}"
  return 1
)

rish_fw_whitelist_edit() (
  local work choice initial
  command -v mcedit >/dev/null 2>&1 || { rish_fw_error "${MSG[common.command_missing]}" mcedit; return 1; }
  rish_fw_paths && rish_fw_secure_path "$RISH_FW_WHITELIST" || return 1
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  initial="$work/original"
  if [[ -e "$RISH_FW_WHITELIST" ]]; then
    [[ -f "$RISH_FW_WHITELIST" ]] && cp -- "$RISH_FW_WHITELIST" "$work/original" || {
      rish_fw_error "${MSG[common.file_unavailable]}" "$RISH_FW_WHITELIST"; return 1;
    }
  else
    # An untouched template is not a request to create the allowlist.
    : >"$work/original" || return 1
    initial="$work/template"
    rish_fw_whitelist_template >"$initial" || return 1
  fi
  cp -- "$initial" "$work/edit.txt" || return 1
  while true; do
    mcedit "$work/edit.txt" || { rish_fw_error "${MSG[common.command_failed]}" mcedit; return 1; }
    cmp -s "$initial" "$work/edit.txt" && return 0
    if rish_fw_whitelist_apply "$work/edit.txt" "$work/original"; then return 0; fi
    choice=0
    vertical_menu current 2 0 32 default=0 "${MSG[common.cancel]}" "${MSG[common.return_to_editor]}" || choice=$?
    [[ "$choice" == 1 ]] || return 1
  done
)

rish_fw_whitelist_add_peer() (
  local peer work RISH_FW_WHITELIST_SOURCE
  peer=$(rish_fw_server_lock_peer) || return 1
  rish_fw_paths && rish_fw_secure_path "$RISH_FW_WHITELIST" || return 1
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  : >"$work/original" || return 1
  if [[ -e "$RISH_FW_WHITELIST" ]]; then
    [[ -f "$RISH_FW_WHITELIST" ]] && cp -- "$RISH_FW_WHITELIST" "$work/original" || {
      rish_fw_error "${MSG[common.file_unavailable]}" "$RISH_FW_WHITELIST"; return 1;
    }
    cp -- "$work/original" "$work/edit" || return 1
  else rish_fw_whitelist_template >"$work/edit" || return 1; fi
  printf '%s\n' "$peer" >"$work/peer" || return 1
  RISH_FW_WHITELIST_SOURCE="$work/original"
  rish_fw_whitelist_filter "$work/peer" "$work/remaining" || return 1
  if [[ ! -s "$work/remaining" ]]; then
    printf -- "${MSG[firewall.allowlist.already]}\n" "$RISH_FW_GREEN$peer$RISH_FW_RESET"
    return 0
  fi
  printf '\n%s # %s\n' "$peer" "${MSG[firewall.allowlist.peer_comment]}" >>"$work/edit" || return 1
  rish_fw_whitelist_apply "$work/edit" "$work/original" || return 1
  rish_fw_field "${MSG[firewall.allowlist.added]}" "$peer"
)

rish_fw_ip_lookup() {
  # Background statistics workers only write JSON and do not load UI catalogs.
  local -a messages=()
  local curl_missing
  if [[ -z "${3:-}" ]]; then
    printf -v curl_missing -- "${MSG[common.command_missing]}" curl
    messages=(
      "invalid=${MSG[firewall.lookup.invalid]}"
      "network=${MSG[firewall.lookup.network]}"
      "address=${MSG[firewall.lookup.address]}"
      "special=${MSG[firewall.lookup.special]}"
      "no_organization=${MSG[firewall.lookup.no_organization]}"
      "organization=${MSG[firewall.lookup.organization]}"
      "name=${MSG[firewall.lookup.name]}"
      "range=${MSG[firewall.lookup.range]}"
      "country=${MSG[firewall.lookup.country]}"
      "prefix=${MSG[firewall.lookup.prefix]}"
      "org_id=${MSG[firewall.lookup.org_id]}"
      "routing=${MSG[firewall.lookup.routing]}"
      "org_name=${MSG[firewall.lookup.org_name]}"
      "info=${MSG[common.info]}"
      "error=${MSG[common.error]}"
      "source=${MSG[common.source]}"
      "no_data=${MSG[common.no_data]}"
      "request_timeout=${MSG[common.request_timeout]}"
      "response_too_large=${MSG[common.response_too_large]}"
      "request_failed=${MSG[common.request_failed]}"
      "invalid_response=${MSG[common.invalid_response]}"
      "curl_missing=$curl_missing"
    )
  fi
  python3 - "$1" "$RISH_FW_GREEN" "$RISH_FW_YELLOW" "$RISH_FW_RESET" "${2:-}" "${3:-}" "${4:-10}" "${messages[@]}" <<'PY'
import ipaddress, json, math, os, re, selectors, shutil, signal, subprocess, sys, time, unicodedata
from urllib.parse import quote

value, green, yellow, reset, result_path, summary_path, timeout_value, *messages = sys.argv[1:]
msg = dict(item.split('=', 1) for item in messages)
try:
    timeout = float(timeout_value)
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError()
    timeout = min(timeout, 10)
except ValueError:
    timeout = 10
deadline = time.monotonic() + timeout
summary = dict.fromkeys(('organization', 'name', 'country', 'asn', 'prefix'), '')
summary['status'] = 'unavailable'
address = ''

def interrupted(signum, frame):
    raise KeyboardInterrupt()

signal.signal(signal.SIGTERM, interrupted)
signal.signal(signal.SIGINT, interrupted)

def clean(value):
    if not isinstance(value, str):
        return ''
    return ' '.join(''.join(' ' if unicodedata.category(c).startswith('C') else c for c in value).split())[:240]

def field(label, value, available=True):
    print('%s: %s%s%s' % (label, green if available else yellow, value, reset))

def result(prefix=''):
    if result_path:
        with open(result_path, 'w', encoding='utf-8') as handle:
            handle.write('%s\n%s\n' % (address, prefix))

def save_summary():
    if summary_path:
        with open(summary_path, 'w', encoding='utf-8') as handle:
            json.dump(summary, handle, ensure_ascii=False)

save_summary()
result()
try:
    if '%' in value:
        raise ValueError()
    interface = ipaddress.ip_interface(value.strip())
    address = interface.ip
except ValueError:
    if msg:
        print(msg['invalid'], file=sys.stderr)
    sys.exit(1)
result()
if msg:
    if '/' in value:
        field(msg['network'], str(interface.network))
    field(msg['address'], str(address))
if (not address.is_global or address.is_multicast or address.is_reserved or
        getattr(address, 'is_site_local', False) or getattr(address, 'ipv4_mapped', None) is not None or
        getattr(address, 'sixtofour', None) is not None):
    summary['status'] = 'special'
    save_summary()
    if msg:
        field(msg['info'], msg['special'], False)
    sys.exit(0)
if shutil.which('curl') is None:
    if msg:
        print(msg['error'] + ': ' + msg['curl_missing'], file=sys.stderr)
    sys.exit(1)

# Initial requests and optional RIPE organization resolution share one budget.
limit, received = 512 * 1024, 0
def fetch(urls):
    global received
    selector, requests = selectors.DefaultSelector(), {}
    for endpoint, url in urls.items():
        state = {'body': bytearray(), 'error': None, 'process': None}
        requests[endpoint] = state
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            state['error'] = 'request_timeout'
            continue
        if received >= limit:
            state['error'] = 'response_too_large'
            continue
        try:
            process = subprocess.Popen(
                ['curl', '--silent', '--fail', '--proto', '=https', '--proto-redir', '=https',
                 '--connect-timeout', str(min(2, remaining)), '--max-time', str(min(8, remaining)),
                 '--max-filesize', str(limit - received), url],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            state['process'] = process
            selector.register(process.stdout, selectors.EVENT_READ, endpoint)
        except OSError:
            state['error'] = 'request_failed'
    try:
        while selector.get_map():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            for key, _ in selector.select(remaining):
                state = requests[key.data]
                chunk = os.read(key.fd, min(65536, limit - received + 1))
                if chunk:
                    received += len(chunk)
                    if received > limit:
                        state['error'] = 'response_too_large'
                        break
                    state['body'].extend(chunk)
                else:
                    selector.unregister(key.fileobj)
                    key.fileobj.close()
                    try:
                        result = state['process'].wait(timeout=max(0.001, deadline - time.monotonic()))
                    except subprocess.TimeoutExpired:
                        state['error'] = 'request_timeout'
                    else:
                        if result != 0:
                            state['error'] = ('request_timeout' if result == 28 else
                                              'response_too_large' if result == 63 else 'request_failed')
            if received > limit:
                break
    finally:
        for key in list(selector.get_map().values()):
            state = requests[key.data]
            state['error'] = state['error'] or ('response_too_large' if received > limit else 'request_timeout')
            selector.unregister(key.fileobj)
            key.fileobj.close()
        selector.close()
        for state in requests.values():
            process = state['process']
            if process is not None and process.poll() is None:
                process.kill()
                process.wait()
    return requests

requests = fetch({endpoint: 'https://stat.ripe.net/data/%s/data.json?resource=%s' %
                  (endpoint, quote(str(address), safe='')) for endpoint in ('whois', 'network-info')})

data = {}
for endpoint, state in requests.items():
    if state['error'] is None:
        try:
            response = json.loads(state['body'])
            if not isinstance(response, dict) or response.get('status') != 'ok' or not isinstance(response.get('data'), dict):
                raise ValueError()
            data[endpoint] = response['data']
        except (ValueError, UnicodeError):
            state['error'] = 'invalid_response'

# Only registry records supply organization and registration country. IRR
# descriptions/origins describe routing objects and are not used for these fields.
records = data.get('whois', {}).get('records', [])
registry, network_countries = {}, []
if isinstance(records, list):
    for record in records:
        if not isinstance(record, list):
            continue
        fields = {}
        for item in record:
            if isinstance(item, dict):
                key, content = clean(item.get('key')).casefold(), clean(item.get('value'))
                if key and content:
                    fields.setdefault(key, []).append(content)
                    registry.setdefault(key, []).append(content)
        if any(key in fields for key in ('inetnum', 'inet6num', 'netrange', 'netname')):
            network_countries.extend(fields.get('country', []))

def first(keys):
    return next((registry[key][0] for key in keys if registry.get(key)), '')

organization = first(('org-name', 'orgname', 'organization'))
organization_id = first(('org', 'organisation', 'orgid'))
rdap_name = False
if not organization and re.fullmatch(r'ORG-[A-Za-z0-9]+-RIPE', organization_id):
    requests.update(fetch({'rdap': 'https://rdap.db.ripe.net/entity/' + quote(organization_id, safe='')}))
    state = requests['rdap']
    if state['error'] is None:
        try:
            entity = json.loads(state['body'])
            if (not isinstance(entity, dict) or entity.get('objectClassName') != 'entity' or
                    entity.get('handle', '').casefold() != organization_id.casefold()):
                raise ValueError()
            card = entity.get('vcardArray')
            if not isinstance(card, list) or len(card) != 2 or card[0] != 'vcard' or not isinstance(card[1], list):
                raise ValueError()
            for item in card[1]:
                if isinstance(item, list) and len(item) >= 4 and item[0] == 'fn':
                    organization = clean(item[3])
                    if organization:
                        rdap_name = True
                        break
            if not organization:
                state['error'] = 'no_organization'
        except (ValueError, UnicodeError, AttributeError):
            state['error'] = 'invalid_response'
name = first(('netname',))
ip_range = first(('inetnum', 'inet6num', 'netrange', 'cidr'))
country = next(iter(network_countries), '') or first(('country',))
route = data.get('network-info', {})
asns = []
if isinstance(route.get('asns'), list):
    for asn in route['asns']:
        text = str(asn)
        if re.fullmatch(r'[0-9]{1,10}', text) and 0 < int(text) <= 4294967295:
            label = 'AS' + str(int(text))
            if label not in asns:
                asns.append(label)
prefix = ''
try:
    announced = ipaddress.ip_network(route.get('prefix', ''), strict=False)
    if address.version == announced.version and address in announced:
        prefix = str(announced)
except (ValueError, TypeError):
    pass
if prefix and 0 < announced.prefixlen < address.max_prefixlen:
    result(prefix)
available = any((organization, organization_id, name, ip_range, country, asns, prefix))
summary.update(organization=clean(organization), name=clean(name), country=clean(country),
               asn=clean(', '.join(asns)), prefix=prefix,
               status=('partial' if any(state['error'] for state in requests.values()) else 'ok')
               if available else 'unavailable')
save_summary()
if not msg:
    sys.exit(0 if available else 1)
print()
for label, content in ((msg['organization'], organization), (msg['name'], name),
                       (msg['range'], ip_range), (msg['country'], country),
                       ('ASN', ', '.join(asns)), (msg['prefix'], prefix)):
    field(label, content or msg['no_data'], bool(content))
if organization_id and not organization:
    field(msg['org_id'], organization_id)
field(msg['source'], 'RIPEstat / RIPE Database' if rdap_name else 'RIPEstat (RIPE NCC)')
for endpoint, state in requests.items():
    if state['error']:
        label = {'whois': 'WHOIS', 'network-info': msg['routing'], 'rdap': msg['org_name']}[endpoint]
        field(label, msg[state['error']], False)
sys.exit(0 if available else 1)
PY
}

rish_fw_ip_lookups() {
  python3 - "$1" "$2" "$3" "${BASH_SOURCE[0]}" "${RISH_FIREWALL_TEST_MODE:-0}" \
    "${RISH_FIREWALL_LOOKUP_BUDGET:-15}" "${MSG[firewall.lookup.save_failed]}" "${4:-}" \
    "${MSG[firewall.access.processed]}" "${MSG[firewall.access.unique]}" \
    "${MSG[firewall.access.network_progress]}" "${MSG[firewall.access.block_progress]}" \
    "${MSG[common.done]}" "${MSG[common.check_failed]}" "$RISH_FW_GREEN" "$RISH_FW_YELLOW" "$RISH_FW_RESET" <<'PY'
import fcntl, ipaddress, json, math, os, signal, subprocess, sys, tempfile, time, unicodedata

(stats_path, output_path, cache_path, script_path, test_mode, budget_value, save_failed,
 block_status, processed, unique, networks, blocks, done, failed, green, yellow, reset) = sys.argv[1:]
budget = 15
if test_mode == '1':
    try:
        candidate = float(budget_value)
        if math.isfinite(candidate) and candidate > 0:
            budget = min(candidate, budget)
    except ValueError:
        pass
deadline = time.monotonic() + budget
fields = ('organization', 'name', 'country', 'asn', 'prefix', 'status')
empty = dict.fromkeys(fields, '')
empty['status'] = 'unavailable'

def clean(value):
    if not isinstance(value, str):
        return ''
    return ' '.join(''.join(' ' if unicodedata.category(c).startswith('C') else c for c in value).split())[:240]

def valid_summary(value):
    if not isinstance(value, dict) or value.get('status') not in ('ok', 'partial', 'special'):
        return None
    return {key: clean(value.get(key)) for key in fields}

def read_json(path, fallback):
    try:
        with open(path, encoding='utf-8') as handle:
            return json.load(handle)
    except (OSError, ValueError, UnicodeError):
        return fallback

def read_cache():
    data = read_json(cache_path, {})
    updated = data.pop('_updated', {}) if isinstance(data, dict) else {}
    entries = {}
    now = time.time()
    if isinstance(updated, dict):
        for ip, stamp in updated.items():
            if not isinstance(stamp, (int, float)) or not 0 <= now - stamp < 3600:
                continue
            value = valid_summary(data.get(ip))
            if value is not None:
                entries[ip] = (stamp, value)
    return entries

def save_cache(updates):
    # Не блокируем другие сеансы на время сетевых запросов. Под блокировкой
    # объединяем свежие ответы, сохраняя исходное время записи для остальных IP.
    directory = os.path.dirname(os.path.abspath(cache_path))
    lock = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    temporary = None
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        entries = read_cache()
        for ip, entry in updates.items():
            # Запоздавший неполный ответ не должен затирать полный из другого сеанса.
            previous = entries.get(ip)
            if previous is None or previous[1]['status'] == 'partial' and entry[1]['status'] == 'ok':
                entries[ip] = entry
            elif entry[0] > previous[0] and entry[1]['status'] == previous[1]['status']:
                entries[ip] = entry
        recent = sorted(entries, key=lambda ip: entries[ip][0], reverse=True)[:2048]
        data = {ip: entries[ip][1] for ip in recent}
        data['_updated'] = {ip: entries[ip][0] for ip in recent}
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=directory, delete=False) as handle:
            temporary = handle.name
            json.dump(data, handle, ensure_ascii=False)
        os.replace(temporary, cache_path)
        temporary = None
    finally:
        os.close(lock)
        if temporary:
            os.unlink(temporary)

stats = read_json(stats_path, {})
rows = stats.get('rows', []) if isinstance(stats, dict) else []
addresses = []
for row in rows if isinstance(rows, list) else []:
    value = row.get('ip') if isinstance(row, dict) else None
    try:
        if not isinstance(value, str) or '%' in value:
            raise ValueError()
        ipaddress.ip_address(value)
    except ValueError:
        continue
    if value not in addresses:
        addresses.append(value)
cache = read_cache()
updates = {}
output = {address: cache[address][1] if address in cache else dict(empty) for address in addresses}
pending = [address for address in addresses if output[address]['status'] in ('unavailable', 'partial')]
active = {}
hits = len(addresses) - len(pending)
show_progress = block_status and sys.stdout.isatty()
last_progress = None
checked = None

def highlight(value, color=green):
    return color + str(value) + reset

def progress():
    global last_progress, checked
    if not show_progress:
        return
    if checked is None:
        checked = read_json(block_status, None)
    count = len(addresses) - len(pending) - len(active)
    if last_progress == (count, checked):
        return
    if last_progress is None:
        print(processed % highlight(stats['lines']))
        print(unique % highlight(stats['unique']))
    else:
        sys.stdout.write('\033[2A')
    state = highlight(done) if checked else highlight(failed, yellow) if checked is False else '…'
    print('\r\033[K' + networks % (highlight(count), highlight(len(addresses)), highlight(hits)))
    print('\r\033[K' + blocks % state, flush=True)
    last_progress = (count, checked)

script_path = os.path.abspath(script_path)
worker_script = 'source "$1" && rish_fw_ip_lookup "$2" "" "$3" "$4"'

def interrupted(signum, frame):
    raise KeyboardInterrupt()

signal.signal(signal.SIGTERM, interrupted)
signal.signal(signal.SIGINT, interrupted)
signal.signal(signal.SIGHUP, interrupted)

def collect(process, address, path):
    process.wait()
    value = valid_summary(read_json(path, {}))
    if value is not None:
        updates[address] = (time.time(), value)
        if value['status'] == 'partial':
            # Дополняем только текущий вывод, не продлевая срок старых полей в кеше.
            value = {key: value[key] or output[address][key] for key in fields}
        output[address] = value

def stop_workers():
    # Each worker has its own group, including its Python parser and curl children.
    for process in active:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    for process in active:
        try:
            process.wait(timeout=0.2)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()

exit_status = 0
try:
    with tempfile.TemporaryDirectory(prefix='rish-ip-lookups-') as directory:
        try:
            progress()
            while pending or active:
                for process, (address, path) in list(active.items()):
                    if process.poll() is not None:
                        collect(process, address, path)
                        del active[process]
                progress()
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                while pending and len(active) < 8:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    address = pending.pop(0)
                    path = os.path.join(directory, str(len(addresses) - len(pending)) + '.json')
                    try:
                        process = subprocess.Popen(
                            ['/bin/bash', '-c', worker_script, 'rish-ip-lookup', script_path,
                             address, path, str(min(10, remaining))],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                        active[process] = (address, path)
                    except OSError:
                        continue
                if active:
                    time.sleep(min(0.03, max(0, deadline - time.monotonic())))
        finally:
            stop_workers()
except KeyboardInterrupt:
    exit_status = 130
try:
    with open(output_path, 'w', encoding='utf-8') as handle:
        json.dump(output, handle, ensure_ascii=False)
except OSError as error:
    print(save_failed % error, file=sys.stderr)
    sys.exit(1)
if cache_path and updates and not exit_status:
    try:
        save_cache(updates)
    except OSError:
        pass  # Кеш необязателен. Данные текущего просмотра уже записаны.
sys.exit(exit_status)
PY
}

rish_fw_family() { [[ "$1" == *:* ]] && printf '6\n' || printf '4\n'; }

rish_fw_ssh_guard() {
  [[ -n "${SSH_CONNECTION:-}" || -n "${SSH_CLIENT:-}" ]] || {
    if [[ "${RISH_FIREWALL_TEST_MODE:-0}" == 1 ]]; then
      return 0
    fi
    rish_fw_error "${MSG[firewall.block.forbidden]}" "${MSG[firewall.block.ssh_unknown]}"
    return 1
  }
  python3 - "$1" "${SSH_CONNECTION:-${SSH_CLIENT:-}}" \
    "${MSG[firewall.block.ssh_unknown]}" "${MSG[firewall.block.ssh_included]}" "${MSG[firewall.block.forbidden]}" <<'PY'
import ipaddress, sys
try:
    net = ipaddress.ip_network(sys.argv[1], strict=False)
    peer = ipaddress.ip_address(sys.argv[2].split()[0])
    if peer.version == 6 and peer.ipv4_mapped:
        peer = peer.ipv4_mapped
    if peer.version == 4 and net.version == 6:
        peer = ipaddress.IPv6Address((0xffff << 32) | int(peer))
except (ValueError, IndexError):
    sys.exit(sys.argv[5] % sys.argv[3])
if peer.version == net.version and peer in net:
    sys.exit(sys.argv[5] % sys.argv[4])
PY
}

# Check a whole addition/attachment in one process, before the first mutation.
# Empty inputs need no SSH context, just like an empty per-entry guard loop.
rish_fw_ssh_guard_file() {
  python3 - "${SSH_CONNECTION:-${SSH_CLIENT:-}}" "${RISH_FIREWALL_TEST_MODE:-0}" \
    "${MSG[firewall.block.ssh_unknown]}" "${MSG[firewall.block.ssh_included]}" "${MSG[firewall.block.forbidden]}" "$@" <<'PY'
import ipaddress, sys
context, test_mode, unknown, included, forbidden, *paths = sys.argv[1:]
peer = None
try:
    for path in paths:
        with open(path, encoding='utf-8') as handle:
            for line in handle:
                value = line.strip()
                if not value:
                    continue
                if not context:
                    if test_mode == '1':
                        continue
                    raise ValueError(unknown)
                if peer is None:
                    peer = ipaddress.ip_address(context.split()[0])
                    if peer.version == 6 and peer.ipv4_mapped:
                        peer = peer.ipv4_mapped
                net = ipaddress.ip_network(value, strict=False)
                comparable = ipaddress.IPv6Address((0xffff << 32) | int(peer)) if peer.version == 4 and net.version == 6 else peer
                if comparable.version == net.version and comparable in net:
                    raise ValueError(included)
except (OSError, UnicodeError, ValueError, IndexError) as error:
    print(forbidden % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_temp_rule() {
  printf 'rule priority="-110" family="ipv%s" source address="%s" drop' "$(rish_fw_family "$1")" "$1"
}

rish_fw_set_rule() {
  printf 'rule priority="-100" family="ipv%s" source ipset="%s" drop' "$1" "$(rish_fw_set_name "$1")"
}

# Server isolation is runtime-only and never grants the peer additional ports.
# Keep its journal after expiry/reload until old firewalld timeout handles have
# been cancelled; reusing an identical rule with an orphan timer is unsafe.
rish_fw_server_lock_peer() {
  python3 - "${SSH_CONNECTION:-}" "${SSH_CLIENT:-}" "${MSG[firewall.peer.missing]}" "${MSG[firewall.peer.invalid]}" \
    "${MSG[firewall.peer.server_invalid]}" "${MSG[firewall.peer.ports]}" "${MSG[firewall.peer.failed]}" <<'PY'
import ipaddress, sys
connection, client, missing, invalid, server_invalid, bad_ports, failed = sys.argv[1:]
try:
    parts = (connection or client).split()
    if len(parts) != (4 if connection else 3):
        raise ValueError(missing)
    try:
        peer = ipaddress.ip_address(parts[0])
    except ValueError:
        raise ValueError(invalid) from None
    if '%' in parts[0] or peer.is_unspecified or peer.is_multicast:
        raise ValueError(invalid)
    ports = (parts[1], parts[3]) if connection else (parts[1], parts[2])
    if any(not value.isdigit() or not 1 <= int(value) <= 65535 for value in ports):
        raise ValueError(bad_ports)
    if connection:
        try:
            ipaddress.ip_address(parts[2])
        except ValueError:
            raise ValueError(server_invalid) from None
    if peer.version == 6 and peer.ipv4_mapped:
        peer = peer.ipv4_mapped
    print(peer)
except (ValueError, IndexError) as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_server_lock_icmptypes() {
  printf '%s\n' neighbour-advertisement neighbour-solicitation router-advertisement redirect \
    mld-listener-done mld-listener-query mld-listener-report mld2-listener-report
}

rish_fw_server_lock_legacy_rules() {
  local peer="$1" family other kind
  family=$(rish_fw_family "$peer"); other=6; [[ "$family" != 6 ]] || other=4
  while IFS= read -r kind; do
    printf 'rule priority="-32001" family="ipv6" icmp-type name="%s" accept\n' "$kind"
  done < <(rish_fw_server_lock_icmptypes)
  # Match the standard dhcpv6-client service without trusting service overrides.
  # Replies to multicast DHCPv6 requests need not be conntrack ESTABLISHED.
  printf 'rule priority="-32001" family="ipv6" destination address="fe80::/64" port port="546" protocol="udp" accept\n'
  printf 'rule priority="-32000" family="ipv%s" source NOT address="%s" drop\n' "$family" "$peer"
  printf 'rule priority="-32000" family="ipv%s" drop\n' "$other"
}

# Compute only DROP exclusions: trusted addresses still use the zone's ports.
# A snapshot in the journal keeps cleanup independent of later whitelist edits.
rish_fw_server_lock_rules() (
  local peer="$1" work kind
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_whitelist_read "$work/whitelist" || return 1
  python3 - "$peer" "$work/whitelist" "${MSG[firewall.lock.exceptions_limit]}" "${MSG[firewall.lock.exceptions_failed]}" >"$work/drops" <<'PY'
import ipaddress, sys
limit, failed = sys.argv[3:]
try:
    peer = ipaddress.ip_address(sys.argv[1])
    protected = [ipaddress.ip_network(str(peer))]
    with open(sys.argv[2], encoding='utf-8') as handle:
        protected.extend(ipaddress.ip_network(line.strip()) for line in handle if line.strip())
    drops = []
    def add_gap(first, last, address_type):
        for net in ipaddress.summarize_address_range(address_type(first), address_type(last)):
            if len(drops) >= 2048:
                raise ValueError(limit)
            drops.append(net)
    for version in (4, 6):
        address_type = ipaddress.IPv4Address if version == 4 else ipaddress.IPv6Address
        first, last = 0, 2 ** (32 if version == 4 else 128) - 1
        # Collapsed networks are sorted and disjoint. Visit each gap once;
        # do not repeatedly rescan the growing complement for every address.
        for allowed in ipaddress.collapse_addresses(net for net in protected if net.version == version):
            start = int(allowed.network_address)
            if first < start:
                add_gap(first, start - 1, address_type)
            first = int(allowed.broadcast_address) + 1
        if first <= last:
            add_gap(first, last, address_type)
    for net in sorted(drops, key=lambda n: (n.version, int(n.network_address), n.prefixlen)):
        print('rule priority="-32000" family="ipv%d" source address="%s" drop' % (net.version, net))
except (OSError, UnicodeError, ValueError) as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
  [[ $? == 0 ]] || return 1
  while IFS= read -r kind; do
    printf 'rule priority="-32001" family="ipv6" icmp-type name="%s" accept\n' "$kind"
  done < <(rish_fw_server_lock_icmptypes)
  printf 'rule priority="-32001" family="ipv6" destination address="fe80::/64" port port="546" protocol="udp" accept\n'
  cat -- "$work/drops"
)

rish_fw_server_lock_owned_rules() {
  if [[ -n "${RISH_FW_SERVER_LOCK_RULES:-}" ]]; then
    printf '%s\n' "$RISH_FW_SERVER_LOCK_RULES"
  else
    rish_fw_server_lock_legacy_rules "$RISH_FW_SERVER_LOCK_IP"
  fi
}

rish_fw_server_lock_read() {
  local record
  RISH_FW_SERVER_LOCK_RULES=""
  rish_fw_paths || return 1
  [[ -e "$RISH_FW_SERVER_LOCK_FILE" || -L "$RISH_FW_SERVER_LOCK_FILE" ]] || return 0
  rish_fw_secure_path "$RISH_FW_SERVER_LOCK_FILE" && [[ -f "$RISH_FW_SERVER_LOCK_FILE" ]] || return 1
  record=$(python3 - "$RISH_FW_SERVER_LOCK_FILE" "${MSG[firewall.lock.read_failed]}" \
    "${MSG[firewall.lock.invalid_count]}" "${MSG[firewall.lock.invalid_fields]}" \
    "${MSG[firewall.lock.duplicate_rule]}" "${MSG[firewall.lock.unknown_rule]}" \
    "${MSG[firewall.lock.invalid_drop]}" "${MSG[firewall.lock.incomplete_snapshot]}" <<'PY'
import ipaddress, re, sys
path, read_failed, invalid_count, invalid_fields, duplicate_rule, unknown_rule, invalid_drop, incomplete = sys.argv[1:]
try:
    with open(path, encoding='utf-8') as handle:
        rows = handle.read().splitlines()
    if not rows or len(rows) > 4106:
        raise ValueError(invalid_count)
    zone, peer, expiry = rows[0].split('\t')
    address = ipaddress.ip_address(peer)
    if (not re.fullmatch(r'[A-Za-z0-9_.-]+', zone) or str(address) != peer or
            '%' in peer or address.is_unspecified or address.is_multicast or
            not re.fullmatch(r'0|[1-9][0-9]{0,11}', expiry)):
        raise ValueError(invalid_fields)
    rules = rows[1:]
    if rules:
        if len(rules) != len(set(rules)):
            raise ValueError(duplicate_rule)
        kinds = {'neighbour-advertisement', 'neighbour-solicitation', 'router-advertisement', 'redirect',
                 'mld-listener-done', 'mld-listener-query', 'mld-listener-report', 'mld2-listener-report'}
        support = {'rule priority="-32001" family="ipv6" icmp-type name="%s" accept' % kind for kind in kinds}
        support.add('rule priority="-32001" family="ipv6" destination address="fe80::/64" port port="546" protocol="udp" accept')
        legacy = {'rule priority="-32000" family="ipv%d" source NOT address="%s" drop' % (address.version, address),
                  'rule priority="-32000" family="ipv%d" drop' % (6 if address.version == 4 else 4)}
        for rule in rules:
            if rule in support or rule in legacy:
                continue
            match = re.fullmatch(r'rule priority="-32000" family="ipv([46])" source address="([^"\s]+)" drop', rule)
            if not match:
                raise ValueError(unknown_rule)
            net = ipaddress.ip_network(match[2], strict=True)
            if str(net.version) != match[1] or str(net) != match[2] or (net.version == address.version and address in net):
                raise ValueError(invalid_drop)
        if not support <= set(rules):
            raise ValueError(incomplete)
    print('\t'.join((zone, peer, expiry)))
    for rule in rules:
        print(rule)
except (OSError, UnicodeError, ValueError) as error:
    print(read_failed % error, file=sys.stderr)
    sys.exit(1)
PY
  ) || return 1
  IFS=$'\t' read -r RISH_FW_SERVER_LOCK_ZONE RISH_FW_SERVER_LOCK_IP RISH_FW_SERVER_LOCK_EXPIRY <<<"$record"
  if [[ "$record" == *$'\n'* ]]; then RISH_FW_SERVER_LOCK_RULES="${record#*$'\n'}"; fi
}

# Validate active bindings separately: a default zone is not necessarily the
# zone actually receiving traffic. An empty list can use the implicit default.
rish_fw_server_lock_zone_check() {
  local expected="$1" current active
  current=$(rish_fw_cmd --get-default-zone) && active=$(rish_fw_cmd --get-active-zones) || return 1
  [[ "$current" == "$expected" ]] || { rish_fw_error "${MSG[firewall.lock.zone_changed]}"; return 1; }
  python3 - "$expected" "$active" "${MSG[firewall.lock.unavailable]}" "${MSG[firewall.lock.invalid_zones]}" \
    "${MSG[firewall.lock.default_mismatch]}" "${MSG[firewall.lock.invalid_bindings]}" "${MSG[firewall.lock.other_zones]}" <<'PY'
import re, sys
try:
    zone, text, unavailable, invalid_zones, default_mismatch, invalid_bindings, other_zones = sys.argv[1:]
    seen = set()
    current = None
    for line in text.splitlines():
        if not line.strip():
            continue
        if not line[0].isspace():
            match = re.fullmatch(r'([A-Za-z0-9_.-]+)( \(default\))?', line)
            if not match or match[1] in seen:
                raise ValueError(invalid_zones)
            current = match[1]
            if match[2] and current != zone:
                raise ValueError(default_mismatch)
            seen.add(current)
        elif current is None or not re.match(r'^\s+(interfaces|sources):', line):
            raise ValueError(invalid_bindings)
    others = seen - {zone}
    if others:
        raise ValueError(other_zones % ', '.join(sorted(others)))
except ValueError as error:
    print(unavailable % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_server_lock_refresh() {
  local diagnostics="${1:-quiet}" rules work output expected_count=0 expected_drops=0 foreign_rules=0
  RISH_FW_SERVER_LOCK_STATE=unknown
  RISH_FW_SERVER_LOCK_IP=""; RISH_FW_SERVER_LOCK_ZONE=""; RISH_FW_SERVER_LOCK_EXPIRY=""
  RISH_FW_SERVER_LOCK_PRESENT=0; RISH_FW_SERVER_LOCK_DROPS=0
  rish_fw_server_lock_read || return 1
  if [[ -z "$RISH_FW_SERVER_LOCK_IP" ]]; then
    [[ -n "$RISH_FW_ZONE" ]] || return 1
    rules=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --list-rich-rules) || return 1
    # Reserved priorities without a valid journal have no proven owner.
    if grep -Eq 'priority="?-3200[01]"?([[:space:]]|$)' <<<"$rules"; then return 1; fi
    RISH_FW_SERVER_LOCK_STATE=off
    return 0
  fi
  rules=$(rish_fw_server_lock_owned_rules) || return 1
  work=$(mktemp -d) || return 1
  if ! printf '%s\n' "$rules" >"$work/expected" ||
      ! rish_fw_cmd --zone="$RISH_FW_SERVER_LOCK_ZONE" --list-rich-rules >"$work/actual"; then
    rm -rf -- "$work"; return 1
  fi
  output=$(python3 - "$work" "${MSG[firewall.lock.compare_failed]}" "${MSG[firewall.lock.invalid_rules]}" <<'PY'
import os, shlex, sys
work, compare_failed, invalid_rules = sys.argv[1:]
try:
    def read(name):
        with open(os.path.join(work, name), encoding='utf-8') as handle:
            return {tuple(sorted(shlex.split(line))) for line in handle if line.strip()}
    expected, actual = read('expected'), read('actual')
    if not expected or any(not row or 'rule' not in row for row in actual):
        raise ValueError(invalid_rules)
    present = expected & actual
    foreign = sum(any(token.startswith('priority=') and int(token.split('=', 1)[1]) <= -32000
                      for token in row) for row in actual - expected)
    print(len(expected), sum('drop' in row for row in expected), len(present),
          sum('drop' in row for row in present), foreign)
except (OSError, UnicodeError, ValueError) as error:
    print(compare_failed % error, file=sys.stderr)
    sys.exit(1)
PY
  ) || { rm -rf -- "$work"; return 1; }
  read -r expected_count expected_drops RISH_FW_SERVER_LOCK_PRESENT RISH_FW_SERVER_LOCK_DROPS foreign_rules <<<"$output"
  if ((foreign_rules > 0)); then
    RISH_FW_SERVER_LOCK_STATE=partial
  elif ((RISH_FW_SERVER_LOCK_DROPS == 0)); then
    RISH_FW_SERVER_LOCK_STATE=off
  elif ((RISH_FW_SERVER_LOCK_PRESENT == expected_count && RISH_FW_SERVER_LOCK_DROPS == expected_drops)) &&
      [[ "$RISH_FW_SERVER_LOCK_EXPIRY" == 0 || "$RISH_FW_SERVER_LOCK_EXPIRY" -gt "$(rish_fw_now)" ]]; then
    # A newly added policy/direct rule can bypass otherwise intact zone rules.
    # Recheck coverage instead of treating our journal as proof of isolation.
    if output=$(local RISH_FW_ZONE="$RISH_FW_SERVER_LOCK_ZONE"; rish_fw_server_lock_preflight "$work" "$RISH_FW_SERVER_LOCK_IP" 2>&1); then
      RISH_FW_SERVER_LOCK_STATE=active
    else
      RISH_FW_SERVER_LOCK_STATE=partial
      if [[ "$diagnostics" == verbose && -n "$output" ]]; then printf '%s\n' "$output" >&2; fi
    fi
  else
    RISH_FW_SERVER_LOCK_STATE=partial
  fi
  rm -rf -- "$work"
}

rish_fw_server_lock_summary() {
  case "$RISH_FW_SERVER_LOCK_STATE" in
    off) return 0 ;;
    active)
      rish_fw_field "${MSG[firewall.lock.title]}" "${MSG[firewall.lock.active]}" "$RISH_FW_YELLOW"
      rish_fw_field "${MSG[firewall.lock.allowed_ip]}" "$RISH_FW_SERVER_LOCK_IP"
      printf '%s\n' "${MSG[firewall.lock.exceptions]}"
      rish_fw_field "${MSG[firewall.lock.zone]}" "$RISH_FW_SERVER_LOCK_ZONE"
      if [[ "$RISH_FW_SERVER_LOCK_EXPIRY" == 0 ]]; then
        rish_fw_field "${MSG[common.duration]}" "${MSG[firewall.lock.indefinite]}" "$RISH_FW_YELLOW"
      else
        rish_fw_field "${MSG[common.valid_until]}" "$(rish_fw_date "$RISH_FW_SERVER_LOCK_EXPIRY")" "$RISH_FW_YELLOW"
      fi ;;
    partial)
      rish_fw_field "${MSG[firewall.lock.title]}" "${MSG[firewall.lock.partial]}" "$RISH_FW_YELLOW"
      rish_fw_field "${MSG[firewall.lock.saved_ip]}" "$RISH_FW_SERVER_LOCK_IP"
      printf '%s\n' "${MSG[firewall.lock.incomplete]}" ;;
    unknown) rish_fw_field "${MSG[firewall.lock.title]}" "${MSG[common.check_failed]}" "$RISH_FW_YELLOW" ;;
  esac
}

rish_fw_server_lock_preflight() {
  local work="$1" own_peer="${2:-}" output help kind
  rish_fw_active && rish_fw_server_lock_zone_check "$RISH_FW_ZONE" || return 1
  for kind in rules chains passthroughs; do
    output=$(rish_fw_cmd --direct "--get-all-${kind}") || { rish_fw_error "${MSG[firewall.lock.direct_failed]}"; return 1; }
    [[ -z "${output//[[:space:]]/}" ]] || { rish_fw_error "${MSG[firewall.lock.direct_present]}"; return 1; }
  done
  rish_fw_cmd --list-all-zones >"${work}/zones" && rish_fw_cmd --get-icmptypes >"${work}/icmptypes" || return 1
  rish_fw_object_snapshot zones "${work}/zones" >/dev/null || return 1
  help=$(LC_ALL=C rish_fw_cmd --help) || return 1
  grep -Eq '^[[:space:]]*--list-all-zones([[:space:]]|$)' <<<"$help" || {
    rish_fw_error "${MSG[firewall.lock.capabilities_failed]}"; return 1;
  }
  : >"${work}/policies" || return 1
  if grep -Eq '^[[:space:]]*--list-all-policies([[:space:]]|$)' <<<"$help"; then
    rish_fw_cmd --list-all-policies >"${work}/policies" || return 1
    rish_fw_object_snapshot policies "${work}/policies" >/dev/null || return 1
  fi
  rish_fw_server_lock_icmptypes >"${work}/required-icmp" || return 1
  : >"${work}/own-rules" || return 1
  [[ -z "$own_peer" ]] || rish_fw_server_lock_owned_rules >"${work}/own-rules" || return 1
  python3 - "$RISH_FW_ZONE" "$work" "${MSG[firewall.lock.unavailable]}" \
    "${MSG[firewall.lock.invalid_header]}" "${MSG[firewall.lock.missing_header]}" \
    "${MSG[firewall.lock.duplicate_field]}" "${MSG[firewall.lock.unknown_field]}" \
    "${MSG[firewall.lock.icmp_missing]}" "${MSG[firewall.lock.zone_missing]}" \
    "${MSG[firewall.lock.zone_forward]}" "${MSG[firewall.lock.rich_forward]}" "${MSG[firewall.lock.priority_conflict]}" \
    "${MSG[firewall.lock.policy_state]}" "${MSG[firewall.lock.policy_forward]}" "${MSG[firewall.lock.policy_direction]}" \
    "${MSG[firewall.lock.policy_bypass]}" "${MSG[firewall.lock.policy_rule]}" <<'PY'
import os, re, shlex, sys
(zone, work, unavailable, invalid_header, missing_header, duplicate_field, unknown_field,
 icmp_missing, zone_missing, zone_forward, rich_forward, priority_conflict,
 policy_state, policy_forward, policy_direction, policy_bypass, policy_rule) = sys.argv[1:]
def read(name):
    with open(os.path.join(work, name), encoding='utf-8') as handle:
        return handle.read()
def objects(text):
    result, item = {}, None
    for line in text.splitlines():
        if not line.strip():
            continue
        if not line[0].isspace():
            match = re.fullmatch(r'([A-Za-z0-9_.-]+)(?: \(([^()]*)\))?', line)
            if not match:
                raise ValueError(invalid_header)
            name = match[1]
            item = {'rules': [], 'attributes': set((match[2] or '').split(', ')) - {''}}
            result[name] = item
        elif item is None:
            raise ValueError(missing_header)
        elif line.strip().startswith('rule '):
            item['rules'].append(shlex.split(line.strip()))
        elif line.strip() == 'rich rules:':
            continue
        elif ':' in line:
            key, value = line.strip().split(':', 1)
            if key in item:
                raise ValueError(duplicate_field)
            item[key] = value.strip()
        else:
            raise ValueError(unknown_field)
    return result
try:
    required = set(read('required-icmp').split())
    own_rules = {tuple(sorted(shlex.split(line))) for line in read('own-rules').splitlines()}
    if not required <= set(read('icmptypes').split()):
        raise ValueError(icmp_missing)
    zones = objects(read('zones'))
    if zone not in zones:
        raise ValueError(zone_missing)
    for name, item in zones.items():
        if 'forward-ports' not in item or item['forward-ports']:
            raise ValueError(zone_forward % name)
        for rule in item['rules']:
            if 'forward-port' in rule:
                raise ValueError(rich_forward % name)
            priorities = [int(t.split('=', 1)[1]) for t in rule if t.startswith('priority=')]
            if name == zone and any(p <= -32000 for p in priorities) and tuple(sorted(rule)) not in own_rules:
                raise ValueError(priority_conflict % name)
    # Policies precede zones. Permit only the strict service-ICMPv6 shape of
    # the standard host policy; its name alone is not a safety guarantee.
    for name, item in objects(read('policies')).items():
        disabled = 'disabled' in item['attributes']
        disable = item.get('disable', 'no')
        if (disable not in ('yes', 'no') or disabled != (disable == 'yes') or
                disabled and 'active' in item['attributes']):
            raise ValueError(policy_state % name)
        # Since firewalld 2.4, bundled gateway templates are listed even when
        # explicitly disabled. They cannot bypass this host's zone rules.
        if disabled:
            continue
        if item.get('forward-ports') or any('forward-port' in r for r in item['rules']):
            raise ValueError(policy_forward % name)
        egress = item.get('egress-zones', '').split()
        if not egress or not item.get('ingress-zones'):
            raise ValueError(policy_direction % name)
        if 'HOST' not in egress:
            continue
        allowed_fields = {'priority', 'target', 'ingress-zones', 'egress-zones',
                          'services', 'ports', 'protocols', 'masquerade',
                          'forward-ports', 'source-ports', 'icmp-blocks', 'rules',
                          'disable', 'attributes'}
        if (set(item) - allowed_fields or item.get('target') != 'CONTINUE' or
                int(item.get('priority', '0')) >= 0 or egress != ['HOST'] or
                item['ingress-zones'].split() != ['ANY'] or
                item.get('masquerade', 'no') != 'no' or
                any(item.get(k) for k in ('services', 'ports', 'protocols', 'source-ports', 'icmp-blocks'))):
            raise ValueError(policy_bypass % name)
        for rule in item['rules']:
            if (len(rule) != 5 or rule[:3] != ['rule', 'family=ipv6', 'icmp-type'] or
                    not rule[3].startswith('name=') or rule[3][5:] not in required or rule[4] != 'accept'):
                raise ValueError(policy_rule % name)
except (OSError, UnicodeError, ValueError) as error:
    print(unavailable % error, file=sys.stderr)
    sys.exit(1)
PY
}

# Remove DROP first so cleanup cannot break IPv6 neighbour discovery. Absent
# timed rules still need their old callbacks cancelled before journal removal.
rish_fw_server_lock_cleanup() {
  local rules rule rc kind cancel_absent="${1:-yes}" pending_timers=0
  [[ -n "$RISH_FW_SERVER_LOCK_IP" && -n "$RISH_FW_SERVER_LOCK_ZONE" ]] || return 1
  local RISH_FW_ZONE="$RISH_FW_SERVER_LOCK_ZONE"
  rules=$(rish_fw_server_lock_owned_rules) || return 1
  for kind in drop accept; do
    while IFS= read -r rule; do
      [[ "$rule" == *" $kind" ]] || continue
      rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
      case "$rc" in
        0) rish_fw_remove_rule_checked "$rule" || return 1 ;;
        1)
          if [[ "$RISH_FW_SERVER_LOCK_EXPIRY" != 0 ]]; then
            if [[ "$cancel_absent" == yes ]]; then
              rish_fw_clear_orphan_timer "$rule" "${MSG[firewall.menu.lock_status]}" || return 1
            else
              pending_timers=1
            fi
          fi ;;
        *) return 1 ;;
      esac
      rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
      [[ "$rc" == 1 ]] || return 1
    done <<<"$rules"
  done
  # An intervening external reload may leave callbacks even during rollback.
  # Preserve ownership until the next explicit cleanup cancels those handles.
  [[ "$pending_timers" == 1 ]] || rm -f -- "$RISH_FW_SERVER_LOCK_FILE"
}

rish_fw_server_lock_enable() (
  local peer="$1" seconds="$2" actual work expiry rule result remaining rc rules failed=0
  [[ "$seconds" == 0 || "$seconds" == 900 || "$seconds" == 3600 || "$seconds" == 86400 ]] || return 1
  actual=$(rish_fw_server_lock_peer) || return 1
  [[ "$actual" == "$peer" ]] || { rish_fw_error "${MSG[firewall.lock.peer_mismatch]}"; return 1; }
  rish_fw_active && rish_fw_lock && rish_fw_server_lock_refresh || return 1
  [[ "$RISH_FW_SERVER_LOCK_STATE" == off ]] || { rish_fw_error "${MSG[firewall.lock.existing]}"; return 1; }
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  rules=$(rish_fw_server_lock_rules "$peer") || return 1
  # Clean expired/reloaded rules and their old timers before another attempt.
  if [[ -n "$RISH_FW_SERVER_LOCK_IP" ]]; then
    rish_fw_server_lock_cleanup || { rish_fw_error "${MSG[firewall.lock.cleanup_failed]}"; return 1; }
  fi
  rish_fw_server_lock_preflight "$work" || return 1
  expiry=0; [[ "$seconds" == 0 ]] || expiry=$(($(rish_fw_now) + seconds))
  # Reserve ownership before any firewalld mutation, including interrupted adds.
  if ! printf '%s\t%s\t%s\n' "$RISH_FW_ZONE" "$peer" "$expiry" >"${work}/journal" ||
      ! printf '%s\n' "$rules" >>"${work}/journal" ||
      ! rish_fw_atomic_file "${work}/journal" "$RISH_FW_SERVER_LOCK_FILE"; then
    rish_fw_error "${MSG[firewall.lock.write_failed]}" "$RISH_FW_SERVER_LOCK_FILE"
    return 1
  fi
  RISH_FW_SERVER_LOCK_ZONE="$RISH_FW_ZONE"; RISH_FW_SERVER_LOCK_IP="$peer"; RISH_FW_SERVER_LOCK_EXPIRY="$expiry"
  RISH_FW_SERVER_LOCK_RULES="$rules"
  trap 'rish_fw_server_lock_cleanup no || rish_fw_error "${MSG[firewall.lock.interrupted]}"; exit 130' INT TERM HUP
  while IFS= read -r rule; do
    remaining=0
    if [[ "$expiry" != 0 ]]; then
      remaining=$((expiry - $(rish_fw_now)))
      ((remaining > 0)) || { failed=1; break; }
      # IPv6 support must outlive DROP, even if several D-Bus calls take time.
      [[ "$rule" != *' accept' ]] || remaining=$((remaining + 30))
    fi
    result=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" --timeout="${remaining}s" 2>&1); rc=$?
    if [[ "$rc" != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
      [[ -z "$result" ]] || printf '%s\n' "$result" >&2
      failed=1; break
    fi
  done <<<"$rules"
  if [[ "$failed" == 0 ]]; then
    rish_fw_server_lock_refresh verbose || failed=1
    [[ "$RISH_FW_SERVER_LOCK_STATE" == active ]] || failed=1
  fi
  if [[ "$failed" == 1 ]]; then
    rish_fw_server_lock_cleanup no || rish_fw_error "${MSG[firewall.lock.rollback_failed]}" "$RISH_FW_SERVER_LOCK_FILE"
    rish_fw_error "${MSG[firewall.lock.apply_incomplete]}"
    return 1
  fi
  trap - INT TERM HUP
  rish_fw_server_lock_summary
)

rish_fw_server_lock_disable() (
  rish_fw_lock && rish_fw_server_lock_refresh || {
    rish_fw_error "${MSG[firewall.lock.state_failed]}"; return 1;
  }
  [[ -n "$RISH_FW_SERVER_LOCK_IP" ]] || { rish_fw_error "${MSG[firewall.lock.not_found]}"; return 1; }
  rish_fw_server_lock_cleanup || { rish_fw_error "${MSG[firewall.lock.cleanup_failed]}"; return 1; }
  printf -- "${MSG[firewall.lock.disabled]}\n" "$RISH_FW_GREEN" "$RISH_FW_RESET"
  printf '%s\n' "${MSG[firewall.lock.ordinary]}"
)

rish_fw_server_lock_add_timed() {
  local rule="$1" expiry="$2" remaining=0 output rc
  if [[ "$expiry" != 0 ]]; then
    remaining=$((expiry - $(rish_fw_now)))
    ((remaining > 0)) || { rish_fw_error "${MSG[firewall.lock.expired]}"; return 1; }
    [[ "$rule" != *' accept' ]] || remaining=$((remaining + 30))
  fi
  output=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" --timeout="${remaining}s" 2>&1); rc=$?
  if [[ "$rc" != 0 || "$output" == *ALREADY_ENABLED* || "$output" == *NOT_ENABLED* ]]; then
    [[ -z "$output" ]] || printf '%s\n' "$output" >&2
    return 1
  fi
}

# Called by the whitelist transaction under the same flock. Keep the absolute
# deadline and publish the union first so interrupted updates remain removable.
rish_fw_server_lock_whitelist_apply() (
  local work peer expiry old_rules new_rules union rule rc failed=0 rollback_failed=0
  local -a attempted_add=() attempted_remove=()
  rish_fw_lock && rish_fw_server_lock_refresh || return 1
  [[ "$RISH_FW_SERVER_LOCK_STATE" != off ]] || return 0
  [[ "$RISH_FW_SERVER_LOCK_STATE" == active ]] || {
    rish_fw_error "${MSG[firewall.lock.review]}"; return 1;
  }
  local RISH_FW_ZONE="$RISH_FW_SERVER_LOCK_ZONE"
  peer="$RISH_FW_SERVER_LOCK_IP"; expiry="$RISH_FW_SERVER_LOCK_EXPIRY"
  old_rules=$(rish_fw_server_lock_owned_rules) || return 1
  new_rules=$(rish_fw_server_lock_rules "$peer") || return 1
  [[ "$old_rules" != "$new_rules" ]] || return 0
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  cp -- "$RISH_FW_SERVER_LOCK_FILE" "$work/original" || return 1
  rish_fw_server_lock_preflight "$work" "$peer" || return 1
  printf '%s\n' "$old_rules" | LC_ALL=C sort -u >"$work/old" || return 1
  printf '%s\n' "$new_rules" | LC_ALL=C sort -u >"$work/new" || return 1
  LC_ALL=C comm -13 "$work/old" "$work/new" >"$work/add" || return 1
  LC_ALL=C comm -23 "$work/old" "$work/new" >"$work/remove" || return 1
  union=$(cat -- "$work/old" "$work/new" | LC_ALL=C sort -u) || return 1
  printf '%s\t%s\t%s\n%s\n' "$RISH_FW_ZONE" "$peer" "$expiry" "$union" >"$work/union" || return 1
  printf '%s\t%s\t%s\n%s\n' "$RISH_FW_ZONE" "$peer" "$expiry" "$new_rules" >"$work/journal" || return 1
  rish_fw_atomic_file "$work/union" "$RISH_FW_SERVER_LOCK_FILE" || return 1
  RISH_FW_SERVER_LOCK_RULES="$union"
  # Add the new DROP coverage before removing old rules, avoiding an interval
  # in which unrelated addresses escape the server restriction.
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    attempted_add+=("$rule")
    if ! rish_fw_server_lock_add_timed "$rule" "$expiry"; then failed=1; break; fi
  done <"$work/add"
  if [[ "$failed" == 0 ]]; then
    while IFS= read -r rule; do
      [[ -n "$rule" ]] || continue
      attempted_remove+=("$rule")
      if ! rish_fw_remove_rule_checked "$rule"; then failed=1; break; fi
    done <"$work/remove"
  fi
  if [[ "$failed" == 0 ]]; then
    if ! rish_fw_atomic_file "$work/journal" "$RISH_FW_SERVER_LOCK_FILE" ||
        ! rish_fw_server_lock_refresh verbose || [[ "$RISH_FW_SERVER_LOCK_STATE" != active ]]; then
      failed=1
    fi
  fi
  [[ "$failed" != 0 ]] || return 0
  rish_fw_atomic_file "$work/union" "$RISH_FW_SERVER_LOCK_FILE" || rollback_failed=1
  RISH_FW_SERVER_LOCK_RULES="$union"
  if [[ "$expiry" != 0 && "$expiry" -le "$(rish_fw_now)" ]]; then
    rish_fw_server_lock_cleanup || rish_fw_error "${MSG[firewall.lock.cleanup_expired]}"
    rish_fw_error "${MSG[firewall.lock.expired_on_edit]}"
    return 1
  fi
  for rule in "${attempted_add[@]}"; do
    rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) rish_fw_remove_rule_checked "$rule" || rollback_failed=1 ;;
      1) [[ "$expiry" == 0 ]] || rish_fw_clear_orphan_timer "$rule" "${MSG[firewall.menu.lock_status]}" || rollback_failed=1 ;;
      *) rollback_failed=1 ;;
    esac
  done
  for rule in "${attempted_remove[@]}"; do
    rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) ;;
      1)
        if [[ "$expiry" != 0 ]] && ! rish_fw_clear_orphan_timer "$rule" "${MSG[firewall.menu.lock_status]}"; then
          rollback_failed=1; continue
        fi
        rish_fw_server_lock_add_timed "$rule" "$expiry" || rollback_failed=1 ;;
      *) rollback_failed=1 ;;
    esac
  done
  # Verify both restored rules and absence of newly introduced rules before
  # restoring the original journal. Keep the union if recovery is uncertain.
  while IFS= read -r rule; do
    rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1 || rollback_failed=1
  done <"$work/old"
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
    [[ "$rc" == 1 ]] || rollback_failed=1
  done <"$work/add"
  if [[ "$rollback_failed" == 0 ]]; then
    rish_fw_atomic_file "$work/original" "$RISH_FW_SERVER_LOCK_FILE" || rollback_failed=1
  fi
  if [[ "$rollback_failed" != 0 ]]; then
    rish_fw_error "${MSG[firewall.lock.exceptions_rollback]}"
  fi
  rish_fw_error "${MSG[firewall.lock.exceptions_incomplete]}"
  return 1
)

# A long explanation/confirmation flow can scroll an early error off screen.
# Collect both streams and show the complete operation result on a fresh screen.
rish_fw_server_lock_run() {
  local operation="$1" output rc=0
  shift
  case "$operation" in enable|disable) ;; *) return 2 ;; esac
  printf '\n%s\n' "${MSG[firewall.lock.progress]}"
  output=$("rish_fw_server_lock_${operation}" "$@" 2>&1) || rc=$?
  clear
  printf '%s\n\n' "${MSG[firewall.lock.result]}"
  if [[ "$rc" != 0 ]]; then
    if [[ "$operation" == enable ]]; then
      rish_fw_error "${MSG[firewall.lock.enable_failed]}"
    else
      rish_fw_error "${MSG[firewall.lock.disable_failed]}"
    fi
    [[ -z "$output" ]] || printf '\n%s\n' "${MSG[firewall.lock.details]}"
  fi
  [[ -z "$output" ]] || printf '%s\n' "$output"
  return "$rc"
}

rish_fw_server_lock_menu() {
  local expected="${1:-}" peer choice=0 seconds
  local -a durations=(
    "${MSG[firewall.duration.minutes15]}" "${MSG[firewall.duration.hour1]}"
    "${MSG[firewall.duration.hours24]}" "${MSG[firewall.lock.manual]}"
  )
  rish_fw_server_lock_refresh verbose || true
  printf '\n'
  if [[ -n "$expected" && "$expected" != "$RISH_FW_SERVER_LOCK_STATE" ]]; then
    printf '%s\n' "${MSG[firewall.lock.changed]}"
    rish_fw_server_lock_summary
    return 0
  fi
  case "$RISH_FW_SERVER_LOCK_STATE" in
    active)
      rish_fw_server_lock_summary
      printf '\n%s\n%s\n' "${MSG[firewall.lock.disable_notice]}" "${MSG[firewall.lock.ordinary_kept]}"
      rish_fw_confirm "${MSG[firewall.lock.disable_confirm]}" || return 0
      rish_fw_server_lock_run disable ;;
    off)
      peer=$(rish_fw_server_lock_peer) || return 1
      printf '%s\n' "${MSG[firewall.lock.connections]}" "${MSG[firewall.lock.impact]}" \
        "${MSG[firewall.lock.preserved]}" "${MSG[firewall.lock.ipv6]}" "${MSG[firewall.lock.allowed_ports]}"
      printf '\n'
      rish_fw_field "${MSG[firewall.lock.peer]}" "$peer"
      rish_fw_field "${MSG[firewall.lock.working_zone]}" "$RISH_FW_ZONE"
      printf '\n%s\n' "${MSG[firewall.lock.choose_duration]}"
      vertical_menu current 2 0 38 default=4 "${durations[@]}" "${MSG[common.cancel]}" || choice=$?
      case "$choice" in
        0) seconds=900 ;;
        1) seconds=3600 ;;
        2) seconds=86400 ;;
        3) seconds=0 ;;
        *) return 0 ;;
      esac
      printf '\n'
      rish_fw_field "${MSG[common.duration]}" "${durations[$choice]}" "$RISH_FW_YELLOW"
      printf -- "${MSG[firewall.lock.reset]}\n" "$RISH_FW_YELLOW" "$RISH_FW_RESET"
      printf -- "${MSG[firewall.lock.remove_hint]}\n" "${MSG[firewall.menu.unlock]}"
      rish_fw_confirm "${MSG[firewall.lock.enable_confirm]}" || return 0
      rish_fw_server_lock_run enable "$peer" "$seconds" ;;
    *)
      rish_fw_server_lock_summary
      printf '\n%s\n' "${MSG[firewall.lock.unconfirmed]}"
      if [[ -n "$RISH_FW_SERVER_LOCK_IP" && "$RISH_FW_SERVER_LOCK_STATE" == partial ]]; then
        printf '%s\n' "${MSG[firewall.lock.cleanup_hint]}"
        rish_fw_confirm "${MSG[firewall.lock.cleanup_confirm]}" || return 0
        rish_fw_server_lock_run disable
      else
        printf '%s\n' "${MSG[firewall.lock.check_log]}"
        rish_fw_field "${MSG[common.log]}" "$RISH_FW_SERVER_LOCK_FILE"
        return 1
      fi ;;
  esac
}

rish_fw_secure_path() {
  local path="$1" parent uid mode attributes
  [[ "$path" == /* ]] || return 1
  parent="$path"
  while [[ "$parent" != / ]]; do
    if [[ "${RISH_FIREWALL_TEST_MODE:-0}" == 1 && "$parent" == /tmp ]]; then
      parent=/
      continue
    fi
    [[ ! -L "$parent" ]] || { rish_fw_error "${MSG[common.symlink_forbidden]}" "$parent"; return 1; }
    if [[ -e "$parent" ]]; then
      attributes=$(stat -c '%u %a' -- "$parent") || return 1
      read -r uid mode <<<"$attributes" || return 1
      [[ "$uid" == 0 || "${RISH_FIREWALL_TEST_MODE:-0}" == 1 && "$uid" == "$EUID" ]] || {
        rish_fw_error "${MSG[common.root_owner_required]}" "$parent"; return 1;
      }
      [[ "$parent" == "$path" || -d "$parent" ]] || {
        rish_fw_error "${MSG[common.parent_not_directory]}" "$parent"; return 1;
      }
      # /tmp is allowed only as a test-harness ancestor, never as a production state directory.
      if [[ "${RISH_FIREWALL_TEST_MODE:-0}" != 1 || "$parent" != /tmp && "$parent" != /private/tmp ]]; then
        (( (8#$mode & 18) == 0 )) || { rish_fw_error "${MSG[common.writable_by_others]}" "$parent"; return 1; }
      fi
    fi
    parent="${parent%/*}"
    [[ -n "$parent" ]] || parent=/
  done
}

rish_fw_lock() {
  if [[ "$RISH_FW_LOCK_HELD" == 1 ]]; then
    flock -n 9 || { rish_fw_error "${MSG[firewall.block.lock_unavailable]}"; return 1; }
    return 0
  fi
  rish_fw_paths || return 1
  rish_fw_secure_path "$RISH_FW_STATE_DIR" || return 1
  install -d -m 700 -- "$RISH_FW_STATE_DIR" || return 1
  rish_fw_secure_path "$RISH_FW_LOCK_FILE" || return 1
  [[ ! -e "$RISH_FW_LOCK_FILE" || -f "$RISH_FW_LOCK_FILE" ]] || return 1
  exec 9>"$RISH_FW_LOCK_FILE" || return 1
  chmod 600 -- "$RISH_FW_LOCK_FILE" || return 1
  flock -n 9 || { rish_fw_error "${MSG[firewall.block.busy]}"; return 1; }
  RISH_FW_LOCK_HELD=1
}

rish_fw_atomic_file() {
  local source_file="$1" target="$2" directory temporary attributes
  directory="${target%/*}"
  rish_fw_secure_path "$target" || return 1
  # The whitelist lives directly in /etc/firewalld; preserve that system
  # directory's existing permissions while retaining private list directories.
  if [[ "$target" != "${RISH_FW_WHITELIST:-}" || ! -d "$directory" ]]; then
    install -d -m 700 -- "$directory" || return 1
  fi
  [[ ! -e "$target" || -f "$target" ]] || return 1
  local owner=0
  [[ "${RISH_FIREWALL_TEST_MODE:-0}" != 1 ]] || owner="$EUID"
  if [[ -f "$target" ]] && cmp -s -- "$source_file" "$target"; then
    attributes=$(stat -c '%u %a' -- "$target") || return 1
    [[ "$attributes" != "$owner 600" ]] || return 0
  fi
  temporary=$(mktemp "${directory}/.rish-firewall.XXXXXX") || return 1
  if cat -- "$source_file" >"$temporary" && chmod 600 -- "$temporary" && chown "$owner" -- "$temporary" && mv -f -- "$temporary" "$target"; then
    return 0
  fi
  rm -f -- "$temporary"
  return 1
}

rish_fw_read_ledger() {
  rish_fw_paths || return 1
  [[ -e "$RISH_FW_LEDGER" ]] || return 0
  rish_fw_secure_path "$RISH_FW_LEDGER" || return 1
  [[ -f "$RISH_FW_LEDGER" ]] || return 1
  python3 - "$RISH_FW_LEDGER" "${MSG[firewall.temporary.ledger_invalid]}" <<'PY'
import ipaddress, re, sys
try:
    rows = []
    with open(sys.argv[1], encoding='utf-8') as handle:
        for line in handle:
            row = line.rstrip('\n').split('\t')
            if len(row) != 4:
                raise ValueError()
            net, zone, expiry, rule = row
            n = ipaddress.ip_network(net, strict=True)
            expected = 'rule priority="-110" family="ipv%d" source address="%s" drop' % (n.version, n)
            if not re.match(r'^[A-Za-z0-9_.-]+$', zone) or not expiry.isdigit() or rule != expected:
                raise ValueError()
            rows.append(row)
    for row in rows:
        print('\t'.join(row))
except (ValueError, OSError, UnicodeError):
    print(sys.argv[2], file=sys.stderr)
    sys.exit(1)
PY
}

# 0: present, 1: confirmed absent, 2: could not read. Older clients may use a
# different missing-set code; only their successful name listing proves absence.
rish_fw_ipset_info() {
  local family="$1" mode="$2" set_name info state names name
  local -a flag=() listed=()
  [[ "$mode" == runtime || "$mode" == permanent ]] || return 2
  set_name=$(rish_fw_set_name "$family") || return 2
  [[ "$mode" != permanent ]] || flag=(--permanent)
  info=$(rish_fw_cmd "${flag[@]}" --info-ipset="$set_name" 2>&1); state=$?
  if [[ "$state" == 0 ]]; then printf '%s\n' "$info"; return 0; fi
  [[ "$state" != 135 ]] || return 1
  if names=$(rish_fw_cmd "${flag[@]}" --get-ipsets); then
    read -r -a listed <<<"$names"
    for name in "${listed[@]}"; do
      [[ "$name" != "$set_name" ]] || { printf '%s\n' "$info" >&2; return 2; }
    done
    return 1
  fi
  [[ -z "$info" ]] || printf '%s\n' "$info" >&2
  return 2
}

rish_fw_ipset_exists() { rish_fw_ipset_info "$1" "$2" >/dev/null; }

rish_fw_ipset_validate() {
  local family="$1" info="$2" expected set_name line type="" options="" option entries_seen=0
  local -a values=()
  set_name=$(rish_fw_set_name "$family") || return 1
  expected=inet
  [[ "$family" == 6 ]] && expected=inet6
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*type:[[:space:]]*(.*)$ ]]; then type="${BASH_REMATCH[1]}";
    elif [[ "$line" =~ ^[[:space:]]*options:[[:space:]]*(.*)$ ]]; then options="${BASH_REMATCH[1]}";
    elif [[ "$line" =~ ^[[:space:]]*entries: ]]; then entries_seen=$((entries_seen + 1)); fi
  done <<<"$info"
  [[ "$type" == hash:net && "$entries_seen" == 1 ]] || {
    rish_fw_error "${MSG[firewall.set.type]}" "$set_name"; return 1;
  }
  if [[ "$options" == *family=* ]]; then
    [[ " $options " == *" family=$expected "* ]] || { rish_fw_error "${MSG[firewall.set.family]}" "$set_name"; return 1; }
  elif [[ "$family" == 6 ]]; then
    rish_fw_error "${MSG[firewall.set.ipv6_family]}"; return 1
  fi
  read -r -a values <<<"$options"
  for option in "${values[@]}"; do
    if [[ "$option" == timeout=* && "$option" != timeout=0 ]]; then
      rish_fw_error "${MSG[firewall.set.timeout]}"
      return 1
    fi
  done
}

rish_fw_ipset_compatible() {
  local info
  info=$(rish_fw_ipset_info "$1" "$2") || return 1
  rish_fw_ipset_validate "$1" "$info"
}

rish_fw_entries_from_info() {
  local family="$1" info="$2" line
  local -a entries=()
  rish_fw_ipset_validate "$family" "$info" || return 1
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*entries:[[:space:]]*(.*)$ ]]; then
      read -r -a entries <<<"${BASH_REMATCH[1]}"
      ((${#entries[@]} == 0)) || printf '%s\n' "${entries[@]}"
      return 0
    fi
  done <<<"$info"
  return 1
}

rish_fw_current_entries() {
  local family="$1" mode="$2" state info
  info=$(rish_fw_ipset_info "$family" "$mode"); state=$?
  [[ "$state" != 2 ]] || return 1
  [[ "$state" == 0 ]] || return 0
  rish_fw_entries_from_info "$family" "$info"
}

rish_fw_entry_map() {
  python3 - "$1" "${MSG[firewall.set.map_failed]}" <<'PY'
import ipaddress, sys
path, map_failed = sys.argv[1:]
seen = set()
try:
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            value = line.strip()
            if not value:
                continue
            canonical = str(ipaddress.ip_network(value, strict=False))
            if canonical in seen:
                raise ValueError('duplicate canonical entry')
            seen.add(canonical)
            print(canonical + '\t' + value)
except (OSError, ValueError):
    print(map_failed, file=sys.stderr)
    sys.exit(1)
PY
}

# Include definitions behind zone/policy service names, including rich rules
# and recursive service includes. The same name can differ between configurations.
rish_fw_service_snapshot() {
  local source_file="$1" mode="$2" names name info includes index=0
  local -a flag=() pending=()
  local -A seen=()
  [[ "$mode" != permanent ]] || flag=(--permanent)
  names=$(python3 - "$source_file" <<'PY'
import re, sys
with open(sys.argv[1], encoding='utf-8') as handle:
    text = handle.read()
names = set()
for line in text.splitlines():
    match = re.match(r'^\s*services:\s*(.*)$', line)
    if match:
        names.update(match.group(1).split())
names.update(re.findall(r'\bservice\s+name="([A-Za-z0-9_.-]+)"', text))
if any(not re.match(r'^[A-Za-z0-9_.-]+$', name) for name in names):
    sys.exit(1)
print(' '.join(sorted(names)))
PY
  ) || return 1
  read -r -a pending <<<"$names"
  while ((index < ${#pending[@]})); do
    name="${pending[$index]}"
    index=$((index + 1))
    [[ -z "${seen[$name]:-}" ]] || continue
    seen["$name"]=1
    info=$(rish_fw_cmd "${flag[@]}" --info-service="$name") || return 1
    printf '\nSERVICE %s\n%s\n' "$name" "$info"
    includes=$(sed -n 's/^[[:space:]]*includes:[[:space:]]*//p' <<<"$info")
    for name in $includes; do
      [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
      pending+=("$name")
    done
  done
}

# Normalize header metadata and unordered rich-rule enumeration, never values.
# Unknown headers must stop reload even when both configurations contain them.
rish_fw_object_snapshot() {
  python3 - "$1" "$2" "${MSG[firewall.snapshot.read_failed]}" "${MSG[firewall.snapshot.unknown_kind]}" \
    "${MSG[firewall.snapshot.invalid_header]}" "${MSG[firewall.snapshot.invalid_attributes]}" \
    "${MSG[firewall.snapshot.duplicate_header]}" "${MSG[firewall.snapshot.no_zones]}" <<'PY'
import re, sys
kind, path, read_failed, unknown_kind, invalid_header, invalid_attributes, duplicate_header, no_zones = sys.argv[1:]
allowed = {'zones': {'default', 'active'}, 'policies': {'active', 'disabled'}}
try:
    if kind not in allowed:
        raise ValueError(unknown_kind)
    with open(path, encoding='utf-8') as handle:
        lines = handle.readlines()
    result, seen = [], set()
    for line in lines:
        line = line.rstrip('\n')
        if line and not line[0].isspace():
            match = re.fullmatch(r'([A-Za-z0-9_.-]+)(?: \(([^()]*)\))?', line)
            if not match:
                raise ValueError(invalid_header)
            name, attributes = match.groups()
            if attributes is not None:
                attributes = attributes.split(', ')
                if len(set(attributes)) != len(attributes) or any(a not in allowed[kind] for a in attributes):
                    raise ValueError(invalid_attributes)
            if name in seen:
                raise ValueError(duplicate_header)
            seen.add(name)
            line = name
        result.append(line.rstrip())
    if kind == 'zones' and not seen:
        raise ValueError(no_zones)
    # firewalld may enumerate the same rich rules in different orders in runtime
    # and permanent. Evaluation uses rule priority, not this display order.
    normalized, pending, in_rules = [], [], False
    for line in result:
        if in_rules and line.strip().startswith('rule '):
            pending.append(line)
            continue
        if pending:
            normalized.extend(sorted(pending))
            pending = []
        normalized.append(line)
        in_rules = line.strip() == 'rich rules:'
    normalized.extend(sorted(pending))
    for line in normalized:
        print(line)
except (OSError, UnicodeError, ValueError) as exc:
    print(read_failed % (kind, exc), file=sys.stderr)
    sys.exit(1)
PY
}

# Entry order and equivalent plain IP/CIDR spelling do not change set coverage.
# Compound native entries remain intact; option values and metadata stay exact.
rish_fw_ipset_snapshot() {
  python3 - "$1" "${MSG[firewall.snapshot.set_read_failed]}" "${MSG[firewall.snapshot.duplicate_field]}" \
    "${MSG[firewall.snapshot.incomplete_set]}" <<'PY'
import ipaddress, re, sys
path, read_failed, duplicate_field, incomplete_set = sys.argv[1:]
try:
    with open(path, encoding='utf-8') as handle:
        lines = handle.readlines()
    result, seen = [], set()
    for line in lines:
        line = line.rstrip('\n')
        match = re.match(r'^(\s*)(options|entries):\s*(.*)$', line)
        if match:
            indent, field, value = match.groups()
            if field in seen:
                raise ValueError(duplicate_field)
            seen.add(field)
            values = value.split()
            if field == 'entries':
                canonical = []
                for entry in values:
                    try:
                        entry = str(ipaddress.ip_network(entry, strict=False))
                    except ValueError:
                        pass
                    canonical.append(entry)
                values = canonical
            line = indent + field + ':' + (' ' + ' '.join(sorted(values)) if values else '')
        result.append(line.rstrip())
    if seen != {'options', 'entries'}:
        raise ValueError(incomplete_set)
    for line in result:
        print(line)
except (OSError, UnicodeError, ValueError) as error:
    print(read_failed % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_reload_preview() {
  local work runtime permanent name mode output now net zone expiry rule
  rish_fw_server_lock_refresh || { rish_fw_error "${MSG[firewall.apply.lock_check_failed]}"; return 1; }
  [[ "$RISH_FW_SERVER_LOCK_STATE" == off ]] || {
    rish_fw_error "${MSG[firewall.apply.lock_active]}"; return 1;
  }
  work=$(mktemp -d) || return 1
  runtime="${work}/runtime"; permanent="${work}/permanent"
  now=$(rish_fw_now)
  output=$(rish_fw_read_ledger) || { rm -rf -- "$work"; return 1; }
  while IFS=$'\t' read -r net zone expiry rule; do
    [[ -n "$net" ]] || continue
    if ((expiry > now)); then
      rish_fw_error "${MSG[firewall.apply.temporary_active]}"
      rm -rf -- "$work"; return 1
    fi
  done <<<"$output"
  for mode in runtime permanent; do
    local -a flag=()
    [[ "$mode" == permanent ]] && flag=(--permanent)
    {
      rish_fw_cmd "${flag[@]}" --list-all-zones >"${work}/zones-${mode}" || exit 1
      rish_fw_object_snapshot zones "${work}/zones-${mode}" || exit 1
      printf '\nIPSETS\n'
      output=$(rish_fw_cmd "${flag[@]}" --get-ipsets) || exit 1
      for name in $(tr ' ' '\n' <<<"$output" | LC_ALL=C sort); do
        rish_fw_cmd "${flag[@]}" --info-ipset="$name" >"${work}/ipset-info" || exit 1
        rish_fw_ipset_snapshot "${work}/ipset-info" || exit 1
      done
      printf '\nDIRECT RULES\n'
      rish_fw_cmd "${flag[@]}" --direct --get-all-rules || exit 1
      rish_fw_cmd "${flag[@]}" --direct --get-all-chains || exit 1
      rish_fw_cmd "${flag[@]}" --direct --get-all-passthroughs || exit 1
    } | sed -e 's/[[:space:]]*$//' >"${work}/${mode}"
    if [[ "${PIPESTATUS[*]}" != '0 0' ]]; then
      rm -rf -- "$work"; rish_fw_error "${MSG[firewall.apply.compare_failed]}"; return 1
    fi
  done
  local default_zone permanent_default_zone
  default_zone=$(rish_fw_cmd --get-default-zone) || { rm -rf -- "$work"; return 1; }
  if [[ ! "$default_zone" =~ ^[A-Za-z0-9_.-]+$ ]] ||
      ! command -v firewall-offline-cmd >/dev/null 2>&1 ||
      ! permanent_default_zone=$(LC_ALL=C command firewall-offline-cmd --get-default-zone) ||
      [[ ! "$permanent_default_zone" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    rm -rf -- "$work"; rish_fw_error "${MSG[firewall.apply.default_failed]}"; return 1
  fi
  if [[ "$default_zone" != "$permanent_default_zone" ]]; then
    rm -rf -- "$work"
    rish_fw_error "${MSG[firewall.apply.default_differs]}" "$default_zone" "$permanent_default_zone"
    return 1
  fi
  # NetworkManager commonly binds an interface only at runtime in the default
  # zone. Reload safely falls back to that same default zone. Do not exempt any
  # explicit binding to another zone, or an interface bound anywhere permanently.
  if ! python3 - "$runtime" "$permanent" "$default_zone" <<'PY'
import re, sys
runtime_path, permanent_path, default = sys.argv[1:]
with open(runtime_path, encoding='utf-8') as handle:
    runtime = handle.readlines()
with open(permanent_path, encoding='utf-8') as handle:
    permanent = handle.readlines()
def bindings(lines):
    zone = None
    result = {}
    for number, line in enumerate(lines):
        if line.strip() == 'IPSETS':
            break
        if line and not line[0].isspace():
            zone = line.strip()
        match = re.match(r'^(\s*)interfaces:\s*(.*?)\s*$', line)
        if match and zone is not None:
            result[zone] = (number, match.group(1), match.group(2).split())
    return result
r, p = bindings(runtime), bindings(permanent)
all_permanent = set(i for _, _, items in p.values() for i in items)
if default in r and default in p:
    number, indent, interfaces = r[default]
    expected = p[default][2]
    retained = [i for i in interfaces if i in expected or i in all_permanent]
    if retained != interfaces:
        runtime[number] = indent + 'interfaces:' + (' ' + ' '.join(retained) if retained else '') + '\n'
with open(runtime_path, 'w', encoding='utf-8') as handle:
    handle.writelines(runtime)
PY
  then
    rm -rf -- "$work"; return 1
  fi
  # Old EL8 clients have no policy option. Probe the CLI without connecting to
  # D-Bus; failed reads on clients that support policies must never permit reload.
  local runtime_policies permanent_policies help_output
  if ! help_output=$(LC_ALL=C rish_fw_cmd --help 2>&1) ||
      ! grep -Eq '^[[:space:]]*--state([[:space:]]|$)' <<<"$help_output" ||
      ! grep -Eq '^[[:space:]]*--list-all-zones([[:space:]]|$)' <<<"$help_output"; then
    rm -rf -- "$work"; rish_fw_error "${MSG[firewall.apply.capabilities_failed]}"; return 1
  fi
  if grep -Eq '^[[:space:]]*--list-all-policies([[:space:]]|$)' <<<"$help_output"; then
    if ! runtime_policies=$(rish_fw_cmd --list-all-policies) ||
        ! permanent_policies=$(rish_fw_cmd --permanent --list-all-policies); then
      rm -rf -- "$work"; rish_fw_error "${MSG[firewall.apply.policies_failed]}"; return 1
    fi
    printf '%s\n' "$runtime_policies" >"${work}/policies-runtime" || { rm -rf -- "$work"; return 1; }
    printf '%s\n' "$permanent_policies" >"${work}/policies-permanent" || { rm -rf -- "$work"; return 1; }
    for mode in runtime permanent; do
      printf '\nPOLICIES\n' >>"${work}/${mode}" || { rm -rf -- "$work"; return 1; }
      if ! rish_fw_object_snapshot policies "${work}/policies-${mode}" >>"${work}/${mode}"; then
        rm -rf -- "$work"; rish_fw_error "${MSG[firewall.apply.compare_policies_failed]}"; return 1
      fi
    done
  fi
  for mode in runtime permanent; do
    if ! rish_fw_service_snapshot "${work}/${mode}" "$mode" >"${work}/services-${mode}"; then
      rm -rf -- "$work"; rish_fw_error "${MSG[firewall.apply.compare_services_failed]}"; return 1
    fi
    cat "${work}/services-${mode}" >>"${work}/${mode}" || { rm -rf -- "$work"; return 1; }
  done
  if ! cmp -s -- "$runtime" "$permanent"; then
    printf -- "\n${MSG[firewall.apply.settings_differ]}\n" "$RISH_FW_YELLOW" "$RISH_FW_RESET"
    printf '%s\n' "${MSG[firewall.apply.keep_runtime]}" "${MSG[firewall.apply.diff_legend]}"
    diff -u -- "$permanent" "$runtime" || true
    rm -rf -- "$work"
    rish_fw_error "${MSG[firewall.apply.resolve_diff]}"
    return 1
  fi
  rm -rf -- "$work"
  return 0
}

rish_fw_ensure_ipsets() {
  local family state runtime_state set_name expected permanent_info runtime_info failed=0
  local -a missing=() created=()
  for family in "$@"; do
    set_name=$(rish_fw_set_name "$family") || return 1
    permanent_info=$(rish_fw_ipset_info "$family" permanent); state=$?
    runtime_info=$(rish_fw_ipset_info "$family" runtime); runtime_state=$?
    [[ "$state" != 2 && "$runtime_state" != 2 ]] || return 1
    if [[ "$state" == 0 && "$runtime_state" == 0 ]]; then
      rish_fw_ipset_validate "$family" "$permanent_info" || return 1
      rish_fw_ipset_validate "$family" "$runtime_info" || return 1
    elif [[ "$state" != "$runtime_state" ]]; then
      rish_fw_error "${MSG[firewall.set.missing_copy]}" "$set_name"
      return 1
    else
      missing+=("$family")
    fi
  done
  ((${#missing[@]} > 0)) || return 0
  rish_fw_reload_preview || return 1
  printf '\n%s\n\n' "${MSG[firewall.set.prepare]}"
  printf -- "${MSG[firewall.set.prepare_hint]}\n" "${RISH_FW_GREEN}firewalld${RISH_FW_RESET}"
  rish_fw_confirm "${MSG[firewall.set.prepare_confirm]}" || return 1
  # The confirmation can stay open while another administrator changes config.
  rish_fw_reload_preview || return 1
  for family in "${missing[@]}"; do
    set_name=$(rish_fw_set_name "$family")
    expected=inet
    [[ "$family" != 6 ]] || expected=inet6
    if rish_fw_quiet --permanent --new-ipset="$set_name" --type=hash:net --option="family=${expected}"; then
      created+=("$set_name")
    else
      failed=1; break
    fi
  done
  if [[ "$failed" == 0 ]]; then
    if ! rish_fw_quiet --reload; then failed=1; fi
  fi
  if [[ "$failed" != 0 ]]; then
    rish_fw_error "${MSG[firewall.set.prepare_failed]}"
    for set_name in "${created[@]}"; do
      rish_fw_quiet --permanent --delete-ipset="$set_name" || rish_fw_error "${MSG[firewall.set.remove_failed]}" "$set_name"
    done
    return 1
  fi
  for family in "${missing[@]}"; do
    rish_fw_ipset_compatible "$family" permanent || return 1
    rish_fw_ipset_compatible "$family" runtime || return 1
  done
}

rish_fw_ensure_ipset() { rish_fw_ensure_ipsets "$1"; }

rish_fw_rollback_ops() {
  local file="$1" mode action value failed=0 i
  shift
  local -a operations=("$@")
  if [[ -n "$file" ]]; then
    mapfile -t operations <"$file" || {
      rish_fw_error "${MSG[firewall.permanent.rollback_read_failed]}"
      return 1
    }
  fi
  for ((i=${#operations[@]}-1; i>=0; i--)); do
    IFS=$'\t' read -r mode action value <<<"${operations[$i]}"
    [[ -n "$mode" ]] || continue
    local -a flag=()
    [[ "$mode" == permanent ]] && flag=(--permanent)
    if [[ "$action" == add ]]; then
      rish_fw_cmd "${flag[@]}" --ipset="$RISH_FW_OPERATION_SET" --remove-entry="$value" >/dev/null || failed=1
    elif [[ "$action" == remove ]]; then
      rish_fw_cmd "${flag[@]}" --ipset="$RISH_FW_OPERATION_SET" --add-entry="$value" >/dev/null || failed=1
    elif [[ "$action" == rule ]]; then
      rish_fw_cmd "${flag[@]}" --zone="$RISH_FW_ZONE" --remove-rich-rule="$value" >/dev/null || failed=1
    fi
  done
  ((failed == 0)) || rish_fw_error "${MSG[firewall.permanent.rollback_failed]}"
  return "$failed"
}

# Repeated entry options use firewalld's per-entry operations, without replacing
# or flushing the runtime set. Successful chunks share the final verification;
# failed/warned chunks need immediate readback to journal partial success.
rish_fw_apply_entry_chunk() {
  local family="$1" mode="$2" action="$3" work="$7" result command_rc map_output canonical raw i
  local -n chunk_nets_ref="$4" chunk_arguments_ref="$5" journal_ref="$6"
  local -a flag=() options=()
  local -A present=()
  [[ "$mode" != permanent ]] || flag=(--permanent)
  for raw in "${chunk_arguments_ref[@]}"; do options+=("--${action}-entry=${raw}"); done
  result=$(rish_fw_cmd "${flag[@]}" --ipset="$RISH_FW_OPERATION_SET" "${options[@]}" 2>&1); command_rc=$?
  if [[ "$command_rc" == 0 && "$result" == success ]]; then
    for raw in "${chunk_arguments_ref[@]}"; do journal_ref+=("$mode"$'\t'"$action"$'\t'"$raw"); done
    return 0
  fi
  if rish_fw_current_entries "$family" "$mode" >"$work/chunk-raw" &&
      map_output=$(rish_fw_entry_map "$work/chunk-raw"); then
    while IFS=$'\t' read -r canonical raw; do [[ -z "$canonical" ]] || present["$canonical"]="$raw"; done <<<"$map_output"
    for ((i=0; i<${#chunk_nets_ref[@]}; i++)); do
      canonical="${chunk_nets_ref[$i]}"; raw="${chunk_arguments_ref[$i]}"
      if [[ "$action" == add && -n "${present[$canonical]:-}" || "$action" == remove && -z "${present[$canonical]:-}" ]]; then
        journal_ref+=("$mode"$'\t'"$action"$'\t'"$raw")
      fi
    done
  else
    # All planned additions were absent, and all planned removals were present.
    # If readback failed, restoring every planned entry is the safe inverse.
    for raw in "${chunk_arguments_ref[@]}"; do journal_ref+=("$mode"$'\t'"$action"$'\t'"$raw"); done
  fi
  [[ -z "$result" ]] || printf '%s\n' "$result" >&2
  return 1
}

# Desired file must contain only the selected address family. All mutations are
# addressed to the RISH ipset; the export file is committed only after verification.
rish_fw_permanent_apply() (
  local family="$1" desired_source="$2" normalize_mode="${3:-collapse}" undo_file="${4:-}" work current_runtime current_permanent desired additions removals gate net mode action failed=0 rollback_failed=0 query_rc result
  local -a applied_ops=() chunk_nets=() chunk_arguments=()
  [[ "$normalize_mode" == collapse || "$normalize_mode" == preserve ]] || return 2
  rish_fw_active && rish_fw_lock || return 1
  umask 077
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  desired="${work}/desired"; current_runtime="${work}/runtime"; current_permanent="${work}/permanent"
  rish_fw_normalize "$desired_source" "$work/unfiltered" "$normalize_mode" &&
    rish_fw_whitelist_filter "$work/unfiltered" "$desired" || return 1
  case "$family" in
    4) if grep -q ':' "$desired"; then rish_fw_error "${MSG[firewall.permanent.wrong_family]}" 6; return 1; fi ;;
    6) if grep -qv ':' "$desired"; then rish_fw_error "${MSG[firewall.permanent.wrong_family]}" 4; return 1; fi ;;
    *) return 2 ;;
  esac
  rish_fw_current_entries "$family" runtime >"${work}/raw-runtime" || return 1
  rish_fw_current_entries "$family" permanent >"${work}/raw-permanent" || return 1
  rish_fw_normalize "${work}/raw-runtime" "$current_runtime" preserve || return 1
  rish_fw_normalize "${work}/raw-permanent" "$current_permanent" preserve || return 1
  local -A runtime_entry_map=() permanent_entry_map=()
  local canonical raw map_output argument
  map_output=$(rish_fw_entry_map "${work}/raw-runtime") || return 1
  while IFS=$'\t' read -r canonical raw; do [[ -z "$canonical" ]] || runtime_entry_map["$canonical"]="$raw"; done <<<"$map_output"
  map_output=$(rish_fw_entry_map "${work}/raw-permanent") || return 1
  while IFS=$'\t' read -r canonical raw; do [[ -z "$canonical" ]] || permanent_entry_map["$canonical"]="$raw"; done <<<"$map_output"
  cmp -s -- "$current_runtime" "$current_permanent" || {
    rish_fw_error "${MSG[firewall.permanent.mismatch]}"; return 1;
  }
  if [[ ! -s "$desired" && ! -s "$current_permanent" ]]; then
    # Commit an explicit empty replacement even when no native set is needed.
    rish_fw_atomic_file "$desired" "$(rish_fw_list_path "$family")"
    return $?
  fi
  additions="${work}/add"; removals="${work}/remove"
  LC_ALL=C sort "$desired" >"${work}/desired-sort" || return 1
  LC_ALL=C sort "$current_permanent" >"${work}/current-sort" || return 1
  LC_ALL=C comm -13 "${work}/current-sort" "${work}/desired-sort" >"$additions" || return 1
  LC_ALL=C comm -23 "${work}/current-sort" "${work}/desired-sort" >"$removals" || return 1
  rish_fw_ssh_guard_file "$additions" || return 1
  rish_fw_ensure_ipset "$family" || return 1
  RISH_FW_OPERATION_SET=$(rish_fw_set_name "$family") || return 1
  gate=$(rish_fw_set_rule "$family")
  for mode in permanent runtime; do
    [[ "${RISH_FW_ATTACH_GATE:-1}" == 1 ]] || break
    local -a flag=()
    [[ "$mode" == permanent ]] && flag=(--permanent)
    rish_fw_cmd "${flag[@]}" --zone="$RISH_FW_ZONE" --query-rich-rule="$gate" >/dev/null 2>&1
    query_rc=$?
    if [[ "$query_rc" != 0 && "$query_rc" != 1 ]]; then failed=1; break; fi
    if [[ "$query_rc" == 1 ]]; then
      # Attaching a shared pre-populated set to a new zone must not lock out
      # the SSH peer through an entry that was already present before this edit.
      rish_fw_ssh_guard_file "$current_permanent" "$desired" &&
        rish_fw_whitelist_guard_file "$current_permanent" || failed=1
      [[ "$failed" == 0 ]] || break
      result=$(rish_fw_cmd "${flag[@]}" --zone="$RISH_FW_ZONE" --add-rich-rule="$gate" 2>&1)
      if [[ $? != 0 ]]; then printf '%s\n' "$result" >&2; failed=1; break; fi
      if [[ "$result" != *ALREADY_ENABLED* ]]; then applied_ops+=("$mode"$'\trule\t'"$gate"); fi
    fi
  done
  # Remove covered old subnets before adding their collapsed parent: hash:net
  # accepts overlaps, but firewalld rejects adding entries already covered by one.
  for action in remove add; do
    [[ "$failed" == 0 ]] || break
    local input_file="$removals"
    [[ "$action" == add ]] && input_file="$additions"
    for mode in permanent runtime; do
      chunk_nets=(); chunk_arguments=()
      while IFS= read -r net; do
        argument="$net"
        if [[ "$action" == remove ]]; then
          if [[ "$mode" == permanent ]]; then argument="${permanent_entry_map[$net]}"; else argument="${runtime_entry_map[$net]}"; fi
        fi
        chunk_nets+=("$net"); chunk_arguments+=("$argument")
        if ((${#chunk_nets[@]} == 100)); then
          rish_fw_apply_entry_chunk "$family" "$mode" "$action" chunk_nets chunk_arguments applied_ops "$work" || { failed=1; break; }
          chunk_nets=(); chunk_arguments=()
        fi
      done <"$input_file"
      if [[ "$failed" == 0 && ${#chunk_nets[@]} -gt 0 ]]; then
        rish_fw_apply_entry_chunk "$family" "$mode" "$action" chunk_nets chunk_arguments applied_ops "$work" || failed=1
      fi
      [[ "$failed" == 0 ]] || break
    done
  done
  if [[ "$failed" == 0 ]]; then
    for mode in permanent runtime; do
      rish_fw_current_entries "$family" "$mode" >"${work}/verify-raw" && rish_fw_normalize "${work}/verify-raw" "${work}/verify" "$normalize_mode" && cmp -s "$desired" "${work}/verify" || failed=1
    done
  fi
  if [[ "$failed" == 0 ]]; then
    # A successful first family can still need undoing if the second fails.
    # Keep applied operations in memory so a full disk cannot lose the local
    # rollback. Publish for the outer transaction before committing the list.
    if [[ -n "$undo_file" ]]; then
      if ((${#applied_ops[@]} > 0)); then
        printf '%s\n' "${applied_ops[@]}" >"$undo_file" || failed=1
      else
        : >"$undo_file" || failed=1
      fi
    fi
  fi
  if [[ "$failed" == 0 ]]; then
    rish_fw_atomic_file "$desired" "$(rish_fw_list_path "$family")" || failed=1
  fi
  if [[ "$failed" != 0 ]]; then
    rish_fw_error "${MSG[firewall.permanent.restore]}"
    rish_fw_rollback_ops "" "${applied_ops[@]}" || rollback_failed=1
    for mode in runtime permanent; do
      rish_fw_current_entries "$family" "$mode" >"${work}/rollback-raw" &&
        rish_fw_normalize "${work}/rollback-raw" "${work}/rollback-verify" preserve &&
        cmp -s "${work}/${mode}" "${work}/rollback-verify" || rollback_failed=1
    done
    ((rollback_failed == 0)) || rish_fw_error "${MSG[firewall.permanent.restore_failed]}"
    [[ -z "$undo_file" ]] || rm -f -- "$undo_file"
    return 1
  fi
  printf -- "${MSG[firewall.apply.saved]}\n" "$RISH_FW_GREEN${RISH_FW_LIST_ID:-manual}$RISH_FW_RESET" "$family"
)

rish_fw_temporary_coverage() (
  local net="$1" family work ids id rt perm
  local RISH_FW_LIST_ID
  family=$(rish_fw_family "$net")
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  : >"$work/entries"
  rish_fw_zone_snapshot "$work/zones" "" "" "$RISH_FW_ZONE" || return 1
  ids=$(rish_fw_list_ids) || return 1
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    RISH_FW_LIST_ID="$id"
    rish_fw_snapshot_gate "$work/zones" "$id" runtime "$RISH_FW_ZONE" "$family"; rt=$?
    rish_fw_snapshot_gate "$work/zones" "$id" permanent "$RISH_FW_ZONE" "$family"; perm=$?
    [[ "$rt" != 2 && "$perm" != 2 ]] || return 1
    if [[ "$rt" == 0 || "$perm" == 0 ]]; then
      rish_fw_current_entries "$family" permanent >>"$work/entries" || return 1
      rish_fw_current_entries "$family" runtime >>"$work/entries" || return 1
    fi
  done <<<"$ids"
  python3 - "$net" "$work/entries" "${MSG[firewall.temporary.covered]}" "${MSG[firewall.temporary.overlap]}" <<'PY'
import ipaddress, sys
net = ipaddress.ip_network(sys.argv[1])
with open(sys.argv[2], encoding='utf-8') as handle:
    entries = [ipaddress.ip_network(line.strip(), strict=False) for line in handle if line.strip()]
entries = list(ipaddress.collapse_addresses(entries))
if any(net.overlaps(other) and net.prefixlen >= other.prefixlen for other in entries):
    print(sys.argv[3], file=sys.stderr)
    sys.exit(1)
if any(net.overlaps(other) for other in entries):
    print(sys.argv[4], file=sys.stderr)
    sys.exit(1)
PY
)

rish_fw_ledger_replace() {
  local records="$1" net="$2" expiry="$3" old_net old_zone old_expiry old_rule
  while IFS=$'\t' read -r old_net old_zone old_expiry old_rule; do
    [[ -n "$old_net" ]] || continue
    [[ "$old_net" != "$net" || "$old_zone" != "$RISH_FW_ZONE" ]] || continue
    printf '%s\t%s\t%s\t%s\n' "$old_net" "$old_zone" "$old_expiry" "$old_rule"
  done <<<"$records"
  printf '%s\t%s\t%s\t%s\n' "$net" "$RISH_FW_ZONE" "$expiry" "$(rish_fw_temp_rule "$net")"
}

rish_fw_remove_rule_checked() {
  local rule="$1" result
  result=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --remove-rich-rule="$rule" 2>&1)
  if [[ $? != 0 || "$result" == *NOT_ENABLED* || "$result" == *ALREADY_ENABLED* ]]; then
    printf '%s\n' "$result" >&2
    return 1
  fi
}

# A reload can remove the rule without cancelling its old GLib callback.
# timeout=0 preserves that callback's handle; exact removal then cancels it.
# Never overwrite the handle with a fresh positive timeout before this succeeds.
rish_fw_clear_orphan_timer() {
  local rule="$1" menu_label="${2:-${MSG[firewall.temporary.menu]}}" result query_rc
  result=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" --timeout=0 2>&1)
  if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
    printf '%s\n' "$result" >&2
    # A daemon failure can arrive after the technical untimed DROP was added.
    # ALREADY_ENABLED does not prove this invocation created the live rule.
    if [[ "$result" != *ALREADY_ENABLED* ]]; then
      rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1
      query_rc=$?
      if [[ "$query_rc" == 0 ]]; then
        rish_fw_remove_rule_checked "$rule" || rish_fw_remove_rule_checked "$rule" >/dev/null 2>&1 ||
          rish_fw_error "${MSG[firewall.temporary.rule_left]}" "$RISH_FW_ZONE" "$menu_label"
      elif [[ "$query_rc" != 1 ]]; then
        rish_fw_error "${MSG[firewall.temporary.check_failed]}" "$RISH_FW_ZONE"
      fi
    fi
    rish_fw_error "${MSG[firewall.temporary.timer_failed]}"
    return 1
  fi
  rish_fw_remove_rule_checked "$rule" && return 0
  # A failed daemon operation can leave the technical rule without a timeout.
  # Retry cleanup, but do not install a fresh timed rule in this failed attempt.
  rish_fw_remove_rule_checked "$rule" >/dev/null 2>&1 || true
  rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1
  query_rc=$?
  if [[ "$query_rc" == 0 ]]; then
    rish_fw_error "${MSG[firewall.temporary.unknown_expiry]}" "$RISH_FW_ZONE" "$menu_label"
  else
    rish_fw_error "${MSG[firewall.temporary.cleanup_failed]}"
  fi
  return 1
}

rish_fw_temporary_load_zone_rules() {
  local zone="$1" output rule key
  local -n loaded_ref="$2" rules_ref="$3"
  [[ -z "${loaded_ref[$zone]:-}" ]] || return 0
  output=$(rish_fw_cmd --zone="$zone" --list-rich-rules) || {
    rish_fw_error "${MSG[firewall.temporary.rules_failed]}" "$zone"
    return 1
  }
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    key="$zone"$'\t'"$rule"
    rules_ref["$key"]=1
  done <<<"$output"
  loaded_ref["$zone"]=1
}

# Keep inactive ledger rows as timer ownership, separately from proven live bans.
# A reload may remove a timed rule before its GLib timer has been cancelled.
rish_fw_temporary_snapshot() (
  local target="$1" net zone expiry rule key now
  local -A loaded_zones=() live_rules=()
  rish_fw_read_ledger >"$target" || return 1
  : >"${target}.active" || return 1
  now=$(rish_fw_now)
  while IFS=$'\t' read -r net zone expiry rule; do
    [[ -n "$net" ]] || continue
    rish_fw_temporary_load_zone_rules "$zone" loaded_zones live_rules || return 1
    key="$zone"$'\t'"$rule"
    [[ -n "${live_rules[$key]:-}" ]] || continue
    ((expiry > now)) || {
      rish_fw_error "${MSG[firewall.temporary.unconfirmed_expiry]}" "$net" "$zone"
      return 1
    }
    printf '%s\t%s\t%s\t%s\n' "$net" "$zone" "$expiry" "$rule" >>"${target}.active" || return 1
  done <"$target"
)

# Both files form one snapshot: the ledger and its .active companion. Native
# timeouts always use the remaining absolute deadline, including during rollback.
rish_fw_temporary_reconcile() (
  local desired="$1" checked_zone="${2:-}" work net zone expiry rule key rc result remaining failed=0 rollback_failed=0 row
  local RISH_FW_ZONE="$RISH_FW_ZONE"
  local -a removed=() attempted=()
  local -A loaded_zones=() live_rules=() desired_rules=()
  if [[ -z "$checked_zone" || "$checked_zone" != "$RISH_FW_ZONE" || "$RISH_FW_LOCK_HELD" != 1 ]]; then
    rish_fw_active || return 1
  fi
  rish_fw_lock || return 1
  [[ -f "$desired" && -f "${desired}.active" ]] || return 1
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_temporary_snapshot "$work/before" || return 1
  python3 - "$work/before" "$desired" "$work" "${MSG[firewall.temporary.invalid_record]}" \
    "${MSG[firewall.temporary.invalid_fields]}" "${MSG[firewall.temporary.ambiguous]}" \
    "${MSG[firewall.temporary.limit]}" "${MSG[firewall.temporary.inconsistent]}" \
    "${MSG[firewall.temporary.prepare_failed]}" <<'PY'
import ipaddress, os, re, sys
before, desired, work, invalid_record, invalid_fields, ambiguous, limit, inconsistent, prepare_failed = sys.argv[1:]
def read(path):
    rows = {}
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            if not line.strip():
                continue
            fields = line.rstrip('\n').split('\t')
            if len(fields) != 4:
                raise ValueError(invalid_record)
            net, zone, expiry, rule = fields
            network = ipaddress.ip_network(net, strict=True)
            expected = 'rule priority="-110" family="ipv%d" source address="%s" drop' % (network.version, network)
            if (not re.fullmatch(r'[A-Za-z0-9_.-]+', zone) or not expiry.isdigit() or rule != expected):
                raise ValueError(invalid_fields)
            key = (zone, net)
            if key in rows and rows[key] != fields:
                raise ValueError(ambiguous)
            rows[key] = fields
            if len(rows) > 8192:
                raise ValueError(limit)
    return rows
def write(name, rows):
    with open(os.path.join(work, name), 'w', encoding='utf-8') as handle:
        for row in rows:
            handle.write('\t'.join(row) + '\n')
try:
    old, old_active, new, new_active = (read(path) for path in (before, before + '.active', desired, desired + '.active'))
    for ledger, active in ((old, old_active), (new, new_active)):
        if any(ledger.get(key) != row or int(row[2]) <= 0 for key, row in active.items()):
            raise ValueError(inconsistent)
    write('remove', (row for key, row in old_active.items() if new_active.get(key) != row))
    write('add', (row for key, row in new_active.items() if old_active.get(key) != row))
    # Cancel an absent rule's old callback before dropping ownership or before
    # reusing its exact identity for a fresh positive timeout.
    write('cleanup', (row for key, row in old.items() if key not in old_active and
                     (key not in new or key in new_active)))
    write('desired', new.values())
    write('desired.active', new_active.values())
except (ValueError, OSError, UnicodeError) as error:
    print(prepare_failed % error, file=sys.stderr)
    sys.exit(1)
PY
  [[ $? == 0 ]] || return 1
  # A rule absent from our ledger must never be adopted or removed as ours.
  while IFS=$'\t' read -r net zone expiry rule; do
    [[ -n "$net" ]] || continue
    rish_fw_cmd --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
    [[ "$rc" == 0 || "$rc" == 1 ]] || return 1
    if [[ "$rc" == 0 ]] && ! grep -Fqx -- "$net"$'\t'"$zone"$'\t'"$expiry"$'\t'"$rule" "$work/remove"; then
      # An extension has the same rule with a different expiry in remove.
      if ! awk -F '\t' -v z="$zone" -v r="$rule" '$2==z && $4==r { found=1 } END { exit !found }' "$work/remove"; then
        rish_fw_error "${MSG[firewall.temporary.untracked]}" "$net"
        return 1
      fi
    fi
  done <"$work/add"
  while IFS=$'\t' read -r net zone expiry rule; do
    [[ -n "$net" ]] || continue
    RISH_FW_ZONE="$zone"
    rish_fw_clear_orphan_timer "$rule" || return 1
  done <"$work/cleanup"
  while IFS=$'\t' read -r net zone expiry rule; do
    [[ -n "$net" ]] || continue
    RISH_FW_ZONE="$zone"
    removed+=("$net"$'\t'"$zone"$'\t'"$expiry"$'\t'"$rule")
    if ! rish_fw_remove_rule_checked "$rule"; then failed=1; break; fi
  done <"$work/remove"
  if [[ "$failed" == 0 ]]; then
    while IFS=$'\t' read -r net zone expiry rule; do
      [[ -n "$net" ]] || continue
      remaining=$((expiry - $(rish_fw_now)))
      ((remaining > 0)) || continue
      attempted+=("$net"$'\t'"$zone"$'\t'"$expiry"$'\t'"$rule")
      result=$(rish_fw_cmd --zone="$zone" --add-rich-rule="$rule" --timeout="${remaining}s" 2>&1)
      if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
        printf '%s\n' "$result" >&2; failed=1; break
      fi
    done <"$work/add"
  fi
  if [[ "$failed" == 0 ]]; then
    while IFS=$'\t' read -r net zone expiry rule; do
      [[ -n "$net" ]] || continue
      rish_fw_temporary_load_zone_rules "$zone" loaded_zones live_rules || { failed=1; break; }
      key="$zone"$'\t'"$rule"
      desired_rules["$key"]=1
      if [[ -z "${live_rules[$key]:-}" && "$expiry" -gt "$(rish_fw_now)" ]]; then failed=1; break; fi
    done <"$work/desired.active"
  fi
  if [[ "$failed" == 0 ]]; then
    while IFS=$'\t' read -r net zone expiry rule; do
      [[ -n "$net" ]] || continue
      # The same identity may have just been re-added with an extended expiry.
      key="$zone"$'\t'"$rule"
      [[ -z "${desired_rules[$key]:-}" ]] || continue
      rish_fw_temporary_load_zone_rules "$zone" loaded_zones live_rules || { failed=1; break; }
      [[ -z "${live_rules[$key]:-}" ]] || { failed=1; break; }
    done <"$work/remove"
  fi
  if [[ "$failed" == 0 ]]; then
    rish_fw_atomic_file "$work/desired" "$RISH_FW_LEDGER" || failed=1
  fi
  [[ "$failed" != 0 ]] || return 0
  rish_fw_error "${MSG[firewall.temporary.restore]}"
  for row in "${attempted[@]}"; do
    IFS=$'\t' read -r net zone expiry rule <<<"$row"
    RISH_FW_ZONE="$zone"
    rish_fw_cmd --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) rish_fw_remove_rule_checked "$rule" || rollback_failed=1 ;;
      1) rish_fw_clear_orphan_timer "$rule" || rollback_failed=1 ;;
      *) rollback_failed=1 ;;
    esac
  done
  for row in "${removed[@]}"; do
    IFS=$'\t' read -r net zone expiry rule <<<"$row"
    remaining=$((expiry - $(rish_fw_now)))
    ((remaining > 0)) || continue
    RISH_FW_ZONE="$zone"
    rish_fw_cmd --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) continue ;;
      1) rish_fw_clear_orphan_timer "$rule" || { rollback_failed=1; continue; } ;;
      *) rollback_failed=1; continue ;;
    esac
    # Queries and orphan cleanup may consume the remaining lifetime.
    remaining=$((expiry - $(rish_fw_now)))
    ((remaining > 0)) || continue
    result=$(rish_fw_cmd --zone="$zone" --add-rich-rule="$rule" --timeout="${remaining}s" 2>&1)
    if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
      printf '%s\n' "$result" >&2; rollback_failed=1
    fi
    rish_fw_cmd --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1 || rollback_failed=1
  done
  ((rollback_failed == 0)) || rish_fw_error "${MSG[firewall.temporary.restore_failed]}"
  return 1
)

rish_fw_temporary_restore() {
  rish_fw_temporary_reconcile "$1"
}

rish_fw_temporary_whitelist_apply() (
  local work net zone expiry rule fragment
  rish_fw_active && rish_fw_lock || return 1
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_temporary_snapshot "$work/before" || return 1
  cp -- "$work/before" "$work/desired" || return 1
  : >"$work/desired.active" || return 1
  : >"$work/replacements" || return 1
  while IFS=$'\t' read -r net zone expiry rule; do
    [[ -n "$net" ]] || continue
    printf '%s\n' "$net" >"$work/input" || return 1
    rish_fw_whitelist_filter "$work/input" "$work/filtered" || return 1
    # Mark all original live identities for replacement, including full removal.
    printf '%s\t%s\n' "$zone" "$net" >>"$work/replacements" || return 1
    while IFS= read -r fragment; do
      [[ -n "$fragment" ]] || continue
      printf '%s\t%s\t%s\t%s\n' "$fragment" "$zone" "$expiry" "$(rish_fw_temp_rule "$fragment")" >>"$work/desired.active" || return 1
    done <"$work/filtered"
  done <"$work/before.active"
  python3 - "$work/before" "$work/replacements" "$work/desired.active" "$work/desired" \
    "${MSG[firewall.temporary.limit]}" "${MSG[firewall.allowlist.temporary_failed]}" <<'PY'
import sys
before, replacements, active, desired, limit, failed = sys.argv[1:]
try:
    with open(replacements, encoding='utf-8') as handle:
        replaced = {tuple(line.rstrip('\n').split('\t')) for line in handle}
    rows = {}
    with open(before, encoding='utf-8') as handle:
        for line in handle:
            row = line.rstrip('\n').split('\t')
            if (row[1], row[0]) not in replaced:
                rows[(row[1], row[0])] = row
    live = {}
    with open(active, encoding='utf-8') as handle:
        for line in handle:
            row = line.rstrip('\n').split('\t')
            key = row[1], row[0]
            if key not in live or int(row[2]) > int(live[key][2]):
                live[key] = row
    rows.update(live)
    if len(rows) > 8192:
        raise ValueError(limit)
    for path, records in ((desired, rows), (active, live)):
        with open(path, 'w', encoding='utf-8') as handle:
            for row in records.values():
                handle.write('\t'.join(row) + '\n')
except (ValueError, OSError, UnicodeError) as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
  [[ $? == 0 ]] || return 1
  rish_fw_temporary_reconcile "$work/desired"
)

rish_fw_temporary_whitelist_guard() (
  local work
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  printf '%s\n' "$1" >"$work/input" || return 1
  rish_fw_whitelist_filter "$work/input" "$work/output" || return 1
  cmp -s "$work/input" "$work/output" || {
    rish_fw_error "${MSG[firewall.temporary.whitelist]}"
    return 1
  }
)

rish_fw_monitor_show_expiry() {
  local net="$1" expiry="$2" deadline
  deadline=$(rish_fw_date "$expiry") || return 1
  printf -- "${MSG[firewall.monitor.active]}\n" "$RISH_FW_GREEN$net$RISH_FW_RESET"
  rish_fw_field "${MSG[common.valid_until]}" "$deadline" "$RISH_FW_YELLOW"
  printf -- "${MSG[firewall.monitor.extend]}\n" "${MSG[firewall.menu.lists]}" "$RISH_FW_ZONE"
}

rish_fw_monitor_check_existing() {
  local net="$1" records old_net old_zone expiry rule rc now
  records=$(rish_fw_read_ledger) || return 1
  while IFS=$'\t' read -r old_net old_zone expiry rule; do
    [[ "$old_net" == "$net" && "$old_zone" == "$RISH_FW_ZONE" ]] || continue
    rish_fw_cmd --zone="$old_zone" --query-rich-rule="$rule" >/dev/null 2>&1
    rc=$?
    case "$rc" in
      0)
        now=$(rish_fw_now) || return 1
        if ((expiry > now)); then
          rish_fw_monitor_show_expiry "$net" "$expiry"
        else
          rish_fw_error "${MSG[firewall.monitor.unknown_expiry]}" "$net" "$old_zone"
        fi
        return 1
        ;;
      1) return 0 ;;
      *) rish_fw_error "${MSG[firewall.monitor.check_failed]}" "$net" "$old_zone"; return 1 ;;
    esac
  done <<<"$records"
  return 0
}

rish_fw_temporary_add() (
  local net seconds="$2" mode="${3:-}" work fragment zone expiry rule rc deadline old_net old_zone old_expiry old_rule key
  local checked_zone
  local -A existing_expiry=() chosen=()
  net=$(rish_fw_network "$1") || return 1
  [[ "$seconds" =~ ^[0-9]+$ ]] && ((seconds >= 1 && seconds <= 31536000)) || { rish_fw_error "${MSG[firewall.duration.range]}"; return 1; }
  rish_fw_active && rish_fw_lock || return 1
  checked_zone="$RISH_FW_ZONE"
  if [[ "$mode" == monitor ]]; then
    rish_fw_monitor_address "${net%/*}" >/dev/null || return 1
  fi
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  printf '%s\n' "$net" >"$work/input" || return 1
  rish_fw_whitelist_filter "$work/input" "$work/filtered" || return 1
  if [[ ! -s "$work/filtered" ]]; then
    printf '%s\n' "${MSG[firewall.temporary.allowed]}"
    [[ "$mode" != monitor ]] || return 1
    return 0
  fi
  rish_fw_ssh_guard_file "$work/filtered" || return 1
  while IFS= read -r fragment; do
    rish_fw_temporary_coverage "$fragment" || return 1
  done <"$work/filtered"
  rish_fw_temporary_snapshot "$work/before" || return 1
  while IFS=$'\t' read -r old_net old_zone old_expiry old_rule; do
    [[ -n "$old_net" ]] || continue
    if [[ "$mode" == monitor && "$old_net" == "$net" && "$old_zone" == "$RISH_FW_ZONE" ]]; then
      rish_fw_monitor_show_expiry "$net" "$old_expiry"
      return 1
    fi
    key="$old_zone"$'\t'"$old_net"
    existing_expiry["$key"]="$old_expiry"
  done <"$work/before.active"
  deadline=$(($(rish_fw_now) + seconds))
  : >"$work/chosen" || return 1
  while IFS= read -r fragment; do
    key="$RISH_FW_ZONE"$'\t'"$fragment"
    chosen["$key"]=1
    expiry="${existing_expiry[$key]:-$deadline}"
    rule=$(rish_fw_temp_rule "$fragment")
    printf '%s\t%s\t%s\t%s\n' "$fragment" "$RISH_FW_ZONE" "$expiry" "$rule" >>"$work/chosen" || return 1
  done <"$work/filtered"
  : >"$work/desired"; : >"$work/desired.active"
  for zone in before before.active; do
    while IFS=$'\t' read -r old_net old_zone old_expiry old_rule; do
      [[ -n "$old_net" ]] || continue
      key="$old_zone"$'\t'"$old_net"
      [[ -z "${chosen[$key]:-}" ]] || continue
      if [[ "$zone" == before ]]; then
        printf '%s\t%s\t%s\t%s\n' "$old_net" "$old_zone" "$old_expiry" "$old_rule" >>"$work/desired" || return 1
      else
        printf '%s\t%s\t%s\t%s\n' "$old_net" "$old_zone" "$old_expiry" "$old_rule" >>"$work/desired.active" || return 1
      fi
    done <"$work/$zone"
  done
  cat "$work/chosen" >>"$work/desired" || return 1
  cat "$work/chosen" >>"$work/desired.active" || return 1
  rish_fw_temporary_reconcile "$work/desired" "$checked_zone" || return 1
  if [[ "$mode" == monitor ]]; then
    rule=$(rish_fw_temp_rule "$net") || return 1
    rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1 || {
      rish_fw_error "${MSG[firewall.temporary.not_confirmed]}" "$RISH_FW_ZONE"
      return 1
    }
  fi
  printf -- "${MSG[firewall.temporary.applied]}\n" "$RISH_FW_GREEN$net$RISH_FW_RESET"
  printf '%s\n' "${MSG[firewall.temporary.existing]}"
  rish_fw_field "${MSG[firewall.temporary.duration]}" "$(rish_fw_duration_label "$seconds")" "$RISH_FW_YELLOW"
  printf -- "${MSG[firewall.temporary.reset]}\n" "$RISH_FW_YELLOW" "$RISH_FW_RESET"
)

rish_fw_temporary_extend() (
  local net seconds="$2" records old_net old_zone old_expiry old_rule rule="" expiry now remaining work result
  net=$(rish_fw_network "$1") || return 1
  rish_fw_temporary_whitelist_guard "$net" || return 1
  [[ "$seconds" =~ ^[0-9]+$ ]] && ((seconds >= 1 && seconds <= 31536000)) || return 1
  rish_fw_active && rish_fw_ssh_guard "$net" && rish_fw_lock && rish_fw_temporary_coverage "$net" || return 1
  records=$(rish_fw_read_ledger) || return 1
  now=$(rish_fw_now)
  while IFS=$'\t' read -r old_net old_zone old_expiry old_rule; do
    if [[ "$old_net" == "$net" && "$old_zone" == "$RISH_FW_ZONE" ]]; then
      rule="$old_rule"; expiry="$old_expiry"; break
    fi
  done <<<"$records"
  [[ -n "$rule" ]] && ((expiry > now)) && rish_fw_cmd --zone="$RISH_FW_ZONE" --query-rich-rule="$rule" >/dev/null 2>&1 || {
    rish_fw_error "${MSG[firewall.temporary.extend_unavailable]}"; return 1;
  }
  if ((now + seconds <= expiry)); then
    rish_fw_error "${MSG[firewall.temporary.too_short]}"; return 1
  fi
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  if ! rish_fw_remove_rule_checked "$rule"; then
    rish_fw_error "${MSG[firewall.temporary.remove_failed]}"
    return 1
  fi
  result=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" --timeout="${seconds}s" 2>&1)
  if [[ $? != 0 || "$result" == *ALREADY_ENABLED* ]]; then
    printf '%s\n' "$result" >&2
    remaining=$((expiry - $(rish_fw_now)))
    if ((remaining > 0)); then
      rish_fw_quiet --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" --timeout="${remaining}s" || rish_fw_error "${MSG[firewall.temporary.not_restored]}"
    fi
    rish_fw_error "${MSG[firewall.temporary.extend_failed]}"; return 1
  fi
  now=$(rish_fw_now)
  while IFS=$'\t' read -r old_net old_zone old_expiry old_rule; do
    [[ -n "$old_net" ]] || continue
    if [[ "$old_net" == "$net" && "$old_zone" == "$RISH_FW_ZONE" ]]; then old_expiry=$((now + seconds)); fi
    printf '%s\t%s\t%s\t%s\n' "$old_net" "$old_zone" "$old_expiry" "$old_rule" >>"$work"
  done <<<"$records"
  if ! rish_fw_atomic_file "$work" "$RISH_FW_LEDGER"; then
    if ! rish_fw_remove_rule_checked "$rule"; then
      rish_fw_error "${MSG[firewall.temporary.new_rule_left]}"
      return 1
    fi
    remaining=$((expiry - $(rish_fw_now)))
    if ((remaining > 0)); then rish_fw_quiet --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" --timeout="${remaining}s" || rish_fw_error "${MSG[firewall.temporary.not_restored]}"; fi
    rish_fw_error "${MSG[firewall.temporary.not_saved]}"; return 1
  fi
  printf -- "${MSG[firewall.temporary.extended]}\n" \
    "$RISH_FW_GREEN$net$RISH_FW_RESET" "$RISH_FW_YELLOW$(rish_fw_date "$((now + seconds))")$RISH_FW_RESET"
)

rish_fw_temporary_remove() (
  local net records old_net old_zone expiry rule work found=0 query_rc result
  net=$(rish_fw_network "$1") || return 1
  rish_fw_active && rish_fw_lock || return 1
  records=$(rish_fw_read_ledger) || return 1
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  while IFS=$'\t' read -r old_net old_zone expiry rule; do
    [[ -n "$old_net" ]] || continue
    if [[ "$old_net" == "$net" && "$old_zone" == "$RISH_FW_ZONE" ]]; then
      found=1
      rish_fw_cmd --zone="$old_zone" --query-rich-rule="$rule" >/dev/null 2>&1
      query_rc=$?
      if [[ "$query_rc" != 0 && "$query_rc" != 1 ]]; then rish_fw_error "${MSG[firewall.temporary.check_failed]}" "$old_zone"; return 1; fi
      if [[ "$query_rc" == 0 ]]; then
        result=$(rish_fw_cmd --zone="$old_zone" --remove-rich-rule="$rule" 2>&1)
        if [[ $? != 0 || "$result" == *NOT_ENABLED* ]]; then printf '%s\n' "$result" >&2; return 1; fi
      else
        # A wall-clock deadline cannot prove that the old callback has run.
        # Retain ownership until an exact live removal confirms cancellation.
        printf '%s\t%s\t%s\t%s\n' "$old_net" "$old_zone" "$expiry" "$rule" >>"$work"
        continue
      fi
    else
      printf '%s\t%s\t%s\t%s\n' "$old_net" "$old_zone" "$expiry" "$rule" >>"$work"
    fi
  done <<<"$records"
  [[ "$found" == 1 ]] || { rish_fw_error "${MSG[firewall.temporary.missing]}" "$net"; return 1; }
  rish_fw_atomic_file "$work" "$RISH_FW_LEDGER" || {
    rish_fw_error "${MSG[firewall.temporary.ledger_failed]}"; return 1;
  }
  printf -- "${MSG[firewall.temporary.removed]}\n" "$RISH_FW_GREEN$net$RISH_FW_RESET"
)

rish_fw_ssh_port() {
  local server_port extra
  read -r _ _ _ server_port extra <<<"${SSH_CONNECTION:-}"
  [[ "$server_port" =~ ^[0-9]+$ && -z "$extra" ]] && ((server_port >= 1 && server_port <= 65535)) || {
    rish_fw_error "${MSG[firewall.endpoint.ssh_unknown]}"; return 1;
  }
  printf '%s\n' "$server_port"
}

rish_fw_port_parts() {
  local spec="$1" start end protocol
  if [[ ! "$spec" =~ ^0*([0-9]{1,5})(-0*([0-9]{1,5}))?/(tcp|udp|sctp|dccp)$ ]]; then
    rish_fw_error "${MSG[firewall.endpoint.format]}"
    return 1
  fi
  start=$((10#${BASH_REMATCH[1]}))
  end="${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}"
  end=$((10#$end))
  protocol="${BASH_REMATCH[4]}"
  if ((start < 1 || end > 65535 || end < start)); then
    rish_fw_error "${MSG[firewall.endpoint.range]}"
    return 1
  fi
  printf '%s %s %s\n' "$start" "$end" "$protocol"
}

rish_fw_port_guard() {
  local spec="$1" ssh_port start end protocol parts
  parts=$(rish_fw_port_parts "$spec") || return 1
  read -r start end protocol <<<"$parts"
  ssh_port=$(rish_fw_ssh_port) || return 1
  if [[ "$protocol" == tcp ]] && ((ssh_port >= start && ssh_port <= end)); then
    rish_fw_error "${MSG[firewall.endpoint.ssh_port]}" "$ssh_port"; return 1
  fi
}

rish_fw_service_guard() {
  local service="$1" info item includes broad mode
  [[ "$service" =~ ^[A-Za-z0-9_.-]+$ ]] || { rish_fw_error "${MSG[firewall.endpoint.service_invalid]}"; return 1; }
  rish_fw_ssh_port >/dev/null || return 1
  for mode in runtime permanent; do
    local -a flag=()
    [[ "$mode" != permanent ]] || flag=(--permanent)
    info=$(rish_fw_cmd "${flag[@]}" --info-service="$service") || {
      rish_fw_error "${MSG[firewall.endpoint.service_read_failed]}" "$service"; return 1;
    }
    while IFS= read -r item; do
      [[ -n "$item" ]] || continue
      rish_fw_port_guard "$item" || return 1
    done < <(sed -n 's/^[[:space:]]*ports:[[:space:]]*//p' <<<"$info" | tr ' ' '\n')
    includes=$(sed -n 's/^[[:space:]]*includes:[[:space:]]*//p' <<<"$info")
    broad=$(sed -n -e 's/^[[:space:]]*protocols:[[:space:]]*//p' -e 's/^[[:space:]]*source-ports:[[:space:]]*//p' <<<"$info" | tr -d '[:space:]')
    if [[ -n "$includes" || -n "$broad" ]]; then
      rish_fw_error "${MSG[firewall.endpoint.service_complex]}"; return 1
    fi
  done
  [[ "$service" != ssh ]] || { rish_fw_error "${MSG[firewall.endpoint.service_ssh]}"; return 1; }
}

# Work with effective coverage: native add/remove coalesce and split ranges.
rish_fw_port_intervals() {
  python3 - "$1" "$2" "${3:-}" "${MSG[firewall.endpoint.invalid_entry]}" "${MSG[firewall.endpoint.out_of_range]}" \
    "${MSG[firewall.endpoint.invalid_operation]}" "${MSG[firewall.endpoint.intervals_failed]}" <<'PY'
import re, sys
mode, before_text, current_text, invalid_entry, out_of_range, invalid_operation, failed = sys.argv[1:]

def intervals(text):
    result = {}
    for token in text.split():
        match = re.match(r'^([0-9]{1,5})(?:-([0-9]{1,5}))?/(tcp|udp|sctp|dccp)$', token)
        if not match:
            raise ValueError(invalid_entry)
        start, end = int(match.group(1)), int(match.group(2) or match.group(1))
        if not 1 <= start <= end <= 65535:
            raise ValueError(out_of_range)
        result.setdefault(match.group(3), []).append((start, end))
    for protocol, ranges in result.items():
        merged = []
        for start, end in sorted(ranges):
            if merged and start <= merged[-1][1] + 1:
                merged[-1] = (merged[-1][0], max(end, merged[-1][1]))
            else:
                merged.append((start, end))
        result[protocol] = merged
    return result

def subtract(left, right):
    result = []
    for start, end in left:
        cursor = start
        for other_start, other_end in right:
            if other_end < cursor:
                continue
            if other_start > end:
                break
            if other_start > cursor:
                result.append((cursor, other_start - 1))
            cursor = max(cursor, other_end + 1)
            if cursor > end:
                break
        if cursor <= end:
            result.append((cursor, end))
    return result

def spec(protocol, start, end):
    port = str(start) if start == end else '%d-%d' % (start, end)
    return port + '/' + protocol

try:
    before = intervals(before_text)
    if mode == 'normalize':
        for protocol in sorted(before):
            for start, end in before[protocol]:
                print(spec(protocol, start, end))
    elif mode == 'diff':
        current = intervals(current_text)
        protocols = sorted(set(before) | set(current))
        # Restore missing old ports before withdrawing any excess permissions.
        for action, left, right in (('add', before, current), ('remove', current, before)):
            for protocol in protocols:
                for start, end in subtract(left.get(protocol, []), right.get(protocol, [])):
                    print(action + '\t' + spec(protocol, start, end))
    else:
        raise ValueError(invalid_operation)
except ValueError as error:
    print(failed % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_restore_ports() {
  local snapshot="$1" expected current operations action port result actual
  expected=$(rish_fw_port_intervals normalize "$snapshot") || return 1
  current=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-ports) || return 1
  operations=$(rish_fw_port_intervals diff "$snapshot" "$current") || return 1
  while IFS=$'\t' read -r action port; do
    [[ -n "$action" ]] || continue
    result=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" "--${action}-port=${port}" 2>&1)
    if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
      printf '%s\n' "$result" >&2
      return 1
    fi
  done <<<"$operations"
  current=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-ports) || return 1
  actual=$(rish_fw_port_intervals normalize "$current") || return 1
  [[ "$actual" == "$expected" ]]
}

rish_fw_endpoint_change() (
  local kind="$1" value="$2" action="$3" mode present runtime_present permanent_present inverse result ports_snapshot ports_expected runtime_snapshot runtime_expected runtime_after
  local services message
  [[ "$kind" == port || "$kind" == service ]] && [[ "$action" == add || "$action" == remove ]] || return 2
  rish_fw_active || return 1
  if [[ "$kind" == port ]]; then
    if [[ "$action" == add ]]; then
      rish_fw_port_parts "$value" >/dev/null || return 1
    else
      rish_fw_port_guard "$value" || return 1
    fi
  else
    [[ "$value" =~ ^[A-Za-z0-9_.-]+$ ]] || { rish_fw_error "${MSG[firewall.endpoint.service_invalid]}"; return 1; }
    services=$(rish_fw_cmd --get-services) || { rish_fw_error "${MSG[firewall.endpoint.services_failed]}"; return 1; }
    tr ' ' '\n' <<<"$services" | grep -Fxq -- "$value" || { rish_fw_error "${MSG[firewall.endpoint.service_missing]}" "$value"; return 1; }
    [[ "$action" != remove ]] || rish_fw_service_guard "$value" || return 1
  fi
  rish_fw_lock || return 1
  for mode in permanent runtime; do
    local -a flag=()
    [[ "$mode" == permanent ]] && flag=(--permanent)
    rish_fw_cmd "${flag[@]}" --zone="$RISH_FW_ZONE" "--query-${kind}=${value}" >/dev/null 2>&1
    present=$?
    [[ "$present" == 0 || "$present" == 1 ]] || {
      rish_fw_error "${MSG[firewall.endpoint.query_failed]}" "$value" "$RISH_FW_ZONE"; return 1;
    }
    if [[ "$mode" == permanent ]]; then permanent_present=$present; else runtime_present=$present; fi
  done
  [[ "$permanent_present" == "$runtime_present" ]] || {
    rish_fw_error "${MSG[firewall.endpoint.mismatch]}"; return 1;
  }
  [[ "$action" != add || "$runtime_present" != 0 ]] || { printf '%s\n' "${MSG[firewall.endpoint.already_open]}"; return 0; }
  [[ "$action" != remove || "$runtime_present" != 1 ]] || { printf '%s\n' "${MSG[firewall.endpoint.already_closed]}"; return 0; }
  if [[ "$kind" == port ]]; then
    ports_snapshot=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-ports) || {
      rish_fw_error "${MSG[firewall.endpoint.ports_failed]}" "$RISH_FW_ZONE"; return 1;
    }
    ports_expected=$(rish_fw_port_intervals normalize "$ports_snapshot") || return 1
    runtime_snapshot=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --list-ports) || {
      rish_fw_error "${MSG[firewall.endpoint.ports_failed]}" "$RISH_FW_ZONE"; return 1;
    }
    runtime_expected=$(rish_fw_port_intervals normalize "$runtime_snapshot") || return 1
    if [[ "$runtime_expected" != "$ports_expected" ]]; then
      rish_fw_error "${MSG[firewall.endpoint.ports_mismatch]}"
      return 1
    fi
  fi
  inverse=remove; [[ "$action" == remove ]] && inverse=add
  result=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" "--${action}-${kind}=${value}" 2>&1)
  if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
    [[ -z "$result" ]] || printf '%s\n' "$result" >&2
    rish_fw_error "${MSG[firewall.endpoint.save_failed]}" "$value" "$RISH_FW_ZONE"
    return 1
  fi
  result=$(rish_fw_cmd --zone="$RISH_FW_ZONE" "--${action}-${kind}=${value}" 2>&1)
  if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
    [[ -z "$result" ]] || printf '%s\n' "$result" >&2
    if [[ "$kind" == port ]]; then
      if rish_fw_restore_ports "$ports_snapshot"; then
        printf '%s\n' "${MSG[firewall.endpoint.restored]}"
      else
        rish_fw_error "${MSG[firewall.endpoint.restore_failed]}" "$RISH_FW_ZONE"
      fi
      if ! runtime_after=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --list-ports) ||
          ! runtime_after=$(rish_fw_port_intervals normalize "$runtime_after") ||
          [[ "$runtime_after" != "$runtime_expected" ]]; then
        rish_fw_error "${MSG[firewall.endpoint.runtime_unconfirmed]}" "$RISH_FW_ZONE"
      fi
    else
      rish_fw_quiet --permanent --zone="$RISH_FW_ZONE" "--${inverse}-${kind}=${value}" || rish_fw_error "${MSG[firewall.endpoint.service_restore_failed]}"
    fi
    rish_fw_error "${MSG[firewall.endpoint.incomplete]}"; return 1
  fi
  case "$kind:$action" in
    port:add) message="${MSG[firewall.endpoint.port_open]}" ;;
    port:remove) message="${MSG[firewall.endpoint.port_closed]}" ;;
    service:add) message="${MSG[firewall.endpoint.service_open]}" ;;
    service:remove) message="${MSG[firewall.endpoint.service_closed]}" ;;
  esac
  printf -- "$message\n" "$RISH_FW_GREEN$RISH_FW_ZONE$RISH_FW_RESET" "$RISH_FW_GREEN$value$RISH_FW_RESET"
)

rish_fw_port_change() { rish_fw_endpoint_change port "$1" "$2"; }
rish_fw_service_change() { rish_fw_endpoint_change service "$1" "$2"; }

rish_fw_status() {
  rish_fw_header
  printf '\n%s\n' "${MSG[firewall.status.zones]}"
  rish_fw_cmd --get-active-zones || return 1
  [[ -n "$RISH_FW_ZONE" ]] || return 0
  printf '\n%s\n' "${MSG[firewall.status.runtime]}"
  if [[ "$RISH_FW_HEADER_INFO_RC" == 0 ]]; then printf '%s\n' "$RISH_FW_HEADER_INFO";
  else rish_fw_cmd --zone="$RISH_FW_ZONE" --list-all || return 1; fi
  printf '\n%s\n' "${MSG[firewall.status.permanent]}"
  rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-all
}

rish_fw_show_blocks() (
  local work
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  rish_fw_collect_blocks "$work" || return 1
  rish_fw_table_page "$work" all "" all 0 145 || return 1
  printf '%s\n' "$RISH_FW_TABLE_HEADER" "${RISH_FW_TABLE_LABELS[@]}"
  printf '%s: %s · %s: %s\n' "${MSG[common.entries]}" "$RISH_FW_TABLE_TOTAL" "${MSG[common.pages]}" "$RISH_FW_TABLE_PAGES"
)

rish_fw_duration() {
  local mode="${1:-}" choice=0 default=1 value seconds
  local -a options=(
    "${MSG[firewall.duration.minutes15]}" "${MSG[firewall.duration.hour1]}"
    "${MSG[firewall.duration.hours24]}" "${MSG[firewall.duration.custom]}"
  )
  if [[ "$mode" != monitor ]]; then
    [[ "$mode" == extend ]] || options+=("${MSG[firewall.duration.permanent]}")
    default=${#options[@]}
  fi
  options+=("${MSG[common.cancel]}")
  vertical_menu current 2 0 38 "default=$default" "${options[@]}" || choice=$?
  case "$choice" in
    0) RISH_FW_DURATION=900 ;;
    1) RISH_FW_DURATION=3600 ;;
    2) RISH_FW_DURATION=86400 ;;
    3)
      while true; do
        read -r -p "${MSG[firewall.duration.prompt]}" value || return 1
        [[ -n "$value" && "$value" != $'\e' ]] || return 1
        if [[ "$value" =~ ^([0-9]{1,8})([smhd])?$ ]]; then
          seconds=$((10#${BASH_REMATCH[1]}))
          case "${BASH_REMATCH[2]:-s}" in
            m) seconds=$((seconds * 60)) ;;
            h) seconds=$((seconds * 3600)) ;;
            d) seconds=$((seconds * 86400)) ;;
          esac
          if ((seconds > 0 && seconds <= 31536000)); then
            RISH_FW_DURATION="$seconds"
            return 0
          fi
        fi
        rish_fw_error "${MSG[firewall.duration.invalid]}"
      done
      ;;
    4)
      [[ "$mode" != monitor && "$mode" != extend ]] || return 1
      RISH_FW_DURATION=permanent
      ;;
    *) return 1 ;;
  esac
}

rish_fw_promote() (
  local net family work
  net=$(rish_fw_network "$1") || return 1
  rish_fw_active && rish_fw_lock || return 1
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  family=$(rish_fw_family "$net")
  rish_fw_current_entries "$family" permanent >"${work}/desired" || return 1
  printf '%s\n' "$net" >>"${work}/desired"
  if rish_fw_permanent_apply "$family" "${work}/desired"; then
    if rish_fw_read_ledger | awk -F '\t' -v n="$net" -v z="$RISH_FW_ZONE" '$1==n && $2==z { found=1 } END { exit !found }'; then
      rish_fw_temporary_remove "$net" || return 1
    fi
  else
    rish_fw_error "${MSG[firewall.row.promote_failed]}"
    return 1
  fi
)

# Named-list storage and independent firewalld sets. No automatic migrations.
rish_fw_list_id_valid() { [[ "$1" =~ ^[a-z][a-z0-9_-]{0,15}$ ]]; }

rish_fw_list_meta_json() {
  python3 - "$1" "$2" "${3:-}" <<'PY'
import json, re, sys, unicodedata
ident, name, description = sys.argv[1:]
if any(c in '\u2028\u2029' for c in name + description):
    sys.exit(1)
name, description = name.strip(), description.strip()
if not re.fullmatch(r'[a-z][a-z0-9_-]{0,15}', ident) or not name or len(name) > 80 or len(description) > 500:
    sys.exit(1)
if any(unicodedata.category(c).startswith('C') for c in name + description):
    sys.exit(1)
print(json.dumps({'version': 1, 'id': ident, 'name': name, 'description': description}, ensure_ascii=False))
PY
}

rish_fw_list_meta() {
  local id="$1" directory file
  rish_fw_list_id_valid "$id" && rish_fw_paths || return 1
  directory="$RISH_FW_LIST_DIR/$id"; file="$directory/metadata.json"
  rish_fw_secure_path "$directory" || return 1
  if [[ "$id" == manual && ! -e "$file" && ! -L "$file" ]]; then
    printf 'manual\t%s\t%s\n' "${MSG[firewall.list.manual]}" "${MSG[firewall.list.manual_description]}"
    return 0
  fi
  [[ -d "$directory" && ! -L "$directory" && -f "$file" && ! -L "$file" ]] || return 1
  [[ $(stat -c %a -- "$directory") == 700 && $(stat -c %a -- "$file") == 600 ]] || return 1
  rish_fw_secure_path "$file" || return 1
  python3 - "$id" "$file" <<'PY'
import json, sys, unicodedata
try:
    with open(sys.argv[2], encoding='utf-8') as handle:
        item = json.load(handle)
    if not isinstance(item, dict) or type(item.get('version')) is not int or item['version'] != 1 or item.get('id') != sys.argv[1]:
        raise ValueError()
    name, description = item.get('name'), item.get('description')
    if not isinstance(name, str) or not name.strip() or not isinstance(description, str) or len(name) > 80 or len(description) > 500:
        raise ValueError()
    if any(unicodedata.category(c).startswith('C') or c in '\u2028\u2029' for c in name + description):
        raise ValueError()
    print('\t'.join((sys.argv[1], name, description)))
except (ValueError, OSError, UnicodeError):
    sys.exit(1)
PY
}

rish_fw_list_metadata() {
  local directory id
  rish_fw_paths && rish_fw_secure_path "$RISH_FW_LIST_DIR" || return 1
  rish_fw_list_meta manual || return 1
  [[ -d "$RISH_FW_LIST_DIR" ]] || return 0
  for directory in "$RISH_FW_LIST_DIR"/*; do
    id="${directory##*/}"
    rish_fw_list_id_valid "$id" || continue
    [[ "$id" != manual ]] || continue
    [[ ! -L "$directory" ]] || { rish_fw_error "${MSG[firewall.list.symlink]}" "$directory"; return 1; }
    [[ -d "$directory" ]] || continue
    rish_fw_list_meta "$id" || { rish_fw_error "${MSG[firewall.list.damaged]}" "$id"; return 1; }
  done
  return 0
}

rish_fw_list_ids() {
  local metadata id rest
  metadata=$(rish_fw_list_metadata) || return 1
  while IFS=$'\t' read -r id rest; do printf '%s\n' "$id"; done <<<"$metadata"
}

rish_fw_list_create() (
  local id="$1" name="$2" description="${3:-}" directory work family mode names set_name failed=0
  local RISH_FW_LIST_ID="$id"
  rish_fw_list_id_valid "$id" && [[ "$id" != manual ]] || return 1
  rish_fw_lock || return 1
  directory="$RISH_FW_LIST_DIR/$id"
  rish_fw_secure_path "$directory" && [[ ! -e "$directory" && ! -L "$directory" ]] || return 1
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  rish_fw_list_meta_json "$id" "$name" "$description" >"$work" || { rish_fw_error "${MSG[firewall.set.invalid_meta]}"; return 1; }
  for mode in runtime permanent; do
    local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
    names=$(rish_fw_cmd "${flag[@]}" --get-ipsets) || return 1
    for family in 4 6; do
      set_name=$(rish_fw_set_name "$family") || return 1
      if tr ' ' '\n' <<<"$names" | grep -Fxq -- "$set_name"; then
        rish_fw_error "${MSG[firewall.set.name_taken]}" "$set_name"
        return 1
      fi
    done
  done
  umask 077
  install -d -m 700 -- "$RISH_FW_LIST_DIR" || return 1
  mkdir -m 700 -- "$directory" || return 1
  : >"$directory/ipv4.txt" && : >"$directory/ipv6.txt" &&
    rish_fw_atomic_file "$work" "$directory/metadata.json" || failed=1
  if [[ "$failed" != 0 ]]; then
    rm -f -- "$directory/ipv4.txt" "$directory/ipv6.txt" "$directory/metadata.json"
    rmdir -- "$directory" 2>/dev/null || true
    return 1
  fi
)

rish_fw_list_rename() (
  local id="$1" name="$2" description="${3:-}" directory work
  rish_fw_list_meta "$id" >/dev/null && rish_fw_lock || return 1
  rish_fw_list_meta "$id" >/dev/null || return 1
  directory="$RISH_FW_LIST_DIR/$id"
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  rish_fw_list_meta_json "$id" "$name" "$description" >"$work" || { rish_fw_error "${MSG[firewall.set.invalid_meta]}"; return 1; }
  rish_fw_secure_path "$directory" && install -d -m 700 -- "$directory" || return 1
  rish_fw_atomic_file "$work" "$directory/metadata.json"
)

# One operation-local snapshot replaces per-list/per-family/per-zone queries.
# Optional raw files let deletion reuse the zones already read for references.
# With a selected zone, read only its rich rules in each configuration.
rish_fw_zone_snapshot() (
  local output="$1" runtime="${2:-}" permanent="${3:-}" selected_zone="${4:-}" work
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  if [[ -z "$runtime" && -z "$permanent" ]]; then
    runtime="$work/runtime"; permanent="$work/permanent"
    if [[ -n "$selected_zone" ]]; then
      rish_fw_cmd --zone="$selected_zone" --list-rich-rules >"$runtime" &&
        rish_fw_cmd --permanent --zone="$selected_zone" --list-rich-rules >"$permanent" || return 1
    else
      rish_fw_cmd --list-all-zones >"$runtime" &&
        rish_fw_cmd --permanent --list-all-zones >"$permanent" || return 1
    fi
  fi
  [[ -f "$runtime" && -r "$runtime" && -f "$permanent" && -r "$permanent" ]] || return 1
  python3 - "$runtime" "$permanent" "$selected_zone" "${MSG[firewall.snapshot.zones_failed]}" \
    "${MSG[firewall.snapshot.invalid_zones]}" "${MSG[firewall.snapshot.duplicate_zone]}" \
    "${MSG[firewall.snapshot.rule_without_zone]}" "${MSG[firewall.snapshot.invalid_rules]}" \
    "${MSG[firewall.snapshot.no_zones]}" >"$output" <<'PYZONE'
import re, shlex, sys
runtime, permanent, selected_zone, zones_failed, invalid_zones, duplicate_zone, rule_without_zone, invalid_rules, no_zones = sys.argv[1:]
try:
    for mode, path in (('runtime', runtime), ('permanent', permanent)):
        zone = selected_zone or None
        zones = {zone: set()} if zone else {}
        with open(path, encoding='utf-8') as handle:
            for line in handle:
                line = line.rstrip('\n')
                if not line.strip():
                    continue
                if not selected_zone and not line[0].isspace():
                    match = re.fullmatch(r'([A-Za-z0-9_.-]+)(?: \(([^)]+)\))?', line)
                    if not match or match[2] and any(marker.strip() not in ('default', 'active') for marker in match[2].split(',')):
                        raise ValueError(invalid_zones)
                    zone = match[1]
                    if zone in zones:
                        raise ValueError(duplicate_zone)
                    zones[zone] = set()
                elif zone is None:
                    raise ValueError(rule_without_zone)
                elif line.strip().startswith('rule '):
                    tokens = shlex.split(line.strip())
                    names = [token[6:] for token in tokens if token.startswith('ipset=')]
                    if len(names) != 1:
                        continue
                    match = re.fullmatch(r'rish_([a-z][a-z0-9_-]{0,15})_ipv([46])', names[0])
                    if not match:
                        continue
                    family = match[2]
                    expected = ['rule', 'priority=-100', 'family=ipv' + family, 'source', 'ipset=' + names[0], 'drop']
                    if sorted(tokens) == sorted(expected):
                        zones[zone].add((family, names[0]))
                elif selected_zone:
                    raise ValueError(invalid_rules)
        if not zones:
            raise ValueError(no_zones)
        for zone, gates in sorted(zones.items()):
            print('\t'.join((mode, zone, '-', '-')))
            for family, name in sorted(gates):
                print('\t'.join((mode, zone, family, name)))
except (OSError, UnicodeError, ValueError) as error:
    print(zones_failed % error, file=sys.stderr)
    sys.exit(1)
PYZONE
)

rish_fw_snapshot_zones() {
  local snapshot="$1" id="$2" mode="$3" wanted="${4:-all}" row_mode zone family set_name
  local -A seen=()
  [[ -r "$snapshot" && ( "$mode" == runtime || "$mode" == permanent ) && ( "$wanted" == all || "$wanted" == 4 || "$wanted" == 6 ) ]] || return 1
  while IFS=$'\t' read -r row_mode zone family set_name; do
    [[ "$row_mode" == "$mode" && "$family" != - && ( "$wanted" == all || "$family" == "$wanted" ) && "$set_name" == "rish_${id}_ipv${family}" ]] || continue
    if [[ -z "${seen[$zone]:-}" ]]; then printf '%s\n' "$zone"; seen[$zone]=1; fi
  done <"$snapshot"
}

# Return codes match --query-rich-rule: 0 present, 1 absent, 2 invalid zone/read.
rish_fw_snapshot_gate() {
  local snapshot="$1" id="$2" mode="$3" wanted_zone="$4" wanted_family="$5" row_mode zone family set_name found_zone=0
  [[ -r "$snapshot" ]] || return 2
  while IFS=$'\t' read -r row_mode zone family set_name; do
    [[ "$row_mode" == "$mode" && "$zone" == "$wanted_zone" ]] || continue
    found_zone=1
    [[ "$family" != "$wanted_family" || "$set_name" != "rish_${id}_ipv${wanted_family}" ]] || return 0
  done <"$snapshot"
  [[ "$found_zone" == 1 ]] || return 2
  return 1
}

rish_fw_list_zones() (
  local id="$1" mode="$2" wanted="${3:-all}" work
  rish_fw_list_meta "$id" >/dev/null || return 1
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  rish_fw_zone_snapshot "$work" && rish_fw_snapshot_zones "$work" "$id" "$mode" "$wanted"
)

rish_fw_list_gate_rollback() {
  local file="$1" mode action rule result failed=0 inverse i
  shift
  local -a operations=("$@")
  if [[ -n "$file" ]]; then
    mapfile -t operations <"$file" || { rish_fw_error "${MSG[firewall.apply.rollback_log_failed]}"; return 1; }
  fi
  for ((i=${#operations[@]}-1; i>=0; i--)); do
    IFS=$'\t' read -r mode action rule <<<"${operations[$i]}"
    [[ -n "$mode" ]] || continue
    local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
    inverse=remove; [[ "$action" != remove ]] || inverse=add
    result=$(rish_fw_cmd "${flag[@]}" --zone="$RISH_FW_ZONE" "--${inverse}-rich-rule=$rule" 2>&1)
    if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
      printf '%s\n' "$result" >&2; failed=1
    fi
  done
  return "$failed"
}

rish_fw_list_toggle() (
  local id="$1" zone="$2" action="$3" family mode info state rule query_rc result work failed=0 expected runtime_state permanent_state path rollback_failed=0
  local RISH_FW_LIST_ID="$id" RISH_FW_ZONE="$zone"
  local -a needed=() missing=() applied_ops=()
  local -A states=()
  [[ "$action" == add || "$action" == remove ]] || return 1
  rish_fw_list_meta "$id" >/dev/null && rish_fw_active && rish_fw_lock || return 1
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  : >"$work/before" || return 1
  if [[ "$action" == add ]]; then
    for family in 4 6; do
      for mode in runtime permanent; do
        info=$(rish_fw_ipset_info "$family" "$mode"); state=$?
        [[ "$state" == 0 || "$state" == 1 ]] || return 1
        states["${family}-${mode}"]="$state"
        : >"$work/$mode.raw" || return 1
        if [[ "$state" == 0 ]]; then
          rish_fw_entries_from_info "$family" "$info" >"$work/$mode.raw" || return 1
        fi
        rish_fw_normalize "$work/$mode.raw" "$work/$mode" preserve || return 1
      done
      runtime_state=${states["${family}-runtime"]}; permanent_state=${states["${family}-permanent"]}
      [[ "$runtime_state" == "$permanent_state" ]] || { rish_fw_error "${MSG[firewall.apply.enable_missing]}"; return 1; }
      cmp -s "$work/runtime" "$work/permanent" || { rish_fw_error "${MSG[firewall.apply.enable_differs]}"; return 1; }
      cp -- "$work/runtime" "$work/guard$family" || return 1
      path=$(rish_fw_list_path "$family") || return 1
      rish_fw_secure_path "$path" || return 1
      if [[ "$runtime_state" == 0 || -s "$path" ]]; then
        needed+=("$family")
        [[ "$runtime_state" != 1 ]] || missing+=("$family")
      fi
    done
    if ((${#needed[@]} == 0)); then
      [[ "$id" != manual ]] || return 0
      rish_fw_error "${MSG[firewall.set.empty]}"
      return 1
    fi
    # Existing sets were read and validated above. Only new sets need preparation.
    if ((${#missing[@]} > 0)); then
      rish_fw_ensure_ipsets "${missing[@]}" || return 1
      for family in "${missing[@]}"; do
        for mode in runtime permanent; do
          rish_fw_current_entries "$family" "$mode" >"$work/$mode.raw" &&
            rish_fw_normalize "$work/$mode.raw" "$work/$mode" preserve || return 1
        done
        cmp -s "$work/runtime" "$work/permanent" || { rish_fw_error "${MSG[firewall.apply.enable_differs]}"; return 1; }
        cp -- "$work/runtime" "$work/guard$family" || return 1
      done
    fi
  fi
  rish_fw_zone_snapshot "$work/zones-before" || return 1
  for family in 4 6; do
    if [[ "$action" == add && " ${needed[*]} " != *" $family "* ]]; then continue; fi
    rule=$(rish_fw_set_rule "$family") || return 1
    for mode in permanent runtime; do
      rish_fw_snapshot_gate "$work/zones-before" "$id" "$mode" "$zone" "$family"; query_rc=$?
      [[ "$query_rc" == 0 || "$query_rc" == 1 ]] || return 1
      printf '%s\t%s\t%s\n' "$mode" "$query_rc" "$rule" >>"$work/before" || return 1
    done
  done
  if [[ "$action" == add ]]; then
    for family in "${needed[@]}"; do
      rule=$(rish_fw_set_rule "$family") || return 1
      if grep -Fq -- $'\t1\t'"$rule" "$work/before"; then
        rish_fw_ssh_guard_file "$work/guard$family" && rish_fw_whitelist_guard_file "$work/guard$family" || return 1
      fi
    done
  fi
  while IFS=$'\t' read -r mode query_rc rule; do
    [[ "$action:$query_rc" != add:0 && "$action:$query_rc" != remove:1 ]] || continue
    local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
    result=$(rish_fw_cmd "${flag[@]}" --zone="$zone" "--${action}-rich-rule=$rule" 2>&1)
    if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then
      printf '%s\n' "$result" >&2; failed=1; break
    fi
    applied_ops+=("$mode"$'\t'"$action"$'\t'"$rule")
  done <"$work/before"
  ((${#applied_ops[@]} > 0 || failed != 0)) || return 0
  if [[ "$failed" == 0 ]]; then
    rish_fw_zone_snapshot "$work/zones-after" || failed=1
    expected=0; [[ "$action" != remove ]] || expected=1
    while IFS=$'\t' read -r mode query_rc rule; do
      family=6; [[ "$rule" != *'family="ipv4"'* ]] || family=4
      rish_fw_snapshot_gate "$work/zones-after" "$id" "$mode" "$zone" "$family"
      [[ $? == "$expected" ]] || failed=1
    done <"$work/before"
  fi
  if [[ "$failed" != 0 ]]; then
    rish_fw_list_gate_rollback "" "${applied_ops[@]}" || rollback_failed=1
    rish_fw_zone_snapshot "$work/zones-rollback" || rollback_failed=1
    while IFS=$'\t' read -r mode expected rule; do
      family=6; [[ "$rule" != *'family="ipv4"'* ]] || family=4
      rish_fw_snapshot_gate "$work/zones-rollback" "$id" "$mode" "$zone" "$family"
      [[ $? == "$expected" ]] || rollback_failed=1
    done <"$work/before"
    ((rollback_failed == 0)) || rish_fw_error "${MSG[firewall.apply.rules_rollback_failed]}" "$zone"
    return 1
  fi
)

rish_fw_list_restore_files() {
  local work="$1" family path failed=0
  for family in 4 6; do
    path=$(rish_fw_list_path "$family") || return 1
    if [[ -f "$work/file$family" ]]; then
      rish_fw_atomic_file "$work/file$family" "$path" && cmp -s "$work/file$family" "$path" || failed=1
    else
      rish_fw_secure_path "$path" && [[ ! -e "$path" || -f "$path" && ! -L "$path" ]] && rm -f -- "$path" || failed=1
    fi
  done
  return "$failed"
}

rish_fw_list_restore_added_gates() (
  local file="$1" zone mode family expected rule state result failed=0 work changed=0
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_zone_snapshot "$work/zones" || return 1
  while IFS=$'\t' read -r zone mode family expected rule; do
    rish_fw_snapshot_gate "$work/zones" "$RISH_FW_LIST_ID" "$mode" "$zone" "$family"; state=$?
    [[ "$state" == 0 || "$state" == 1 ]] || { failed=1; continue; }
    if [[ "$expected" == 1 && "$state" == 0 ]]; then
      local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
      result=$(rish_fw_cmd "${flag[@]}" --zone="$zone" --remove-rich-rule="$rule" 2>&1)
      if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then printf '%s\n' "$result" >&2; failed=1; fi
      changed=1
    fi
  done <"$file"
  if [[ "$changed" == 1 ]]; then rish_fw_zone_snapshot "$work/zones" || return 1; fi
  while IFS=$'\t' read -r zone mode family expected rule; do
    rish_fw_snapshot_gate "$work/zones" "$RISH_FW_LIST_ID" "$mode" "$zone" "$family"; state=$?
    [[ "$state" == "$expected" ]] || failed=1
  done <"$file"
  return "$failed"
)

rish_fw_list_apply_internal() (
  local id="$1" source_file="$2" operation="$3" zone="${4:-${RISH_FW_ZONE:-}}" normalize_mode="${5:-collapse}" family mode work path enabled_zone state info rule query_rc expected failed=0 rollback_failed=0 gates_changed=0
  local RISH_FW_LIST_ID="$id" RISH_FW_ATTACH_GATE=0 RISH_FW_ZONE="$zone"
  local -a missing=()
  local -A states=()
  [[ "$operation" == add || "$operation" == replace ]] && [[ "$normalize_mode" == preserve || "$normalize_mode" == collapse ]] || return 1
  rish_fw_list_meta "$id" >/dev/null && [[ -f "$source_file" && -r "$source_file" ]] || return 1
  [[ -n "$RISH_FW_ZONE" ]] || RISH_FW_ZONE=$(rish_fw_cmd --get-default-zone) || return 1
  rish_fw_active && rish_fw_lock || return 1
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_normalize "$source_file" "$work/unfiltered" "$normalize_mode" &&
    rish_fw_whitelist_filter "$work/unfiltered" "$work/input" || return 1
  rish_fw_zone_snapshot "$work/zones-before" || return 1
  : >"$work/gates-before"; : >"$work/enabled-zones"
  for family in 4 6; do
    for mode in runtime permanent; do
      info=$(rish_fw_ipset_info "$family" "$mode"); state=$?
      [[ "$state" == 0 || "$state" == 1 ]] || return 1
      states["${family}-${mode}"]="$state"
      : >"$work/$mode$family.raw" || return 1
      if [[ "$state" == 0 ]]; then
        rish_fw_entries_from_info "$family" "$info" >"$work/$mode$family.raw" || return 1
      fi
      rish_fw_normalize "$work/$mode$family.raw" "$work/$mode$family" preserve || return 1
      rish_fw_snapshot_zones "$work/zones-before" "$id" "$mode" "$family" >"$work/zones-$family-$mode" || return 1
    done
    [[ "${states["${family}-runtime"]}" == "${states["${family}-permanent"]}" ]] || { rish_fw_error "${MSG[firewall.apply.missing_copy]}" "$family"; return 1; }
    cmp -s "$work/runtime$family" "$work/permanent$family" || { rish_fw_error "${MSG[firewall.apply.lists_differ]}" "$family"; return 1; }
    cmp -s "$work/zones-$family-runtime" "$work/zones-$family-permanent" || { rish_fw_error "${MSG[firewall.apply.zones_differ]}" "$family"; return 1; }
    cat "$work/zones-$family-runtime" >>"$work/enabled-zones" || return 1
    path=$(rish_fw_list_path "$family") || return 1
    rish_fw_secure_path "$path" || return 1
    if [[ -e "$path" ]]; then [[ -f "$path" && ! -L "$path" ]] && cp -- "$path" "$work/file$family" || return 1; fi
    if [[ "$family" == 4 ]]; then grep -v ':' "$work/input" >"$work/all$family" || true; else grep ':' "$work/input" >"$work/all$family" || true; fi
    [[ "$operation" != add ]] || cat "$work/permanent$family" >>"$work/all$family"
    rish_fw_normalize "$work/all$family" "$work/unfiltered$family" "$normalize_mode" &&
      rish_fw_whitelist_filter "$work/unfiltered$family" "$work/new$family" || return 1
    LC_ALL=C sort "$work/permanent$family" >"$work/old-sort" || return 1
    LC_ALL=C sort "$work/new$family" >"$work/new-sort" || return 1
    LC_ALL=C comm -13 "$work/old-sort" "$work/new-sort" >"$work/add$family" || return 1
    if [[ "${states["${family}-runtime"]}" == 1 && -s "$work/new$family" ]]; then missing+=("$family"); fi
  done
  rish_fw_ssh_guard_file "$work/add4" "$work/add6" || return 1
  LC_ALL=C sort -u "$work/enabled-zones" >"$work/enabled-sorted" || return 1
  # A legacy split between nonempty IPv4/IPv6 coverage must not silently widen it.
  for family in 4 6; do
    [[ -s "$work/permanent$family" ]] || continue
    while IFS= read -r enabled_zone; do
      grep -Fxq -- "$enabled_zone" "$work/zones-$family-runtime" || { rish_fw_error "${MSG[firewall.apply.family_zones_differ]}"; return 1; }
    done <"$work/enabled-sorted"
  done
  while IFS= read -r enabled_zone; do
    for mode in permanent runtime; do
      for family in 4 6; do
        rule=$(rish_fw_set_rule "$family") || return 1
        query_rc=1
        grep -Fxq -- "$enabled_zone" "$work/zones-$family-$mode" && query_rc=0
        printf '%s\t%s\t%s\t%s\t%s\n' "$enabled_zone" "$mode" "$family" "$query_rc" "$rule" >>"$work/gates-before" || return 1
      done
    done
  done <"$work/enabled-sorted"
  # Prepare missing families before the first address/file change. Existing
  # families were validated above and permanent_apply reads them again itself.
  if ((${#missing[@]} > 0)); then
    rish_fw_ensure_ipsets "${missing[@]}" || return 1
    rish_fw_zone_snapshot "$work/zones-prepared" && cmp -s "$work/zones-before" "$work/zones-prepared" || { rish_fw_error "${MSG[firewall.apply.zones_changed]}"; return 1; }
  fi
  for family in 4 6; do
    if ((${#missing[@]} == 0)) && cmp -s "$work/new$family" "$work/permanent$family"; then
      # Initial entries are already validated and equal in both configurations.
      # A preparation/reload confirmation above always keeps the fresh-read path.
      path=$(rish_fw_list_path "$family") || { failed=1; break; }
      if ! { : >"$work/undo$family" && rish_fw_atomic_file "$work/new$family" "$path"; }; then failed=1; break; fi
      if [[ -s "$work/new$family" ]]; then
        printf -- "${MSG[firewall.apply.saved]}\n" "$RISH_FW_GREEN$id$RISH_FW_RESET" "$family"
      fi
    elif ! rish_fw_permanent_apply "$family" "$work/new$family" "$normalize_mode" "$work/undo$family"; then failed=1; break; fi
  done
  if [[ "$failed" == 0 ]]; then
    # Existing gates do not need a second full list_toggle. Only a newly
    # populated family may need its gate added in already enabled zones.
    while IFS=$'\t' read -r enabled_zone mode family query_rc rule; do
      [[ "$query_rc" == 1 && -s "$work/new$family" ]] || continue
      local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
      info=$(rish_fw_cmd "${flag[@]}" --zone="$enabled_zone" --add-rich-rule="$rule" 2>&1)
      if [[ $? != 0 || "$info" == *ALREADY_ENABLED* || "$info" == *NOT_ENABLED* ]]; then printf '%s\n' "$info" >&2; failed=1; break; fi
      gates_changed=1
    done <"$work/gates-before"
    if [[ "$failed" == 0 && "$gates_changed" == 1 ]]; then
      rish_fw_zone_snapshot "$work/zones-after" || failed=1
      while IFS=$'\t' read -r enabled_zone mode family expected rule; do
        [[ -s "$work/new$family" ]] || continue
        rish_fw_snapshot_gate "$work/zones-after" "$id" "$mode" "$enabled_zone" "$family" || failed=1
      done <"$work/gates-before"
    fi
  fi
  if [[ "$failed" != 0 ]]; then
    rish_fw_list_restore_added_gates "$work/gates-before" || rollback_failed=1
    for family in 6 4; do
      if [[ -f "$work/undo$family" ]]; then
        RISH_FW_OPERATION_SET=$(rish_fw_set_name "$family")
        rish_fw_rollback_ops "$work/undo$family" || rollback_failed=1
      fi
    done
    rish_fw_list_restore_files "$work" || rollback_failed=1
    for family in 4 6; do
      for mode in runtime permanent; do
        rish_fw_current_entries "$family" "$mode" >"$work/verify.raw" &&
          rish_fw_normalize "$work/verify.raw" "$work/verify" preserve &&
          cmp -s "$work/$mode$family" "$work/verify" || rollback_failed=1
      done
    done
    ((rollback_failed == 0)) || rish_fw_error "${MSG[firewall.apply.rollback_failed]}"
    return 1
  fi
)

rish_fw_list_apply_file() { rish_fw_list_apply_internal "$1" "$2" "$3" "${4:-${RISH_FW_ZONE:-}}" collapse; }

rish_fw_list_remove_entry() (
  local id="$1" net family work found=0
  local RISH_FW_LIST_ID="$id"
  rish_fw_list_meta "$id" >/dev/null && rish_fw_lock || return 1
  net=$(rish_fw_network "$2") || return 1
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  : >"$work/desired"
  for family in 4 6; do
    rish_fw_current_entries "$family" permanent >"$work/raw" && rish_fw_normalize "$work/raw" "$work/current" preserve || return 1
    if grep -Fxq -- "$net" "$work/current"; then found=1; fi
    grep -Fxv -- "$net" "$work/current" >>"$work/desired" || true
  done
  [[ "$found" == 1 ]] || { rish_fw_error "${MSG[firewall.manage.entry_missing]}"; return 1; }
  rish_fw_list_apply_internal "$id" "$work/desired" replace "${RISH_FW_ZONE:-}" preserve
)

# Native deletion does not reject foreign references. Inspect all supported
# configurations before removing anything; only our exact zone gates are exempt.
rish_fw_list_delete_references() {
  local work="$1" mode help name4 name6
  name4=$(rish_fw_set_name 4); name6=$(rish_fw_set_name 6)
  help=$(LC_ALL=C rish_fw_cmd --help) || return 1
  for mode in runtime permanent; do
    local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
    rish_fw_cmd "${flag[@]}" --list-all-zones >"$work/refs-$mode-zones" || return 1
    : >"$work/refs-$mode-other"
    if grep -Eq '^[[:space:]]*--list-all-policies([[:space:]]|$)' <<<"$help"; then
      rish_fw_cmd "${flag[@]}" --list-all-policies >>"$work/refs-$mode-other" || return 1
    fi
    rish_fw_cmd "${flag[@]}" --direct --get-all-rules >>"$work/refs-$mode-other" || return 1
    rish_fw_cmd "${flag[@]}" --direct --get-all-passthroughs >>"$work/refs-$mode-other" || return 1
  done
  python3 - "$work" "$name4" "$name6" "${MSG[firewall.manage.in_use]}" "${MSG[firewall.manage.delete_cancelled]}" <<'PY'
import os, re, shlex, sys
directory, name4, name6, in_use, delete_cancelled = sys.argv[1:]
names = (name4, name6)
pattern = re.compile(r'(?<![A-Za-z0-9_-])(?:' + '|'.join(re.escape(n) for n in names) + r')(?![A-Za-z0-9_-])')
owned = [sorted(shlex.split('rule priority="-100" family="ipv%d" source ipset="%s" drop' % (family, name))) for family, name in ((4, name4), (6, name6))]
try:
    for mode in ('runtime', 'permanent'):
        for kind in ('zones', 'other'):
            with open(os.path.join(directory, 'refs-' + mode + '-' + kind), encoding='utf-8') as handle:
                for line in handle:
                    if not pattern.search(line):
                        continue
                    if kind == 'zones' and sorted(shlex.split(line.strip())) in owned:
                        continue
                    raise ValueError(in_use % line.strip())
except (ValueError, OSError, UnicodeError) as error:
    print(delete_cancelled % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_list_delete_verify() (
  local work="$1" family mode expected state zone rule info failed=0
  while IFS=$'\t' read -r family mode expected; do
    info=$(rish_fw_ipset_info "$family" "$mode"); state=$?
    [[ "$state" == "$expected" ]] || { failed=1; continue; }
    if [[ "$state" == 0 ]]; then
      rish_fw_entries_from_info "$family" "$info" >"$work/verify.raw" &&
        rish_fw_normalize "$work/verify.raw" "$work/verify" preserve &&
        cmp -s "$work/before-$family-$mode" "$work/verify" || failed=1
    fi
  done <"$work/exists"
  rish_fw_zone_snapshot "$work/zones-verify" || return 1
  while IFS=$'\t' read -r zone mode family expected rule; do
    rish_fw_snapshot_gate "$work/zones-verify" "$RISH_FW_LIST_ID" "$mode" "$zone" "$family"; state=$?
    [[ "$state" == "$expected" ]] || failed=1
  done <"$work/gates"
  return "$failed"
)

rish_fw_list_delete_restore() {
  local work="$1" need_reload="$2" family set_name state zone mode expected rule result failed=0
  for family in 4 6; do
    [[ -f "$work/set$family.xml" ]] || continue
    rish_fw_ipset_exists "$family" permanent; state=$?
    if [[ "$state" == 1 ]]; then
      set_name=$(rish_fw_set_name "$family")
      rish_fw_quiet --permanent --new-ipset-from-file="$work/set$family.xml" --name="$set_name" || failed=1
    elif [[ "$state" != 0 ]]; then failed=1; fi
    rish_fw_ipset_exists "$family" runtime; state=$?
    [[ "$state" != 1 ]] || need_reload=1
  done
  # Saved gates must exist before recovery reload can recreate runtime sets.
  for mode in permanent runtime; do
    if [[ "$mode" == runtime && "$need_reload" == 1 ]]; then
      if [[ "$failed" == 0 ]]; then
        rish_fw_quiet --check-config && rish_fw_quiet --reload || failed=1
      fi
    fi
    while IFS=$'\t' read -r zone original_mode family expected rule; do
      [[ "$original_mode" == "$mode" && "$expected" == 0 ]] || continue
      local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
      rish_fw_cmd "${flag[@]}" --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1; state=$?
      if [[ "$state" == 1 ]]; then
        result=$(rish_fw_cmd "${flag[@]}" --zone="$zone" --add-rich-rule="$rule" 2>&1)
        if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then printf '%s\n' "$result" >&2; failed=1; fi
      elif [[ "$state" != 0 ]]; then failed=1; fi
    done <"$work/gates"
  done
  rish_fw_quiet --check-config || failed=1
  rish_fw_list_delete_verify "$work" || failed=1
  return "$failed"
}

rish_fw_list_delete() (
  local id="$1" work directory family mode state set_name xml_path zone row_family rule query_rc result path archive="" info failed=0 reload_attempted=0 had_sets=0
  local RISH_FW_LIST_ID="$id"
  [[ "$id" != manual ]] || { rish_fw_error "${MSG[firewall.manage.manual_protected]}"; return 1; }
  rish_fw_list_meta "$id" >/dev/null && rish_fw_active && rish_fw_lock || return 1
  rish_fw_list_meta "$id" >/dev/null || return 1
  directory="$RISH_FW_LIST_DIR/$id"
  # Refuse unexpected/symlinked registry contents instead of deleting recursively.
  for path in "$directory"/* "$directory"/.[!.]* "$directory"/..?*; do
    [[ -e "$path" || -L "$path" ]] || continue
    case "${path##*/}" in metadata.json|ipv4.txt|ipv6.txt) ;; *) rish_fw_error "${MSG[firewall.manage.unexpected_files]}"; return 1;; esac
    [[ -f "$path" && ! -L "$path" ]] && rish_fw_secure_path "$path" || return 1
  done
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  : >"$work/exists"; : >"$work/gates"; : >"$work/ops"
  rish_fw_list_delete_references "$work" || return 1
  rish_fw_zone_snapshot "$work/zones-before" "$work/refs-runtime-zones" "$work/refs-permanent-zones" || return 1
  rish_fw_quiet --check-config || return 1
  rish_fw_reload_preview || return 1
  for family in 4 6; do
    for mode in runtime permanent; do
      info=$(rish_fw_ipset_info "$family" "$mode"); state=$?
      [[ "$state" == 0 || "$state" == 1 ]] || return 1
      printf '%s\t%s\t%s\n' "$family" "$mode" "$state" >>"$work/exists"
      if [[ "$state" == 0 ]]; then
        had_sets=1
        rish_fw_entries_from_info "$family" "$info" >"$work/before.raw" &&
          rish_fw_normalize "$work/before.raw" "$work/before-$family-$mode" preserve || return 1
        if [[ "$mode" == permanent ]]; then
          set_name=$(rish_fw_set_name "$family")
          xml_path=$(rish_fw_cmd --permanent --path-ipset="$set_name") || return 1
          [[ -f "$xml_path" && ! -L "$xml_path" ]] && rish_fw_secure_path "$xml_path" && cp -- "$xml_path" "$work/set$family.xml" || return 1
        fi
      fi
    done
  done
  while IFS=$'\t' read -r mode zone row_family set_name; do
    [[ "$row_family" == - ]] || continue
    for family in 4 6; do
      rule=$(rish_fw_set_rule "$family") || return 1
      rish_fw_snapshot_gate "$work/zones-before" "$id" "$mode" "$zone" "$family"; query_rc=$?
      [[ "$query_rc" == 0 || "$query_rc" == 1 ]] || return 1
      printf '%s\t%s\t%s\t%s\t%s\n' "$zone" "$mode" "$family" "$query_rc" "$rule" >>"$work/gates" || return 1
    done
  done <"$work/zones-before"
  # Recheck immediately before writes; other administrators do not share our lock.
  rish_fw_list_delete_references "$work" && rish_fw_reload_preview || return 1
  rish_fw_zone_snapshot "$work/zones-rechecked" "$work/refs-runtime-zones" "$work/refs-permanent-zones" &&
    cmp -s "$work/zones-before" "$work/zones-rechecked" || { rish_fw_error "${MSG[firewall.manage.zones_changed]}"; return 1; }
  while IFS=$'\t' read -r zone mode family query_rc rule; do
    [[ "$query_rc" == 0 ]] || continue
    local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
    result=$(rish_fw_cmd "${flag[@]}" --zone="$zone" --remove-rich-rule="$rule" 2>&1)
    if [[ $? != 0 || "$result" == *ALREADY_ENABLED* || "$result" == *NOT_ENABLED* ]]; then printf '%s\n' "$result" >&2; failed=1; break; fi
    printf '%s\t%s\t%s\n' "$zone" "$mode" "$rule" >>"$work/ops"
  done <"$work/gates"
  if [[ "$failed" == 0 ]]; then
    for family in 4 6; do
      [[ -f "$work/set$family.xml" ]] || continue
      set_name=$(rish_fw_set_name "$family")
      rish_fw_quiet --permanent --delete-ipset="$set_name" || { failed=1; break; }
    done
  fi
  if [[ "$failed" == 0 && "$had_sets" == 1 ]]; then
    reload_attempted=1
    rish_fw_quiet --check-config && rish_fw_quiet --reload || failed=1
  fi
  if [[ "$failed" == 0 ]]; then
    for family in 4 6; do
      for mode in runtime permanent; do
        rish_fw_ipset_exists "$family" "$mode"; [[ $? == 1 ]] || failed=1
      done
    done
  fi
  if [[ "$failed" == 0 ]]; then
    archive=$(mktemp -d "$RISH_FW_LIST_DIR/.rish-delete-${id}.XXXXXX") || failed=1
    if [[ "$failed" == 0 ]] && ! mv -- "$directory" "$archive/registry"; then failed=1; fi
  fi
  if [[ "$failed" != 0 ]]; then
    rish_fw_list_delete_restore "$work" "$reload_attempted" || rish_fw_error "${MSG[firewall.manage.rollback_failed]}"
    [[ -z "$archive" ]] || rmdir -- "$archive" 2>/dev/null || true
    return 1
  fi
  # The active registry disappears atomically, only after native deletion verified.
  rm -f -- "$archive/registry/metadata.json" "$archive/registry/ipv4.txt" "$archive/registry/ipv6.txt" &&
    rmdir -- "$archive/registry" "$archive" || rish_fw_error "${MSG[firewall.manage.cleanup_failed]}" "$archive"
  return 0
)


# Collect UI records separately from their labels: kind, list ID, title, CIDR,
# zones, expiry, state, writable. Optional coverage keeps active and saved ranges
# separate in the selected zone; combined zones cannot establish persistence.
# Queries fail closed; no per-address native calls.
rish_fw_collect_blocks() (
  local target="$1" summary="${2:-}" coverage="${3:-}" work id rest family mode names set_name now
  local RISH_FW_LIST_ID
  local -a ids=() set_names=()
  local -A known_sets=()
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_list_metadata >"$work/metadata" || return 1
  while IFS=$'\t' read -r id rest; do
    [[ -n "$id" ]] || continue
    ids+=("$id")
  done <"$work/metadata"
  for mode in runtime permanent; do
    local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
    rish_fw_cmd "${flag[@]}" --list-all-zones >"$work/zones-$mode" || return 1
    names=$(rish_fw_cmd "${flag[@]}" --get-ipsets) || return 1
    known_sets=()
    while read -r -a set_names; do
      for set_name in "${set_names[@]}"; do known_sets["$set_name"]=1; done
    done <<<"$names"
    for id in "${ids[@]}"; do
      RISH_FW_LIST_ID="$id"
      for family in 4 6; do
        set_name=$(rish_fw_set_name "$family") || return 1
        if [[ -n "${known_sets[$set_name]:-}" ]]; then
          rish_fw_cmd "${flag[@]}" --info-ipset="$set_name" >"$work/info-$id-$family-$mode" || return 1
        fi
      done
    done
  done
  rish_fw_read_ledger >"$work/ledger" || return 1
  now=$(rish_fw_now)
  python3 - "$work" "$now" "$summary" "$coverage" "$RISH_FW_ZONE" \
    "${MSG[firewall.snapshot.invalid_zones]}" "${MSG[firewall.snapshot.rule_without_zone]}" "${MSG[firewall.snapshot.no_zones]}" \
    "${MSG[firewall.table.incompatible]}" "${MSG[firewall.table.invalid_entry]}" "${MSG[firewall.table.no_zone]}" \
    "${MSG[firewall.table.no_rule_zone]}" "${MSG[firewall.table.read_failed]}" >"$target" <<'PY'
import ipaddress, json, os, re, sys
(directory, now, summary, coverage, selected_zone, invalid_zones, rule_without_zone, no_zones,
 incompatible, invalid_entry, no_zone, no_rule_zone, read_failed) = sys.argv[1:]
now = int(now)
def read(name):
    with open(os.path.join(directory,name),encoding='utf-8') as handle:
        return handle.read()
def zones(mode):
    result, zone = {}, None
    for line in read('zones-'+mode).splitlines():
        if not line.strip():
            continue
        if not line[0].isspace():
            match = re.fullmatch(r'([A-Za-z0-9_.-]+)(?: \(([^)]+)\))?',line)
            if not match or match[2] and any(marker.strip() not in ('default','active') for marker in match[2].split(',')):
                raise ValueError(invalid_zones)
            zone = match[1]
            result[zone] = set()
        elif zone is None:
            raise ValueError(rule_without_zone)
        elif line.strip().startswith('rule '):
            result[zone].add(line.strip())
    if not result:
        raise ValueError(no_zones)
    return result
def entries(ident,family,mode):
    name = 'info-%s-%s-%s' % (ident,family,mode)
    if not os.path.exists(os.path.join(directory,name)):
        return set()
    fields = {}
    for line in read(name).splitlines()[1:]:
        if ':' in line:
            key,value = line.strip().split(':',1)
            fields[key] = value.strip()
    options = dict(token.split('=',1) for token in fields.get('options','').split() if '=' in token)
    expected = 'inet' if family == 4 else 'inet6'
    if fields.get('type') != 'hash:net' or options.get('family','inet') != expected or options.get('timeout','0') != '0' or 'entries' not in fields:
        raise ValueError(incompatible % (ident,family))
    result = set()
    loopback = ipaddress.ip_network('127.0.0.0/8' if family == 4 else '::1/128')
    for value in fields['entries'].split():
        try:
            net = ipaddress.ip_network(value,strict=False)
        except ValueError:
            raise ValueError(invalid_entry) from None
        if net.version != family or net.prefixlen == 0 or net.network_address.is_unspecified or net.overlaps(loopback) or '%' in value:
            raise ValueError(invalid_entry)
        result.add(str(net))
    return result
def sort_key(value):
    net = ipaddress.ip_network(value)
    return (net.version,int(net.network_address),net.prefixlen)
try:
    configurations = {mode: zones(mode) for mode in ('runtime','permanent')}
    if coverage and selected_zone not in configurations['runtime']:
        raise ValueError(no_zone)
    coverage_networks = {'runtime': set(), 'permanent': set(), 'temporary': set()}
    records, summaries = [], []
    for metadata in read('metadata').split('\n'):
        if not metadata:
            continue
        ident,title,description = metadata.split('\t')
        all_runtime_zones, all_permanent_zones, drift = set(), set(), False
        for family in (4,6):
            runtime,permanent = (entries(ident,family,mode) for mode in ('runtime','permanent'))
            gate = 'rule priority="-100" family="ipv%s" source ipset="rish_%s_ipv%s" drop' % (family,ident,family)
            zr,zp = ({zone for zone,rules in configurations[mode].items() if gate in rules} for mode in ('runtime','permanent'))
            if coverage and selected_zone in zr:
                coverage_networks['runtime'].update(runtime)
            if coverage and selected_zone in zp:
                coverage_networks['permanent'].update(permanent)
            all_runtime_zones.update(zr)
            all_permanent_zones.update(zp)
            present = [os.path.exists(os.path.join(directory,'info-%s-%s-%s' % (ident,family,mode))) for mode in ('runtime','permanent')]
            same_entries, same_zones = runtime == permanent, zr == zp
            zone_text = ','.join(sorted(zr | zp)) or '-'
            writable = 'yes' if same_entries else 'no'
            drift = drift or not same_entries or not same_zones or present[0] != present[1]
            for net in sorted(runtime | permanent,key=sort_key):
                if net not in runtime:
                    state = 'permanent'
                elif net not in permanent:
                    state = 'runtime'
                elif not same_zones:
                    state = 'zones'
                elif not zr:
                    state = 'off'
                else:
                    state = 'saved'
                records.append(('P',ident,title,net,zone_text,'-',state,writable))
        summaries.append((ident,title,','.join(sorted(all_runtime_zones | all_permanent_zones)) or '-', 'drift' if drift else 'enabled' if all_runtime_zones else 'disabled'))
    for line in read('ledger').splitlines():
        net,zone,expiry,rule = line.split('\t')
        if zone not in configurations['runtime']:
            raise ValueError(no_rule_zone)
        present = rule in configurations['runtime'][zone]
        state = 'expired' if not present else 'temporary' if int(expiry) > now else 'uncertain'
        records.append(('T','temporary','temporary',net,zone,expiry,state,'yes' if present else 'no'))
        if coverage and present and zone == selected_zone:
            coverage_networks['temporary'].add(net)
    if summary:
        with open(summary,'w',encoding='utf-8') as handle:
            for row in summaries:
                handle.write('\t'.join(row)+'\n')
    if coverage:
        # Merge once per snapshot; rendering up to 200 IPs then uses binary search.
        ranges = {'zone': selected_zone}
        for kind, networks in coverage_networks.items():
            parsed = [ipaddress.ip_network(net) for net in networks]
            ranges[kind] = {str(family): [[int(net.network_address), int(net.broadcast_address)]
                for net in ipaddress.collapse_addresses(net for net in parsed if net.version == family)]
                for family in (4, 6)}
        with open(coverage, 'w', encoding='utf-8') as handle:
            json.dump(ranges, handle)
    for record in records:
        print('\t'.join(record))
except (ValueError,OSError,UnicodeError) as error:
    print(read_failed % error,file=sys.stderr)
    sys.exit(1)
PY
)


# At most 200 rows plus navigation: vertical_menu returns an 8-bit index.
rish_fw_table_page() {
  local source_file="$1" scope="$2" search="$3" filter="$4" page="$5" columns="$6" page_size="${7:-200}" cache="${8:-}" result line label row
  RISH_FW_TABLE_LABELS=(); RISH_FW_TABLE_ROWS=()
  local -a messages=(
    "address=${MSG[firewall.block.address]}" "list=${MSG[common.list]}" "type=${MSG[common.type]}"
    "zones_header=${MSG[firewall.table.zones]}" "duration=${MSG[common.duration]}" "status=${MSG[common.status]}"
    "P=${MSG[firewall.table.permanent]}" "T=${MSG[firewall.table.temporary]}" "temporary_name=${MSG[firewall.table.filter_temporary]}"
    "saved=${MSG[firewall.state.saved]}" "runtime=${MSG[firewall.state.runtime]}" "permanent=${MSG[firewall.state.permanent]}"
    "zones=${MSG[firewall.state.zones]}" "off=${MSG[firewall.state.off]}" "temporary=${MSG[firewall.state.temporary]}"
    "expired=${MSG[firewall.state.expired]}" "uncertain=${MSG[firewall.state.uncertain]}"
    "short_runtime=${MSG[firewall.state.short_runtime]}" "short_permanent=${MSG[firewall.state.short_permanent]}"
    "short_zones=${MSG[firewall.state.short_zones]}" "short_uncertain=${MSG[firewall.state.short_uncertain]}"
    "unknown=${MSG[common.unknown]}" "invalid_row=${MSG[firewall.table.invalid_row]}"
  )
  result=$(python3 - "$source_file" "$scope" "$search" "$filter" "$page" "$columns" "$page_size" "$cache" "${messages[@]}" <<'PY'
import datetime, ipaddress, json, os, sys
path, scope, search, kind, page, columns, page_size, cache, *strings = sys.argv[1:]
msg = dict(item.split('=', 1) for item in strings)
page, columns = int(page), max(30, int(columns))
page_size = min(200,max(1,int(page_size)))
query = None
try:
    query = ipaddress.ip_network(search, strict=False) if search else None
except ValueError:
    pass
rows, metadata = [], None
if cache:
    source_stat = os.stat(path)
    key = [path, scope, search, kind, page_size, source_stat.st_mtime_ns, source_stat.st_size, msg['temporary_name'], msg['address']]
    try:
        with open(cache+'.json', encoding='utf-8') as handle:
            metadata = json.load(handle)
        if metadata['key'] != key or not os.path.isfile(cache+'.tsv'):
            metadata = None
    except (OSError, ValueError, KeyError, TypeError):
        metadata = None
def selected():
    folded = search.casefold()
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            values = line.rstrip('\n').split('\t')
            if len(values) != 8:
                sys.exit(msg['invalid_row'])
            typ, ident, title, net, zones, expiry, state, writable = values
            if scope.startswith('temporary:') and (typ != 'T' or zones != scope.split(':',1)[1]):
                continue
            if scope == 'temporary' and typ != 'T' or scope not in ('all', 'temporary') and not scope.startswith('temporary:') and ident != scope:
                continue
            if kind in ('P', 'T') and typ != kind:
                continue
            if search:
                if typ == 'T':
                    title = msg['temporary_name']
                match = folded in ' '.join((typ, ident, title, net, zones)).casefold()
                if query and not match:
                    network = ipaddress.ip_network(net)
                    match = network.version == query.version and network.overlaps(query)
                if not match:
                    continue
            yield values
if metadata is None:
    total, address_width, offsets = 0, len(msg['address']), []
    if cache:
        try:
            os.unlink(cache+'.json')
        except FileNotFoundError:
            pass
        with open(cache+'.tsv', 'wb') as handle:
            for values in selected():
                if total % page_size == 0:
                    offsets.append(handle.tell())
                handle.write(('\t'.join(values)+'\n').encode('utf-8'))
                address_width = max(address_width, len(values[3]))
                total += 1
        metadata = {'key': key, 'total': total, 'address_width': address_width, 'offsets': offsets or [0]}
        with open(cache+'.json', 'w', encoding='utf-8') as handle:
            json.dump(metadata, handle)
    else:
        rows = list(selected())
        total = len(rows)
        address_width = max(address_width, max((len(row[3]) for row in rows), default=0))
else:
    total, address_width = metadata['total'], metadata['address_width']
pages = max(1, (total + page_size-1) // page_size)
page = min(max(0, page), pages - 1)
if cache:
    rows = []
    with open(cache+'.tsv', 'rb') as handle:
        handle.seek(metadata['offsets'][page])
        for number in range(page_size):
            line = handle.readline()
            if not line:
                break
            rows.append(line.decode('utf-8').rstrip('\n').split('\t'))
else:
    rows = rows[page*page_size:(page+1)*page_size]
print('%s\t%s\t%s' % (total, page, pages))
def clip(text, width):
    return text if len(text) <= width else text[:max(0, width-1)] + '…'
def label(values, header=False):
    typ, ident, title, net, zones, expiry, state, writable = values
    state_code = state
    if typ == 'T':
        title = msg['temporary_name']
    typ = msg['type'] if header else msg[typ]
    state = msg['status'] if header else msg[state]
    until = '—'
    if header:
        until = msg['duration']
    elif expiry != '-':
        until = datetime.datetime.fromtimestamp(int(expiry)).strftime('%d.%m %H:%M') if expiry != '0' else msg['unknown']
    if columns >= 145:
        return '%-*s │ %-18s │ %-10s │ %-14s │ %-11s │ %s' % (address_width, net, clip(title,18), typ, clip(zones,14), until, state)
    if scope == 'all' and columns >= 120:
        return '%-*s │ %-18s │ %-10s │ %s' % (address_width, net, clip(title,18), typ, state)
    if columns >= 120:
        return '%-*s │ %-10s │ %-12s │ %-11s │ %s' % (address_width, net, typ, clip(zones,12), until, state)
    if columns < 55:
        return clip(net, max(12, columns-8))
    if not header:
        state = msg.get('short_' + state_code, state)
    width = min(address_width, max(12, columns - 30))
    state_width = max(6, columns-width-24)
    return ('%-'+str(width)+'s │ %-10s │ %s') % (clip(net,width), typ, clip(state,state_width))
headers = ['P','',msg['list'],msg['address'],msg['zones_header'],'-','saved','no']
print(label(headers, True))
for values in rows:
    print(label(values) + '\t' + '\t'.join(values))
PY
  ) || return 1
  local first=1 second=0
  while IFS= read -r line; do
    if [[ "$first" == 1 ]]; then
      IFS=$'\t' read -r RISH_FW_TABLE_TOTAL RISH_FW_TABLE_PAGE RISH_FW_TABLE_PAGES <<<"$line"
      first=0; second=1
    elif [[ "$second" == 1 ]]; then RISH_FW_TABLE_HEADER="$line"; second=0
    else
      label=${line%%$'\t'*}; row=${line#*$'\t'}
      RISH_FW_TABLE_LABELS+=("$label"); RISH_FW_TABLE_ROWS+=("$row")
    fi
  done <<<"$result"
}

rish_fw_context_menu() {
  local columns x y width=0 item
  columns=$(tput cols 2>/dev/null) || columns=80
  for item in "$@"; do ((${#item} <= width)) || width=${#item}; done
  x=$(( ${VERTICAL_MENU_LAST_RIGHT_X:-0} + 3 ))
  y=$(( ${VERTICAL_MENU_LAST_Y:-0} + ${VERTICAL_MENU_LAST_VISIBLE_SELECTED:-0} ))
  if ((x + width + 8 <= columns)); then
    if declare -F cursor_to >/dev/null && declare -F repl >/dev/null; then
      cursor_to "$((y + 1))" "$VERTICAL_MENU_LAST_RIGHT_X"; printf '├'; repl '─' 2
    fi
    vertical_menu "$y" "$x" 0 "$width" "$@"
  else
    clear
    vertical_menu current 2 0 "$width" "$@"
  fi
}

rish_fw_pause() { vertical_menu current 2 0 25 "$@" "${MSG[common.press_enter]}"; }

rish_fw_ui_changed() {
  [[ -z "${RISH_FW_UI_CHANGED_FILE:-}" ]] || : >"$RISH_FW_UI_CHANGED_FILE"
}

rish_fw_row_info() {
  local kind id name net zones expiry state writable
  IFS=$'\t' read -r kind id name net zones expiry state writable <<<"$1"
  printf '\n'
  [[ "$kind" != T ]] || name="${MSG[firewall.table.filter_temporary]}"
  rish_fw_field "${MSG[firewall.block.address]}" "$net"
  rish_fw_field "${MSG[common.list]}" "$name"
  rish_fw_field "${MSG[firewall.table.zones]}" "$zones"
  if [[ "$kind" == T ]]; then
    if [[ "$expiry" == 0 ]]; then rish_fw_field "${MSG[common.duration]}" "${MSG[firewall.row.unconfirmed]}" "$RISH_FW_YELLOW";
    else rish_fw_field "${MSG[firewall.row.deadline]}" "$(rish_fw_date "$expiry")" "$RISH_FW_YELLOW"; fi
  fi
  case "$state" in
    saved) state="${MSG[firewall.state.saved]}" ;;
    runtime) state="${MSG[firewall.row.runtime]}" ;;
    permanent) state="${MSG[firewall.row.permanent]}" ;;
    zones) state="${MSG[firewall.row.zones]}" ;;
    off) state="${MSG[firewall.row.off]}" ;;
    temporary) state="${MSG[firewall.state.temporary]}" ;;
    expired) state="${MSG[firewall.state.expired]}" ;;
    uncertain) state="${MSG[firewall.row.uncertain]}" ;;
  esac
  rish_fw_field "${MSG[common.status]}" "$state" "$RISH_FW_YELLOW"
  [[ "$writable" != no ]] || printf '%s\n' "${MSG[firewall.row.readonly]}"
}

# Revalidate the stable raw identity under the same lock as the backend action.
rish_fw_row_action() (
  local original="$1" action="$2" kind id name net zones expiry state writable work found line newkind newid newname newnet newzones rest prompt rc
  IFS=$'\t' read -r kind id name net zones expiry state writable <<<"$original"
  rish_fw_lock || return 1
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  rish_fw_collect_blocks "$work" || return 1
  found=""
  while IFS= read -r line; do
    IFS=$'\t' read -r newkind newid newname newnet newzones rest <<<"$line"
    if [[ "$newkind" == "$kind" && "$newid" == "$id" && "$newnet" == "$net" && ( "$kind" == P || "$newzones" == "$zones" ) ]]; then found="$line"; break; fi
  done <"$work"
  [[ -n "$found" ]] || { rish_fw_error "${MSG[firewall.row.changed]}"; return 1; }
  IFS=$'\t' read -r kind id name net zones expiry state writable <<<"$found"
  [[ "$writable" == yes ]] || { rish_fw_error "${MSG[firewall.row.unavailable]}"; return 1; }
  if [[ "$kind" == P ]]; then
    [[ "$action" == remove ]] || return 2
    printf -v prompt -- "${MSG[firewall.row.remove_confirm]}" "$RISH_FW_GREEN$net$RISH_FW_RESET" "$RISH_FW_GREEN$name$RISH_FW_RESET"
    rish_fw_confirm "$prompt" || return 0
    rish_fw_ui_changed || return 1
    rish_fw_list_remove_entry "$id" "$net"
  else
    local RISH_FW_ZONE="$zones"
    case "$action" in
      remove)
        printf -v prompt -- "${MSG[firewall.row.unblock_confirm]}" "$RISH_FW_GREEN$net$RISH_FW_RESET" "$RISH_FW_GREEN$zones$RISH_FW_RESET"
        rish_fw_confirm "$prompt" || return 0
        rish_fw_ui_changed || return 1
        rish_fw_temporary_remove "$net" ;;
      extend)
        [[ "$state" == temporary && "$expiry" -gt "$(rish_fw_now)" ]] || { rish_fw_error "${MSG[firewall.temporary.extend_unavailable]}"; return 1; }
        rish_fw_duration extend || return 0
        rish_fw_confirm "${MSG[firewall.row.extend_confirm]}" || return 0
        rish_fw_ui_changed || return 1
        rish_fw_temporary_extend "$net" "$RISH_FW_DURATION" ;;
      promote)
        rish_fw_choose_list || { rc=$?; [[ "$rc" == 2 ]] && return 0; return "$rc"; }
        printf -v prompt -- "${MSG[firewall.row.promote_confirm]}" "$RISH_FW_GREEN$net$RISH_FW_RESET" \
          "$RISH_FW_GREEN$zones$RISH_FW_RESET" "$RISH_FW_GREEN$RISH_FW_SELECTED_NAME$RISH_FW_RESET"
        rish_fw_confirm "$prompt" || return 0
        rish_fw_ui_changed || return 1
        rish_fw_add_to_selected "$net" ensure || return 1
        rish_fw_temporary_remove "$net" ;;
    esac
  fi
)

rish_fw_new_list_fields() {
  local name
  read -r -p "${MSG[firewall.list.new_name]}" name || return 2
  [[ -n "$name" && "$name" != $'\e' ]] || return 2
  # Validate names before using them in terminal labels or confirmation text.
  python3 - "$name" "${MSG[firewall.list.invalid_name]}" <<'PY'
import sys, unicodedata
name = sys.argv[1]
if not name.strip() or len(name) > 80 or any(unicodedata.category(c).startswith('C') or c in '\u2028\u2029' for c in name):
    print(sys.argv[2], file=sys.stderr)
    sys.exit(1)
PY
  [[ $? == 0 ]] || return 1
  RISH_FW_SELECTED_ID="l$(date +%s)${RANDOM:0:4}"
  RISH_FW_SELECTED_NAME="$name"
  RISH_FW_SELECTED_DESCRIPTION=""
  RISH_FW_SELECTED_NEW=1
}

rish_fw_choose_list() {
  local metadata id name description choice count i columns width label height
  local -a all_ids=() all_names=() labels=()
  metadata=$(rish_fw_list_metadata) || { rish_fw_error "${MSG[firewall.list.read_failed]}"; return 1; }
  while IFS=$'\t' read -r id name description; do
    [[ -n "$id" ]] || continue
    all_ids+=("$id"); all_names+=("$name")
  done <<<"$metadata"
  columns=$(tput cols 2>/dev/null) || columns=80
  width=$((columns-10)); ((width >= 20)) || width=20
  height=$(tput lines 2>/dev/null) || height=24
  height=$((height-8)); ((height > 4)) || height=5
  count=${#all_ids[@]}
  ((count + 2 <= 255)) || { rish_fw_error "${MSG[firewall.list.too_many]}"; return 1; }
  for ((i=0; i<count; i++)); do
    label=${all_names[$i]}
    ((${#label} <= width)) || label="${label:0:$((width-1))}…"
    labels+=(" $label")
  done
  choice=0
  printf '\n%s\n' "${MSG[firewall.list.choose]}"
  vertical_menu current 2 "$height" 32 default=0 "${labels[@]}" "${MSG[firewall.list.new]}" "${MSG[common.cancel]}" || choice=$?
  if ((choice < count)); then
    RISH_FW_SELECTED_ID=${all_ids[$choice]}
    RISH_FW_SELECTED_NAME=${all_names[$choice]}
    RISH_FW_SELECTED_DESCRIPTION=""; RISH_FW_SELECTED_NEW=0
    return 0
  fi
  case "$((choice-count))" in
    0) rish_fw_new_list_fields; return $? ;;
    *) return 2 ;;
  esac
}

rish_fw_prepare_selected() {
  [[ "${RISH_FW_SELECTED_NEW:-0}" == 1 ]] || return 0
  rish_fw_list_create "$RISH_FW_SELECTED_ID" "$RISH_FW_SELECTED_NAME" "$RISH_FW_SELECTED_DESCRIPTION" || return 1
  RISH_FW_SELECTED_NEW=0
}

rish_fw_add_to_selected() (
  local net="$1" work zones selected_zone="$RISH_FW_ZONE" attach="${2:-keep}"
  rish_fw_lock || return 1
  rish_fw_prepare_selected || return 1
  work=$(mktemp) || return 1
  trap 'rm -f -- "$work"' EXIT
  printf '%s\n' "$net" >"$work"
  # Existing enabled lists retain all zone bindings. A disabled/new list is
  # explicitly enabled in the zone shown in the user's confirmation.
  zones=$(rish_fw_list_zones "$RISH_FW_SELECTED_ID" runtime) || return 1
  rish_fw_list_apply_file "$RISH_FW_SELECTED_ID" "$work" add "$selected_zone" || return 1
  if [[ -z "$zones" || "$attach" == ensure ]]; then
    if ! rish_fw_list_toggle "$RISH_FW_SELECTED_ID" "$selected_zone" add; then
      rish_fw_error "${MSG[firewall.list.enable_failed]}" "$selected_zone"
      return 1
    fi
  fi
  if [[ "$attach" == ensure ]]; then
    local RISH_FW_LIST_ID="$RISH_FW_SELECTED_ID" gate family mode
    family=$(rish_fw_family "$net"); gate=$(rish_fw_set_rule "$family")
    for mode in runtime permanent; do
      local -a flag=(); [[ "$mode" != permanent ]] || flag=(--permanent)
      rish_fw_cmd "${flag[@]}" --zone="$selected_zone" --query-rich-rule="$gate" >/dev/null 2>&1 || {
        rish_fw_error "${MSG[firewall.list.unconfirmed]}"; return 1;
      }
    done
  fi
)

rish_fw_block_preview() (
  local net="$1" work excluded
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  printf '%s\n' "$net" >"$work/input" || return 1
  excluded=$(rish_fw_whitelist_filter "$work/input" "$work/filtered" preview) || return 1
  if [[ ! -s "$work/filtered" ]]; then
    printf -- "${MSG[firewall.block.allowed]}\n" "$RISH_FW_GREEN$net$RISH_FW_RESET" >&2
    return 1
  fi
  if [[ "${2:-}" == guard ]]; then rish_fw_ssh_guard_file "$work/filtered" || return 1; fi
  if [[ -n "$excluded" ]]; then rish_fw_field "${MSG[firewall.block.exceptions]}" "$excluded"; fi
)

rish_fw_block_menu() (
  local input="${1:-}" mode="${2:-}" net zones notice
  if (($# == 0)); then
    read -r -p "${MSG[firewall.block.prompt]}" input || return 2
    [[ -n "$input" && "$input" != $'\e' ]] || return 2
  fi
  if [[ "$mode" == monitor ]]; then
    input=$(rish_fw_monitor_address "$input") || return 1
    rish_fw_active || return 1
  fi
  net=$(rish_fw_network "$input") || return 1
  notice=$(rish_fw_block_preview "$net" guard) || return 1
  if [[ "$mode" == monitor ]]; then
    rish_fw_monitor_check_existing "$net" || return 1
    printf '\n%s\n' "${MSG[firewall.block.choose_duration]}"
  fi
  rish_fw_duration "$mode" || return 2
  if [[ "$RISH_FW_DURATION" == permanent ]]; then
    rish_fw_choose_list || return $?
    zones=""
    [[ "$RISH_FW_SELECTED_NEW" == 1 ]] || zones=$(rish_fw_list_zones "$RISH_FW_SELECTED_ID" runtime) || return 1
    [[ -n "$zones" ]] || zones="$RISH_FW_ZONE"
    zones=$(tr '\n' ' ' <<<"$zones")
  else zones="$RISH_FW_ZONE"; fi
  printf '\n'
  if [[ "$mode" == monitor ]]; then
    rish_fw_field "${MSG[common.ip_address]}" "$input"
    rish_fw_field "${MSG[firewall.monitor.zone]}" "$zones"
    rish_fw_field "${MSG[firewall.monitor.scope]}" "${MSG[firewall.monitor.all_ports]}" "$RISH_FW_YELLOW"
    printf '%s\n' "${MSG[firewall.monitor.connections]}"
  else
    rish_fw_field "${MSG[firewall.block.address]}" "$net"
    [[ -z "$notice" ]] || printf '%s\n' "$notice"
    rish_fw_field "${MSG[firewall.block.zones]}" "$zones"
  fi
  rish_fw_field "${MSG[common.duration]}" "$(rish_fw_duration_label "$RISH_FW_DURATION")" "$RISH_FW_YELLOW"
  [[ "$RISH_FW_DURATION" != permanent ]] || rish_fw_field "${MSG[common.list]}" "$RISH_FW_SELECTED_NAME"
  rish_fw_confirm "${MSG[firewall.block.confirm]}" || return 2
  rish_fw_ui_changed || return 1
  if [[ "$RISH_FW_DURATION" != permanent ]]; then rish_fw_temporary_add "$net" "$RISH_FW_DURATION" "$mode" || return 1;
  else rish_fw_add_to_selected "$net" || return 1; fi
)

rish_fw_choose_import_file() {
  local directory=/root candidate label choice=0 height columns width
  local -a files=() labels=()
  RISH_FW_IMPORT_FILE=""
  if [[ "${RISH_FIREWALL_TEST_MODE:-0}" == 1 ]]; then
    directory="${RISH_FIREWALL_IMPORT_DIR:-/root}"
  fi
  printf '\n%s\n' "${MSG[firewall.import.title]}"
  rish_fw_field "${MSG[firewall.import.files]}" "${directory}/ipset*" "$RISH_FW_YELLOW"
  [[ -d "$directory" && -r "$directory" && -x "$directory" ]] || {
    rish_fw_error "${MSG[common.directory_unavailable]}" "$directory"; return 1;
  }
  for candidate in "$directory"/ipset*; do
    [[ -f "$candidate" && -r "$candidate" && ! -L "$candidate" ]] || continue
    files+=("$candidate")
  done
  if ((${#files[@]} == 0)); then
    printf -- "${MSG[firewall.import.not_found]}\n" "$directory/ipset*"
    printf -- "${MSG[firewall.import.hint]}\n" "$directory/ipset-scanners.txt"
    return 1
  fi
  ((${#files[@]} < 255)) || { rish_fw_error "${MSG[firewall.import.too_many]}"; return 1; }
  columns=$(tput cols 2>/dev/null) || columns=80
  width=$((columns-10)); ((width >= 20)) || width=20
  for candidate in "${files[@]}"; do
    label=${candidate##*/}
    ((${#label} <= width)) || label="${label:0:$((width-1))}…"
    labels+=(" $label")
  done
  height=$(tput lines 2>/dev/null) || height=24
  height=$((height-8)); ((height > 3)) || height=3
  printf '\n%s\n' "${MSG[firewall.import.choose]}"
  vertical_menu current 2 "$height" 52 "${labels[@]}" "${MSG[common.cancel]}" || choice=$?
  ((choice < ${#files[@]})) || return 2
  candidate=${files[$choice]}
  [[ -f "$candidate" && -r "$candidate" && ! -L "$candidate" ]] || {
    rish_fw_error "${MSG[common.file_unavailable]}" "$candidate"; return 1;
  }
  RISH_FW_IMPORT_FILE="$candidate"
}

rish_fw_import_menu() (
  local selected="${1:-}" source_file work mode=0 rc
  rish_fw_choose_import_file || { rc=$?; [[ "$rc" == 2 ]] && return 0; return "$rc"; }
  source_file="$RISH_FW_IMPORT_FILE"
  work=$(mktemp) || { rish_fw_error "${MSG[common.temp_file_failed]}"; return 1; }
  trap 'rm -f -- "$work"' EXIT
  rish_fw_normalize "$source_file" "$work" || return 1
  if [[ -n "$selected" ]]; then
    local meta
    meta=$(rish_fw_list_meta "$selected") || { rish_fw_error "${MSG[firewall.list.damaged]}" "$selected"; return 1; }
    IFS=$'\t' read -r RISH_FW_SELECTED_ID RISH_FW_SELECTED_NAME RISH_FW_SELECTED_DESCRIPTION <<<"$meta"
    RISH_FW_SELECTED_NEW=0
  else
    rish_fw_choose_list || { rc=$?; [[ "$rc" == 2 ]] && return 0; return "$rc"; }
  fi
  vertical_menu current 2 0 32 default=2 "${MSG[firewall.import.add]}" "${MSG[firewall.import.replace]}" "${MSG[common.cancel]}" || mode=$?
  [[ "$mode" == 0 || "$mode" == 1 ]] || return 0
  rish_fw_field "${MSG[common.list]}" "$RISH_FW_SELECTED_NAME"
  rish_fw_field "${MSG[firewall.import.file]}" "$source_file" "$RISH_FW_YELLOW"
  if [[ "$mode" == 0 ]]; then mode=add; else mode=replace; fi
  if [[ "$mode" == replace && "$RISH_FW_SELECTED_NEW" == 0 ]]; then
    printf '%s\n' "${MSG[firewall.import.replace_hint]}"
  fi
  rish_fw_lock || return 1
  rish_fw_list_preview "$RISH_FW_SELECTED_ID" "$work" "$mode" "$RISH_FW_SELECTED_NEW" || return 1
  if [[ "$RISH_FW_SELECTED_NEW" == 1 ]]; then
    rish_fw_field "${MSG[firewall.import.zone]}" "$RISH_FW_ZONE"
  else
    printf '%s\n' "${MSG[firewall.import.preserve]}"
  fi
  rish_fw_confirm "${MSG[firewall.import.confirm]}" || return 0
  local new_list_created="$RISH_FW_SELECTED_NEW"
  rish_fw_ui_changed || return 1
  rish_fw_prepare_selected || return 1
  rish_fw_list_apply_file "$RISH_FW_SELECTED_ID" "$work" "$mode" "$RISH_FW_ZONE" || return 1
  if [[ "$new_list_created" == 1 ]]; then
    rish_fw_list_toggle "$RISH_FW_SELECTED_ID" "$RISH_FW_ZONE" add || {
      rish_fw_error "${MSG[firewall.import.enable_failed]}" "$RISH_FW_ZONE"; return 1;
    }
  fi
)

rish_fw_list_preview() (
  local RISH_FW_LIST_ID="$1" file="$2" operation="$3" new_list="${4:-0}" work family excluded
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_normalize "$file" "$work/unfiltered" || return 1
  excluded=$(rish_fw_whitelist_filter "$work/unfiltered" "$work/input" preview) || return 1
  if [[ -n "$excluded" ]]; then rish_fw_field "${MSG[firewall.block.exceptions]}" "$excluded"; fi
  if [[ "$new_list" == 1 && ! -s "$work/input" ]]; then
    rish_fw_error "${MSG[firewall.import.empty]}"
    return 1
  fi
  for family in 4 6; do
    rish_fw_current_entries "$family" permanent >"$work/raw" || { rish_fw_error "${MSG[firewall.import.preview_failed]}"; return 1; }
    rish_fw_normalize "$work/raw" "$work/old" preserve || return 1
    if [[ "$family" == 4 ]]; then
      grep -v ':' "$work/input" >"$work/all"
    else
      grep ':' "$work/input" >"$work/all"
    fi || [[ $? == 1 ]] || { rish_fw_error "${MSG[firewall.import.preview_failed]}"; return 1; }
    if [[ "$operation" == add ]]; then
      cat "$work/old" >>"$work/all" || { rish_fw_error "${MSG[firewall.import.preview_failed]}"; return 1; }
    fi
    rish_fw_normalize "$work/all" "$work/unfiltered" &&
      rish_fw_whitelist_filter "$work/unfiltered" "$work/new" || return 1
    printf -- "\n${MSG[firewall.import.changes]}\n" "$family"
    if diff -u --label "${MSG[common.before]}" --label "${MSG[common.after]}" -- "$work/old" "$work/new"; then
      printf '%s\n' "${MSG[common.no_changes]}"
    elif [[ $? != 1 ]]; then
      rish_fw_error "${MSG[firewall.import.preview_failed]}"
      return 1
    fi
  done
)

rish_fw_update_files_menu() (
  local id="$1" work family path
  local RISH_FW_LIST_ID="$id"
  rish_fw_list_meta "$id" >/dev/null || { rish_fw_error "${MSG[firewall.list.damaged]}" "$id"; return 1; }
  rish_fw_lock || return 1
  work=$(mktemp) || { rish_fw_error "${MSG[common.temp_file_failed]}"; return 1; }
  trap 'rm -f -- "$work"' EXIT
  for family in 4 6; do
    path=$(rish_fw_list_path "$family") || return 1
    rish_fw_secure_path "$path" || return 1
    if [[ -e "$path" ]]; then
      [[ -f "$path" && ! -L "$path" ]] && cat -- "$path" >>"$work" || {
        rish_fw_error "${MSG[common.file_unavailable]}" "$path"; return 1;
      }
      printf '\n' >>"$work"
    fi
  done
  rish_fw_list_preview "$id" "$work" replace || return 1
  rish_fw_confirm "${MSG[firewall.import.apply_saved]}" || return 0
  rish_fw_ui_changed || return 1
  rish_fw_list_apply_file "$id" "$work" replace
)

rish_fw_list_zone_menu() (
  local id="$1" zone="$RISH_FW_ZONE" current saved family rule active_families="" saved_families="" action=add prompt
  local RISH_FW_LIST_ID="$id"
  [[ "$zone" =~ ^[A-Za-z0-9_.-]+$ ]] || { rish_fw_error "${MSG[firewall.zone_required]}"; return 1; }
  current=$(rish_fw_cmd --zone="$zone" --list-rich-rules) || return 1
  saved=$(rish_fw_cmd --permanent --zone="$zone" --list-rich-rules) || return 1
  for family in 4 6; do
    rule=$(rish_fw_set_rule "$family") || return 1
    if grep -Fxq -- "$rule" <<<"$current"; then active_families+="$family"; fi
    if grep -Fxq -- "$rule" <<<"$saved"; then saved_families+="$family"; fi
  done
  [[ "$active_families" == "$saved_families" ]] || {
    rish_fw_error "${MSG[firewall.manage.zone_mismatch]}" "$zone"; return 1;
  }
  [[ -z "$active_families" ]] || action=remove
  if [[ "$action" == add ]]; then
    printf -v prompt -- "${MSG[firewall.manage.confirm_enable]}" "$RISH_FW_GREEN$zone$RISH_FW_RESET"
  else
    printf -v prompt -- "${MSG[firewall.manage.confirm_disable]}" "$RISH_FW_GREEN$zone$RISH_FW_RESET"
  fi
  rish_fw_confirm "$prompt" || return 0
  rish_fw_ui_changed || return 1
  rish_fw_list_toggle "$id" "$zone" "$action"
)

rish_fw_list_info() (
  local id="$1" summary="${2:-}" meta name _description mode zones family label cached_id _cached_name cached_zones cached_status found=0
  local RISH_FW_LIST_ID="$id"
  meta=$(rish_fw_list_meta "$id") || { rish_fw_error "${MSG[firewall.list.damaged]}" "$id"; return 1; }
  IFS=$'\t' read -r id name _description <<<"$meta"
  printf '\n'
  rish_fw_field "${MSG[common.list]}" "$name"
  rish_fw_field "ID" "$id"
  if [[ -n "$summary" ]]; then
    [[ -f "$summary" && -r "$summary" ]] || { rish_fw_error "${MSG[firewall.manage.stale]}"; return 1; }
    while IFS=$'\t' read -r cached_id _cached_name cached_zones cached_status; do
      [[ "$cached_id" == "$id" ]] || continue
      found=1
      break
    done <"$summary"
    [[ "$found" == 1 && -n "$cached_zones" ]] || { rish_fw_error "${MSG[firewall.manage.stale]}"; return 1; }
    case "$cached_status" in
      enabled) label="${MSG[firewall.lists.enabled]}" ;;
      disabled) label="${MSG[firewall.lists.disabled]}" ;;
      drift) label="${MSG[firewall.lists.drift]}" ;;
      *) rish_fw_error "${MSG[firewall.manage.stale]}"; return 1 ;;
    esac
    [[ "$cached_zones" != - ]] || cached_zones="${MSG[common.none]}"
    rish_fw_field "${MSG[firewall.block.zones]}" "$cached_zones"
    rish_fw_field "${MSG[common.status]}" "$label"
  else
    for mode in runtime permanent; do
      zones=$(rish_fw_list_zones "$id" "$mode") || return 1
      zones=${zones//$'\n'/ }
      label="${MSG[firewall.manage.runtime_zones]}"; [[ "$mode" != permanent ]] || label="${MSG[firewall.manage.permanent_zones]}"
      rish_fw_field "$label" "${zones:-${MSG[common.none]}}"
    done
  fi
  for family in 4 6; do
    printf -v label -- "${MSG[firewall.manage.file]}" "$family"
    rish_fw_field "$label" "$(rish_fw_list_path "$family")"
  done
)

rish_fw_list_menu() {
  local id="$1" name="$2" records="${3:-}" summary="${4:-}" choice=0 newname description meta entry_id _entry_name zones _state
  local offer_enable=0 zone_label prompt result=0
  printf -v zone_label -- "${MSG[firewall.manage.toggle]}" "$RISH_FW_ZONE"
  if [[ -r "$summary" ]]; then
    while IFS=$'\t' read -r entry_id _entry_name zones _state; do
      [[ "$entry_id" == "$id" ]] || continue
      if [[ ",$zones," == *",$RISH_FW_ZONE,"* ]]; then
        printf -v zone_label -- "${MSG[firewall.manage.disable]}" "$RISH_FW_ZONE"
      else
        offer_enable=1
        printf -v zone_label -- "${MSG[firewall.manage.enable]}" "$RISH_FW_ZONE"
      fi
      break
    done <"$summary"
  fi
  rish_fw_context_menu "${MSG[firewall.manage.addresses]}" "${MSG[firewall.manage.add]}" "${MSG[common.import_file]}" "$zone_label" \
    "${MSG[common.rename]}" "${MSG[firewall.manage.delete]}" "${MSG[common.info]}" "${MSG[common.back]}" || choice=$?
  ((choice < 7)) || return 0
  clear
  if [[ "$choice" != 0 && "$choice" != 6 ]]; then
    rish_fw_field "${MSG[common.list]}" "$name"
    rish_fw_field "${MSG[firewall.zone]}" "$RISH_FW_ZONE"
    printf '\n'
  fi
  case "$choice" in
    0) rish_fw_blocks_table "$id" "$name" "$records"; return $? ;;
    1)
      local input net
      read -r -p "${MSG[firewall.block.prompt]}" input || return 0
      [[ -n "$input" && "$input" != $'\e' ]] || return 0
      net=$(rish_fw_network "$input") || { rish_fw_pause; return 1; }
      RISH_FW_SELECTED_ID="$id"; RISH_FW_SELECTED_NAME="$name"; RISH_FW_SELECTED_NEW=0
      rish_fw_shared_notice "$name"
      rish_fw_block_preview "$net" || { rish_fw_pause; return 1; }
      printf -v prompt -- "${MSG[firewall.manage.confirm_add]}" "$RISH_FW_GREEN$net$RISH_FW_RESET"
      rish_fw_confirm "$prompt" || return 0
      rish_fw_ui_changed || { rish_fw_pause; return 1; }
      rish_fw_add_to_selected "$net" || result=$? ;;
    2) rish_fw_import_menu "$id" || result=$? ;;
    3)
      if ((offer_enable)) && [[ -r "$records" ]] &&
          ! grep -q -- "^P"$'\t'"${id}"$'\t' "$records"; then
        printf '%s\n' "${MSG[firewall.set.empty]}"
      else rish_fw_list_zone_menu "$id" || result=$?; fi ;;
    4)
      meta=$(rish_fw_list_meta "$id") || { rish_fw_error "${MSG[firewall.list.damaged]}" "$id"; rish_fw_pause; return 1; }
      IFS=$'\t' read -r entry_id _entry_name description <<<"$meta"
      read -r -p "${MSG[common.new_name]}" newname || return 0
      [[ -n "$newname" && "$newname" != $'\e' ]] || return 0
      rish_fw_ui_changed || { rish_fw_pause; return 1; }
      rish_fw_list_rename "$id" "$newname" "$description" || result=$? ;;
    5)
      [[ "$id" != manual ]] || { rish_fw_error "${MSG[firewall.manage.manual_protected]}"; rish_fw_pause; return 1; }
      printf -v prompt -- "${MSG[firewall.manage.confirm_delete]}" "$RISH_FW_GREEN$name$RISH_FW_RESET"
      rish_fw_confirm "$prompt" || return 0
      rish_fw_ui_changed || { rish_fw_pause; return 1; }
      rish_fw_list_delete "$id" || result=$? ;;
    6) rish_fw_list_info "$id" "$summary" || result=$? ;;
  esac
  rish_fw_pause
  return "$result"
}

rish_fw_lists_table() {
  local records="$1" names_file="$2" columns="$3" result line first=1 second=0
  RISH_FW_LIST_LABELS=(); RISH_FW_LIST_ROWS=()
  local -a messages=(
    "list=${MSG[common.list]}" "type=${MSG[common.type]}" "count=${MSG[firewall.lists.count]}"
    "zones=${MSG[firewall.table.zones]}" "status=${MSG[common.status]}"
    "permanent=${MSG[firewall.lists.permanent]}" "temporary=${MSG[firewall.lists.temporary]}"
    "temporary_zone=${MSG[firewall.lists.temporary_zone]}" "by_expiry=${MSG[firewall.lists.by_expiry]}"
    "enabled=${MSG[firewall.lists.enabled]}" "disabled=${MSG[firewall.lists.disabled]}" "drift=${MSG[firewall.lists.drift]}"
  )
  result=$(python3 - "$records" "$names_file" "$columns" "${messages[@]}" <<'PY'
import collections, sys
records, names, columns, *strings = sys.argv[1:]
msg = dict(item.split('=', 1) for item in strings)
columns = int(columns)
groups = collections.OrderedDict()
with open(names, encoding='utf-8') as handle:
    for line in handle:
        ident, title, zones, status = line.rstrip('\n').split('\t')
        groups[ident] = [ident, title, msg['permanent'], 0, zones, status]
with open(records, encoding='utf-8') as handle:
    for line in handle:
        typ, ident, title, net, zones, expiry, state, writable = line.rstrip('\n').split('\t')
        if typ == 'T':
            ident = 'temporary:' + zones
            groups.setdefault(ident, [ident, msg['temporary_zone'] % zones, msg['temporary'], 0, zones, 'by_expiry'])
        elif state not in ('saved', 'off'):
            groups[ident][5] = 'drift'
        groups[ident][3] += 1
rows = list(groups.values())
print(len(rows))
def clip(text,width):
    return text if len(text)<=width else text[:width-1]+'…'
def format_row(title,typ,count,zones,state):
    if columns >= 105:
        return '%-30s │ %-10s │ %7s │ %-18s │ %s' % (clip(title,30),typ,count,clip(zones,18),state)
    if columns < 55:
        width = max(12,columns-19)
        return ('%-'+str(width)+'s │ %7s') % (clip(title,width),count)
    width = min(24,max(12,columns-44))
    return ('%-'+str(width)+'s │ %-10s │ %7s │ %s') % (clip(title,width),typ,count,clip(state,max(6,columns-width-41)))
print(format_row(msg['list'],msg['type'],msg['count'],msg['zones'],msg['status']))
for ident,title,typ,count,zones,state in rows:
    label = format_row(title,typ,count,zones,msg[state])
    print(label+'\t'+ident+'\t'+title)
PY
  ) || return 1
  while IFS= read -r line; do
    if [[ "$first" == 1 ]]; then
      RISH_FW_LIST_TOTAL="$line"; first=0; second=1
    elif [[ "$second" == 1 ]]; then RISH_FW_LIST_HEADER="$line"; second=0
    else RISH_FW_LIST_LABELS+=("${line%%$'\t'*}"); RISH_FW_LIST_ROWS+=("${line#*$'\t'}"); fi
  done <<<"$result"
}

rish_fw_lists_menu() (
  local work id name choice count columns height selected="" default=0 i refresh=1 table_columns="" prompt
  local RISH_FW_UI_CHANGED_FILE
  local -a menu_labels=()
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  RISH_FW_UI_CHANGED_FILE="${work}/changed"
  while true; do
    if [[ "$refresh" == 1 ]]; then
      rish_fw_collect_blocks "${work}/blocks" "${work}/names" || return 1
      refresh=0
      table_columns=""
      rm -f -- "$RISH_FW_UI_CHANGED_FILE"
    fi
    columns=$(tput cols 2>/dev/null) || columns=80
    height=$(tput lines 2>/dev/null) || height=24
    height=$((height - 8)); ((height > 3)) || height=3
    if [[ "$table_columns" != "$columns" ]]; then
      rish_fw_lists_table "${work}/blocks" "${work}/names" "$columns" || return 1
      table_columns="$columns"
    fi
    count=${#RISH_FW_LIST_ROWS[@]}; default=0; menu_labels=()
    ((count + 3 <= 255)) || { rish_fw_error "${MSG[firewall.list.too_many]}"; return 1; }
    for ((i=0; i<count; i++)); do
      menu_labels+=("├─ ${RISH_FW_LIST_LABELS[$i]}")
      [[ "${RISH_FW_LIST_ROWS[$i]%%$'\t'*}" != "$selected" ]] || default="$i"
    done
    clear
    rish_fw_field "${MSG[firewall.menu.lists]}" "$RISH_FW_LIST_TOTAL"
    printf '%s\n\n' "${MSG[common.actions_hint]}"
    printf '         %s\n' "$RISH_FW_LIST_HEADER"
    choice=0
    vertical_menu current_noclear 2 "$height" 32 "default=$default" "${menu_labels[@]}" \
      "${MSG[firewall.lists.create]}" "${MSG[firewall.lists.all]}" "${MSG[common.back]}" || choice=$?
    if ((choice < count)); then
      IFS=$'\t' read -r id name <<<"${RISH_FW_LIST_ROWS[$choice]}"; selected="$id"
      if [[ "$id" == temporary:* ]]; then rish_fw_blocks_table "$id" "$name" "${work}/blocks";
      else rish_fw_list_menu "$id" "$name" "${work}/blocks" "${work}/names"; fi
      [[ ! -f "$RISH_FW_UI_CHANGED_FILE" ]] || refresh=1
    else
      case "$((choice-count))" in
        0)
          if rish_fw_new_list_fields; then
            printf -v prompt -- "${MSG[firewall.lists.create_confirm]}" "$RISH_FW_GREEN$RISH_FW_SELECTED_NAME$RISH_FW_RESET"
            if rish_fw_confirm "$prompt"; then
              rish_fw_prepare_selected; selected="$RISH_FW_SELECTED_ID"; refresh=1; rish_fw_pause
            fi
          elif [[ $? == 1 ]]; then
            rish_fw_pause
          fi ;;
        1)
          rish_fw_blocks_table all "${MSG[firewall.lists.all]}" "${work}/blocks"
          [[ ! -f "$RISH_FW_UI_CHANGED_FILE" ]] || refresh=1 ;;
        *) return 0 ;;
      esac
    fi
  done
)

rish_fw_row_menu() {
  local row="$1" kind id name net zones expiry state writable choice=0
  local -a labels=("${MSG[common.info]}" "${MSG[firewall.menu.lookup]}") actions=(info lookup)
  IFS=$'\t' read -r kind id name net zones expiry state writable <<<"$row"
  if [[ "$writable" == yes ]]; then
    if [[ "$kind" == P ]]; then labels+=("${MSG[firewall.row.remove]}"); else labels+=("${MSG[firewall.row.unblock]}"); fi
    actions+=(remove)
    if [[ "$kind" == T ]]; then
      if [[ "$state" == temporary ]]; then labels+=("${MSG[firewall.row.extend]}"); actions+=(extend); fi
      labels+=("${MSG[firewall.row.promote]}"); actions+=(promote)
    fi
  fi
  labels+=("${MSG[common.back]}"); actions+=(back)
  rish_fw_context_menu "${labels[@]}" || choice=$?
  ((choice < ${#actions[@]})) || return 0
  [[ "${actions[$choice]}" != back ]] || return 0
  clear
  case "${actions[$choice]}" in
    info) rish_fw_row_info "$row"; rish_fw_pause ;;
    lookup) rish_fw_ip_lookup_actions "$net" ;;
    back) return 0 ;;
    *) rish_fw_row_action "$row" "${actions[$choice]}"; rish_fw_pause ;;
  esac
}

rish_fw_blocks_table() (
  local scope="${1:-all}" title="${2:-${MSG[firewall.lists.all]}}" snapshot="${3:-}" work work_dir search="" query filter=all page=0 choice count columns height selected="" default=0 i key kind id name net zones rest refresh=1
  local parent_changed_file="${RISH_FW_UI_CHANGED_FILE:-}" RISH_FW_UI_CHANGED_FILE
  local render_page=-1 render_columns="" render_height="" render_search="" render_filter=""
  local -a labels=() actions=()
  work_dir=$(mktemp -d) || return 1
  work="${work_dir}/blocks"
  RISH_FW_UI_CHANGED_FILE="${work_dir}/changed"
  trap 'rm -rf -- "$work_dir"' EXIT
  if [[ -n "$snapshot" ]]; then
    cp -- "$snapshot" "$work" || return 1
    refresh=0
  fi
  while true; do
    if [[ "$refresh" == 1 ]]; then
      rish_fw_collect_blocks "$work" || { rish_fw_error "${MSG[firewall.list.read_failed]}"; return 1; }
      refresh=0
      render_page=-1
      rm -f -- "${work_dir}/page.json"
    fi
    columns=$(tput cols 2>/dev/null) || columns=80
    height=$(tput lines 2>/dev/null) || height=24
    height=$((height - 10)); ((height > 3)) || height=3
    if [[ "$render_page" != "$page" || "$render_columns" != "$columns" || "$render_height" != "$height" ||
          "$render_search" != "$search" || "$render_filter" != "$filter" ]]; then
      rish_fw_table_page "$work" "$scope" "$search" "$filter" "$page" "$columns" "$((height>5 ? height-5 : 1))" "${work_dir}/page" || return 1
      render_page=$RISH_FW_TABLE_PAGE; render_columns="$columns"; render_height="$height"
      render_search="$search"; render_filter="$filter"
    fi
    page=$RISH_FW_TABLE_PAGE; count=${#RISH_FW_TABLE_ROWS[@]}; default=0
    for ((i=0; i<count; i++)); do
      IFS=$'\t' read -r kind id name net zones rest <<<"${RISH_FW_TABLE_ROWS[$i]}"
      key="${kind}/${id}/${net}"; [[ "$kind" != T ]] || key+="/${zones}"
      [[ "$key" != "$selected" ]] || default="$i"
    done
    clear
    rish_fw_field "${MSG[firewall.table.title]}" "$title"
    printf '%s: %s%s%s' "${MSG[common.entries]}" "$RISH_FW_GREEN" "$RISH_FW_TABLE_TOTAL" "$RISH_FW_RESET"
    if ((RISH_FW_TABLE_PAGES > 1)); then
      printf -- " · ${MSG[common.page_of]}" "$RISH_FW_GREEN$((page+1))" "$RISH_FW_TABLE_PAGES$RISH_FW_RESET"
    fi
    printf '\n'
    [[ -z "$search" ]] || rish_fw_field "${MSG[common.search]}" "$search" "$RISH_FW_YELLOW"
    printf '%s\n\n      %s\n' "${MSG[common.actions_hint]}" "$RISH_FW_TABLE_HEADER"
    labels=("${RISH_FW_TABLE_LABELS[@]}" "${MSG[common.search]}"); actions=(search)
    if [[ "$scope" == all ]]; then labels+=("${MSG[common.filter]}"); actions+=(filter); fi
    if ((page > 0)); then labels+=("${MSG[common.previous_page]}"); actions+=(prev); fi
    if ((page+1 < RISH_FW_TABLE_PAGES)); then labels+=("${MSG[common.next_page]}"); actions+=(next); fi
    labels+=("${MSG[common.back]}"); actions+=(back)
    choice=0
    vertical_menu current_noclear 2 "$height" 30 "default=$default" "${labels[@]}" || choice=$?
    if ((choice < count)); then
      IFS=$'\t' read -r kind id name net zones rest <<<"${RISH_FW_TABLE_ROWS[$choice]}"
      selected="${kind}/${id}/${net}"; [[ "$kind" != T ]] || selected+="/${zones}"
      rish_fw_row_menu "${RISH_FW_TABLE_ROWS[$choice]}"
      if [[ -f "$RISH_FW_UI_CHANGED_FILE" ]]; then
        refresh=1
        [[ -z "$parent_changed_file" ]] || : >"$parent_changed_file" || return 1
        rm -f -- "$RISH_FW_UI_CHANGED_FILE"
      fi
    else
      case "${actions[$((choice-count))]:-back}" in
        search)
          read -r -p "${MSG[firewall.table.search]}" query || continue
          [[ "$query" != $'\e' ]] || continue
          search="$query"; page=0; selected="" ;;
        filter)
          choice=0
          vertical_menu current 2 0 25 "${MSG[common.all]}" "${MSG[firewall.table.filter_permanent]}" \
            "${MSG[firewall.table.filter_temporary]}" "${MSG[common.cancel]}" || choice=$?
          case "$choice" in 0) filter=all;; 1) filter=P;; 2) filter=T;; *) continue;; esac
          page=0; selected="" ;;
        prev) page=$((page-1)); selected="" ;;
        next) page=$((page+1)); selected="" ;;
        *) return 0 ;;
      esac
    fi
  done
)


rish_fw_ip_lookup_actions() (
  local metadata address="" prefix="" label choice=0 result=0
  local -a labels=("${MSG[common.back]}") targets=("")
  metadata=$(mktemp) || { rish_fw_error "${MSG[common.temp_file_failed]}"; rish_fw_pause; return 1; }
  trap 'rm -f -- "$metadata"' EXIT
  # A valid address is still available if the registry query fails.
  rish_fw_ip_lookup "$1" "$metadata" || true
  {
    IFS= read -r address
    IFS= read -r prefix
  } <"$metadata"
  if [[ -n "$address" ]]; then
    printf -v label -- "${MSG[firewall.lookup.block_address]}" "$address"
    labels+=("$label"); targets+=("$address")
  fi
  if [[ -n "$prefix" ]]; then
    printf -v label -- "${MSG[firewall.lookup.block_network]}" "$prefix"
    labels+=("$label"); targets+=("$prefix")
  fi
  printf '\n'
  vertical_menu current 2 0 38 default=0 "${labels[@]}" || choice=$?
  ((choice > 0 && choice < ${#targets[@]})) || return 0
  rish_fw_block_menu "${targets[$choice]}" || result=$?
  [[ "$result" != 2 ]] || return 0
  rish_fw_pause
  return "$result"
)

rish_fw_ip_lookup_menu() {
  local address
  read -r -p "${MSG[firewall.lookup.prompt]}" address || return 0
  [[ -n "${address//[[:space:]]/}" && "$address" != $'\e' ]] || return 0
  printf '\n'
  rish_fw_ip_lookup_actions "$address"
}

rish_fw_rich_port_data() {
  local -a messages=(
    "from=${MSG[firewall.rich.from]}" "except=${MSG[firewall.rich.except]}"
    "any=${MSG[firewall.rich.any]}" "any_family=${MSG[firewall.rich.any_family]}"
    "destination=${MSG[firewall.rich.destination]}" "except_destination=${MSG[firewall.rich.except_destination]}"
    "limit=${MSG[firewall.rich.limit]}" "ambiguous_action=${MSG[firewall.rich.ambiguous_action]}"
    "unknown_accept=${MSG[firewall.rich.unknown_accept]}" "unknown_source=${MSG[firewall.rich.unknown_source]}"
    "missing_field=${MSG[firewall.rich.missing_field]}" "invalid_saved=${MSG[firewall.rich.invalid_saved]}"
    "ambiguous_prefix=${MSG[firewall.rich.ambiguous_prefix]}" "parse_xml=${MSG[firewall.rich.parse_xml]}"
    "invalid_xml=${MSG[firewall.rich.invalid_xml]}" "prefix_changed=${MSG[firewall.rich.prefix_changed]}"
    "prefix_mismatch=${MSG[firewall.rich.prefix_mismatch]}" "invalid_rule=${MSG[firewall.rich.invalid_rule]}"
    "parse_failed=${MSG[firewall.rich.parse_failed]}"
  )
  python3 - "$1" "${4:-}" "${messages[@]}" 3<<<"$2" 4<<<"$3" <<'PY'
import ipaddress
import re
import shlex
import sys
from itertools import islice

msg = dict(item.split('=', 1) for item in sys.argv[3:])

def port_range(value):
    if re.fullmatch(r'[0-9]+(?:-[0-9]+)?', value):
        ports = sorted(set(int(part) for part in value.split('-')))
    else:
        try:
            from firewall.functions import getPortRange
        except ImportError:
            return value
        ports = getPortRange(value)
        if not isinstance(ports, (tuple, list)):
            return value
    return '-'.join(str(port) for port in ports)

def port_endpoint(tokens):
    if 'port' not in tokens:
        return None
    port_index = tokens.index('port')
    port, protocol = tokens[port_index + 1:port_index + 3]
    if not port.startswith('port=') or protocol not in {
        'protocol=tcp', 'protocol=udp', 'protocol=sctp', 'protocol=dccp'
    }:
        return None
    return '%s/%s' % (port_range(port.partition('=')[2]), protocol.partition('=')[2])

def simple_key(tokens):
    # Only compare bare accepts. Destination, rate, logging and priority
    # can change how a rule is applied and retain their own exact identities.
    if tokens[1:2] == ['priority=0']:
        tokens = tokens[:1] + tokens[2:]
    if len(tokens) != 8:
        return None
    rule, family, source, address, element, _, _, action = tokens
    if (rule != 'rule' or family not in ('family=ipv4', 'family=ipv6')
            or source != 'source' or not address.startswith('address=')
            or element != 'port' or action != 'accept'):
        return None
    endpoint = port_endpoint(tokens)
    if endpoint is None:
        return None
    value = address.partition('=')[2].replace('[', '').replace(']', '')
    return family, ipaddress.ip_network(value, strict=False), endpoint

def log_prefix_is_lossless(rule, tokens):
    prefixes = [token for token in tokens if token.startswith('prefix=')]
    _, marker, tail = rule.partition(' prefix="')
    if not marker:
        return not prefixes
    prefix, closing_quote, suffix = tail.partition('"')
    # Firewalld emits the prefix verbatim. More quotes can make a prefix
    # indistinguishable from a shorter prefix plus another quoted attribute.
    # Its parser also strips control characters before passing text to shlex.
    return bool(prefix and closing_quote and '"' not in suffix and '=' not in prefix
                and not re.search(r'[\x00-\x1f\x7f-\x9f]', prefix)
                and prefixes == ['prefix=' + prefix])

def port_rule(rule):
    tokens = shlex.split(rule)
    endpoint = port_endpoint(tokens)
    if endpoint is None:
        return None
    actions = [index for index, token in enumerate(tokens)
               if token in ('accept', 'drop', 'reject', 'mark')]
    if len(actions) > 1:
        raise ValueError(msg['ambiguous_action'])
    if not actions or tokens[actions[0]] != 'accept':
        return None
    action_options = tokens[actions[0] + 1:]
    if action_options and (len(action_options) not in (2, 3)
                           or action_options[0] != 'limit'
                           or not action_options[1].startswith('value=')
                           or len(action_options) == 3 and not action_options[2].startswith('burst=')):
        raise ValueError(msg['unknown_accept'])
    writable, lookup_source = 'no', '-'
    # In canonical output, source comes directly after the rule attributes.
    # A lossy log prefix can otherwise be mistaken for a source clause.
    source_index = 1
    while source_index < len(tokens) and tokens[source_index].startswith(('family=', 'priority=')):
        source_index += 1
    if tokens[0] == 'rule' and tokens[source_index:source_index + 1] == ['source']:
        index = source_index + 1
        inverted = tokens[index] == 'NOT'
        kind, _, source = tokens[index + inverted].partition('=')
        if kind == 'address':
            if not inverted:
                lookup_source = source.replace('[', '').replace(']', '') or '-'
                if log_prefix_is_lossless(rule, tokens):
                    writable = 'yes'
        elif kind == 'mac':
            source = 'MAC ' + source
        elif kind == 'ipset':
            source = 'ipset ' + source
        else:
            raise ValueError(msg['unknown_source'])
        label = msg['except' if inverted else 'from'] % (endpoint, source)
    else:
        family = next((token.partition('=')[2].upper()
                       for token in tokens if token.startswith('family=')), '')
        label = msg['any_family'] % (endpoint, family) if family else msg['any'] % endpoint
    if 'destination' in tokens:
        destination_index = tokens.index('destination') + 1
        inverted = tokens[destination_index] == 'NOT'
        kind, _, destination = tokens[destination_index + inverted].partition('=')
        if kind == 'ipset':
            destination = 'ipset ' + destination
        label += ' · ' + msg['except_destination' if inverted else 'destination'] % destination
    if action_options:
        label += ' · ' + msg['limit'] % action_options[1].partition('=')[2]
    return endpoint, writable, label, lookup_source

def rules(fd, zone_summary=False):
    with open(fd, encoding='utf-8') as handle:
        if zone_summary:
            for line in handle:
                if line.strip() == 'rich rules:':
                    break
            else:
                raise ValueError(msg['missing_field'])
        for line in handle:
            rule = line.strip()
            if rule:
                yield rule

def show_rows(selected_rule):
    rows, skipped = {}, set()
    for mode, fd in ((1, 3), (2, 4)):
        for rule in rules(fd, zone_summary=True):
            if rule in rows:
                previous, summary = rows[rule]
                rows[rule] = (previous | mode, summary)
                continue
            try:
                summary = port_rule(rule)
            except (ValueError, IndexError):
                skipped.add(rule)
                continue
            if summary is not None:
                rows[rule] = (mode, summary)
    visible = list(islice(rows, 100))
    if selected_rule in rows and selected_rule not in visible:
        visible[-1] = selected_rule
    print('%d\t%d' % (len(skipped), len(rows)))
    for rule in visible:
        mode, (endpoint, writable, label, lookup_source) = rows[rule]
        print('%d\t%s\t%s\t%s\t%s\t%s' % (mode, endpoint, writable, label, lookup_source, rule))

def matching_rule(fd, requested, key):
    equivalent = None
    for rule in rules(fd):
        if rule == requested:
            return rule
        try:
            if equivalent is None and simple_key(shlex.split(rule)) == key:
                equivalent = rule
        except (ValueError, IndexError):
            continue
    return equivalent

def check_saved_rules(zone_file):
    prefixes, needs_xml = [], False
    for rule in rules(4):
        tokens = shlex.split(rule)
        if tokens[:1] != ['rule']:
            raise ValueError(msg['invalid_saved'])
        if not log_prefix_is_lossless(rule, tokens):
            needs_xml = True
        values = [token.partition('=')[2] for token in tokens if token.startswith('prefix=')]
        if values:
            log_types = [token for token in tokens if token in ('log', 'nflog')]
            if len(values) != 1 or len(log_types) != 1:
                raise ValueError(msg['ambiguous_prefix'])
            prefixes.append((log_types[0], values[0]))
    if not needs_xml:
        return
    if not zone_file:
        sys.exit(2)

    # Saved writes reparse every rule in the zone. Check the XML behind
    # ambiguous CLI output, including prefixes on rules outside this menu.
    from xml.etree import ElementTree
    try:
        zone = ElementTree.parse(zone_file).getroot()
    except ElementTree.ParseError as error:
        raise ValueError(msg['parse_xml']) from error
    if zone.tag != 'zone':
        raise ValueError(msg['invalid_xml'])
    verified = []
    for log_type in ('log', 'nflog'):
        for element in zone.findall('./rule/' + log_type):
            prefix = element.get('prefix')
            if not prefix:
                continue
            if (re.search(r'["=\x00-\x1f\x7f-\x9f]', prefix)
                    or shlex.split('prefix="%s"' % prefix) != ['prefix=' + prefix]):
                raise ValueError(msg['prefix_changed'])
            verified.append((log_type, prefix))
    if sorted(prefixes) != sorted(verified):
        raise ValueError(msg['prefix_mismatch'])

try:
    if sys.argv[1] == 'match':
        requested = sys.argv[2]
        key = simple_key(shlex.split(requested))
        if key is None:
            raise ValueError(msg['invalid_rule'])
        runtime = matching_rule(3, requested, key)
        saved = matching_rule(4, requested, key)
        state = int(runtime is not None) + 2 * int(saved is not None)
        print('%d\t%s' % (state, runtime or saved or requested))
    elif sys.argv[1] == 'check-remove':
        summary = port_rule(sys.argv[2])
        if summary is None or summary[1] != 'yes':
            sys.exit(1)
    elif sys.argv[1] == 'check-saved':
        check_saved_rules(sys.argv[2])
    else:
        show_rows(sys.argv[2])
except (ValueError, IndexError, OSError) as error:
    print(msg['parse_failed'] % error, file=sys.stderr)
    sys.exit(1)
PY
}

rish_fw_rich_port_check_saved() {
  local saved="$1" status=0 zone_file
  rish_fw_rich_port_data check-saved "" "$saved" || status=$?
  if ((status == 0)); then return 0; fi
  if ((status == 2)) &&
      zone_file=$(rish_fw_cmd --permanent --path-zone="$RISH_FW_ZONE") &&
      [[ "$zone_file" == /* ]] &&
      rish_fw_rich_port_data check-saved "" "$saved" "$zone_file"; then
    return 0
  fi
  rish_fw_error "${MSG[firewall.rich.save_check_failed]}" "$RISH_FW_ZONE"
  return 1
}

rish_fw_rich_port_state() {
  local rule="$1" runtime saved state=0
  runtime=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --list-rich-rules) || return 1
  saved=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-rich-rules) || return 1
  if grep -Fxq -- "$rule" <<<"$runtime"; then state=1; fi
  if grep -Fxq -- "$rule" <<<"$saved"; then state=$((state | 2)); fi
  printf '%s\n' "$state"
}

rish_fw_rich_port_add() (
  local rule="$1" runtime saved match state output added_saved=0 reused_runtime=1
  rish_fw_active && rish_fw_lock || return 1
  if ! runtime=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --list-rich-rules) ||
      ! saved=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-rich-rules) ||
      ! match=$(rish_fw_rich_port_data match "$runtime" "$saved" "$rule"); then
    rish_fw_error "${MSG[firewall.rich.state_failed]}"
    return 1
  fi
  IFS=$'\t' read -r state rule <<<"$match"
  if (((state & 2) == 0)); then
    rish_fw_rich_port_check_saved "$saved" || return 1
    if output=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" 2>&1); then
      # An ALREADY_ENABLED response does not make this invocation the owner.
      if [[ "$output" == success ]]; then added_saved=1; fi
    fi
    [[ -z "$output" || "$output" == success ]] || printf '%s\n' "$output" >&2
    state=$(rish_fw_rich_port_state "$rule") || {
      rish_fw_error "${MSG[firewall.rich.verify_save_failed]}"
      return 1
    }
    if (((state & 2) == 0)); then
      rish_fw_error "${MSG[firewall.rich.not_saved]}"
      return 1
    fi
  fi
  if (((state & 1) == 0)); then
    if output=$(rish_fw_cmd --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" 2>&1); then
      if [[ "$output" == success ]]; then reused_runtime=0; fi
    fi
    [[ -z "$output" || "$output" == success ]] || printf '%s\n' "$output" >&2
    state=$(rish_fw_rich_port_state "$rule") || {
      rish_fw_error "${MSG[firewall.rich.verify_apply_failed]}"
      return 1
    }
  fi
  if [[ "$state" == 3 ]]; then
    if ((reused_runtime)); then
      printf '%s\n' "${MSG[firewall.rich.reused]}" >&2
    else
      printf '%s\n' "${MSG[firewall.rich.saved]}" >&2
    fi
    printf '%s\n' "$rule"
    return 0
  fi
  if [[ "$state" == 2 && "$added_saved" == 1 ]]; then
    rish_fw_quiet --permanent --zone="$RISH_FW_ZONE" --remove-rich-rule="$rule" || true
    if [[ "$(rish_fw_rich_port_state "$rule")" == 0 ]]; then
      rish_fw_error "${MSG[firewall.rich.add_rollback]}"
      return 1
    fi
  fi
  rish_fw_error "${MSG[firewall.rich.unconfirmed]}"
  return 1
)

rish_fw_rich_port_add_menu() {
  local selection_var="$1" spec parts start end protocol port address network new_rule prompt result=0
  printf -v prompt -- "${MSG[firewall.ports.prompt]}" "3306/tcp"
  read -r -p "$prompt" spec || return 0
  [[ -n "$spec" && "$spec" != $'\e' ]] || return 0
  parts=$(rish_fw_port_parts "$spec") || { rish_fw_pause; return 1; }
  read -r -p "${MSG[firewall.rich.source]}: " address || return 0
  [[ -n "$address" && "$address" != $'\e' ]] || return 0
  network=$(rish_fw_network "$address" source) || { rish_fw_pause; return 1; }
  read -r start end protocol <<<"$parts"
  port="$start"
  [[ "$start" == "$end" ]] || port+="-$end"
  printf -v new_rule 'rule family="ipv%s" source address="%s" port port="%s" protocol="%s" accept' \
    "$(rish_fw_family "$network")" "$network" "$port" "$protocol"
  printf '\n'
  rish_fw_field "${MSG[firewall.zone]}" "$RISH_FW_ZONE"
  rish_fw_field "${MSG[firewall.ports.range]}" "$port/$protocol"
  rish_fw_field "${MSG[firewall.rich.source]}" "$network"
  printf '%s\n' "${MSG[firewall.ports.persistent]}"
  rish_fw_confirm "${MSG[firewall.rich.confirm]}" || return 0
  if new_rule=$(rish_fw_rich_port_add "$new_rule"); then
    printf -v "$selection_var" '%s' "$new_rule"
  else
    result=$?
  fi
  rish_fw_pause
  return "$result"
}

rish_fw_rich_port_remove() (
  local rule="$1" port="$2" expected="$3" state saved remaining
  if ! rish_fw_rich_port_data check-remove "" "" "$rule"; then
    rish_fw_error "${MSG[firewall.rich.readonly]}"
    return 1
  fi
  rish_fw_active && rish_fw_port_guard "$port" && rish_fw_lock || return 1
  state=$(rish_fw_rich_port_state "$rule") || {
    rish_fw_error "${MSG[firewall.rich.verify_state_failed]}"
    return 1
  }
  if [[ "$state" != "$expected" || "$state" == 0 ]]; then
    rish_fw_error "${MSG[firewall.rich.changed]}"
    return 1
  fi
  # Remove the saved copy first so rollback never needs to recreate a timed rule.
  if ((state & 2)); then
    saved=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-rich-rules) || {
      rish_fw_error "${MSG[firewall.rich.saved_read_failed]}" "$RISH_FW_ZONE"
      return 1
    }
    rish_fw_rich_port_check_saved "$saved" || return 1
    rish_fw_quiet --permanent --zone="$RISH_FW_ZONE" --remove-rich-rule="$rule" || true
    saved=$(rish_fw_cmd --permanent --zone="$RISH_FW_ZONE" --list-rich-rules) || {
      rish_fw_error "${MSG[firewall.rich.verify_saved_removal_failed]}"
      return 1
    }
    if grep -Fxq -- "$rule" <<<"$saved"; then
      rish_fw_error "${MSG[firewall.rich.not_removed]}"
      return 1
    fi
  fi
  if ((state & 1)); then
    rish_fw_quiet --zone="$RISH_FW_ZONE" --remove-rich-rule="$rule" || true
  fi
  remaining=$(rish_fw_rich_port_state "$rule") || {
    rish_fw_error "${MSG[firewall.rich.verify_removal_failed]}"
    return 1
  }
  if [[ "$remaining" == 0 ]]; then
    printf -- "${MSG[firewall.rich.removed]}\n" "$RISH_FW_GREEN$port$RISH_FW_RESET"
    return 0
  fi
  if [[ "$state" == 3 && "$remaining" == 1 ]]; then
    if rish_fw_quiet --permanent --zone="$RISH_FW_ZONE" --add-rich-rule="$rule" &&
        [[ "$(rish_fw_rich_port_state "$rule")" == 3 ]]; then
      rish_fw_error "${MSG[firewall.rich.remove_rollback]}"
      return 1
    fi
    rish_fw_error "${MSG[firewall.rich.restore_failed]}"
  fi
  rish_fw_error "${MSG[firewall.rich.still_present]}"
  return 1
)

rish_fw_listening_ports_menu() (
  rish_fw_zone_fields "$1"
  printf '%s\n\n' "${MSG[firewall.ports.listening]}"
  if ! command -v ss >/dev/null; then
    rish_fw_error "${MSG[firewall.ports.ss_missing]}" ss iproute
  elif ! PYTHONIOENCODING=utf-8 python3 - "$RISH_FW_ZONE_INTERFACES" "$RISH_FW_GREEN" "$RISH_FW_RESET" \
    "${MSG[common.interface]}" "${MSG[common.interfaces]}" "${MSG[common.port]}" "${MSG[common.service]}" \
    "${MSG[firewall.ports.listening_on]}" "${MSG[firewall.ports.listening_empty]}" \
    "${MSG[firewall.ports.all_addresses]}" "${MSG[firewall.ports.all_ipv4]}" \
    "${MSG[firewall.ports.all_ipv6]}" "${MSG[firewall.ports.all_dual]}" <<'PY'
import ipaddress
import json
import os
import re
import subprocess
import sys
from collections import defaultdict

(zone_interfaces, green, reset, one_interface, many_interfaces, port_heading, service_heading,
 listening_on, empty, all_addresses, all_ipv4, all_ipv6, all_dual) = sys.argv[1:]
environment = dict(os.environ, LC_ALL='C')
environment.pop('COLUMNS', None)
services = {'sshd': 'SSH', 'httpd': 'Apache', 'mariadbd': 'MariaDB'}
process_pattern = re.compile(r'\("([^"]+)",pid=\d+,fd=\d+\)')
wildcards = {'*': all_addresses, '0.0.0.0': all_ipv4, '::': all_ipv6}


def output(*command):
    result = subprocess.run(command, env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            encoding='utf-8', errors='replace', timeout=4, check=True)
    if result.stderr.strip():
        raise ValueError(command[0])
    return result.stdout


def external_interfaces():
    interfaces = set()
    for family in ('-4', '-6'):
        for route in json.loads(output('ip', '-j', family, 'route', 'show', 'default')):
            paths = [route, *route.get('nexthops', [])]
            interfaces.update(path['dev'] for path in paths if path.get('dev'))
    return (interfaces or set(zone_interfaces.split())) - {'lo'}


def address_label(host, device, bindings):
    suffix = f' ({device})' if device else ''
    if host not in wildcards:
        return green + host + reset + suffix
    if host != '*' and ('*', device) in bindings:
        return ''
    if ('0.0.0.0', device) in bindings and ('::', device) in bindings and host != '*':
        return all_dual + suffix if host == '0.0.0.0' else ''
    return wildcards[host] + suffix


try:
    interfaces = external_interfaces()
    local_addresses = defaultdict(set)
    if interfaces:
        for link in json.loads(output('ip', '-j', 'address', 'show', 'scope', 'global')):
            if link['ifname'] in interfaces:
                for info in link.get('addr_info', []):
                    # ip can emit empty entries for addresses excluded by the scope filter.
                    local = info.get('local')
                    if local:
                        host = str(ipaddress.ip_address(local))
                        local_addresses[host].add(link['ifname'])

    rows = defaultdict(set)
    # Older ss versions wrap columns even when stdout is a pipe.
    sockets = output('ss', '-H', '-lntup')
    for socket in re.split(r'\n(?=(?:tcp|udp)[ \t])', sockets):
        fields = socket.split(None, 6)
        if len(fields) < 6 or fields[0] not in ('tcp', 'udp'):
            continue
        endpoint, port = fields[4].rsplit(':', 1)
        if not port.isdecimal():
            continue
        host, _, device = endpoint.replace(']', '').lstrip('[').partition('%')
        if device and device not in interfaces:
            continue
        if host != '*':
            address = ipaddress.ip_address(host)
            if address.version == 6 and address.ipv4_mapped:
                address = address.ipv4_mapped
            host = str(address)
            if address.is_loopback or (not address.is_unspecified and host not in local_addresses):
                continue
            if device and not address.is_unspecified and device not in local_addresses[host]:
                continue
        names = process_pattern.findall(fields[6]) if len(fields) == 7 else []
        names = {services.get(name, name) for name in names if name.isprintable()}
        service = ', '.join(sorted(names)) or '—'
        rows[(int(port), fields[0].upper(), service)].add((host, device))
except (OSError, KeyError, ValueError, subprocess.SubprocessError):
    sys.exit(1)

if interfaces:
    heading = one_interface if len(interfaces) == 1 else many_interfaces
    print(f"{heading}: {green}{', '.join(sorted(interfaces))}{reset}\n")
if not rows:
    print(empty)
    sys.exit(0)

port_width = max(9, len(port_heading))
service_width = max(len(service_heading), max(len(key[2]) for key in rows))
print(f"{port_heading:<{port_width}} │ {service_heading:<{service_width}} │ {listening_on}")
for (port, protocol, service), bindings in sorted(rows.items()):
    label = f'{port}/{protocol}'
    addresses = []
    for host, device in sorted(bindings):
        display = address_label(host, device, bindings)
        if display:
            addresses.append(display)
    padding = ' ' * (port_width - len(label))
    print(f'{green}{label}{reset}{padding} │ {service:<{service_width}} │ {addresses[0]}')
    for address in addresses[1:]:
        print(f"{'':<{port_width}} │ {'':<{service_width}} │ {address}")
PY
  then
    rish_fw_error "${MSG[firewall.ports.listening_failed]}"
  fi
  printf '\n'
  vertical_menu current 2 0 25 "${MSG[common.back]}" || true
)

rish_fw_ports_menu() {
  local choice=0 value kind action mode values info_rc action_label kind_label prompt result=0
  local services_label ports_label item
  local runtime saved rows skipped rule_total row rule port state writable rule_label lookup_source i last first columns lines
  local page=0 page_size=12 rich_ok selected_rule="" default menu_mode menu_width menu_height row_width context_choice
  local -a items actions rule_rows
  local -a scopes=("" "${MSG[firewall.ports.runtime]}" "${MSG[firewall.ports.permanent]}" "${MSG[firewall.ports.both]}")
  local -a context_items=("${MSG[common.info]}" "${MSG[common.delete]}" "${MSG[common.back]}")
  local context_columns=0
  for item in "${context_items[@]}"; do
    if ((19 + ${#item} > context_columns)); then context_columns=$((19 + ${#item})); fi
  done
  while true; do
    printf '\n'
    rish_fw_field "${MSG[firewall.zone]}" "$RISH_FW_ZONE"
    rich_ok=1
    for mode in runtime permanent; do
      local -a flag=()
      if [[ "$mode" == runtime ]]; then
        services_label="${MSG[firewall.ports.services_runtime]}"
        ports_label="${MSG[firewall.ports.ports_runtime]}"
      else
        flag=(--permanent)
        services_label="${MSG[firewall.ports.services_permanent]}"
        ports_label="${MSG[firewall.ports.ports_permanent]}"
      fi
      values=$(rish_fw_cmd "${flag[@]}" --zone="$RISH_FW_ZONE" --list-all); info_rc=$?
      if [[ "$mode" == runtime ]]; then runtime="$values"; else saved="$values"; fi
      [[ "$info_rc" == 0 ]] || rich_ok=0
      rish_fw_zone_fields "$values"
      if [[ "$info_rc" == 0 && "$RISH_FW_ZONE_FIELDS" == *' services '* ]]; then
        rish_fw_field "$services_label" "${RISH_FW_ZONE_SERVICES:-${MSG[common.none]}}"
      else
        rish_fw_field "$services_label" "${MSG[common.read_failed]}" "$RISH_FW_YELLOW"
      fi
      if [[ "$info_rc" == 0 && "$RISH_FW_ZONE_FIELDS" == *' ports '* ]]; then
        rish_fw_field "$ports_label" "${RISH_FW_ZONE_PORTS:-${MSG[common.none]}}"
      else
        rish_fw_field "$ports_label" "${MSG[common.read_failed]}" "$RISH_FW_YELLOW"
      fi
    done

    items=("${MSG[firewall.ports.open_port]}" "${MSG[firewall.ports.close_port]}"
           "${MSG[firewall.ports.open_service]}" "${MSG[firewall.ports.close_service]}"
           "${MSG[firewall.ports.open_source]}" "${MSG[firewall.ports.listening]}")
    actions=(add-port remove-port add-service remove-service add-rich-port listening-ports)
    menu_mode=current; menu_width=38; menu_height=0; default=""
    rule_rows=()
    if ((rich_ok)) && rows=$(rish_fw_rich_port_data rows "$runtime" "$saved" "$selected_rule"); then
      IFS=$'\t' read -r skipped rule_total <<<"${rows%%$'\n'*}"
      if [[ "$rows" == *$'\n'* ]]; then
        mapfile -t rule_rows <<<"${rows#*$'\n'}"
      elif [[ "$skipped" == 0 ]]; then
        rish_fw_field "${MSG[firewall.ports.rich_rules]}" "${MSG[common.none]}"
      fi
      if ((rule_total > ${#rule_rows[@]})); then
        printf "${MSG[firewall.ports.shown]}\n" \
          "${RISH_FW_YELLOW}${#rule_rows[@]}${RISH_FW_RESET}" "${RISH_FW_YELLOW}$rule_total${RISH_FW_RESET}"
      fi
      if [[ "$skipped" != 0 ]]; then
        rish_fw_field "${MSG[firewall.ports.skipped]}" "$skipped" "$RISH_FW_YELLOW"
      fi
    else
      rish_fw_field "${MSG[firewall.ports.rich_rules]}" "${MSG[common.read_failed]}" "$RISH_FW_YELLOW"
    fi
    if ((${#rule_rows[@]} > 0)); then
      if [[ -n "$selected_rule" ]]; then
        for i in "${!rule_rows[@]}"; do
          if [[ "${rule_rows[$i]}" == *$'\t'"$selected_rule" ]]; then
            page=$((i / page_size))
            break
          fi
        done
      fi
      if ((page * page_size >= ${#rule_rows[@]})); then page=$(((${#rule_rows[@]} - 1) / page_size)); fi
      first=$((page * page_size))
      last=$((first + page_size))
      columns=$(tput cols 2>/dev/null) || columns=80
      [[ "$columns" =~ ^[1-9][0-9]{0,4}$ ]] || columns=80
      row_width=$((columns - 9)); ((row_width >= 1)) || row_width=1
      # Reserve room for the connector and context menu when both menus fit.
      if ((columns >= menu_width + context_columns)); then row_width=$((columns - context_columns)); fi
      ((menu_width <= row_width)) || menu_width=$row_width
      printf '%s\n' "${MSG[common.actions_hint]}"
      menu_mode=current_noclear
      if [[ -t 0 ]]; then
        lines=$(tput lines 2>/dev/null) || lines=24
        menu_height=$((lines - $(get_cursor_row) - ${#context_items[@]}))
        ((menu_height >= 1)) || menu_height=1
      fi
      for ((i=first; i<last && i<${#rule_rows[@]}; i++)); do
        IFS=$'\t' read -r state port writable rule_label lookup_source rule <<<"${rule_rows[$i]}"
        row="$rule_label · ${scopes[$state]}"
        if ((${#row} > row_width)); then row="${row:0:row_width-1}…"; fi
        [[ "$rule" != "$selected_rule" ]] || default=${#items[@]}
        items+=("$row"); actions+=("rule:$i")
      done
      if ((page > 0)); then items+=("${MSG[common.previous_page]}"); actions+=(prev); fi
      if ((last < ${#rule_rows[@]})); then items+=("${MSG[common.next_page]}"); actions+=(next); fi
    fi
    default=${default:-${#items[@]}}
    items+=("${MSG[common.back]}")
    choice=0
    vertical_menu "$menu_mode" 2 "$menu_height" "$menu_width" "default=$default" "${items[@]}" || choice=$?
    case "${actions[$choice]:-back}" in
      add-port) kind=port; action=add; break ;;
      remove-port) kind=port; action=remove; break ;;
      add-service) kind=service; action=add; break ;;
      remove-service) kind=service; action=remove; break ;;
      add-rich-port)
        if [[ "$menu_mode" == current_noclear ]]; then
          clear
          rish_fw_header
        fi
        rish_fw_rich_port_add_menu selected_rule || true
        ;;
      listening-ports)
        clear
        rish_fw_listening_ports_menu "$runtime"
        ;;
      prev) page=$((page - 1)); selected_rule="" ;;
      next) page=$((page + 1)); selected_rule="" ;;
      rule:*)
        i="${actions[$choice]#rule:}"
        IFS=$'\t' read -r state port writable rule_label lookup_source rule <<<"${rule_rows[$i]}"
        selected_rule="$rule"
        context_choice=0
        if [[ "$writable" == yes ]]; then
          rish_fw_context_menu "${context_items[@]}" || context_choice=$?
        else
          rish_fw_context_menu "${context_items[0]}" "${context_items[2]}" || context_choice=$?
        fi
        if ((context_choice == 0)) || [[ "$writable" == yes && "$context_choice" == 1 ]]; then
          clear
          rish_fw_field "${MSG[firewall.zone]}" "$RISH_FW_ZONE"
          rish_fw_field "${MSG[common.rule]}" "$rule"
          rish_fw_field "${MSG[common.status]}" "${scopes[$state]}"
          if ((context_choice == 0)); then
            if [[ "$lookup_source" != - ]]; then
              printf '\n'
              rish_fw_ip_lookup "$lookup_source" || true
            fi
            rish_fw_pause
          elif rish_fw_confirm "${MSG[firewall.ports.delete_confirm]}"; then
            rish_fw_rich_port_remove "$rule" "$port" "$state" || true
            rish_fw_pause
          fi
        fi
        ;;
      *) return 0 ;;
    esac
    clear
    rish_fw_header
  done
  if [[ "$menu_mode" == current_noclear ]]; then
    clear
    rish_fw_header
  fi
  if [[ "$kind" == port ]]; then
    printf -v prompt -- "${MSG[firewall.ports.prompt]}" '443/tcp'
    kind_label="${MSG[firewall.ports.range]}"
  else
    prompt="${MSG[firewall.ports.service_prompt]}"
    kind_label="${MSG[common.service]}"
  fi
  read -r -p "$prompt" value || return 0
  [[ -n "$value" && "$value" != $'\e' ]] || return 0
  action_label="${MSG[firewall.ports.allow]}"
  [[ "$action" != remove ]] || action_label="${MSG[firewall.ports.deny]}"
  printf '\n'
  rish_fw_field "${MSG[firewall.zone]}" "$RISH_FW_ZONE"
  rish_fw_field "$kind_label" "$value"
  rish_fw_field "${MSG[common.action]}" "$action_label" "$RISH_FW_YELLOW"
  printf '%s\n' "${MSG[firewall.ports.persistent]}"
  rish_fw_confirm "${MSG[firewall.ports.confirm]}" || return 0
  rish_fw_endpoint_change "$kind" "$value" "$action" || result=$?
  rish_fw_pause
  return "$result"
}

# MC context is optional. Do not source site helpers: reading logs needs no credentials.
rish_fw_site_context() {
  local result
  RISH_FW_SITE_NAME=""; RISH_FW_SITE_LOG=""
  result=$(python3 - "$1" "$2" "${RISH_FIREWALL_TEST_MODE:-0}" "${RISH_FIREWALL_WWW_ROOT:-}" "${RISH_FIREWALL_VHOST_DIR:-}" <<'PY'
import os, re, sys
directory, site, testing, test_root, test_vhosts = sys.argv[1:]
root = os.path.realpath(test_root if testing == '1' and test_root else '/var/www')
vhosts = os.path.realpath(test_vhosts if testing == '1' and test_vhosts else '/etc/httpd/conf.d')
try:
    if len(site) > 253 or not re.fullmatch(r'([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?', site):
        raise ValueError()
    directory = os.path.abspath(directory)
    relative = os.path.relpath(os.path.realpath(directory), root).split(os.sep)
    if len(relative) != 2 or relative[1] != 'www' or not re.fullmatch(r'[A-Za-z0-9_-]+', relative[0]):
        raise ValueError()
    user = relative[0]
    parent = os.path.join(root, user, 'www')
    selected = os.path.join(parent, site)
    if not os.path.isdir(selected) or os.path.realpath(selected) != selected:
        raise ValueError()
    conf = os.path.join(vhosts, site + '.conf')
    if not os.path.isfile(conf) or os.path.islink(conf):
        raise ValueError()
    with open(conf, encoding='utf-8') as handle:
        content = handle.read()
    documents = re.findall(r'^\s*DocumentRoot\s+(?:"([^"]+)"|(\S+))\s*$', content, re.MULTILINE | re.IGNORECASE)
    if not documents:
        raise ValueError()
    for quoted, plain in documents:
        document = os.path.realpath(quoted or plain)
        if not os.path.isdir(document) or not (document == selected or document.startswith(selected + os.sep)):
            raise ValueError()
    log = os.path.join(root, user, 'logs', site + '-access-log')
    if os.path.realpath(log) != log:
        raise ValueError()
    print(site)
    print(log)
except (OSError, ValueError, UnicodeError):
    sys.exit(1)
PY
  ) || return 1
  { IFS= read -r RISH_FW_SITE_NAME; IFS= read -r RISH_FW_SITE_LOG; } <<<"$result"
}

# Read a fixed tail snapshot, not the whole log. Bound bytes as well as line count.
rish_fw_access_stats() (
  local work
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_whitelist_read "$work/whitelist" || return 1
  python3 - "$@" "$work/whitelist" "${MSG[firewall.access.limits]}" "${MSG[firewall.access.regular_file]}" \
    "${MSG[firewall.access.log_changed]}" "${MSG[firewall.access.log_shrunk]}" "${MSG[firewall.access.read_failed]}" <<'PY'
import bisect, collections, datetime, ipaddress, json, os, re, stat, sys
(path, site, lines, top, output, whitelist_path, limits, regular_file,
 log_changed, log_shrunk, read_failed) = sys.argv[1:]
with open(whitelist_path, encoding='utf-8') as handle:
    whitelist = [str(ipaddress.ip_network(line.strip())) for line in handle if line.strip()]
protected = {}
for family in (4, 6):
    networks = ipaddress.collapse_addresses(ipaddress.ip_network(value) for value in whitelist
                                          if ipaddress.ip_network(value).version == family)
    pairs = [(int(net.network_address), int(net.broadcast_address)) for net in networks]
    protected[family] = ([pair[0] for pair in pairs], [pair[1] for pair in pairs])
def excluded_address(value):
    ip = ipaddress.ip_address(value)
    starts, ends = protected[ip.version]
    index = bisect.bisect_right(starts, int(ip)) - 1
    return index >= 0 and int(ip) <= ends[index]
def clean(value):
    # Отличаем байт FF от буквального текста «\xff». Управляющие символы
    # также выводим по байтам, чтобы в терминал не попали управляющие коды.
    value = value.replace('\\', '\\\\')
    if value.isprintable():
        return value or '-'
    return ''.join(c if c.isprintable() else
                   ''.join('\\x%02x' % b for b in c.encode('utf-8', 'surrogateescape')) for c in value)
quoted = rb'"((?:[^"\\]|\\.)*)"'
pattern = re.compile(rb'^(\S+)\s+\S+\s+\S+\s+\[([^\]]+)\]\s+' + quoted + rb'\s+([1-5][0-9]{2})\s+(?:[0-9]+|-)\s+' + quoted + rb'\s+' + quoted + rb'\s*$')
months = {name: number for number, name in enumerate(('Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'), 1)}
def timestamp(value):
    match = re.fullmatch(r'(\d{2})/([A-Za-z]{3})/(\d{4}):(\d{2}):(\d{2}):(\d{2}) ([+-])(\d{2})(\d{2})', value)
    if not match:
        raise ValueError()
    day, month, year, hour, minute, second, sign, offset_hour, offset_minute = match.groups()
    if int(offset_hour) > 23 or int(offset_minute) > 59:
        raise ValueError()
    offset = datetime.timedelta(hours=int(offset_hour), minutes=int(offset_minute))
    zone = datetime.timezone(offset if sign == '+' else -offset)
    return datetime.datetime(int(year), months[month], int(day), int(hour), int(minute), int(second), tzinfo=zone)
def text(value):
    if b'\\' not in value:
        return value.decode('utf-8', 'surrogateescape')
    def replace(match):
        if match.group(1):
            return bytes([int(match.group(1), 16)])
        char = match.group(2)
        return {b'n': b'\n', b'r': b'\r', b't': b'\t', b'b': b'\b', b'v': b'\v'}.get(char, char)
    return re.sub(rb'\\(?:x([0-9a-fA-F]{2})|(.))', replace, value).decode('utf-8', 'surrogateescape')
def parse(line):
    if len(line) > 65536:
        return None
    match = pattern.fullmatch(line)
    if not match:
        return None
    raw_ip, date, request, status, referer, agent = match.groups()
    try:
        raw_ip = raw_ip.decode('ascii')
        if '%' in raw_ip:
            return None
        address = ipaddress.ip_address(raw_ip)
        if address.version == 6 and address.ipv4_mapped:
            address = address.ipv4_mapped
        address = str(address)
        label = date.decode('ascii')
        moment = timestamp(label)
    except (ValueError, KeyError, UnicodeError):
        return None
    return address, label, moment, int(status), request, agent

def request_parts(request):
    # У ошибочных запросов встречаются лишние пробелы, в том числе внутри URL.
    raw = text(request)
    parts = raw.split(None, 1)
    if len(parts) != 2:
        return '-', clean(raw)
    method, target = parts
    fields = target.rsplit(None, 1)
    if len(fields) == 2 and re.fullmatch(r'HTTP/[0-9]+(?:\.[0-9]+)?', fields[1]):
        target = fields[0]
    return clean(method), clean(target)

def save_requests(handle, records):
    # Apache может записать одновременно обслуженные запросы не по времени начала.
    records.sort(key=lambda record: record[0])
    zone = records[0][0].tzinfo
    start = records[0][0].strftime('%d.%m.%Y %H:%M:%S')
    groups = {key: collections.Counter() for key in ('errors', 'success', 'other3xx', 'info')}
    last, agents = {}, collections.Counter()
    indices = {'timeline': [], 'all_errors': []}
    def write(data):
        offset = handle.tell()
        handle.write((json.dumps(data, ensure_ascii=False) + '\n').encode('utf-8'))
        return offset
    for i, (moment, status, request, agent) in enumerate(records):
        records[i] = None  # Не держим исходные запросы в памяти вместе со сводкой.
        method, target = request_parts(request)
        agent = clean(text(agent))
        stamp = moment.astimezone(zone).strftime('%d.%m.%Y %H:%M:%S')
        group = 'errors' if status >= 400 else 'other3xx' if status >= 300 else 'success' if status >= 200 else 'info'
        key = (status, method, target)
        groups[group][key] += 1
        last[key] = stamp
        agents[agent] += 1
        offset = write([stamp, status, method, target, agent])
        indices['timeline'].append(offset)
        if status >= 400:
            indices['all_errors'].append(offset)
    # В общей статистике оставляем только смещение карточки. В меню читаем одну
    # страницу по индексу, даже если между двумя ошибками тысячи запросов.
    detail = {'start': start, 'end': stamp, 'agents': agents.most_common(5), 'groups': {}, 'pages': {}}
    for group, hits in groups.items():
        if hits:
            if group == 'other3xx' and all(key[0] in (301, 302, 303, 307, 308) for key in hits):
                group = 'redirects'
            detail['groups'][group] = [sum(hits.values()), len(hits),
                                       [[*key, count, last[key]] for key, count in hits.most_common(30)]]
    for mode, offsets in indices.items():
        detail['pages'][mode] = [write(offsets[i:i+200]) for i in range(0, len(offsets), 200)]
    return write(detail)

try:
    lines, top = int(lines), int(top)
    if not 1 <= lines <= 200000 or not 1 <= top <= 200:
        raise ValueError(limits)
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, 'O_NOFOLLOW', 0))
    with os.fdopen(fd, 'rb') as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(regular_file)
        position, size = info.st_size, info.st_size
        chunks, newline_count, received = [], 0, 0
        byte_limit = 32 * 1024 * 1024
        while position > 0 and newline_count < lines + 2 and received < byte_limit:
            length = min(65536, position, byte_limit - received)
            position -= length
            handle.seek(position)
            chunk = handle.read(length)
            if len(chunk) != length:
                raise ValueError(log_changed)
            chunks.append(chunk)
            newline_count += chunk.count(b'\n')
            received += length
        if os.fstat(handle.fileno()).st_size < size:
            raise ValueError(log_shrunk)
    data = b''.join(reversed(chunks))
    del chunks
    selected = data.split(b'\n')
    del data
    if position > 0:
        selected = selected[1:]  # The first fragment can start in the middle of a line.
    selected = selected[:-1][-lines:]  # Ignore the final, possibly incomplete request.
    counts, errors4, errors5 = collections.Counter(), collections.Counter(), collections.Counter()
    parsed, excluded, invalid = 0, 0, 0
    start, end, start_label, end_label = None, None, '', ''
    for line in selected:
        record = parse(line)
        if record is None:
            invalid += 1
            continue
        address, label, moment, status, request, agent = record
        if excluded_address(address):
            excluded += 1
            continue
        parsed += 1
        counts[address] += 1
        errors4[address] += int(400 <= status < 500)
        errors5[address] += int(500 <= status < 600)
        if start is None or moment < start:
            start, start_label = moment, label
        if end is None or moment > end:
            end, end_label = moment, label
    addresses = sorted(counts, key=lambda ip: (-counts[ip], ipaddress.ip_address(ip).version, int(ipaddress.ip_address(ip))))[:top]
    records = {ip: [] for ip in addresses}
    line_count = len(selected)
    for line in selected:
        record = parse(line)
        if record is None or record[0] not in records:
            continue
        address, label, moment, status, request, agent = record
        records[address].append((moment, status, request, agent))
    del selected
    rows = []
    with open(output + '.requests', 'wb') as history:
        for ip in addresses:
            rows.append({'ip': ip, 'requests': counts[ip], 'share': round(100.0 * counts[ip] / parsed, 2),
                         'errors4': errors4[ip], 'errors5': errors5[ip],
                         'detail': save_requests(history, records.pop(ip))})
    result = {'site': site, 'log': path, 'requested_lines': lines, 'top': top,
              'lines': line_count, 'parsed': parsed, 'skipped': invalid, 'excluded': excluded,
              'whitelist': whitelist,
              'unique': len(counts), 'period_start': start_label, 'period_end': end_label,
              'byte_limited': position > 0 and received >= byte_limit and newline_count < lines + 2, 'rows': rows}
    with open(output, 'w', encoding='utf-8') as handle:
        json.dump(result, handle, ensure_ascii=False)
except (OSError, ValueError, UnicodeError) as error:
    print(read_failed % error, file=sys.stderr)
    sys.exit(1)
PY
)

rish_fw_access_export() (
  local work
  local -a messages=(
    "title=${MSG[firewall.menu.access]}" "log=${MSG[common.log]}" "period=${MSG[common.period]}"
    "requests=${MSG[common.requests]}" "share=${MSG[common.share]}"
    "root=${MSG[firewall.access.export_root]}" "permissions=${MSG[firewall.access.export_permissions]}"
    "whitelist_changed=${MSG[firewall.access.whitelist_changed]}" "invalid_site=${MSG[firewall.access.invalid_site]}"
    "summary=${MSG[firewall.access.export_summary]}" "edit=${MSG[firewall.access.export_edit]}"
    "zones=${MSG[firewall.access.export_zones]}" "no_network=${MSG[firewall.access.no_network]}"
    "unknown_asn=${MSG[firewall.access.unknown_asn]}" "unknown_country=${MSG[firewall.access.unknown_country]}"
    "forbidden=${MSG[firewall.access.forbidden]}" "empty=${MSG[firewall.access.export_empty]}"
    "failed=${MSG[firewall.access.export_failed]}"
  )
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  rish_fw_whitelist_read "$work/whitelist" || return 1
  python3 - "$1" "$2" "${3:-/root}" "${RISH_FIREWALL_TEST_MODE:-0}" "$work/whitelist" "${messages[@]}" <<'PY'
import datetime, ipaddress, json, os, re, stat, sys, tempfile, unicodedata
source, ownership, directory, testing, whitelist_path, *messages = sys.argv[1:]
msg = dict(item.split('=', 1) for item in messages)
def clean(value):
    if not isinstance(value, str):
        return ''
    return ' '.join(''.join(' ' if unicodedata.category(c).startswith('C') else c for c in value).split())[:240]
path = None
try:
    if testing != '1' and directory != '/root':
        raise ValueError(msg['root'] % '/root')
    info = os.lstat(directory)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise ValueError(msg['permissions'])
    with open(source, encoding='utf-8') as handle:
        stats = json.load(handle)
    with open(ownership, encoding='utf-8') as handle:
        owners = json.load(handle)
    with open(whitelist_path, encoding='utf-8') as handle:
        whitelist = [str(ipaddress.ip_network(line.strip())) for line in handle if line.strip()]
    if stats.get('whitelist', []) != whitelist:
        raise ValueError(msg['whitelist_changed'])
    site = stats['site']
    if len(site) > 253 or not re.fullmatch(r'([a-z0-9-]+\.)+[a-z0-9-]+', site):
        raise ValueError(msg['invalid_site'])
    content = [
        '# ' + msg['title'] % site,
        '# %s: %s' % (msg['log'], clean(stats['log'])),
        '# %s: %s — %s' % (msg['period'], clean(stats['period_start']), clean(stats['period_end'])),
        '# ' + msg['summary'] % (stats['lines'], stats['parsed'], stats['skipped'], stats.get('excluded', 0)),
        '# ' + msg['edit'], '# ' + msg['zones'], ''
    ]
    count = 0
    for row in stats['rows']:
        ip = ipaddress.ip_address(row['ip'])
        item = owners.get(str(ip), {})
        comment = '%s=%d; %s=%.2f%%; 4xx=%d; 5xx=%d; %s; %s; %s' % (
            msg['requests'], row['requests'], msg['share'], row['share'], row['errors4'], row['errors5'],
            clean(item.get('organization') or item.get('name')) or msg['no_network'],
            clean(item.get('asn')) or msg['unknown_asn'], clean(item.get('country')) or msg['unknown_country'])
        forbidden = ip.is_unspecified or ip in ipaddress.ip_network('127.0.0.0/8' if ip.version == 4 else '::1/128')
        content.append(('# ' if forbidden else '') + str(ip) + ' # ' + comment + ('; ' + msg['forbidden'] if forbidden else ''))
        count += int(not forbidden)
    if count == 0:
        raise ValueError(msg['empty'])
    # mkstemp never overwrites an existing report and creates the file with mode 0600.
    # A full domain can be 253 bytes; keep the filename below filesystem limits.
    prefix = 'ipset-%s-%s-' % (site[:120], datetime.datetime.now().strftime('%Y%m%d-%H%M%S'))
    fd, path = tempfile.mkstemp(prefix=prefix, suffix='.txt', dir=directory)
    with os.fdopen(fd, 'w', encoding='utf-8', newline='\n') as handle:
        handle.write('\n'.join(content) + '\n')
    print(path)
except (OSError, ValueError, TypeError, KeyError) as error:
    if path:
        os.unlink(path)
    print(msg['failed'] % error, file=sys.stderr)
    sys.exit(1)
PY
)


rish_fw_access_table() {
  local result line stage=0
  local -a messages=(
    "ban=${MSG[firewall.access.ban]}" "permanent=${MSG[firewall.access.permanent]}"
    "temporary=${MSG[firewall.access.temporary]}" "unsaved=${MSG[firewall.access.unsaved]}"
    "requests=${MSG[common.requests]}" "share=${MSG[common.share]}" "owner=${MSG[firewall.access.owner]}"
    "summary=${MSG[firewall.access.summary]}" "counts=${MSG[firewall.access.counts]}"
    "empty=${MSG[firewall.access.period_empty]}" "no_data=${MSG[common.no_data]}"
    "limit=${MSG[firewall.access.byte_limit]}" "mib=${MSG[common.mib]}"
  )
  RISH_FW_ACCESS_LABELS=(); RISH_FW_ACCESS_IPS=()
  result=$(python3 - "$1" "$2" "$3" "$RISH_FW_GREEN" "$RISH_FW_YELLOW" "$RISH_FW_RESET" \
    "${4:-}" "$RISH_FW_ZONE" "${messages[@]}" <<'PY'
import bisect, datetime, ipaddress, json, sys
source, ownership, columns, green, yellow, reset, coverage, zone, *messages = sys.argv[1:]
msg = dict(item.split('=', 1) for item in messages)
with open(source, encoding='utf-8') as handle:
    stats = json.load(handle)
with open(ownership, encoding='utf-8') as handle:
    owners = json.load(handle)
try:
    with open(coverage, encoding='utf-8') as handle:
        bans = json.load(handle)
    if bans['zone'] != zone:
        raise ValueError()
    ranges = {}
    for kind in ('runtime', 'permanent', 'temporary'):
        for family in ('4', '6'):
            starts, ends = [], []
            for pair in bans[kind][family]:
                if (len(pair) != 2 or any(type(value) is not int for value in pair) or
                        not 0 <= pair[0] <= pair[1] < 2 ** (32 if family == '4' else 128) or
                        ends and pair[0] <= ends[-1]):
                    raise ValueError()
                starts.append(pair[0]); ends.append(pair[1])
            ranges[(kind, family)] = (starts, ends)
except (OSError, ValueError, KeyError, TypeError, UnicodeError):
    ranges = None
def ban_status(address):
    if ranges is None:
        return '?'
    ip = ipaddress.ip_address(address)
    def covered(kind):
        starts, ends = ranges[(kind, str(ip.version))]
        index = bisect.bisect_right(starts, int(ip)) - 1
        return index >= 0 and int(ip) <= ends[index]
    if covered('runtime'):
        return msg['permanent'] if covered('permanent') else msg['unsaved']
    if covered('temporary'):
        return msg['temporary']
    return '—'
columns = max(30, int(columns) - 9)
def clip(value, width):
    return value if len(value) <= width else value[:max(0, width - 1)] + '…'
def error_counts(row):
    return '%s/%s' % (row['errors4'], row['errors5'])
ip_width = max([len('IP')] + [len(row['ip']) for row in stats['rows']])
ban_width = max(len(msg[key]) for key in ('ban', 'permanent', 'temporary', 'unsaved'))
count_width = max([len(msg['requests'])] + [len(str(row['requests'])) for row in stats['rows']])
share_width = max(6, len(msg['share']))
error_width = max([9] + [len(error_counts(row)) for row in stats['rows']])
errors = columns >= 79
def render(ip, ban, requests, share, error, owner):
    left = '%-*s │ %-*s │ %*s │ %*s' % (ban_width, ban, ip_width, ip, count_width, requests, share_width, share)
    if errors:
        left += ' │ %*s' % (error_width, error)
    width = max(1, columns - len(left) - 3)
    return clip(left + ' │ ' + clip(owner, width), columns)
def value(number):
    return green + str(number) + reset
def period():
    if not stats['period_start'] or not stats['period_end']:
        return msg['empty']
    months = {name: number for number, name in enumerate(('Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'), 1)}
    def moment(stamp):
        day, month, rest = stamp.split('/', 2)
        return datetime.datetime.strptime('%s/%s/%s' % (day, months[month], rest), '%d/%m/%Y:%H:%M:%S %z')
    first, last = moment(stats['period_start']), moment(stats['period_end'])
    last = last.astimezone(first.tzinfo)
    if first == last:
        return first.strftime('%d.%m.%Y %H:%M:%S')
    if first.date() == last.date():
        return first.strftime('%d.%m.%Y %H:%M:%S') + '–' + last.strftime('%H:%M:%S')
    return first.strftime('%d.%m.%Y %H:%M:%S') + ' — ' + last.strftime('%d.%m.%Y %H:%M:%S')
print(msg['summary'] % tuple(
    value(stats.get(key, 0)) for key in ('lines', 'requested_lines', 'parsed', 'skipped', 'excluded')))
counts = msg['counts'] % (value(stats['unique']), value(len(stats['rows'])), value(stats.get('top', 20)))
if stats['byte_limited']:
    counts += ' · ' + msg['limit'] % (yellow + '32 ' + msg['mib'] + reset)
print(counts)
print(period())
print(render('IP', msg['ban'], msg['requests'], msg['share'], '4xx/5xx', msg['owner']))
for row in stats['rows']:
    item = owners.get(row['ip'], {})
    owner = ' / '.join(value for value in (item.get('organization') or item.get('name') or msg['no_data'], item.get('asn'), item.get('country')) if value)
    print(render(row['ip'], ban_status(row['ip']), row['requests'], '%.1f%%' % row['share'], error_counts(row), owner) + '\t' + row['ip'])
PY
  ) || return 1
  while IFS= read -r line; do
    case "$stage" in
      0) RISH_FW_ACCESS_SUMMARY="$line" ;;
      1) RISH_FW_ACCESS_COUNTS="$line" ;;
      2) RISH_FW_ACCESS_PERIOD="$line" ;;
      3) RISH_FW_ACCESS_HEADER="$line" ;;
      *) RISH_FW_ACCESS_LABELS+=("${line%%$'\t'*}"); RISH_FW_ACCESS_IPS+=("${line#*$'\t'}") ;;
    esac
    stage=$((stage+1))
  done <<<"$result"
}

rish_fw_access_prefix() {
  python3 - "$1" "$2" <<'PY'
import ipaddress, json, sys
try:
    with open(sys.argv[1], encoding='utf-8') as handle:
        owners = json.load(handle)
    address = ipaddress.ip_address(sys.argv[2])
    prefix = owners.get(str(address), {}).get('prefix', '')
    if not isinstance(prefix, str) or '%' in prefix:
        sys.exit(1)
    network = ipaddress.ip_network(prefix, strict=False)
    loopback = ipaddress.ip_network('127.0.0.0/8' if network.version == 4 else '::1/128')
    if (network.version != address.version or address not in network or
            not 0 < network.prefixlen < address.max_prefixlen or
            network.network_address.is_unspecified or network.overlaps(loopback)):
        sys.exit(1)
    print(network)
except (OSError, ValueError, TypeError, AttributeError):
    sys.exit(1)
PY
}

rish_fw_access_details() {
  local source="$1" owners="$2" address="$3" mode="$4" page="$5" index="$6" columns="$7" height="$8"
  local -a messages=(
    "requests=${MSG[common.requests]}" "errors=${MSG[common.errors]}" "source=${MSG[common.source]}"
    "partial=${MSG[firewall.access.partial]}" "special=${MSG[firewall.lookup.special]}"
    "unavailable=${MSG[firewall.access.unavailable]}" "agents=${MSG[firewall.access.agents]}"
    "success=${MSG[firewall.access.success]}" "redirects=${MSG[firewall.access.redirects]}"
    "other3xx=${MSG[firewall.access.other3xx]}" "info=${MSG[firewall.access.info]}"
    "shown=${MSG[firewall.access.shown]}"
    "method=${MSG[firewall.access.method]}" "hits=${MSG[firewall.access.hits]}"
    "last=${MSG[firewall.access.last]}" "time=${MSG[firewall.access.time]}"
    "failed=${MSG[firewall.access.read_failed]}"
  )
  python3 - "$source" "$owners" "$address" "$mode" "$page" "$index" "$columns" "$height" \
    "$RISH_FW_GREEN" "$RISH_FW_YELLOW" "$RISH_FW_RED" "$RISH_FW_RESET" "${messages[@]}" <<'PY'
import json, sys, unicodedata
(source, owners, address, mode, page, index, columns, height,
 green, yellow, red, reset, *messages) = sys.argv[1:]
msg = dict(item.split('=', 1) for item in messages)
columns, height = int(columns), int(height)
def value(text, color=green):
    return '%s%s%s' % (color, text, reset)
def clip(text, width):
    # В таблицах и vertical_menu один символ должен занимать одну колонку.
    # В полном запросе выводим URL и User-Agent без этих преобразований.
    text = ''.join(ascii(c)[1:-1] if unicodedata.east_asian_width(c) in 'WF' or
                   unicodedata.category(c) in ('Mn', 'Me') else c for c in text[:width+1])
    return text if len(text) <= width else text[:max(0, width-1)] + '…'
def code(status):
    color = red if status >= 500 else yellow if status >= 400 else green if 200 <= status < 300 else ''
    return value(status, color) if color else str(status)
def read_at(offset):
    history.seek(offset)
    return json.loads(history.readline())

try:
    with open(source, encoding='utf-8') as handle:
        row = next(item for item in json.load(handle)['rows'] if item['ip'] == address)
    with open(source + '.requests', 'rb') as history:
        detail = read_at(row['detail'])
        if mode != 'card':
            pages = detail['pages'][mode]
            offsets = read_at(pages[int(page)])
            if int(index) >= 0:
                stamp, status, method, url, agent = read_at(offsets[int(index)])
                print('IP: %s    %s    HTTP %s    %s' % (value(address), stamp, code(status), method))
                print('\nURL\n%s\n\nUser-Agent\n%s\n' % (url, agent))
                sys.exit(0)
            events = [read_at(offset) for offset in offsets]
    if mode == 'card':
        with open(owners, encoding='utf-8') as handle:
            owner = json.load(handle).get(address, {})
except (OSError, ValueError, KeyError, IndexError, StopIteration) as error:
    sys.exit(msg['failed'] % error)

start, end = detail['start'], detail['end']
same_day = start[:10] == end[:10]
def clock(stamp):
    return stamp[11:] if same_day else stamp
errors = row['errors4'] + row['errors5']
method_width = max(8, len(msg['method']))
if mode != 'card':
    print('%d %d' % (errors if mode == 'all_errors' else row['requests'], len(pages)))
    time_width = 8 if same_day else 19
    def line(stamp, status, method, target):
        return clip('%-*s │ %4s │ %-*s │ %s' % (time_width, stamp, status, method_width,
                                                 clip(method, method_width), target), columns - 9)
    print(line(msg['time'], 'HTTP', msg['method'], 'URL'))
    for stamp, status, method, target, agent in events:
        print(line(clock(stamp), status, method, target))
    sys.exit(0)

# Первая строка служебная. По ней меню решает, нужен ли пункт «Все ошибки».
print(errors)
period = start if start == end else start + '–' + clock(end)
print('IP: %s    %s' % (value(address), period))
print('%s: %s (%.2f%%)    %s: %s (%.1f%%)    4xx=%s · 5xx=%s' % (
    msg['requests'], value(row['requests']), row['share'], msg['errors'],
    value(errors, yellow if errors else green), 100.0 * errors / row['requests'],
    value(row['errors4'], yellow if row['errors4'] else green),
    value(row['errors5'], red if row['errors5'] else green)))
names = ' · '.join(owner[k] for k in ('organization', 'name') if owner.get(k))
routing = ' · '.join(owner[k] for k in ('asn', 'country', 'prefix') if owner.get(k))
network = [part for part in (names, routing) if part]
if len(network) == 2 and len(names) + len(routing) + 3 < columns:
    network = [' · '.join(network)]
for part in network:
    print(value(clip(part, columns-1)))
status = owner.get('status')
if status in ('ok', 'partial'):
    print('%s: RIPEstat / RIPE Database%s' % (msg['source'],
          ' (%s)' % value(msg['partial'], yellow) if status == 'partial' else ''))
elif status == 'special':
    print(msg['special'])
else:
    print(clip(msg['unavailable'], columns-1))

groups = detail['groups']
order = [key for key in ('errors', 'success', 'redirects', 'other3xx', 'info') if key in groups]
# height уже учитывает место под меню. Для каждой группы оставляем хотя бы одну строку.
space = height - 3 - len(network)
agent_count = min(len(detail['agents']), max(1, min(5, space - 7 * len(order) - 1)))
print(msg['agents'] + ':')
for agent, count in detail['agents'][:agent_count]:
    prefix = '  %d × ' % count
    print(prefix + clip(agent, columns-1-len(prefix)))
space -= 1 + agent_count
compact = space < 5 * len(order)
visible = dict.fromkeys(order, 1)
remaining = space - (2 * len(order) + 1 if compact else 5 * len(order))
# Две дополнительные строки ошибок на каждую строку других групп.
priority = (['errors'] if errors else []) + order
while remaining > 0:
    before = remaining
    for key in priority:
        if remaining and visible[key] < len(groups[key][2]):
            visible[key] += 1
            remaining -= 1
    if remaining == before:
        break

last_width = max(len(msg['last']), 8 if same_day else 19)
def line(status, method, hits, stamp, url):
    fields = ' │ %-*s │ %6s │ %-*s │ ' % (method_width, clip(method, method_width), hits, last_width, stamp)
    http = ' ' + code(status) if isinstance(status, int) else status
    return http + fields + clip(url, max(1, columns-5-len(fields)))
header = line('HTTP', msg['method'], msg['hits'], msg['last'], 'URL')
for key in order:
    total, distinct, rows = groups[key]
    title = '%s: %s' % (msg[key], value(total, yellow if key == 'errors' else green))
    if visible[key] < distinct:
        title += '  ·  ' + msg['shown'] % (visible[key], distinct)
    if not compact:
        print()
    print(title)
    if not compact or key == order[0]:
        print(header)
    if not compact:
        print(''.join('┼' if c == '│' else '─' for c in header).ljust(columns-1, '─'))
    for status, method, target, count, stamp in rows[:visible[key]]:
        print(line(status, method, count, clock(stamp), target))
PY
}

rish_fw_access_requests() {
  local work="$1" address="$2" mode="$3" title="$4"
  local columns height result total pages count page=0 choice selected=0
  local -a rows labels actions
  while true; do
    columns=$(tput cols 2>/dev/null) || columns=80
    height=$(tput lines 2>/dev/null) || height=24
    clear
    result=$(rish_fw_access_details "$work/stats.json" "$work/owners.json" "$address" "$mode" \
      "$page" -1 "$columns" "$height") || { rish_fw_pause nomouse; return 1; }
    mapfile -t rows <<<"$result"
    IFS=' ' read -r total pages <<<"${rows[0]}"
    labels=("${rows[@]:2}")
    count=${#labels[@]}
    actions=()
    if ((page > 0)); then labels+=("${MSG[common.previous_page]}"); actions+=(prev); fi
    if ((page + 1 < pages)); then labels+=("${MSG[common.next_page]}"); actions+=(next); fi
    labels+=("${MSG[common.back]}"); actions+=(back)
    printf '%s  %s%s%s    %s: %s' "$title" "$RISH_FW_GREEN" "$address" "$RISH_FW_RESET" "${MSG[common.entries]}" "$total"
    if ((pages > 1)); then printf -- " · ${MSG[common.page_of]}" "$((page+1))" "$pages"; fi
    printf '\n%s\n\n      %s\n' "${MSG[firewall.access.open_request]}" "${rows[1]}"
    choice=0
    vertical_menu current 2 "$((height > 7 ? height-7 : 1))" 25 "default=$selected" "${labels[@]}" || choice=$?
    if ((choice < count)); then
      selected=$choice
      clear
      rish_fw_access_details "$work/stats.json" "$work/owners.json" "$address" "$mode" \
        "$page" "$choice" "$columns" "$height"
      rish_fw_pause nomouse || true
    else
      case "${actions[choice-count]:-back}" in
        prev) page=$((page-1)); selected=0 ;;
        next) page=$((page+1)); selected=0 ;;
        *) return 0 ;;
      esac
    fi
  done
}

rish_fw_access_card() {
  local work="$1" address="$2" target_var="$3" prefix label columns height result choice selected=0
  local -a labels actions
  printf -v "$target_var" '%s' ""
  prefix=$(rish_fw_access_prefix "$work/owners.json" "$address") || prefix=""
  while true; do
    columns=$(tput cols 2>/dev/null) || columns=80
    height=$(tput lines 2>/dev/null) || height=24
    clear
    result=$(rish_fw_access_details "$work/stats.json" "$work/owners.json" "$address" card \
      0 -1 "$columns" "$((height-8))") || { rish_fw_pause nomouse; return 1; }
    printf '%s\n' "${result#*$'\n'}"
    labels=(); actions=()
    if [[ "${result%%$'\n'*}" != 0 ]]; then
      labels+=("${MSG[firewall.access.all_errors]}"); actions+=(all_errors)
    fi
    labels+=("${MSG[firewall.access.timeline]}"); actions+=(timeline)
    printf -v label -- "${MSG[firewall.lookup.block_address]}" "$address"
    labels+=("$label"); actions+=(address)
    if [[ -n "$prefix" ]]; then
      printf -v label -- "${MSG[firewall.lookup.block_network]}" "$prefix"
      labels+=("$label"); actions+=(network)
    fi
    labels+=("${MSG[common.back]}"); actions+=(back)
    choice=0
    vertical_menu current 2 0 25 nomouse "default=$selected" "${labels[@]}" || choice=$?
    case "${actions[choice]:-back}" in
      all_errors|timeline)
        selected=$choice
        rish_fw_access_requests "$work" "$address" "${actions[choice]}" "${labels[choice]}" || return 1 ;;
      address) printf -v "$target_var" '%s' "$address"; return 0 ;;
      network) printf -v "$target_var" '%s' "$prefix"; return 0 ;;
      *) return 0 ;;
    esac
  done
}

rish_fw_access_refresh() (
  local work="$1" cache="$1/cache.json" bans_pid block_result status=0
  # Кеш принадлежит RISH, общим для сайтов остаётся только справочник IP.
  if [[ -n "${RISH_FW_STATE_DIR:-}" ]] &&
      rish_fw_secure_path "$RISH_FW_STATE_DIR/ip-owners.json" 2>/dev/null &&
      [[ ! -e "$RISH_FW_STATE_DIR/ip-owners.json" || -f "$RISH_FW_STATE_DIR/ip-owners.json" ]] &&
      { [[ -d "$RISH_FW_STATE_DIR" ]] || install -d -m 700 -- "$RISH_FW_STATE_DIR"; }; then
    cache="$RISH_FW_STATE_DIR/ip-owners.json"
  fi

  rm -f -- "$work/bans.json" "$work/block-status" || return 1
  # Отдельная группа только для проверки блокировок. Вложенные оболочки
  # и firewall-cmd остаются в ней, а запросы RIPE выполняются вне группы.
  set -m
  {
    set +m
    if TMPDIR="$work" rish_fw_collect_blocks "$work/blocks" "" "$work/bans.json"; then
      printf 'true' >"$work/block-status"
    else
      printf 'false' >"$work/block-status"
      exit 1
    fi
  } </dev/null 2>"$work/block-errors" &
  bans_pid=$!
  set +m
  trap 'exit 130' INT TERM HUP
  trap 'trap "" INT TERM HUP
        kill -TERM -- "-$bans_pid" 2>/dev/null || true
        wait "$bans_pid" 2>/dev/null || true' EXIT
  rish_fw_ip_lookups "$work/stats.json" "$work/owners.json" "$cache" "$work/block-status" || status=$?
  if ((status >= 128)); then return "$status"; fi
  if wait "$bans_pid"; then
    block_result="${RISH_FW_GREEN}${MSG[common.done]}${RISH_FW_RESET}"
  else
    rm -f -- "$work/bans.json"
    block_result="${RISH_FW_YELLOW}${MSG[common.check_failed]}${RISH_FW_RESET}"
  fi
  trap - EXIT INT TERM HUP
  # При попадании в кеш проверка блокировок часто заканчивается последней.
  if [[ -t 1 && "$status" == 0 ]]; then
    printf -- "\033[1A\r\033[K${MSG[firewall.access.block_progress]}\n" "$block_result"
  fi
  if [[ -s "$work/block-errors" ]]; then cat "$work/block-errors" >&2; fi
  if ((status != 0)); then printf '{}\n' >"$work/owners.json"; fi
)

rish_fw_access_menu() (
  local work lines=20000 top=20 refresh=1 bans_refresh=1 columns height choice count new_lines new_top exported export_dir=/root
  local address target result prompt
  [[ -n "$RISH_FW_SITE_NAME" && -n "$RISH_FW_SITE_LOG" ]] || return 1
  work=$(mktemp -d) || { rish_fw_error "${MSG[common.temp_dir_failed]}"; rish_fw_pause; return 1; }
  trap 'rm -rf -- "$work"' EXIT
  if [[ "${RISH_FIREWALL_TEST_MODE:-0}" == 1 ]]; then export_dir="${RISH_FIREWALL_IMPORT_DIR:-/root}"; fi
  while true; do
    rish_fw_whitelist_read "${work}/whitelist-current" || { rish_fw_pause; return 1; }
    if [[ ! -f "${work}/whitelist-used" ]] || ! cmp -s -- "${work}/whitelist-current" "${work}/whitelist-used"; then
      refresh=1
    fi
    if [[ "$refresh" == 1 ]]; then
      clear
      rish_fw_field "${MSG[firewall.access.title]}" "$RISH_FW_SITE_NAME"
      printf -- "${MSG[firewall.access.reading]}\n" "${RISH_FW_GREEN}${lines}${RISH_FW_RESET}"
      RISH_FW_WHITELIST_SOURCE="${work}/whitelist-current" rish_fw_access_stats "$RISH_FW_SITE_LOG" "$RISH_FW_SITE_NAME" "$lines" "$top" "${work}/stats.json" || { rish_fw_pause; return 1; }
      cp -- "${work}/whitelist-current" "${work}/whitelist-used" || return 1
      if [[ -t 1 ]]; then printf '\033[1A\r\033[K'; fi
      rish_fw_access_refresh "$work" || return $?
      refresh=0; bans_refresh=0
    elif [[ "$bans_refresh" == 1 ]]; then
      # Never keep a previous positive/negative result after a failed refresh.
      rm -f -- "${work}/bans.json"
      if ! rish_fw_collect_blocks "${work}/blocks" "" "${work}/bans.json"; then
        rm -f -- "${work}/bans.json"
      fi
      bans_refresh=0
    fi
    columns=$(tput cols 2>/dev/null) || columns=80
    height=$(tput lines 2>/dev/null) || height=24
    height=$((height-15)); ((height > 3)) || height=3
    rish_fw_access_table "${work}/stats.json" "${work}/owners.json" "$columns" "${work}/bans.json" || return 1
    count=${#RISH_FW_ACCESS_IPS[@]}
    clear
    rish_fw_field "${MSG[firewall.access.title]}" "$RISH_FW_SITE_NAME"
    rish_fw_field "${MSG[common.log]}" "$RISH_FW_SITE_LOG"
    printf '%s\n%s\n' "$RISH_FW_ACCESS_SUMMARY" "$RISH_FW_ACCESS_COUNTS"
    if ((count > 0)); then rish_fw_field "${MSG[common.period]}" "$RISH_FW_ACCESS_PERIOD";
    else rish_fw_field "${MSG[common.period]}" "$RISH_FW_ACCESS_PERIOD" "$RISH_FW_YELLOW"; fi
    printf '%s\n' "${MSG[firewall.access.details_hint]}"
    printf -- "${MSG[firewall.access.bans]}\n" "$RISH_FW_GREEN$RISH_FW_ZONE$RISH_FW_RESET" \
      "${MSG[firewall.access.permanent]}" "${MSG[firewall.access.temporary]}" "${MSG[firewall.access.unsaved]}"
    printf -- "${MSG[firewall.access.legend]}\n" "${MSG[firewall.access.unsaved]}"
    printf '%s\n\n      %s\n' "${MSG[firewall.access.caution]}" "$RISH_FW_ACCESS_HEADER"
    choice=0
    vertical_menu current_noclear 2 "$height" 30 "default=$((count > 0 ? 0 : 3))" "${RISH_FW_ACCESS_LABELS[@]}" \
      "${MSG[firewall.access.export]}" "${MSG[firewall.access.settings]}" "${MSG[common.refresh]}" "${MSG[common.back]}" || choice=$?
    # A menu can remain open while another session changes the whitelist.
    rish_fw_whitelist_read "${work}/whitelist-current" || { rish_fw_pause; return 1; }
    if ! cmp -s -- "${work}/whitelist-current" "${work}/whitelist-used"; then
      refresh=1
      continue
    fi
    if ((choice < count)); then
      address="${RISH_FW_ACCESS_IPS[$choice]}"
      rish_fw_access_card "$work" "$address" target || continue
      if [[ -n "$target" ]]; then
        result=0
        rish_fw_block_menu "$target" || result=$?
        bans_refresh=1
        if [[ "$result" != 2 ]]; then rish_fw_pause nomouse; fi
      fi
    else
      case "$((choice-count))" in
        0)
          if exported=$(rish_fw_access_export "${work}/stats.json" "${work}/owners.json" "$export_dir"); then
            rish_fw_field "${MSG[common.export_file]}" "$exported"
            printf -- "${MSG[firewall.access.import_hint]}\n" "${MSG[firewall.menu.import]}"
          fi
          rish_fw_pause ;;
        1)
          printf -v prompt -- "${MSG[firewall.access.lines_prompt]}" "${RISH_FW_GREEN}${lines}${RISH_FW_RESET}"
          read -r -p "$prompt" new_lines || return 0
          [[ "$new_lines" != $'\e' ]] || continue
          printf -v prompt -- "${MSG[firewall.access.top_prompt]}" "${RISH_FW_GREEN}${top}${RISH_FW_RESET}"
          read -r -p "$prompt" new_top || return 0
          [[ "$new_top" != $'\e' ]] || continue
          new_lines="${new_lines:-$lines}"; new_top="${new_top:-$top}"
          if [[ "$new_lines" =~ ^[0-9]{1,6}$ && "$new_top" =~ ^[0-9]{1,3}$ ]] &&
              ((10#$new_lines >= 1 && 10#$new_lines <= 200000 && 10#$new_top >= 1 && 10#$new_top <= 200)); then
            lines=$((10#$new_lines)); top=$((10#$new_top)); refresh=1
          else rish_fw_error "${MSG[firewall.access.limits]}"; rish_fw_pause; fi ;;
        2) refresh=1 ;;
        *) return 0 ;;
      esac
    fi
  done
)

rish_fw_menu() {
  local LC_ALL=C.UTF-8
  local choice columns width menu_width site_label i server_lock_state
  local tcp_module="${RISH_FIREWALL_HOME}/scripts/tcp_diagnostics.sh"
  local -a labels=() actions=()
  rish_load_messages server_management || return 1
  if ! declare -F vertical_menu >/dev/null 2>&1; then
    source "${RISH_FIREWALL_HOME}/windows.sh" || return 1
  fi
  while true; do
    clear
    rish_fw_header
    server_lock_state="$RISH_FW_SERVER_LOCK_STATE"
    columns=$(tput cols 2>/dev/null) || columns=80
    [[ "$columns" =~ ^[0-9]{1,5}$ ]] || columns=80
    width=$((columns-9)); ((width >= 1)) || width=1
    menu_width=46; ((menu_width <= width)) || menu_width="$width"
    labels=(
      "${MSG[firewall.menu.block]}" "${MSG[firewall.menu.lists]}" "${MSG[firewall.menu.import]}"
      "${MSG[firewall.menu.whitelist]}" "${MSG[firewall.menu.whitelist_peer]}"
      "${MSG[firewall.menu.ports]}" "${MSG[server.menu.tcp]}" "${MSG[firewall.menu.lookup]}"
    )
    actions=(block lists import whitelist whitelist-peer ports tcp lookup)
    case "$RISH_FW_SERVER_LOCK_STATE" in
      off) labels+=("${MSG[firewall.menu.lock]}") ;;
      active) labels+=("${MSG[firewall.menu.unlock]}") ;;
      *) labels+=("${MSG[firewall.menu.lock_status]}") ;;
    esac
    actions+=(server-lock)
    if [[ -n "$RISH_FW_SITE_NAME" ]]; then
      printf -v site_label -- "${MSG[firewall.menu.access]}" "$RISH_FW_SITE_NAME"
      if ((${#site_label} > width)); then rish_fw_field "${MSG[common.site_label]}" "$RISH_FW_SITE_NAME"; fi
      labels+=("$site_label"); actions+=(access)
    fi
    labels+=("${MSG[firewall.menu.check]}" "${MSG[common.exit]}"); actions+=(check back)
    for ((i=0; i<${#labels[@]}; i++)); do
      if ((${#labels[i]} > width)); then labels[i]="${labels[i]:0:$((width-1))}…"; fi
    done
    choice=0
    vertical_menu current 2 0 "$menu_width" "default=$((${#labels[@]}-1))" "${labels[@]}" || choice=$?
    case "${actions[$choice]:-back}" in
      block) rish_fw_block_menu ;;
      lists) rish_fw_lists_menu && continue ;;
      import) rish_fw_import_menu ;;
      whitelist) rish_fw_whitelist_edit ;;
      whitelist-peer) rish_fw_whitelist_add_peer ;;
      ports) rish_fw_ports_menu; continue ;;
      tcp)
        clear
        if [[ ! -r "$tcp_module" ]]; then
          rish_fw_error "${MSG[server.module_missing]}" "$tcp_module"
        elif bash "$tcp_module"; then
          continue
        fi
        ;;
      server-lock)
        rish_fw_server_lock_menu "$server_lock_state"
        rish_fw_pause nomouse
        continue ;;
      lookup) rish_fw_ip_lookup_menu; continue ;;
      access) rish_fw_access_menu; continue ;;
      check) rish_fw_check_config ;;
      *) return 0 ;;
    esac
    rish_fw_pause
  done
}

rish_fw_main() {
  local RISH_HOME="$RISH_FIREWALL_HOME" RISH_LANG=ru
  local action="${1:-menu}"
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || return 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages firewall || return 1

  RISH_FW_SITE_NAME=""; RISH_FW_SITE_LOG=""
  case "$action" in
    -h|--help) printf -- "${MSG[firewall.usage]}\n" "$0"; return 0 ;;
    --status) action=status ;;
    --check-config) action=check-config ;;
    menu-from-mc) rish_fw_site_context "${2:-}" "${3:-}" || true; action=menu ;;
    block-from-monitor)
      if [[ $# != 2 || ! -t 0 || ! -t 1 ]]; then
        rish_fw_error "${MSG[firewall.monitor_usage]}"
        return 1
      fi
      ;;
    menu|status|check-config) ;;
    *) rish_fw_error "${MSG[common.unknown_command]}" "$action"; return 2 ;;
  esac
  rish_fw_require || return 1
  RISH_FW_ZONE=$(rish_fw_cmd --get-default-zone 2>/dev/null) || RISH_FW_ZONE=""
  case "$action" in
    status) rish_fw_status ;;
    check-config) rish_fw_check_config ;;
    menu) rish_fw_menu ;;
    block-from-monitor)
      # Exit 0 means the rule was verified, 2 means the user canceled.
      source "${RISH_FIREWALL_HOME}/windows.sh" || return 1
      rish_fw_block_menu "$2" monitor
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rish_fw_main "$@"
fi
