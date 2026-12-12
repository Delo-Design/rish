#!/usr/bin/env bash

# Диагностика идёт в stderr. stdout предназначен только для данных импорта.
zonefile_message() {
  local line_no="$1" format="$2" detail
  shift 2
  printf -v detail -- "$format" "$@"
  printf -- "${MSG[dns_zone.parse_line]}\n" "$YELLOW$line_no$WHITE" "$detail" >&2
}

# Скобки объединяют строки, а кавычки и экранирование защищают разделители.
# Сохраняем кавычки и обратные косые черты до разбора значения конкретного типа.
zonefile_scan_line() {
  local line="$1" line_no="$2" char token="" i quoted=0
  local -n parts_ref="$3" depth_ref="$4"

  for ((i = 0; i < ${#line}; i++)); do
    char="${line:i:1}"
    if [[ "$char" == "\\" ]]; then
      if ((i + 1 == ${#line})); then
        zonefile_message "$line_no" "${MSG[dns_zone.parse_quote]}"
        return 1
      fi
      token+="${line:i:2}"
      i=$((i + 1))
      continue
    fi
    if [[ "$char" == '"' ]]; then
      quoted=$((1 - quoted))
      token+="$char"
      continue
    fi
    if ((quoted)); then
      token+="$char"
      continue
    fi

    case "$char" in
      ';') break ;;
      '(') depth_ref=$((depth_ref + 1)) ;;
      ')')
        if ((depth_ref == 0)); then
          zonefile_message "$line_no" "${MSG[dns_zone.parse_closing]}"
          return 1
        fi
        depth_ref=$((depth_ref - 1))
        ;;
      [[:space:]]) ;;
      *) token+="$char"; continue ;;
    esac
    if [[ -n "$token" ]]; then
      parts_ref+=("$token")
      token=""
    fi
  done

  if ((quoted)); then
    zonefile_message "$line_no" "${MSG[dns_zone.parse_quote]}"
    return 1
  fi
  if [[ -n "$token" ]]; then parts_ref+=("$token"); fi
  return 0
}

zonefile_number() {
  [[ "$1" =~ ^0*([0-9]{1,10})$ ]] && ((10#${BASH_REMATCH[1]} <= $2)) || return 1
  printf -v "$3" '%d' "$((10#${BASH_REMATCH[1]}))"
}

zonefile_abs_name() {
  local input="$1" origin="$2" absolute
  local source_origin="${ZONEFILE_REWRITE_SOURCE_ORIGIN:-}"
  local target_origin="${ZONEFILE_REWRITE_TARGET_ORIGIN:-}"

  if [[ "$input" == "@" ]]; then
    absolute="$origin"
  elif [[ "$input" == *. ]]; then
    absolute="$input"
  else
    absolute="$input.${origin#.}"
  fi
  if [[ "$absolute" != . ]]; then
    [[ "$absolute" != .* && "$absolute" != *..* && "$absolute" != *[[:space:][:cntrl:]@\"\\]* ]] || return 1
  fi

  # При замене $ORIGIN меняем только саму исходную зону и её поддомены.
  # Значение директивы оставляем исходным для следующих относительных имён.
  if [[ "${4:-}" != origin && -n "$source_origin" && -n "$target_origin" ]]; then
    source_origin="${source_origin%.}."
    target_origin="${target_origin%.}."
    if [[ "${absolute,,}" == "${source_origin,,}" ]]; then
      absolute="$target_origin"
    elif [[ "${absolute,,}" == *".${source_origin,,}" ]]; then
      absolute="${absolute:0:${#absolute}-${#source_origin}}$target_origin"
    fi
  fi
  ((${#absolute} <= 254)) && [[ ! "$absolute" =~ [^.]{64} ]] || return 1
  printf -v "$3" '%s' "$absolute"
}

zonefile_record_value() {
  local type="$1" origin="$2"
  local -n result_ref="$3"
  local target priority weight port address octet
  local -a octets=()
  local IFS=' '
  shift 3

  (($# > 0)) || return 1
  case "$type" in
    TXT)
      # Одинаковое декодирование фрагментов в файле и в ответах dig.
      # Пишем в переменную напрямую, чтобы не потерять завершающий перевод строки.
      normalize_public_dns_txt_value "$*" result_ref || return 1
      ;;
    A)
      (($# == 1)) && [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
      IFS=. read -r -a octets <<< "$1"
      for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || return 1
      done
      result_ref="$1"
      ;;
    AAAA)
      (($# == 1)) && [[ "$1" != *:::* && "$1" != :[^:]* && "$1" != *[^:]: ]] || return 1
      address="$(normalize_ipv6_address "$1")" || return 1
      [[ "$address" =~ ^([[:xdigit:]]{1,4}:){7}[[:xdigit:]]{1,4}$ ]] || return 1
      result_ref="$1"
      ;;
    ALIAS | CNAME | DNAME | PTR)
      (($# == 1)) && zonefile_abs_name "$1" "$origin" target || return 1
      result_ref="$target"
      ;;
    MX | HTTPS | SVCB)
      (($# >= 2)) && zonefile_number "$1" 65535 priority || return 1
      [[ "$type" != MX || $# == 2 ]] || return 1
      zonefile_abs_name "$2" "$origin" target || return 1
      shift 2
      result_ref="$priority $target"
      if (($#)); then result_ref+=" $*"; fi
      ;;
    SRV)
      (($# == 4)) || return 1
      zonefile_number "$1" 65535 priority && zonefile_number "$2" 65535 weight &&
        zonefile_number "$3" 65535 port && zonefile_abs_name "$4" "$origin" target || return 1
      result_ref="$priority $weight $port $target"
      ;;
    RP)
      (($# == 2)) && zonefile_abs_name "$1" "$origin" address &&
        zonefile_abs_name "$2" "$origin" target || return 1
      result_ref="$address $target"
      ;;
    NAPTR)
      (($# == 6)) && zonefile_abs_name "$6" "$origin" target || return 1
      result_ref="$1 $2 $3 $4 $5 $target"
      ;;
    CAA | SSHFP)
      (($# == 3)) && zonefile_number "$1" 255 priority || return 1
      if [[ "$type" == SSHFP ]]; then
        zonefile_number "$2" 255 weight && [[ "$3" =~ ^[[:xdigit:]]+$ ]] || return 1
      else
        normalize_public_dns_txt_value "$3" target || return 1
      fi
      result_ref="$*"
      ;;
    *) result_ref="$*" ;;
  esac
  return 0
}

zonefile_read() {
  local zone_file="$1" origin mode="$3" raw_line token
  local line_no=0 start=0 depth=0 indented=0 ttl=3600 record_ttl
  local name="" last_name="" type value index class_seen ttl_seen next_origin
  local -a tokens=()

  origin="$(dns_fqdn "$2")"
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_no=$((line_no + 1))
    raw_line="${raw_line%$'\r'}"
    if ((line_no == 1)); then raw_line="${raw_line#$'\xef\xbb\xbf'}"; fi
    if ((depth == 0)); then
      start="$line_no"
      tokens=()
      indented=0
      if [[ "$raw_line" == [[:space:]]* ]]; then indented=1; fi
    fi
    zonefile_scan_line "$raw_line" "$line_no" tokens depth || return 1
    ((depth == 0 && ${#tokens[@]} > 0)) || continue

    token="${tokens[0]^^}"
    if [[ "$token" == \$ORIGIN ]]; then
      if ((${#tokens[@]} != 2)) || ! zonefile_abs_name "${tokens[1]}" "$origin" next_origin origin; then
        zonefile_message "$start" "${MSG[dns_zone.parse_origin]}"
        return 1
      fi
      origin="$next_origin"
      if [[ "$mode" == detect ]]; then
        printf '%s' "$origin"
        return
      fi
      continue
    fi
    [[ "$mode" != detect ]] || continue
    case "$token" in
      \$TTL)
        if ((${#tokens[@]} != 2)) || ! zonefile_number "${tokens[1]}" 2147483647 ttl; then
          zonefile_message "$start" "${MSG[dns_zone.parse_ttl]}"
          return 1
        fi
        continue
        ;;
      '$'*)
        zonefile_message "$start" "${MSG[dns_zone.parse_directive]}" "$YELLOW$token$WHITE"
        return 1
        ;;
    esac

    # Только отступ обозначает пропущенное имя. Метки «123» и «A» допустимы.
    if ((indented)) && { [[ "$token" == IN || "$token" == SOA || "$token" =~ ^[0-9]+$ ]] ||
         dns_record_type_allowed "$token"; }; then
      if [[ -z "$last_name" ]]; then
        zonefile_abs_name "@" "$origin" last_name || return 1
      fi
      name="$last_name"
      index=0
    else
      if ! zonefile_abs_name "${tokens[0]}" "$origin" name; then
        zonefile_message "$start" "${MSG[dns_zone.parse_name]}" "$YELLOW${tokens[0]}$WHITE"
        return 1
      fi
      last_name="$name"
      index=1
    fi
    type=""
    record_ttl="$ttl"
    class_seen=0
    ttl_seen=0
    while ((index < ${#tokens[@]})); do
      token="${tokens[index]^^}"
      index=$((index + 1))
      if [[ "$token" == IN ]] && ((!class_seen)); then
        class_seen=1
      elif [[ "$token" =~ ^[0-9]+$ ]]; then
        if ((ttl_seen)) || ! zonefile_number "$token" 2147483647 record_ttl; then
          zonefile_message "$start" "${MSG[dns_zone.parse_ttl]}"
          return 1
        fi
        ttl_seen=1
      else
        type="$token"
        break
      fi
    done

    if [[ -z "$type" ]]; then
      zonefile_message "$start" "${MSG[dns_zone.parse_type]}"
      return 1
    fi
    if [[ "$type" == SOA || "$type" == NS ]]; then
      zonefile_message "$start" "${MSG[dns_zone.parse_skip]}" "$YELLOW$type ${name%.}$WHITE"
      continue
    fi
    if ! dns_record_type_allowed "$type"; then
      zonefile_message "$start" "${MSG[dns_zone.parse_unsupported]}" "$YELLOW$type$WHITE"
      return 1
    fi
    if ! zonefile_record_value "$type" "$origin" value "${tokens[@]:index}"; then
      zonefile_message "$start" "${MSG[dns_zone.parse_value]}" "$YELLOW$type ${name%.}$WHITE"
      return 1
    fi
    printf '%s\0' "$name" "$type" "$record_ttl" "$value" || return 1
  done < "$zone_file" || return 1

  if ((depth)); then
    zonefile_message "$start" "${MSG[dns_zone.parse_unclosed]}"
    return 1
  fi
  if [[ "$mode" == detect ]]; then printf '%s' "$origin"; fi
  return 0
}

zonefile_check_file() {
  if [[ ! -f "$1" ]]; then
    printf -- "${MSG[common.file_missing]}\n" "$YELLOW$1$WHITE" >&2
    return 1
  fi
  if [[ ! -r "$1" ]]; then
    printf -- "${MSG[dns_zone.parse_read]}\n" "$YELLOW$1$WHITE" >&2
    return 1
  fi
  # При построчном чтении Bash без предупреждения удаляет байты NUL.
  if IFS= read -r -d '' _ < "$1"; then
    printf -- "${MSG[dns_zone.parse_encoding]}\n" "$YELLOW$1$WHITE" >&2
    return 1
  fi
  return 0
}

zonefile_detect_origin() {
  zonefile_check_file "$1" && zonefile_read "$1" "$2" detect
}

parse_zonefile() (
  local records_tmp
  zonefile_check_file "$1" || return 1
  records_tmp="$(mktemp)" || {
    printf '%s\n' "${MSG[dns_zone.parse_temp]}" >&2
    return 1
  }
  trap 'rm -f -- "$records_tmp"' EXIT
  trap 'exit 1' INT TERM HUP

  # Нулевой разделитель сохраняет пробелы, табуляции и переводы строк TXT.
  # До успешного разбора всего файла не передаём записей вызывающему коду.
  zonefile_read "$1" "$2" parse >"$records_tmp" || return 1
  # Десятичные escape-последовательности могут образовать невалидный UTF-8.
  # Не даём jq молча заменить такие байты при формировании значений JSON.
  if ! jq -Rsj . "$records_tmp" | cmp -s - "$records_tmp"; then
    printf -- "${MSG[dns_zone.parse_encoding]}\n" "$YELLOW$1$WHITE" >&2
    return 1
  fi
  jq -Rsr '
    split("\u0000")
    | [range(0; length - 1; 4) as $i | .[$i:$i+4]]
    | group_by((.[0] | ascii_downcase), .[1], .[2])[]
    | "\(.[0][1])\t\(.[0][2])\t\(.[0][0])\t\(map(.[3]) | tojson)"
  ' "$records_tmp" || {
    printf -- "${MSG[dns_zone.parse_group]}\n" "$YELLOW$1$WHITE" >&2
    return 1
  }
)
