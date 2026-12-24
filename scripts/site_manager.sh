#!/usr/bin/env bash

site_manager_is_site_name() {
  [[ "$1" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]
}

site_manager_message() {
  printf '%s\n' "$1"
  vertical_menu "current" 2 0 5 "${MSG[common.press_enter]}"
}

site_manager_user_is_available() {
  local user="$1" user_id user_root destination canonical_destination

  [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || return 1
  user_id="$(id -u "$user" 2>/dev/null)" || return 1
  [[ "$user_id" =~ ^[0-9]+$ ]] && ((user_id > 0)) || return 1
  id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -Fxq sftp || return 1
  user_root="/var/www/${user}"
  destination="${user_root}/www"
  [[ -d "$user_root" && ! -L "$user_root" && -d "$destination" && ! -L "$destination" ]] || return 1
  canonical_destination="$(realpath -e -- "$destination" 2>/dev/null)" || return 1
  [[ "$canonical_destination" == "$destination" ]]
}

site_manager_choose_user() {
  local user label choice page_start=0 page_end previous_index next_index cancel_index
  local -a users=()
  local -a labels=()

  SM_SELECTED_USER=""
  SM_CREATE_DIRECTORY=""
  while IFS= read -r user; do
    if site_manager_user_is_available "$user"; then
      users+=("$user")
    fi
  done < <(get_sftp_users | LC_ALL=C sort -u)

  clear
  if ((${#users[@]} == 0)); then
    printf '%s\n' "${MSG[site.no_users]}"
    printf -v label -- "${MSG[site.create_user_first]}" "${MSG[mc.users]}"
    site_manager_message "$label"
    return 1
  fi
  while true; do
    clear
    printf '%s\n' "${MSG[site.choose_user]}"
    # Индекс 255 зарезервирован vertical_menu для Esc.
    page_end=$((page_start + 250))
    ((page_end <= ${#users[@]})) || page_end=${#users[@]}
    labels=()
    for user in "${users[@]:page_start:page_end-page_start}"; do
      printf -v label -- "${MSG[users.user]}" "$user"
      labels+=("$label")
    done
    previous_index=-1
    next_index=-1
    if ((page_start > 0)); then
      previous_index=${#labels[@]}
      labels+=("${MSG[common.previous_page]}")
    fi
    if ((page_end < ${#users[@]})); then
      next_index=${#labels[@]}
      labels+=("${MSG[common.next_page]}")
    fi
    cancel_index=${#labels[@]}
    labels+=("${MSG[common.cancel]}")
    vertical_menu "current" 2 20 20 "${labels[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#labels[@]} || choice == cancel_index)); then
      return 1
    fi
    if ((choice == previous_index)); then
      page_start=$((page_start - 250))
      continue
    fi
    if ((choice == next_index)); then
      page_start=$page_end
      continue
    fi
    SM_SELECTED_USER="${users[$((page_start + choice))]}"
    SM_CREATE_DIRECTORY="/var/www/${SM_SELECTED_USER}/www"
    return 0
  done
}

site_manager_create_site() {
  local site_directory="$SM_SITE_DIRECTORY" created RISH_LANG
  if ((SM_CREATE_NEEDS_USER)); then
    site_manager_choose_user || return 1
    if ! site_manager_user_is_available "$SM_SELECTED_USER"; then
      site_manager_message "${MSG[site.user_changed]}"
      return 1
    fi
    site_directory="$SM_CREATE_DIRECTORY"
  fi

  # Каталоги сообщений мастера загружаются в области видимости этой функции.
  # shellcheck source=create_site.sh
  source "$RISH_HOME/create_site.sh" || return 1
  create_site_interactive "$SM_CREATE_NAME" "$site_directory" created || return 1
  SM_DIRECTORY="$site_directory"
  SM_FILE_NAME="$created"
}

site_manager_resolve_context() {
  local current_directory current_www user_root user_real selected_real logical_real site_relative site_real parent_real document_root document_real

  SM_OUTSIDE_CONTEXT=0
  SM_CREATE_NEEDS_USER=0
  SM_SELECTED_PATH=""
  SM_SITE_DIRECTORY=""
  SM_SITE_NAME=""
  SM_SITE_PATH=""
  SM_DOCUMENT_ROOT=""
  SM_CREATE_NAME=""
  SM_CREATE_AVAILABLE=0
  SM_DELETE_AVAILABLE=0
  SM_CLEAR_AVAILABLE=0
  SM_SITE_AVAILABLE=0
  SM_PERMISSIONS_AVAILABLE=0
  SM_VHOST_EXISTS=0
  SM_WARNING_KEY=""

  if ! current_directory="$(realpath -ms -- "$SM_DIRECTORY" 2>/dev/null)"; then
    SM_WARNING_KEY="site.context.current"
    return 1
  fi
  if [[ ! "$current_directory" =~ ^(/var/www/([^/]+)/www)(/|$) ]]; then
    SM_OUTSIDE_CONTEXT=1
    SM_CREATE_NEEDS_USER=1
    SM_CREATE_AVAILABLE=1
    return 0
  fi
  current_www="${BASH_REMATCH[1]}"
  user_root="/var/www/${BASH_REMATCH[2]}"
  if [[ "$SM_FILE_NAME" == */* ]]; then
    SM_WARNING_KEY="site.context.arguments"
    return 1
  fi
  if [[ "$SM_FILE_NAME" == ".." && "${current_directory%/*}" == "$current_www" ]]; then
    SM_FILE_NAME="."
  fi
  if ! SM_SELECTED_PATH="$(realpath -ms -- "${SM_DIRECTORY}/${SM_FILE_NAME}" 2>/dev/null)"; then
    SM_WARNING_KEY="site.context.selected"
    return 1
  fi
  if [[ "$SM_SELECTED_PATH" != "$user_root" && "$SM_SELECTED_PATH" != "$user_root/"* ]]; then
    SM_WARNING_KEY="site.context.choose"
    return 1
  fi

  if ! user_real="$(realpath -e -- "$user_root" 2>/dev/null)"; then
    SM_WARNING_KEY="site.context.user"
    return 1
  fi
  SM_SITE_DIRECTORY="$current_www"
  if [[ -d "$current_www" ]] &&
    parent_real="$(realpath -e -- "$current_www" 2>/dev/null)" &&
    [[ "$parent_real" == "$user_real/"* ]]; then
    SM_CREATE_AVAILABLE=1
  fi
  selected_real="$(realpath -e -- "${SM_DIRECTORY}/${SM_FILE_NAME}" 2>/dev/null)" || selected_real=""
  logical_real="$(realpath -e -- "$SM_SELECTED_PATH" 2>/dev/null)" || logical_real=""
  if [[ "$selected_real" != "$logical_real" ]]; then
    SM_WARNING_KEY="site.context.link"
    return 0
  fi
  if [[ -n "$selected_real" && "$selected_real" != "$user_real" && "$selected_real" != "$user_real/"* ]]; then
    SM_WARNING_KEY="site.context.outside_user"
    return 0
  fi
  if [[ -d "$SM_SELECTED_PATH" && "$SM_SELECTED_PATH" == "$current_www/"* ]]; then
    SM_PERMISSIONS_AVAILABLE=1
  fi

  if [[ "$SM_SELECTED_PATH" =~ ^(/var/www/[^/]+/www)(/(.*))?$ ]]; then
    SM_SITE_DIRECTORY="${BASH_REMATCH[1]}"
    site_relative="${BASH_REMATCH[3]}"
    SM_SITE_NAME="${site_relative%%/*}"
  else
    return 0
  fi

  # Переход на .. или . в www не должен превращаться в изменение прав всех сайтов.
  if [[ "$SM_SELECTED_PATH" == "$SM_SITE_DIRECTORY" &&
    ("$SM_FILE_NAME" == "." || "$SM_FILE_NAME" == "..") ]]; then
    SM_PERMISSIONS_AVAILABLE=0
  fi
  [[ -n "$SM_SITE_NAME" ]] || return 0
  SM_SITE_PATH="${SM_SITE_DIRECTORY}/${SM_SITE_NAME}"

  if site_manager_is_site_name "$SM_SITE_NAME" && [[ -f "/etc/httpd/conf.d/${SM_SITE_NAME}.conf" ]]; then
    SM_VHOST_EXISTS=1
  fi
  if ((SM_VHOST_EXISTS == 0)) && [[ -d "$SM_SELECTED_PATH" && "$SM_SELECTED_PATH" == "$SM_SITE_PATH" &&
    "$SM_FILE_NAME" != "." && "$SM_FILE_NAME" != ".." ]]; then
    SM_CREATE_NAME="$SM_SITE_NAME"
  fi
  ((SM_VHOST_EXISTS == 1)) || return 0
  [[ -d "$SM_SITE_PATH" ]] || return 0
  site_real="$(realpath -e -- "$SM_SITE_PATH" 2>/dev/null)" || return 0
  if [[ "$site_real" != "$parent_real/"* || -z "$selected_real" ||
    ("$selected_real" != "$site_real" && "$selected_real" != "$site_real/"*) ]]; then
    SM_WARNING_KEY="site.context.outside_site"
    return 0
  fi

  document_root="$(rish_read_vhost_document_roots "$SM_SITE_NAME" --inherit "/etc/httpd/conf.d/${SM_SITE_NAME}.conf")" || document_root=""
  document_root="${document_root%%$'\n'*}"
  document_real="$(realpath -m -- "$document_root" 2>/dev/null)" || document_real=""
  if [[ "$document_root" != /* || -z "$document_real" ||
    ("$document_real" != "$site_real" && "$document_real" != "$site_real/"*) ]]; then
    SM_WARNING_KEY="site.context.document_root"
    return 0
  fi
  # Отсутствующий DocumentRoot не должен мешать удалению неисправного сайта.
  SM_DELETE_AVAILABLE=1
  SM_DOCUMENT_ROOT="$(realpath -ms -- "$document_root" 2>/dev/null)" || SM_DOCUMENT_ROOT=""
  if [[ ! -L "$SM_SITE_PATH" &&
    ("$SM_DOCUMENT_ROOT" == "$SM_SITE_PATH" || "$SM_DOCUMENT_ROOT" == "$SM_SITE_PATH/"*) ]]; then
    SM_CLEAR_AVAILABLE=1
  fi
  if [[ ! -d "$document_real" ]]; then
    SM_WARNING_KEY="site.context.missing_root"
    return 0
  fi
  SM_SITE_AVAILABLE=1
  return 0
}

# Для каждого подходящего VirtualHost возвращаем позиции путей в исходных
# строках. Сначала DocumentRoot, затем его Directory, даже если он записан раньше.
site_manager_document_root_plan() {
  LC_ALL=C command -p awk -v site="$1" -v spaces="$2" '
    # Кавычки и экранирование в именах и Include. Комментарий начинается вне кавычек.
    function arguments(text, values,    i, c, quote, word, started, count) {
      count = 0
      for (i = 1; i <= length(text); i++) {
        c = substr(text, i, 1)
        if (c == quote) {
          quote = ""
        } else if (c == "\\" && quote != "\047") {
          if (++i > length(text)) return -1
          c = substr(text, i, 1)
          if (quote == "\"" && c != "\"" && c != "\\") word = word "\\"
          word = word c
          started = 1
        } else if (quote != "") {
          word = word c
        } else if (c == "\"" || c == "\047") {
          quote = c
          started = 1
        } else if (c == "#") {
          break
        } else if (c == " " || c == "\t") {
          if (started) values[++count] = word
          word = ""
          started = 0
        } else {
          word = word c
          started = 1
        }
      }
      if (quote != "") return -1
      if (started) values[++count] = word
      return count
    }

    # Сопоставление масок ServerAlias (*, ?, [a-z], [!a-z]) с буквальным
    # именем. Символы регулярных выражений и расширенные шаблоны Bash не активны.
    function covers(mask, name,    i, j, c, ch, star, retry, end, neg, hit, lo, hi) {
      i = j = 1
      while (j <= length(name)) {
        c = substr(mask, i++, 1)
        ch = substr(name, j, 1)
        if (c == "*") {
          star = i
          retry = j
          continue
        }
        hit = (c == "?" || c == ch)
        if (c == "[") {
          neg = (substr(mask, i, 1) == "!")
          i += neg
          end = i + (substr(mask, i, 1) == "]")
          while (end <= length(mask) && substr(mask, end, 1) != "]") end++
          if (end > length(mask)) return 0
          while (i < end) {
            lo = hi = substr(mask, i++, 1)
            if (i + 1 < end && substr(mask, i, 1) == "-") {
              hi = substr(mask, i + 1, 1)
              i += 2
            }
            if (ch >= lo && ch <= hi) hit = 1
          }
          hit = (hit != neg)
          i++
        }
        if (hit) j++
        else if (star) { i = star; j = ++retry }
        else return 0
      }
      return substr(mask, i) ~ /^\**$/
    }

    function hostname(value) {
      sub(/^.*:\/\//, "", value)
      sub(/:.*/, "", value)
      sub(/\.+$/, "", value)
      return tolower(value)
    }

    function fail(reason) { print "error", reason; exit }

    function inspect(first, last,    n, line, logical, args, count, i, name, alias, exact, pattern,
                                      includes, include_count, declared, root, dirs, dir_count) {
      for (n = first; n <= last; n++) {
        line = raw[n]
        sub(/\r$/, "", line)
        logical = logical line
        if (sub(/\\$/, "", logical)) continue
        line = logical
        logical = ""
        if (match(tolower(line), /^[ \t]*server(name|alias)[ \t]+/)) {
          alias = (tolower(substr(line, 1, RLENGTH)) ~ /serveralias/)
          count = arguments(substr(line, RLENGTH + 1), args)
          if (count < 0) fail("directive")
          for (i = 1; i <= count; i++) {
            if (index(args[i], "${")) fail("variable")
            name = hostname(args[i])
            if (name == site || name == www) exact = 1
            else if (alias && (covers(name, site) || covers(name, www))) pattern = 1
          }
        } else if (match(tolower(line), /^[ \t]*include(optional)?[ \t]/) && length(line) > RLENGTH) {
          includes[++include_count] = substr(line, RLENGTH + 1)
        }
      }
      if (!exact) {
        if (pattern) fail("alias")
        return
      }
      for (i = 1; i <= include_count; i++) {
        count = arguments(includes[i], args)
        if (count < 0) fail("directive")
        if (count != 1 || args[1] != "/etc/letsencrypt/options-ssl-apache.conf") fail("include")
      }

      # Пути разбираем по физическим строкам, сохраняя исходные смещения.
      for (n = first; n <= last; n++) {
        line = tolower(raw[n])
        if (line ~ /^[ \t]*documentroot([^[:alnum:]_]|$)/) {
          declared++
          if (read_path(n, 0)) root = n
        } else if (line ~ /^[ \t]*<directory[ \t]/ && read_path(n, 1)) dirs[++dir_count] = n
      }
      if (declared != 1 || !root) fail("ambiguous")
      print "root", root, start[root], width[root]
      for (i = 1; i <= dir_count; i++) {
        n = dirs[i]
        if (path[n] == path[root]) print "directory", n, start[n], width[n]
      }
    }

    function read_path(n, section,    text, size, rest, token) {
      text = raw[n]
      if (!match(tolower(text), /^[ \t]*(documentroot|<directory)[ \t]+/)) return 0
      start[n] = RLENGTH
      text = substr(text, RLENGTH + 1)
      if (match(text, /^("[^"\r\n]*"|\047[^\047\r\n]*\047)/)) {
        size = RLENGTH
        token = substr(text, 2, size - 2)
      } else {
        if (section) {
          if (!match(text, /^[^[:space:]"\047]+[ \t]*>/)) return 0
          token = substr(text, 1, RLENGTH - 1)
          sub(/[ \t]+$/, "", token)
        } else {
          if (!match(text, /^[^[:space:]"\047]+/)) return 0
          token = substr(text, 1, RLENGTH)
        }
        if (token ~ spaces) return 0
        size = length(token)
      }
      rest = substr(text, size + 1)
      if (section && !sub(/^[ \t]*>/, "", rest)) return 0
      if (rest !~ /^[ \t]*(#.*)?\r?$/) return 0
      sub(/\/+$/, "", token)
      path[n] = (token == "" ? "/" : token)
      width[n] = size
      return 1
    }

    BEGIN { www = "www." site }
    # Bash не сможет сохранить строку с нулевым байтом.
    index($0, "\0") { fail("directive") }
    !first && tolower($0) ~ /^[ \t]*<virtualhost[ \t]+([^>]|$)/ {
      first = NR
      opened = 0
    }
    first {
      raw[NR] = $0
      # Список адресов открывающего тега может занимать несколько строк.
      if (!opened) {
        opened = index($0, ">")
        next
      }
      if (tolower($0) ~ /^[ \t]*<\/virtualhost[ \t]*>/) {
        inspect(first, NR)
        delete raw
        first = 0
      }
    }
  '
}

site_manager_render_document_root() {
  local file="$1" site="$2" new_root="$3" site_path="${4:-}" mode="${5:-render}"
  local LC_ALL=C plan kind row start width line token quote old_root old_real site_real="" target_real=""
  local reason="" matched=0 change=0
  local -a lines=()

  # Смещения считаем в байтах, но учитываем и пробельные символы Unicode в UTF-8.
  local spaces=$'[[:space:]\034-\037]|\xc2[\x85\xa0]|\xe1\x9a\x80|\xe2\x80[\x80-\x8a\xa8\xa9\xaf]|\xe2\x81\x9f|\xe3\x80\x80'
  plan="$(site_manager_document_root_plan "$site" "$spaces" <"$file")" || return 1
  # mapfile без -t сохраняет CRLF и отсутствие последнего перевода строки.
  mapfile lines <"$file" || return 1
  while IFS=' ' read -r kind row start width; do
    [[ -n "$kind" ]] || continue
    if [[ "$kind" == error ]]; then
      reason="$row"
      break
    fi
    line="${lines[row-1]}"
    token="${line:start:width}"
    quote="${token:0:1}"
    if [[ "$quote" == '"' || "$quote" == "'" ]]; then
      token="${token:1:-1}"
    else
      quote=""
    fi
    if [[ "$kind" == root ]]; then
      matched=1
      old_root="$token"
      while [[ "$old_root" == */ && "$old_root" != / ]]; do old_root="${old_root%/}"; done
      old_root="${old_root:-/}"
      if [[ "$old_root" != /* || "$old_root" == *'${'* || "$old_root" == *\\* ]]; then
        reason=path
        break
      fi
      old_real="$(realpath -m -- "$old_root")" || return 1
      if [[ -n "$site_path" ]]; then
        if [[ -z "$site_real" ]]; then site_real="$(realpath -m -- "$site_path")" || return 1; fi
        if [[ "$old_real" != "$site_real" && "$old_real" != "${site_real%/}/"* ]]; then
          reason=outside
          break
        fi
      fi
      if [[ "$mode" == check ]]; then
        if [[ -z "$target_real" ]]; then target_real="$(realpath -m -- "$new_root")" || return 1; fi
        if [[ "$old_real" != "$target_real" ]]; then
          reason=mismatch
          break
        fi
      fi
      change=0
      if [[ "$mode" == render && "$old_root" != "$new_root" ]]; then change=1; fi
    fi
    if ((change)); then
      if [[ -z "$quote" && ( "$new_root" =~ $spaces || "$new_root" == *['<>#']* ) ]]; then
        quote='"'
      fi
      lines[row-1]="${line:0:start}$quote$new_root$quote${line:start+width}"
    fi
  done <<<"$plan"

  if [[ -z "$reason" && "$matched" == 0 && "${file##*/}" == "$site.conf" ]]; then reason=missing; fi
  if [[ -n "$reason" ]]; then
    case "$reason" in
      directive|variable) printf '%s' "${MSG[site.root.parse.$reason]}" >&2 ;;
      outside|mismatch) printf -- "${MSG[site.root.parse.$reason]}" "$site" "$old_root" >&2 ;;
      *) printf -- "${MSG[site.root.parse.$reason]}" "$site" >&2 ;;
    esac
    printf ' (%s)\n' "${file##*/}" >&2
    return 1
  fi
  if [[ "$mode" == render ]]; then printf '%s' "${lines[@]}"; fi
}

site_manager_apply_document_root() {
  local status=0
  site_manager_commit_document_root "$@" || status=$?
  ((status == 2)) && return 2
  vertical_menu current 2 0 5 "${MSG[common.press_enter]}"
  return "$status"
}

site_manager_print_root_change() {
  local LC_ALL=en_US.UTF-8
  local before="${MSG[site.root.before]}" after="${MSG[site.root.after]}" width
  width=${#before}
  if ((${#after} > width)); then width=${#after}; fi
  printf '%s%*s  %s\n' "$before" "$((width - ${#before}))" '' "$1"
  printf '%s%*s  %s\n\n' "$after" "$((width - ${#after}))" '' "$2"
}

site_manager_commit_document_root() (
  local conf_dir="$1" site="$SM_SITE_NAME" site_path="$SM_SITE_PATH" old_root="$SM_DOCUMENT_ROOT" new_root="$2"
  local mode="${3:-select}" confirm work name file lock_fd reload_attempted=0 restoring=0
  local after_change="${4:-}" finish_change="${5:-}" after_change_started=0
  local target_real site_user site_uid path index directory_id displayed_root folder columns
  local config_root="$new_root" site_real green white
  # The archive and CMS callers supply escaped ANSI sequences.
  printf -v green '%b' "$GREEN"
  printf -v white '%b' "$WHITE"
  local -a missing=() created=() created_ids=()
  local input_count=0 current_count=0
  local -a configs=() touched=()

  if ! site_manager_document_root_path_ok "$site_path" "$new_root" ||
    ! site_manager_check_document_root "$site_path" "$new_root"; then
    printf '%s\n' "${MSG[site.root.invalid_path]}" >&2
    return 1
  fi
  target_real="$(realpath -m -- "$new_root")" || return 1
  case "$mode" in
    create)
      if [[ -e "$new_root" || -L "$new_root" ]]; then
        printf '%s\n' "${MSG[site.root.exists]}" >&2
        return 1
      fi
      ;;
    select)
      if [[ ! -d "$new_root" ]]; then
        printf '%s\n' "${MSG[site.root.gone]}" >&2
        return 1
      fi
      ;;
    *) return 1 ;;
  esac

  # При выборе активной папки сохраняем путь, записанный в vhost развёрнутого через симлинк сайта.
  if [[ "$old_root" != "$site_path" && "$old_root" != "$site_path/"* ]]; then
    site_real="$(realpath -e -- "$site_path")" || return 1
    if [[ "$(realpath -m -- "$old_root")" == "$site_real${new_root#"$site_path"}" ]]; then
      config_root="$old_root"
    fi
  fi
  if [[ "$mode" == create && "$config_root" == "$old_root" ]]; then
    restoring=1
  fi
  work="$(mktemp -d -- "$conf_dir/.rish-documentroot.XXXXXX")" || return 1
  site_manager_finish_document_root() {
    local status=$? item failed=0 index
    trap - EXIT INT TERM HUP
    if ((after_change_started)); then
      trap '' INT TERM HUP
      # Finish or isolate the site's files before the original vhosts can serve them.
      if [[ -n "$finish_change" ]] && ! "$finish_change" "$status"; then
        printf -- "${MSG[site.root.restore_failed]}\n" "$work" >&2
        return
      fi
      if ((status != 0)); then
        for item in "${touched[@]}"; do
          if [[ -L "$conf_dir/$item" ]] || ! cmp -s -- "$work/applied/$item" "$conf_dir/$item"; then
            printf -- "${MSG[site.root.install_conflict]}\n" "$item" "$work" >&2
            return
          fi
        done
      fi
    fi
    if ((status != 0)); then
      for item in "${touched[@]}"; do
        cp -a -- "$work/original/$item" "$work/restore/$item" &&
          mv -fT -- "$work/restore/$item" "$conf_dir/$item" || failed=1
      done
      if ((reload_attempted && !failed)); then
        apachectl configtest && systemctl reload httpd || failed=1
      fi
      if ((!failed)); then
        for ((index=${#created[@]}-1; index>=0; index--)); do
          item="${created[index]}"
          if [[ -n "${created_ids[index]}" && ! -L "$item" ]] &&
            [[ "$(stat -Lc '%d:%i' -- "$item" 2>/dev/null)" == "${created_ids[index]}" ]] &&
            site_manager_check_document_root "$site_path" "$item"; then
            runuser -u "$site_user" -- rmdir -- "$item" ||
              printf -- "${MSG[site.root.kept]}\n" "$item" >&2
          fi
        done
      fi
    fi
    if ((failed)); then
      printf -- "${MSG[site.root.rollback_failed]}\n" "$work" >&2
    else
      if ((status != 0 && ${#touched[@]})); then
        printf '%s\n' "${MSG[site.root.rolled_back]}" >&2
      fi
      rm -rf -- "$work"
    fi
  }
  trap site_manager_finish_document_root EXIT
  trap 'exit 1' INT TERM HUP

  mkdir -- "$work/original" "$work/new" "$work/applied" "$work/restore" || return 1
  if [[ -L "$conf_dir/$site.conf" || ! -f "$conf_dir/$site.conf" ]]; then
    printf -- "${MSG[site.root.regular_file]}\n" "$conf_dir/$site.conf" >&2
    return 1
  fi
  for file in "$conf_dir"/*.conf; do
    name="${file##*/}"
    if [[ ! -f "$file" ]]; then
      printf -- "${MSG[site.root.regular_file]}\n" "$file" >&2
      return 1
    fi
    ((input_count += 1))
    cp -aL -- "$file" "$work/original/$name" &&
      cp -a -- "$work/original/$name" "$work/new/$name" || return 1
    if ! site_manager_render_document_root "$work/original/$name" "$site" "$config_root" "$site_path" >"$work/new/$name"; then
      printf -- "${MSG[site.root.prepare_failed]}\n" "$file" >&2
      return 1
    fi
    if ! cmp -s -- "$work/original/$name" "$work/new/$name"; then
      if [[ -L "$file" ]]; then
        printf -- "${MSG[site.root.link]}\n" "$file" >&2
        return 1
      fi
      configs+=("$name")
    fi
  done
  if ((${#configs[@]} == 0)) && [[ "$mode" == select ]]; then
    printf -- "${MSG[site.root.unchanged]}\n" "${green}${site}${white}" "${green}${new_root}${white}"
    return 0
  fi
  if [[ "$new_root" == "$site_path" ]]; then
    folder="${MSG[common.site_root]}"
  else
    printf -v folder -- "${MSG[site.root.folder]}" "${new_root#"$site_path/"}"
  fi
  if ((restoring)); then
    printf -- "${MSG[site.root.restore_question]}\n\n" "${green}${site}${white}"
    printf -- "${MSG[site.root.restore_path]}\n" "${green}${new_root}${white}"
    if ((${#configs[@]})); then
      printf '%s\n' "${MSG[site.root.restore_others]}"
    fi
    confirm="${MSG[site.root.restore_button]}"
  else
    if [[ "$mode" == create ]]; then
      printf -- "${MSG[site.root.create_question]}\n\n" "$folder" "${green}${site}${white}"
      confirm="${MSG[site.root.create_button]}"
    else
      if [[ "$new_root" == "$site_path" ]]; then
        printf -- "${MSG[site.root.use_root_question]}\n\n" "${green}${site}${white}"
      else
        printf -- "${MSG[site.root.use_question]}\n\n" "$folder" "${green}${site}${white}"
      fi
      printf -v confirm -- "${MSG[site.root.use_button]}" "$folder"
      read -r _ columns < <(stty size 2>/dev/null)
      [[ "$columns" =~ ^[1-9][0-9]*$ ]] || columns=80
      if ((${#confirm} > columns - 10)); then
        confirm="${MSG[site.root.use_short]}"
      fi
    fi
    if [[ "$config_root" == "$old_root" ]]; then
      printf '%s\n' "${MSG[site.root.different_paths]}"
      printf -- "${MSG[site.root.shared_path]}\n\n" "${green}${new_root}${white}"
    else
      site_manager_format_path "$old_root" displayed_root
      site_manager_print_root_change "${green}${displayed_root}${white}" "${green}${new_root}${white}"
    fi
    if [[ "$mode" == create ]]; then
      printf '%s\n' "${MSG[site.root.empty]}"
    fi
    printf '%s\n' "${MSG[site.root.keep_files]}"
  fi
  echo
  vertical_menu current 2 0 24 "${MSG[common.cancel]}" "$confirm"
  [[ $? == 1 ]] || return 2

  exec {lock_fd}<"$conf_dir" && flock -n "$lock_fd" || {
    printf '%s\n' "${MSG[site.root.busy]}" >&2
    return 1
  }
  if ! site_manager_resolve_context || ((!SM_DELETE_AVAILABLE)) ||
    [[ "$SM_SITE_PATH" != "$site_path" || "$SM_DOCUMENT_ROOT" != "$old_root" ]] ||
    ! site_manager_check_document_root "$site_path" "$new_root" ||
    [[ "$(realpath -m -- "$new_root")" != "$target_real" ]]; then
    printf '%s\n' "${MSG[site.root.cancelled_change]}" >&2
    return 1
  fi
  if [[ "$mode" == create ]]; then
    if [[ -e "$new_root" || -L "$new_root" ||
      ( "$restoring" == 0 && ! -d "${new_root%/*}" ) ]]; then
      printf '%s\n' "${MSG[site.root.selection_changed]}" >&2
      return 1
    fi
    site_user="${SM_SITE_DIRECTORY%/www}"
    site_user="${site_user##*/}"
    site_uid="$(id -u -- "$site_user")" && [[ "$site_uid" =~ ^[1-9][0-9]*$ ]] || {
      printf '%s\n' "${MSG[site.root.user_error]}" >&2
      return 1
    }
    path="$new_root"
    while [[ "$path" == "$site_path/"* && ! -e "$path" && ! -L "$path" ]]; do
      missing+=("$path")
      path="${path%/*}"
    done
    if [[ ! -d "$path" || ${#missing[@]} -eq 0 ]]; then
      printf '%s\n' "${MSG[site.root.parent_missing]}" >&2
      return 1
    fi
    for ((index=${#missing[@]}-1; index>=0; index--)); do
      path="${missing[index]}"
      site_manager_check_document_root "$site_path" "$path" &&
        runuser -u "$site_user" -- mkdir -m 755 -- "$path" || return 1
      directory_id="$(stat -Lc '%d:%i' -- "$path")" || return 1
      created+=("$path")
      created_ids+=("$directory_id")
    done
  fi
  if [[ ! -d "$new_root" || "$(realpath -e -- "$new_root")" != "$target_real" ]] ||
    ! site_manager_check_document_root "$site_path" "$new_root"; then
    printf '%s\n' "${MSG[site.root.folder_changed]}" >&2
    return 1
  fi
  for file in "$conf_dir"/*.conf; do
    name="${file##*/}"
    ((current_count += 1))
    if [[ ! -f "$file" ]] || ! cmp -s -- "$work/original/$name" "$file"; then
      printf -- "${MSG[site.root.config_changed]}\n" "$file" >&2
      return 1
    fi
  done
  if ((current_count != input_count)); then
    printf '%s\n' "${MSG[site.root.list_changed]}" >&2
    return 1
  fi
  if ((${#configs[@]} == 0)); then
    printf -- "${MSG[site.root.created]}\n" "${green}${new_root}${white}"
  else
    for name in "${configs[@]}"; do
      if [[ -L "$conf_dir/$name" ]]; then
        printf -- "${MSG[site.root.config_changed]}\n" "$conf_dir/$name" >&2
        return 1
      fi
      if [[ -n "$after_change" ]]; then
        cp -a -- "$work/new/$name" "$work/applied/$name" || return 1
      fi
      touched+=("$name")
      mv -fT -- "$work/new/$name" "$conf_dir/$name" || return 1
    done
    apachectl configtest || return 1
    reload_attempted=1
    systemctl reload httpd || return 1
    printf -- "${MSG[site.root.success]}\n" "${green}${site}${white}" "${green}${new_root}${white}"
  fi
  if [[ -n "$after_change" ]]; then
    after_change_started=1
    "$after_change" "$site" "$new_root" || return 1
  fi
)

site_manager_check_document_root() {
  local site_real document_real
  [[ "$2" == "$1" || "$2" == "$1/"* ]] || return 1
  site_real="$(realpath -e -- "$1")" && document_real="$(realpath -m -- "$2")" || return 1
  [[ ( "$document_real" == "$site_real" || "$document_real" == "$site_real/"* ) &&
    ( -d "$2" || ( ! -e "$2" && ! -L "$2" ) ) ]]
}

site_manager_document_root_name_ok() {
  case "$1" in
    ''|.|..|*/*|*[[:cntrl:]]*|*\"*|*\'*|*\\*|*'${'*|*'*'*|*'?'*|*'['*|*']'*) return 1 ;;
  esac
  local LC_ALL=C
  ((${#1} <= 255))
}

site_manager_document_root_path_ok() {
  local site_path="$1" path="$2" remaining
  [[ "$path" != "$site_path" ]] || return 0
  [[ "$path" == "$site_path/"* ]] || return 1
  remaining="${path#"$site_path/"}"/
  while [[ -n "$remaining" ]]; do
    site_manager_document_root_name_ok "${remaining%%/*}" || return 1
    remaining="${remaining#*/}"
  done
}

site_manager_format_path() {
  if [[ "$1" == *[[:cntrl:]]* ]]; then
    printf -v "$2" '%q' "$1"
  else
    printf -v "$2" '%s' "$1"
  fi
}

site_manager_document_root_label() {
  local LC_ALL=en_US.UTF-8
  local prefix="$1" name="$2" suffix="$3" width="$4" display available
  site_manager_format_path "$name" display
  available=$((width - ${#prefix} - ${#suffix}))
  ((available >= 4)) || available=4
  if ((${#display} > available)); then
    display="${display:0:available-1}…"
  fi
  printf -v "$5" '%s%s%s' "$prefix" "$display" "$suffix"
}

site_manager_change_document_root() {
  local site_path="$SM_SITE_PATH" selected="" active="$SM_DOCUMENT_ROOT" site_real active_real
  local name path label mark focus choice action mode status rows width menu_height default_index
  local page=0 page_size=245 first last index restore=0
  local previous_label="${MSG[common.previous_page]}" next_label="${MSG[common.next_page]}" cancel_label="${MSG[common.cancel]}"
  local root_prefix="${MSG[site.root.prefix]} " root_label
  local -a folders=("$site_path") labels actions

  if [[ -d "$SM_SELECTED_PATH" ]] && site_manager_check_document_root "$site_path" "$SM_SELECTED_PATH"; then
    selected="$SM_SELECTED_PATH"
    [[ "$selected" == "$site_path" ]] || folders+=("$selected")
  fi
  # При развёртывании через симлинк vhost может содержать физический путь.
  if [[ "$active" != "$site_path" && "$active" != "$site_path/"* ]]; then
    site_real="$(realpath -e -- "$site_path")" || return 1
    active_real="$(realpath -m -- "$active")" || return 1
    case "$active_real" in
      "$site_real") active="$site_path" ;;
      "$site_real/"*) active="$site_path/${active_real#"$site_real/"}" ;;
    esac
  fi
  if [[ "$active" != "$site_path" && "$active" != "$selected" ]] &&
    site_manager_check_document_root "$site_path" "$active"; then
    folders+=("$active")
    [[ -d "$active" ]] || restore=1
  fi
  while IFS= read -r -d '' name; do
    path="$site_path/$name"
    [[ "$path" != "$selected" && "$path" != "$active" ]] || continue
    if [[ -L "$path" ]] && { [[ ! -d "$path" ]] || ! site_manager_check_document_root "$site_path" "$path"; }; then
      continue
    fi
    folders+=("$path")
  done < <(find -H "$site_path" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) -printf '%f\0' | LC_ALL=C sort -z)

  focus="${selected:-$active}"
  while true; do
    clear
    printf -- "${MSG[site.root.title]}\n\n" "${GREEN}${SM_SITE_NAME}${WHITE}"
    printf '%s\n' "${MSG[site.root.choose]}"
    echo
    read -r rows width < <(stty size 2>/dev/null)
    [[ "$rows" =~ ^[1-9][0-9]*$ ]] || rows=24
    [[ "$width" =~ ^[1-9][0-9]*$ ]] || width=80
    menu_height=$((rows > 6 ? rows - 6 : 1))
    width=$((width - 10))
    labels=("${MSG[site.root.new]}")
    actions=(create)
    site_manager_document_root_label "$root_prefix" "$SM_SITE_NAME" "" "$width" root_label
    default_index=1
    [[ "$focus" != create ]] || default_index=0
    # Оставляем место для служебных пунктов: индекс 255 означает Esc.
    first=$((page * page_size))
    last=$((first + page_size))
    for ((index = first; index < last && index < ${#folders[@]}; index++)); do
      path="${folders[index]}"
      mark=""
      if [[ "$path" == "$active" && "$restore" == 0 ]]; then
        mark=" — ${MSG[site.root.current]}"
      fi
      if [[ "$path" == "$site_path" ]]; then
        site_manager_document_root_label "$root_prefix" "$SM_SITE_NAME" "$mark" "$width" label
      elif [[ "$path" == "$active" && "$restore" == 1 ]]; then
        site_manager_document_root_label "${MSG[common.restore]} " "${path#"$site_path/"}" " — ${MSG[site.root.missing]}" "$width" label
      else
        site_manager_document_root_label "" "${path#"$site_path/"}" "$mark" "$width" label
        case "$label" in
          # vertical_menu разбирает эти аргументы как параметры даже среди пунктов.
          default=*|nomouse) label=" $label" ;;
          # Одноимённый каталог должен отличаться от команды меню.
          "$cancel_label"|"$previous_label"|"$next_label"|"${labels[0]}"|"$root_label"|"$root_prefix$SM_SITE_NAME") label+="/" ;;
        esac
      fi
      [[ "$path" != "$focus" ]] || default_index=${#labels[@]}
      labels+=("$label")
      actions+=("$path")
    done
    if ((page > 0)); then
      labels+=("$previous_label")
      actions+=(previous)
    fi
    if ((last < ${#folders[@]})); then
      labels+=("$next_label")
      actions+=(next)
    fi
    labels+=("$cancel_label")
    actions+=(cancel)
    vertical_menu current 2 "$menu_height" 32 "default=$default_index" "${labels[@]}"
    choice=$?
    action="${actions[choice]:-cancel}"
    focus="$action"
    mode=select
    case "$action" in
      create)
        printf -- "${MSG[site.root.create_in]}\n" "${GREEN}${site_path}${WHITE}"
        printf -- "${MSG[site.root.name_help]}\n" public
        while true; do
          IFS= read -r -e -p "${MSG[site.root.name_prompt]} " name || return 0
          [[ -n "$name" ]] || continue 2
          path="$site_path/$name"
          if ! site_manager_document_root_name_ok "$name"; then
            printf '%s\n' "${MSG[site.root.invalid_name]}"
          elif [[ -e "$path" || -L "$path" ]]; then
            printf '%s\n' "${MSG[site.root.name_taken]}"
          else
            break
          fi
        done
        mode=create
        ;;
      previous) page=$((page - 1)); continue ;;
      next) page=$((page + 1)); continue ;;
      cancel) return 0 ;;
      *)
        path="$action"
        if [[ "$path" == "$active" && "$restore" == 1 ]]; then
          mode=create
        fi
        ;;
    esac
    status=0
    site_manager_apply_document_root /etc/httpd/conf.d "$path" "$mode" || status=$?
    ((status == 2)) || return "$status"
  done
}

site_manager_clear_site() {
  local site_path="$SM_SITE_PATH" document_root="$SM_DOCUMENT_ROOT" site_user choice

  clear
  printf -- "${MSG[site.clear]}?\n" "${GREEN}${SM_SITE_NAME}${WHITE}"
  printf '%s %s\n' "${MSG[site.folder]}" "${GREEN}${site_path}${WHITE}"
  printf -- "${MSG[site.clear.warning]}\n" "${YELLOW}${MSG[site.clear.removed]}${WHITE}"
  printf -- "${MSG[site.clear.empty]}\n" "${GREEN}${document_root}${WHITE}"
  vertical_menu "current" 2 0 30 "${MSG[common.cancel]}" "${MSG[site.clear.button]}"
  choice=$?
  ((choice == 1)) || return 0

  if ! site_manager_resolve_context || ((SM_CLEAR_AVAILABLE == 0)) ||
    [[ "$SM_SITE_PATH" != "$site_path" || "$SM_DOCUMENT_ROOT" != "$document_root" ]]; then
    site_manager_message "${MSG[site.clear.changed]}"
    return 1
  fi
  site_user="${SM_SITE_DIRECTORY%/www}"
  site_user="${site_user##*/}"
  if ! cd -- "$SM_SITE_DIRECTORY"; then
    site_manager_message "${MSG[site.clear.parent_error]}"
    return 1
  fi
  SM_DIRECTORY="$SM_SITE_DIRECTORY"
  SM_FILE_NAME="$SM_SITE_NAME"
  if find "$site_path" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + &&
    install -d -m 755 -o "$site_user" -g "$site_user" -- "$document_root" &&
    chown -R "$site_user:$site_user" -- "$site_path"; then
    site_manager_message "${MSG[site.clear.done]}"
  else
    site_manager_message "${MSG[site.clear.failed]}"
    return 1
  fi
}

site_manager_is_cms_action() {
  case "$1" in
    install_joomla|install_wordpress|install_opencart|install_phpmyadmin|audit_joomla_extensions|install_joomla_extensions|update_joomla|manage_joomla_users|run_manual_joomla_cli_command|fix_joomla_site_configuration) return 0 ;;
    *) return 1 ;;
  esac
}

site_manager_load_cms_context() {
  local index token
  local -a descriptor=()

  SM_CMS_DOCUMENT_ROOT=""
  SM_CMS_PHP_BIN=""
  SM_CMS_NAME=""
  SM_CMS_PMA_VERSION=""
  SM_CMS_PMA_PATH=""
  SM_CMS_WARNING=""
  SM_CMS_MENU_ITEMS=()
  SM_CMS_MENU_ACTIONS=()
  ((SM_SITE_AVAILABLE)) || return 0
  mapfile -d '' -t descriptor < <(
    bash "${RISH_HOME}/scripts/cms_install.sh" --describe "$SM_SITE_DIRECTORY" "$SM_SITE_NAME" 2>/dev/null
  )
  if ((${#descriptor[@]} < 6 || (${#descriptor[@]} - 6) % 2 != 0)) ||
    [[ "${descriptor[0]}" != rish-cms-v1 ]]; then
    SM_CMS_WARNING="${MSG[site.cms_info_error]}"
    return 1
  fi
  for ((index = 6; index < ${#descriptor[@]}; index += 2)); do
    token="${descriptor[$index]}"
    if ! site_manager_is_cms_action "$token"; then
      SM_CMS_WARNING="${MSG[site.cms_actions_error]}"
      return 1
    fi
  done
  SM_CMS_DOCUMENT_ROOT="${descriptor[1]}"
  SM_CMS_PHP_BIN="${descriptor[2]}"
  SM_CMS_NAME="${descriptor[3]}"
  SM_CMS_PMA_VERSION="${descriptor[4]}"
  SM_CMS_PMA_PATH="${descriptor[5]}"
  for ((index = 6; index < ${#descriptor[@]}; index += 2)); do
    SM_CMS_MENU_ACTIONS+=("cms:${descriptor[$index]}")
    SM_CMS_MENU_ITEMS+=("${descriptor[$((index + 1))]}")
  done
}

site_manager_print_site_info() {
  local LC_ALL=en_US.UTF-8
  local site_label="${MSG[site.folder]}" public_label="${MSG[site.public_folder]}"
  local site_path public_path width
  width=${#site_label}
  if ((${#public_label} > width)); then width=${#public_label}; fi
  site_manager_format_path "$SM_SITE_PATH" site_path
  site_manager_format_path "${SM_DOCUMENT_ROOT:-${SM_CMS_DOCUMENT_ROOT:-${MSG[site.undetermined]}}}" public_path
  printf '%s%*s %b%s%b\n' "$site_label" "$((width - ${#site_label}))" '' "$GREEN" "$site_path" "$WHITE"
  printf '%s%*s %b%s%b\n' "$public_label" "$((width - ${#public_label}))" '' "$GREEN" "$public_path" "$WHITE"
  if [[ -n "$SM_CMS_PHP_BIN" ]]; then
    printf '%s %b%s%b\n' "${MSG[site.php]}" "$GREEN" "$SM_CMS_PHP_BIN" "$WHITE"
  fi
  if [[ -n "$SM_CMS_NAME" ]]; then
    printf '%s %b%s%b\n' "${MSG[site.cms]}" "$GREEN" "$SM_CMS_NAME" "$WHITE"
  fi
  if [[ -n "$SM_CMS_PMA_VERSION" ]]; then
    printf -- "${MSG[site.phpmyadmin]}\n" "${GREEN}${SM_CMS_PMA_VERSION}${WHITE}" "$SM_CMS_PMA_PATH"
  fi
  if [[ -n "$SM_CMS_WARNING" ]]; then
    printf '%s\n' "$SM_CMS_WARNING"
  fi
}

site_manager_print_apache_info() {
  local LC_ALL=en_US.UTF-8
  local info kind value columns prefix="${MSG[site.aliases]} " indent line="" index
  local -a aliases=() certificates=()

  info=$(bash "${RISH_HOME}/scripts/certs.sh" --describe-site "$SM_SITE_NAME" 2>/dev/null) || return 0
  while IFS=$'\t' read -r kind value; do
    case "$kind" in
      alias) aliases+=("$value") ;;
      certificate)
        site_manager_format_path "$value" value
        certificates+=("$value")
        ;;
    esac
  done <<< "$info"

  if ((${#aliases[@]} == 0)); then
    printf '%s—\n' "$prefix"
  else
    read -r _ columns < <(stty size 2>/dev/null)
    [[ "$columns" =~ ^[1-9][0-9]*$ ]] || columns=80
    printf -v indent '%*s' "${#prefix}" ''
    for index in "${!aliases[@]}"; do
      value="${aliases[$index]}"
      ((index == ${#aliases[@]} - 1)) || value+=","
      if [[ -n "$line" ]] && ((${#prefix} + ${#line} + 1 + ${#value} > columns)); then
        printf '%s%b%s%b\n' "$prefix" "$GREEN" "$line" "$WHITE"
        prefix="$indent"
        line=""
      fi
      line+="${line:+ }${value}"
    done
    printf '%s%b%s%b\n' "$prefix" "$GREEN" "$line" "$WHITE"
  fi
  if ((${#certificates[@]} > 0)); then
    printf -v value '%s, ' "${certificates[@]}"
    printf '%s %b%s%b\n' "${MSG[site.certificate]}" "$YELLOW" "${value%, }" "$WHITE"
  fi
}

site_manager_build_menu() {
  local create_label="${MSG[site.create]}" clear_label

  SM_MENU_ITEMS=()
  SM_MENU_ACTIONS=()
  if ((SM_OUTSIDE_CONTEXT)); then
    SM_MENU_ITEMS=("$create_label" "${MSG[common.exit]}")
    SM_MENU_ACTIONS=(create back)
    return 0
  fi
  if ((SM_PERMISSIONS_AVAILABLE)); then
    SM_MENU_ITEMS+=("${MSG[site.permissions]}")
    SM_MENU_ACTIONS+=(permissions)
  fi
  if ((SM_CREATE_AVAILABLE)); then
    [[ -z "$SM_CREATE_NAME" ]] || create_label+=" ${SM_CREATE_NAME}"
    SM_MENU_ITEMS+=("$create_label")
    SM_MENU_ACTIONS+=(create)
  fi
  if ((SM_SITE_AVAILABLE)); then
    SM_MENU_ITEMS+=("${MSG[site.change_php]}")
    SM_MENU_ACTIONS+=(php)
  fi
  if ((SM_DELETE_AVAILABLE)); then
    SM_MENU_ITEMS+=("${MSG[site.document_root]}")
    SM_MENU_ACTIONS+=(document_root)
  fi
  if ((SM_SITE_AVAILABLE)); then
    SM_MENU_ITEMS+=("${SM_CMS_MENU_ITEMS[@]}" "${MSG[site.ssl]}")
    SM_MENU_ACTIONS+=("${SM_CMS_MENU_ACTIONS[@]}" ssl)
  fi
  if ((SM_DELETE_AVAILABLE)) && [[ -x "${RISH_HOME}/dns/.enabled" ]]; then
    SM_MENU_ITEMS+=("DNS")
    SM_MENU_ACTIONS+=(dns)
  fi
  if ((SM_SITE_AVAILABLE)) && [[ -x "${RISH_HOME}/composer/.enabled" ]]; then
    SM_MENU_ITEMS+=("Composer")
    SM_MENU_ACTIONS+=(composer)
  fi
  if ((SM_DELETE_AVAILABLE)); then
    SM_MENU_ITEMS+=("${MSG[common.delete_site]} ${SM_SITE_NAME}")
    SM_MENU_ACTIONS+=(delete)
  fi
  if ((SM_CLEAR_AVAILABLE)); then
    printf -v clear_label -- "${MSG[site.clear]}" "$SM_SITE_NAME"
    SM_MENU_ITEMS+=("$clear_label")
    SM_MENU_ACTIONS+=(clear)
  fi
  SM_MENU_ITEMS+=("${MSG[common.back]}")
  SM_MENU_ACTIONS+=(back)
}

site_manager_main() {
  local choice action default_action=permissions default_index index php_version php_branch server_ip
  local terminal_rows menu_height RISH_LANG=ru

  RISH_HOME="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || return 1
  export RISH_HOME
  if [[ -f "$RISH_HOME/rish_config.sh" ]]; then
    source "$RISH_HOME/rish_config.sh" || return 1
  fi
  source "$RISH_HOME/scripts/i18n.sh" || return 1
  rish_load_messages common || return 1
  rish_load_messages mc_menu || return 1
  rish_load_messages user_management || return 1
  rish_load_messages site_manager || return 1

  GREEN=$'\033[0;32m'
  YELLOW=$'\033[0;33m'
  WHITE=$'\033[0m'
  source "${RISH_HOME}/windows.sh" || return 1
  source "${RISH_HOME}/php_helpers.sh" || return 1
  source "${RISH_HOME}/scripts/site_helpers.sh" || return 1
  source "${RISH_HOME}/scripts/ssh_authentication.sh" || return 1

  SM_FILE_NAME="${1:-.}"
  SM_DIRECTORY="${2:-$PWD}"
  SM_DIRECTORY="${SM_DIRECTORY%/}"
  SM_DIRECTORY="${SM_DIRECTORY:-/}"

  while true; do
    clear
    if ! site_manager_resolve_context; then
      site_manager_message "${MSG[$SM_WARNING_KEY]}"
      return 1
    fi
    site_manager_load_cms_context || :
    if ((SM_SITE_AVAILABLE || SM_DELETE_AVAILABLE)); then
      printf '%s %b%s%b\n' "${MSG[mc.site]}" "$GREEN" "$SM_SITE_NAME" "$WHITE"
      if php_version="$(get_site_php_version "$SM_SITE_NAME")"; then
        php_branch="${php_version#php}"
        printf '%s %b%s.%s%b\n' "${MSG[site.php_version]}" "$GREEN" "${php_branch:0:1}" "${php_branch:1}" "$WHITE"
      else
        printf '%s %s\n' "${MSG[site.php_version]}" "${MSG[site.undetermined]}"
      fi
      server_ip=$(ip route get 1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }') || server_ip=""
      printf '%s: %b%s%b\n' "${MSG[mc.ip]}" "$YELLOW" "${server_ip:-${MSG[mc.ip_unknown]}}" "$WHITE"
      site_manager_print_site_info
      site_manager_print_apache_info
    else
      printf '%s\n' "${MSG[mc.site]}"
    fi
    echo
    if ((SM_OUTSIDE_CONTEXT)); then
      printf '%s\n\n' "${MSG[site.no_site]}"
      printf '%s\n' "${MSG[site.instructions]}"
      printf '1. %s\n' "${MSG[site.leave]}"
      printf '2. %s\n   %s\n' "${MSG[site.open_www]}" "${MSG[site.select_folder]}"
      printf -- "3. ${MSG[site.open_menu]}\n\n" F2 "${MSG[mc.site]}"
      printf '%s\n' "${MSG[site.shortcuts]}"
      printf -- "${MSG[site.hotlist]}\n\n" 'Ctrl+\'
    fi
    if [[ -n "$SM_WARNING_KEY" ]]; then
      printf '%s\n\n' "${MSG[$SM_WARNING_KEY]}"
    fi
    site_manager_build_menu
    default_index=0
    for index in "${!SM_MENU_ACTIONS[@]}"; do
      if [[ "${SM_MENU_ACTIONS[$index]}" == "$default_action" ]]; then
        default_index=$index
        break
      fi
    done
    menu_height=0
    if ((SM_SITE_AVAILABLE || SM_DELETE_AVAILABLE)) && [[ -t 0 && -t 1 ]] &&
      read -r terminal_rows _ < <(stty size 2>/dev/null) && [[ "$terminal_rows" =~ ^[1-9][0-9]*$ ]]; then
      menu_height=$((terminal_rows - $(get_cursor_row) - 1))
      ((menu_height >= 5)) || menu_height=5
    fi
    vertical_menu "current" 2 "$menu_height" 32 "default=$default_index" "${SM_MENU_ITEMS[@]}"
    choice=$?
    if ((choice == 255 || choice >= ${#SM_MENU_ACTIONS[@]})); then
      return 0
    fi
    action="${SM_MENU_ACTIONS[$choice]}"
    [[ "$action" != back ]] || return 0
    default_action="$action"

    # Пока открыто меню, сайт или признаки включённых модулей могли измениться.
    if ! site_manager_resolve_context; then
      site_manager_message "${MSG[$SM_WARNING_KEY]}"
      return 1
    fi
    case "$action" in
      create)
        ((SM_CREATE_AVAILABLE)) || continue
        site_manager_create_site && default_action=permissions
        ;;
      permissions)
        ((SM_PERMISSIONS_AVAILABLE)) || continue
        bash "${RISH_HOME}/scripts/fix_permissions.sh" "$SM_DIRECTORY" "$SM_FILE_NAME"
        ;;
      dns)
        ((SM_DELETE_AVAILABLE)) || continue
        [[ -x "${RISH_HOME}/dns/.enabled" ]] || continue
        bash "${RISH_HOME}/scripts/dns/dns.sh" menu-from-mc "$SM_SITE_DIRECTORY" "$SM_SITE_NAME"
        ;;
      delete)
        ((SM_DELETE_AVAILABLE)) || continue
        bash "${RISH_HOME}/scripts/delete_site.sh" "$SM_SITE_DIRECTORY" "$SM_SITE_NAME"
        ;;
      clear)
        ((SM_CLEAR_AVAILABLE)) || continue
        site_manager_clear_site
        ;;
      document_root)
        ((SM_DELETE_AVAILABLE)) || continue
        site_manager_change_document_root
        ;;
      cms:*)
        ((SM_SITE_AVAILABLE)) || continue
        site_manager_load_cms_context || continue
        for index in "${!SM_CMS_MENU_ACTIONS[@]}"; do
          if [[ "${SM_CMS_MENU_ACTIONS[$index]}" == "$action" ]]; then
            bash "${RISH_HOME}/scripts/cms_install.sh" --action "${action#cms:}" "$SM_SITE_DIRECTORY" "$SM_SITE_NAME"
            break
          fi
        done
        ;;
      php|ssl|composer)
        ((SM_SITE_AVAILABLE)) || continue
        case "$action" in
          php) bash "${RISH_HOME}/change_php_version.sh" "$SM_SITE_NAME" "$SM_SITE_DIRECTORY" ;;
          ssl) bash "${RISH_HOME}/scripts/certs.sh" "$SM_SITE_NAME" ;;
          composer)
            [[ -x "${RISH_HOME}/composer/.enabled" ]] || continue
            bash "${RISH_HOME}/scripts/composer_manager.sh" site-menu "$SM_SITE_DIRECTORY" "$SM_SITE_NAME"
            ;;
        esac
        ;;
    esac
  done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  site_manager_main "$@"
fi
