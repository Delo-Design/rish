#!/usr/bin/env bash

rish_tcp_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)) || return 1
  printf '%d\n' "$((10#$1))"
}

rish_tcp_sockets() {
  local port="$1" limit="$2" error status=0
  # stdout сразу уходит в awk. Даже при коде 0 предупреждение ss делает выборку неполной.
  unset COLUMNS
  {
    error=$(LC_ALL=C timeout -k 1 "$limit" ss -Hnt state listening state established \
      state syn-recv sport = ":$port" 2>&1 >&3) || status=$?
  } 3>&1
  case "$status" in
    124|137) printf '\n!timeout\n' ;;
    126|127) printf '\n!unavailable\n' ;;
    0) if [[ -n "${error//[[:space:]]/}" ]]; then printf '\n!failed\n'; fi ;;
    *) printf '\n!failed\n' ;;
  esac
}

rish_tcp_sample() {
  local limit=4
  rish_tcp_sockets "$1" "$limit" | LC_ALL=C awk -v limit="$limit" '
    function now(    line, fields) {
      if ((getline line < "/proc/uptime") <= 0) return systime()
      close("/proc/uptime")
      split(line, fields)
      return fields[1] + 0
    }

    function kernel(    file, line, names, values, n, i) {
      stamp = now()
      file = "/proc/net/netstat"
      overflows = drops = "-"
      while ((getline line < file) > 0) {
        if (line !~ /^TcpExt:/) continue
        n = split(line, names)
        if ((getline line < file) <= 0 || split(line, values) != n || values[1] != "TcpExt:") break
        for (i = 2; i <= n; i++) {
          if (values[i] !~ /^[0-9]+$/) continue
          if (names[i] == "ListenOverflows") overflows = values[i]
          if (names[i] == "ListenDrops") drops = values[i]
        }
        break
      }
      close(file)
    }

    # Раскрываем ::, затем сокращаем первую самую длинную цепочку нулей.
    # Так разные записи одного IPv6 попадают в один счётчик.
    function ipv6(ip,    tail, v4, pos, a, b, n, m, i, w, run, longest, start, out, hi, lo) {
      if (index(ip, ".")) {
        tail = ip
        sub(/^.*:/, "", tail)
        if (tail !~ ipv4) return ""
        split(tail, v4, /[.]/)
        ip = substr(ip, 1, length(ip) - length(tail)) \
             sprintf("%x:%x", 256 * v4[1] + v4[2], 256 * v4[3] + v4[4])
      }
      pos = index(ip, "::")
      if (pos) {
        n = split(substr(ip, 1, pos - 1), a, ":")
        m = split(substr(ip, pos + 2), b, ":")
        if (n + m >= 8) return ""
        for (i = n + 1; i <= 8 - m; i++) a[i] = "0"
        for (i = 1; i <= m; i++) a[8 - m + i] = b[i]
      } else if (split(ip, a, ":") != 8) return ""

      for (i = 1; i <= 8; i++) {
        w = a[i]
        if (w !~ /^[[:xdigit:]]{1,4}$/) return ""
        sub(/^0+/, "", w)
        a[i] = (w == "" ? "0" : tolower(w))
        run = (w == "" ? run + 1 : 0)
        if (run > longest) {
          longest = run
          start = i - run + 1
        }
      }
      if (start == 1 && longest == 5 && a[6] == "ffff") {
        hi = strtonum("0x" a[7])
        lo = strtonum("0x" a[8])
        return sprintf("%d.%d.%d.%d", int(hi / 256), hi % 256, int(lo / 256), lo % 256)
      }
      for (i = 1; i <= 8; i++) {
        if (i == start && longest >= 2) {
          out = out "::"
          i += longest - 1
        } else {
          if (i > 1 && out !~ /:$/) out = out ":"
          out = out a[i]
        }
      }
      return out
    }

    function address(remote,    scope, pos, a, n) {
      if (!sub(/:[0-9]+$/, "", remote)) return ""
      if (remote ~ /^\[.*\]$/) remote = substr(remote, 2, length(remote) - 2)
      pos = index(remote, "%")
      if (pos) {
        scope = substr(remote, pos)
        remote = substr(remote, 1, pos - 1)
      }
      # Обычный вывод ss для IPv4-mapped адресов.
      if (index(remote, "::ffff:") == 1 && substr(remote, 8) ~ ipv4) return substr(remote, 8) scope
      if (remote ~ ipv4) return remote scope
      if (!index(remote, ":")) return ""
      # Если все группы без ведущих нулей и :: заменяет хотя бы две группы,
      # адрес уже нормализован. Остальные формы разбираем полностью.
      if (remote ~ canonical6) {
        n = split(remote, a, ":")
        if (index(remote, "::") ? n <= 7 : n == 8) return remote scope
      }
      remote = ipv6(remote)
      return (remote == "" ? "" : remote scope)
    }

    function paint(text, tone) {
      return (color && tone != "" ? ansi[tone] text ansi["reset"] : text)
    }

    function decimal(value,    text) {
      text = sprintf("%.1f", value)
      sub(/[.]/, msg["tcp.decimal"], text)
      return text
    }

    function screen(text) {
      print "screen\t" (text == "" ? "-" : "  " text)
    }

    function table(cols, right1, right2) {
      delete value
      delete tint
      columns = cols
      align1 = right1
      align2 = right2
    }

    function cell(r, c, text, tone) {
      value[r,c] = text
      tint[r,c] = tone
    }

    # В локали C awk работает с байтами. Для ширины не учитываем байты
    # продолжения UTF-8, а сокращаем ячейки только по границам символов.
    function chars(text) {
      gsub(/[\200-\277]/, "", text)
      return length(text)
    }

    function shorten(text, width,    letters, n, left, i, out) {
      n = patsplit(text, letters, /[^\200-\277][\200-\277]*/)
      left = int((width - 1) / 2)
      for (i = 1; i <= left; i++) out = out letters[i]
      out = out "…"
      for (i = n - width + left + 2; i <= n; i++) out = out letters[i]
      return out
    }

    function row(r, plain,    c, text, padding, out) {
      for (c = 1; c <= columns; c++) {
        text = value[r,c]
        if (chars(text) > size[c]) text = shorten(text, size[c])
        padding = sprintf("%*s", size[c] - chars(text), "")
        if (!plain) text = paint(text, tint[r,c])
        if (c > 1) out = out " │ "
        out = out (c == align1 || c == align2 ? padding text : text padding)
      }
      sub(/ +$/, "", out)
      return out
    }

    # Для меню заново считаем ширины по всем строкам и передаём IP без сокращения.
    function display(rows, menu, reserve,    i, r, c, room, line, len) {
      delete size
      room = width - (menu ? 9 : 3)
      for (i = 0; i <= rows; i++) {
        r = (i == rows && reserve > rows ? reserve : i)
        for (c = 1; c <= columns; c++) {
          len = chars(value[r,c])
          if (len > size[c]) size[c] = len
        }
      }
      for (c = 2; c <= columns; c++) room -= size[c] + 3
      if (room < 8) room = 8
      if (size[1] > room) size[1] = room
      if (menu) {
        print "peer-header\t" row(0, 1)
        for (i = 1; i <= rows; i++) print "peer\t" value[i,1] "\t" row(i, 1)
        return
      }
      screen(row(0))
      for (c = 1; c <= columns; c++) {
        if (c > 1) line = line "─┼─"
        for (i = 1; i <= size[c]; i++) line = line "─"
      }
      screen(line)
      for (i = 1; i <= rows; i++) screen(row(i == rows && reserve > rows ? reserve : i))
    }

    function queues(    sorted, slots, shown, count, i, key, level, tone) {
      screen("")
      screen(paint(msg["tcp.queue.title"], "bold"))
      if (!listeners) {
        screen(paint(msg["tcp.queue.not_listening"], "yellow"))
        return 1
      }
      # Сначала переполненные очереди, затем заполненные до предела.
      count = asorti(local_addr, sorted)
      slots = height - 25
      if (slots < 2) slots = 2
      shown = (!once && count > slots ? slots - 1 : count)
      table(4, 2, 3)
      cell(0, 1, msg["tcp.queue.address"])
      cell(0, 2, msg["tcp.queue.queued"])
      cell(0, 3, msg["tcp.queue.limit"])
      cell(0, 4, msg["tcp.state"])
      for (i = 1; i <= shown; i++) {
        key = sorted[i]
        level = substr(key, 1, 1)
        tone = (level == 1 ? "red" : level == 2 ? "yellow" : "green")
        cell(i, 1, local_addr[key], "green")
        cell(i, 2, queued[key], tone)
        cell(i, 3, capacity[key])
        cell(i, 4, msg["tcp.queue." status[level]], tone)
      }
      display(shown)
      if (shown < count) screen(sprintf(msg["tcp.queue.shown"], shown, count))
      return 2 + shown + (shown < count)
    }

    # Три адреса каждого семейства. Не сортируем весь список клиентов.
    function top(counts, candidates,    ip, n, i, best, hits) {
      for (ip in counts) {
        n = counts[ip]
        if (n < hits[3] || (n == hits[3] && ip >= best[3])) continue
        i = 3
        while (i > 1 && (n > hits[i-1] || (n == hits[i-1] && ip < best[i-1]))) {
          best[i] = best[i-1]
          hits[i] = hits[i-1]
          i--
        }
        best[i] = ip
        hits[i] = n
      }
      for (i = 1; i <= 3 && hits[i]; i++) candidates[best[i]] = hits[i]
    }

    function by_count(ip1, n1, ip2, n2) {
      if (n1 != n2) return n2 - n1
      return (ip1 < ip2 ? -1 : ip1 > ip2)
    }

    function peers(lines,    slots, rows, first_syn, state, candidates, sorted, n, i, ip, hits, s) {
      screen("")
      screen(paint(msg["tcp.peers.title"], "bold"))
      screen(sprintf(msg["tcp.peers.established"], paint(total["ESTAB"] + 0, "green")) "  ·  " \
             sprintf(msg["tcp.peers.pending"], paint(total["SYN-RECV"] + 0, "green")))
      if (!total["ESTAB"] && !total["SYN-RECV"]) {
        screen(msg["tcp.peers.empty"])
        return
      }
      table(4, 3, 4)
      cell(0, 1, msg["tcp.peers.address"])
      cell(0, 2, msg["tcp.state"])
      cell(0, 3, msg["tcp.peers.count"])
      cell(0, 4, msg["tcp.peers.share"])
      for (s = 1; s <= 2; s++) {
        state = (s == 1 ? "ESTAB" : "SYN-RECV")
        if (!total[state]) continue
        if (s == 2) first_syn = rows + 1
        delete candidates
        if ((state,4) in counts) top(counts[state,4], candidates)
        if ((state,6) in counts) top(counts[state,6], candidates)
        n = asorti(candidates, sorted, "by_count")
        for (i = 1; i <= n; i++) {
          ip = sorted[i]
          hits = candidates[ip]
          rows++
          cell(rows, 1, ip, "green")
          cell(rows, 2, (s == 1 ? "ESTABLISHED" : state))
          cell(rows, 3, hits)
          cell(rows, 4, decimal(100 * hits / total[state]) " %")
        }
      }
      # На низком экране оставляем хотя бы одну строку для каждого состояния.
      slots = height - lines - 21
      if (slots < 2) slots = 2
      display((once || rows <= slots ? rows : slots), 0, first_syn)
      display(rows, 1)
    }

    function counter(r, label, current, previous,    change, tone) {
      tone = "yellow"
      if (current == "-" || (prior[1] != "" && (previous == "-" || current < previous))) {
        change = msg["tcp.kernel.unavailable"]
      } else if (prior[1] == "") {
        change = msg["tcp.kernel.first"]
      } else {
        change = "+" (current - previous)
        if (current == previous) tone = "green"
      }
      cell(r, 1, msg["tcp.kernel." label])
      cell(r, 2, change, tone)
    }

    function counters(    title) {
      title = msg["tcp.kernel.title"]
      if (prior[1] != "") title = sprintf(msg["tcp.kernel.interval"], decimal(stamp - prior[1]))
      screen("")
      screen(paint(title, "bold"))
      table(2, 2)
      cell(0, 1, msg["tcp.kernel.counter"])
      cell(0, 2, msg["tcp.kernel.change"])
      counter(1, "overflows", overflows, prior[2])
      counter(2, "drops", drops, prior[3])
      display(2)
      screen("")
      screen(msg["tcp.kernel.note"])
    }

    BEGIN {
      port = ARGV[1]
      local_port = ":" port "$"
      split(ARGV[2], prior)
      once = (ARGV[3] == "once")
      width = ARGV[4]
      height = ARGV[5]
      color = ARGV[6]
      interval = ARGV[7]
      for (i = 8; i < ARGC; i += 2) msg[ARGV[i]] = ARGV[i+1]
      ARGC = 1

      octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
      ipv4 = "^" octet "([.]" octet "){3}$"
      group = "[1-9a-f][0-9a-f]{0,3}"
      part = group "(:" group ")*"
      canonical6 = "^" part "(::" part ")?$"
      ansi["green"] = "\033[0;32m"
      ansi["yellow"] = "\033[0;33m"
      ansi["red"] = "\033[0;31m"
      ansi["bold"] = "\033[1m"
      ansi["reset"] = "\033[0m"
      status[1] = "full"
      status[2] = "at_limit"
      status[3] = "available"
      kernel()
      timestamp = strftime(once ? "%Y-%m-%d %H:%M:%S %z" : "%H:%M:%S")
    }

    /^!(timeout|unavailable|failed)$/ { error = substr($0, 2); next }
    error { next }
    NF < 5 || $4 !~ local_port { error = "invalid"; next }
    $1 == "LISTEN" {
      if ($2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/) { error = "invalid"; next }
      level = ($2 > $3 ? 1 : $2 == $3 && $2 > 0 ? 2 : 3)
      key = level " " $4 sprintf(" %010d %010d %d", $2, $3, ++listeners)
      local_addr[key] = $4
      queued[key] = $2 + 0
      capacity[key] = $3 + 0
      next
    }
    {
      ip = address($5)
      if (($1 != "ESTAB" && $1 != "SYN-RECV") || ip == "") { error = "invalid"; next }
      counts[$1,(ip ~ /^[^%]*:/ ? 6 : 4)][ip]++
      total[$1]++
    }

    END {
      if (once) {
        prior[1] = stamp
        prior[2] = overflows
        prior[3] = drops
        wait = stamp + interval - now()
        if (wait > 0 && system(sprintf("sleep %.3f", wait)) != 0) exit 1
        kernel()
      }
      print "sample\t" sprintf("%.2f", stamp) " " overflows " " drops
      screen(paint(msg["tcp.title"], "bold") "  " paint(port "/tcp", "green") "    " \
             sprintf(msg["tcp.updated"], timestamp))
      if (error) {
        print "incomplete\t1"
        screen("")
        screen(paint(msg["tcp.queue.combined"], "bold"))
        text = msg["tcp.ss." error]
        screen(paint(error == "timeout" ? sprintf(text, limit) : text, "yellow"))
      } else {
        peers(queues())
      }
      counters()
      delay = int(1000 * (stamp + interval - now()))
      print "delay\t" (delay < 50 ? 50 : delay)
    }
  ' "$@"
}

rish_tcp_key() {
  local LC_ALL=C output="$1" input suffix status
  local -a timeout=()

  if [[ -n "${2:-}" ]]; then timeout=(-t "$2"); fi
  IFS= read -r -s -N 1 "${timeout[@]}" input
  status=$?
  if ((status != 0)); then
    ((status > 128)) && return 1
    return 2
  fi
  if [[ "$input" == $'\e' ]]; then
    # CSI and SS3 sequences also start with Esc (for example, arrow keys).
    IFS= read -r -s -N 1 -t 0.08 suffix || return 2
    if [[ "$suffix" == $'\e' ]]; then return 2; fi
    if [[ "$suffix" == '[' || "$suffix" == 'O' ]]; then
      while IFS= read -r -s -N 1 -t 0.08 suffix; do
        [[ "$suffix" == [@-~] ]] && break
      done
    fi
    return 1
  fi
  printf -v "$output" '%s' "$input"
}

rish_tcp_live_key() {
  local delay="$1" deadline remaining timeout key status

  deadline=$(($(get_time_ms) + delay))
  while true; do
    remaining=$((deadline - $(get_time_ms)))
    ((remaining > 0)) || return 1
    printf -v timeout '%d.%03d' "$((remaining / 1000))" "$((remaining % 1000))"
    status=0
    rish_tcp_key key "$timeout" || status=$?
    if ((status == 2)); then return 2; fi
    if ((status == 0)) && [[ "$key" == $'\n' || "$key" == $'\r' ]]; then return 0; fi
  done
}

rish_tcp_read_port() {
  local key status typed=''

  printf '  %s\n  ' "${MSG[tcp.port_prompt]}"
  while true; do
    status=0
    rish_tcp_key key || status=$?
    if ((status == 2)); then return 2; fi
    ((status == 0)) || continue
    case "$key" in
      [0-9])
        if ((${#typed} < 6)); then typed+="$key"; printf '%s' "$key"; fi
        ;;
      $'\x7f'|$'\b')
        if [[ -n "$typed" ]]; then typed=${typed%?}; printf '\b \b'; fi
        ;;
      $'\n'|$'\r')
        printf '\n'
        new_port=$(rish_tcp_port "$typed")
        return $?
        ;;
      $'\x04') return 2 ;;
    esac
  done
}

rish_tcp_main() {
  local RISH_HOME RISH_LANG=ru
  local mode=monitor port sample type value label previous='' delay notice='' choice action read_status address new_port
  local color=0 width=80 height=24 dimensions peer_header incomplete green='' yellow='' bold='' reset=''
  local key interval=5 https_label http_label
  local -a messages=()
  local -a report=() peer_labels=() peer_addresses=() labels actions

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  if [[ -f "${RISH_HOME}/rish_config.sh" ]]; then
    source "${RISH_HOME}/rish_config.sh" || return 1
  fi
  source "${RISH_HOME}/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages tcp || return 1

  case "${1:-}" in
    --once) mode=once; shift ;;
    -h|--help) printf -- "${MSG[tcp.usage]}\n" "$0"; return 0 ;;
  esac
  if (($# > 1)) || ! port=$(rish_tcp_port "${1-443}"); then
    printf '%s\n' "${MSG[tcp.invalid_port]}" >&2
    return 2
  fi
  if ! command -v ss >/dev/null || ! command -v timeout >/dev/null ||
     ! command -v sleep >/dev/null || ! awk 'BEGIN { exit !("version" in PROCINFO) }' 2>/dev/null; then
    printf '%s\n' "${MSG[tcp.dependencies]}" >&2
    return 1
  fi
  if [[ "$mode" == monitor ]]; then
    if [[ ! -t 0 || ! -t 1 ]]; then
      printf '%s\n' "${MSG[tcp.terminal_required]}" >&2
      return 1
    fi
    source "${RISH_HOME}/windows.sh" || return 1
    printf -v https_label -- "${MSG[tcp.menu.port]}" 443
    printf -v http_label -- "${MSG[tcp.menu.port]}" 80
    color=1
    green=$'\033[0;32m' yellow=$'\033[0;33m' bold=$'\033[1m' reset=$'\033[0m'
  fi

  # Ключи и тексты передаём отдельными аргументами, без интерпретации как код awk.
  for key in "${!MSG[@]}"; do
    [[ "$key" == tcp.* ]] || continue
    messages+=("$key" "${MSG[$key]}")
  done

  while true; do
    report=() peer_labels=() peer_addresses=()
    incomplete=0
    delay=$((interval * 1000))
    if [[ "$mode" == monitor ]] && dimensions=$(stty size 2>/dev/null); then
      read -r height width <<<"$dimensions"
      ((height > 0)) || height=24
      ((width > 0)) || width=80
    fi
    if sample=$(rish_tcp_sample "$port" "$previous" "$mode" "$width" "$height" "$color" \
      "$interval" "${messages[@]}" 2>&1); then
      while IFS=$'\t' read -r type value label; do
        case "$type" in
          sample) previous="$value" ;;
          delay) delay="$value" ;;
          incomplete) incomplete=1 ;;
          screen)
            [[ "$value" != '-' ]] || value=''
            report+=("$value")
            ;;
          peer-header) peer_header="$value" ;;
          peer)
            peer_addresses+=("$value")
            peer_labels+=("$label")
            ;;
        esac
      done <<<"$sample"
    else
      if [[ "$mode" == once ]]; then printf '%s\n' "$sample" >&2; return 1; fi
      previous=''
      report=("  ${MSG[tcp.title]}  ${green}${port}/tcp${reset}" "" "  ${yellow}${sample}${reset}")
    fi
    if [[ "$mode" == once ]]; then printf '%s\n' "${report[@]}"; return "$incomplete"; fi

    clear
    printf '%s\n' "${report[@]}"
    if [[ -n "$notice" ]]; then printf '\n  %s\n' "$notice"; notice=''; fi
    printf -- "\n  ${MSG[tcp.footer]}\n" "$interval" "${bold}Enter${reset}" "${bold}Esc${reset}"
    read_status=0
    rish_tcp_live_key "$delay" || read_status=$?
    case "$read_status" in
      1) continue ;;
      2) return 0 ;;
    esac
    previous=''

    while true; do
      clear
      printf '\n  %s  %s   %s\n\n' "${MSG[tcp.title]}" "${green}${port}/tcp${reset}" "${yellow}${MSG[tcp.paused]}${reset}"
      labels=("${MSG[tcp.menu.resume]}" "$https_label" "$http_label" "${MSG[tcp.menu.custom]}")
      actions=(continue 443 80 custom_port)
      if ((${#peer_addresses[@]})); then
        labels+=("${MSG[tcp.menu.block]}")
        actions+=(block)
      fi
      labels+=("${MSG[common.exit]}")
      actions+=(exit)
      choice=0
      vertical_menu current 2 0 26 default=0 "${labels[@]}" || choice=$?
      action="${actions[choice]:-exit}"
      case "$action" in
        continue) break ;;
        443|80) port="$action"; break ;;
        custom_port)
          read_status=0
          rish_tcp_read_port || read_status=$?
          if ((read_status == 2)); then return 0; fi
          if ((read_status == 0)); then port="$new_port"; break; fi
          printf '%s\n' "${MSG[tcp.invalid_port]}"
          choice=0
          vertical_menu current 2 0 20 "${MSG[common.press_enter]}" || choice=$?
          if ((choice == 255)); then return 0; fi
          ;;
        block)
          clear
          printf '\n  %s\n  %s\n\n' "${MSG[tcp.block.title]}" "${MSG[tcp.block.prompt]}"
          printf '      %s\n' "$peer_header"
          choice=0
          vertical_menu current 2 10 20 "default=${#peer_labels[@]}" "${peer_labels[@]}" "${MSG[common.exit]}" || choice=$?
          ((choice < ${#peer_addresses[@]})) || return 0
          address=${peer_addresses[choice]}
          clear
          if bash "${RISH_HOME}/scripts/firewall_management.sh" block-from-monitor "$address"; then
            printf -v notice -- "${MSG[tcp.block.confirmed]}" "${green}${address}${reset}"
            break
          elif [[ $? != 2 ]]; then
            choice=0
            vertical_menu current 2 0 20 "${MSG[common.press_enter]}" || choice=$?
            if ((choice == 255)); then return 0; fi
          fi
          ;;
        *) return 0 ;;
      esac
    done
  done
}

rish_tcp_main "$@"
