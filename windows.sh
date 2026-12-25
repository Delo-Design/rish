#!/usr/bin/env bash
#set -euo pipefail
#IFS=$'\n\t'

# little helpers for terminal print control and key input
ESC=$( printf "\033")
cursor_blink_on()     { printf "%s" "${ESC}[?25h"; }
cursor_blink_off()    { printf "%s" "${ESC}[?25l"; }
mouse_tracking_on()   { printf "%s" "${ESC}[?1000h${ESC}[?1006h"; }
mouse_tracking_off()  { printf "%s" "${ESC}[?1006l${ESC}[?1000l"; }

VERTICAL_MENU_LAST_WHEEL_MS=0
VERTICAL_MENU_MOUSE_TRACKING_ENABLED=1

# Метаданные последнего отрисованного меню (обновляются в vertical_menu)
VERTICAL_MENU_LAST_WIDTH=0
VERTICAL_MENU_LAST_OUTER_WIDTH=0
VERTICAL_MENU_LAST_HEIGHT=0
VERTICAL_MENU_LAST_X=0
VERTICAL_MENU_LAST_Y=0
VERTICAL_MENU_LAST_RIGHT_X=0
VERTICAL_MENU_LAST_VISIBLE_SELECTED=0

vertical_menu_next_x() {
  local gap="${1:-1}"
  echo $((VERTICAL_MENU_LAST_RIGHT_X + gap + 1))
}

cursor_to() {
  local row="$1"
  local col="${2:-1}"
  printf "%s" "${ESC}[${row};${col}H"
}

print_option()        { printf '%s%*s' "$1" "${2:-1}" ""; }
print_selected_on()   { printf "%s" "${ESC}[7m"; }
print_selected_off()  { printf "%s" "${ESC}[27m"; }

clear_input_buffer() {
  # Удаляем мусор из stdin
  local dummy
  while IFS= read -rsn1 -t 0.01 dummy 2>/dev/null; do :; done
}

vertical_menu_cleanup() {
  mouse_tracking_off
  cursor_blink_on
  if [[ -n "$stty_state" ]]; then
    stty "$stty_state"
  fi
}

vertical_menu_restore_traps() {
  if [[ -n "$previous_int_trap" ]]; then eval "$previous_int_trap"; else trap - INT; fi
  if [[ -n "$previous_term_trap" ]]; then eval "$previous_term_trap"; else trap - TERM; fi
  if [[ -n "$previous_hup_trap" ]]; then eval "$previous_hup_trap"; else trap - HUP; fi
}

vertical_menu_install_traps() {
  trap 'vertical_menu_handle_signal INT' INT
  trap 'vertical_menu_handle_signal TERM' TERM
  trap 'vertical_menu_handle_signal HUP' HUP
}

vertical_menu_handle_signal() {
  local signal="$1"
  vertical_menu_cleanup
  vertical_menu_restore_traps
  # $$ still refers to the parent shell inside a subshell.
  kill -s "$signal" "${BASHPID:-$$}"

  # If the previous handler returned or ignored the signal, resume the menu.
  vertical_menu_install_traps
  if [[ -n "$stty_state" ]]; then
    stty -echo
  fi
  if ((VERTICAL_MENU_MOUSE_TRACKING_ENABLED)); then
    mouse_tracking_on
  fi
  cursor_blink_off
}

get_time_ms() {
  local now

  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    now="${EPOCHREALTIME/./}"
    printf "%s\n" "${now:0:${#now}-3}"
    return
  fi

  now=$(date +%s%3N)
  [[ "$now" =~ ^[0-9]+$ ]] && printf "%s\n" "$now" || printf "0\n"
}

get_cursor_row() {
    local row col
    IFS=';' read -sdR -p $'\E[6n' row col
    row=${row#*[}
    [[ "$row" =~ ^[0-9]+$ ]] && echo "$row" || echo 1
}

get_cursor_column() {
    local row col
    IFS=';' read -sdR -p $'\E[6n' row col
    [[ "$col" =~ ^[0-9]+$ ]] && echo "$col" || echo 1
}
repl() {
    local char="$1"
    local count="$2"
    local out

    ((count > 0)) || return
    printf -v out "%*s" "$count" ""
    printf "%s" "${out// /$char}"
}

# ESC уже прочитан. Только перед первым символом отличаем одиночный Esc
# от начала последовательности. Дальше пауза в потоке не завершает ввод.
vertical_menu_read_escape() {
    local result_var="$1" seq c i in_paste=0
    local esc=$'\e'

    while true; do
        IFS= read -rsn1 -t 0.008 seq 2>/dev/null || return 1
        case "$seq" in
            "$esc") continue ;;
            '['|O)
                # CSI и SS3 заканчиваются байтом 0x40–0x7e. Длинный хвост
                # дочитываем без накопления, чтобы цифры не попали в меню.
                while true; do
                    IFS= read -rsN1 c 2>/dev/null || return 1
                    [[ "$c" == "$esc" ]] && continue 2
                    if ((${#seq} < 32)); then seq+="$c"; fi
                    [[ "$c" == [@-~] ]] && break
                done
                ;;
        esac

        # Внутри bracketed paste могут быть свои ESC-команды, например цвета.
        # До маркера конца вставки не передаём меню ни команды, ни текст.
        if [[ "$seq" == '[200~' ]]; then in_paste=1; fi
        if ((in_paste)) && [[ "$seq" != '[201~' ]]; then
            while true; do
                IFS= read -rsN1 c 2>/dev/null || return 1
                [[ "$c" == "$esc" ]] && continue 2
            done
        fi

        case "$seq" in
            '[M')
                # Старый формат мыши X10 содержит ещё три символа после M.
                for ((i = 0; i < 3; i++)); do
                    IFS= read -rsN1 c 2>/dev/null || return 1
                    [[ "$c" == "$esc" ]] && continue 2
                done
                ;;
            ']'|P|X|'^'|'_')
                # Строковые команды терминала.
                # Следующий ESC начинает маркер конца или новую команду.
                while true; do
                    IFS= read -rsN1 c 2>/dev/null || return 1
                    [[ "$c" == "$esc" ]] && continue 2
                    [[ "$seq" == ']' && "$c" == $'\a' ]] && break
                done
                ;;
        esac
        printf -v "$result_var" '%s' "$seq"
        return 0
    done
}

key_input() {
    local result_var="$1" key sequence
    local mouse_pattern='^\[<([0-9]{1,3});([1-9][0-9]{0,4});([1-9][0-9]{0,4})([Mm])$'
    local mouse_button mouse_x mouse_y mouse_action mouse_wheel_ms

    if ! IFS= read -rsn1 key 2>/dev/null; then
        printf -v "$result_var" '%s' "esc"
    elif [[ -z "$key" ]]; then
        printf -v "$result_var" '%s' "enter"
    elif [[ "$key" != $'\e' ]]; then
        printf -v "$result_var" '%s' "other:$key"
    elif ! vertical_menu_read_escape sequence; then
        printf -v "$result_var" '%s' "esc"
    else
        case "$sequence" in
            '[A'|OA) printf -v "$result_var" '%s' "up"; return ;;
            '[B'|OB) printf -v "$result_var" '%s' "down"; return ;;
        esac

        # Только полное SGR-событие с тремя числовыми параметрами.
        printf -v "$result_var" '%s' "other:ignored"
        [[ "$sequence" =~ $mouse_pattern ]] || return 0
        # Убираем флаги Shift, Alt и Ctrl при определении кнопки.
        mouse_button=$((10#${BASH_REMATCH[1]} & ~(4 | 8 | 16)))
        mouse_x=${BASH_REMATCH[2]}
        mouse_y=${BASH_REMATCH[3]}
        mouse_action=${BASH_REMATCH[4]}

        if ((mouse_button == 64 || mouse_button == 65)) && [ "$mouse_action" = M ]; then
            mouse_wheel_ms=$(get_time_ms)
            if ((mouse_wheel_ms > 0 &&
                 mouse_wheel_ms - VERTICAL_MENU_LAST_WHEEL_MS < 30)); then
                return 0
            fi
            VERTICAL_MENU_LAST_WHEEL_MS=$mouse_wheel_ms
            case "$mouse_button" in
                64) printf -v "$result_var" '%s' "up" ;;
                65) printf -v "$result_var" '%s' "down" ;;
            esac
        elif ((mouse_button == 0)) && [ "$mouse_action" = m ]; then
            printf -v "$result_var" '%s' "mouse_click:${mouse_x}:${mouse_y}"
        fi
    fi
}

function refresh_window {
# формат вызова
# refresh_window y x height width shift "@"

	local MaxWindowWidth
	local left_x
	local top_y
	local ReturnKey=""
	local temp
	local -a ms
	local -a menu_items
	local height
	local i=0
	local shift_y
	ms=( "$@" )
	left_x=${ms[1]}
	top_y=${ms[0]}
	MaxWindowWidth=${ms[3]}
	menu_items=( "${ms[@]:5}" )
	height=${ms[2]}
	shift_y=${ms[4]}

	cursor_to $(($top_y )) $(($left_x))
	printf "┌"
	repl "─" $(( $MaxWindowWidth + 3 ))
	printf "┐"

	for ((i=0;i<${height};i++))
	do
		cursor_to $(($top_y + ${i}  + 1)) $(($left_x))
        print_option "│  ${menu_items[i + shift_y]}" "$((MaxWindowWidth - ${#menu_items[i + shift_y]}))"
		print_vertical_menu_right_border "$i" "$height" "$shift_y" "${#menu_items[@]}"
	done

	cursor_to $(($top_y + ${i} +1 )) $(($left_x))
	printf "└"
	repl "─" $(( $MaxWindowWidth + 3 ))
	printf "┘"
}

print_vertical_menu_right_border() {
  local row="$1"
  local height="$2"
  local shift_y="$3"
  local item_count="$4"

  if ((row == 0 && shift_y > 0)); then
    printf "↑│"
  elif ((row == height - 1 && shift_y + height < item_count)); then
    printf "↓│"
  else
    printf " │"
  fi
}

# Первый пробел после клавиши уже нарисован в refresh_window и остаётся без инверсии.
print_vertical_menu_label() {
  local y="$1" x="$2" width="$3" label="$4" highlight="$5"

  cursor_to "$y" "$x"
  if ((highlight)); then print_selected_on; fi
  print_option "${label:1}" "$((width - ${#label}))"
  if ((highlight)); then print_selected_off; fi
}

print_vertical_menu_hotkeys() {
  local top_y="$1" x="$2" height="$3" shift_y="$4" hotkeys="$5" show="$6"
  local row key

  for ((row = 0; row < height && shift_y + row < ${#hotkeys}; row++)); do
    key="${hotkeys:shift_y+row:1}"
    [[ "$key" != " " ]] || continue
    cursor_to "$((top_y + row + 1))" "$x"
    if ((show)); then
      printf '\033[33m%s\033[39m' "$key"
    else
      printf " "
    fi
  done
}

function vertical_menu {
  # формат вызова
  # vertical_menu y x height width "@"
  # если x = center - то центрирование по горизонтали
  # если y = 	center - то центрирование по вертикали
  # 		 =	current - выводим меню в текущей строке
  # 		 =	current_noclear - выводим меню в текущей строке без очистки после выбора,
  #                курсор ставится под меню
  # если height = 0 - не устанавливать высоты (она будет посчитана автоматически)
  #			  = число - установить высоту окна равную числу. Пункты меню будут скролироваться
  #	width = число. Если строка будет больше этого числа - то ширина будет расширена до него
  # если среди пунктов меню встречается слово default со знаком =, то это значит установка пункта меню по умолчанию
  # этот пункт меню будет выбранным при выводе меню
  # если среди аргументов встречается слово nomouse, то меню не включает mouse tracking
  # это оставляет колесо мыши для прокрутки терминального scrollback
  # Клавиши 1–9, a–z сразу выбирают пункт. В меню от трёх пунктов 0 выбирает последний.
  # vertical_menu y x height width  "default=2" "First Item" "Second Item" "Third Item"
  local MaxWindowWidth
  local left_x
  local top_y
  local ReturnKey=""
  local -a ms
  local -a menu_items
  local size
  local lines
  local columns
  local current_y
  local is_current_mode=0
  local skip_lines=0
  local required_bottom
  local scroll_lines=0
  local max_visible_height
  local stty_state=""
  local height
  local shift_y=0
  local el
  local arg
  local previous_int_trap
  local previous_term_trap
  local previous_hup_trap
  local selected
  local previous_selected
  local previous_shift_y=-1
  local item_index item_count
  local hotkeys="123456789abcdefghijklmnopqrstuvwxyz"
  local hotkey_x label_x key key_prefix
  local activate=0
  local mouse_tracking_enabled=1
  local previous_mouse_tracking_enabled=$VERTICAL_MENU_MOUSE_TRACKING_ENABLED
  size=$(stty size)
  lines=${size% *}
  columns=${size#* }

  # Обработка и удаление аргумента default, если он присутствует
  local default_selected_index=0
  local new_menu_items=()
  for arg in "$@"; do
    if [[ $arg == default=* ]]; then
      default_selected_index=${arg#default=}
    elif [[ $arg == "nomouse" ]]; then
      mouse_tracking_enabled=0
    else
      new_menu_items+=("$arg")
    fi
  done

  ms=("${new_menu_items[@]:0:4}")
  menu_items=("${new_menu_items[@]:4}")
  item_count=${#menu_items[@]}
  if ((item_count == 0)); then
    return 255
  fi
  # Позиция клавиши в строке совпадает с индексом пункта. После z оставляем
  # пробелы до последнего пункта. Индексы выше 254 нельзя вернуть через $? (255 — Esc).
  if ((item_count >= 3 && item_count <= 255)); then
    printf -v hotkeys '%-*s0' "$((item_count - 1))" "${hotkeys:0:item_count-1}"
  else
    hotkeys="${hotkeys:0:item_count}"
  fi
  left_x=${ms[1]}
  top_y=${ms[0]}
  MaxWindowWidth=${ms[3]}
  clear_input_buffer
  current_y=$(get_cursor_row)

  height=${ms[2]}
  if ((height == 0 || height > item_count)); then
    height=$item_count
  fi

  max_visible_height=$((lines - 2))
  if ((max_visible_height < 1)); then
    max_visible_height=1
  fi
  if ((height > max_visible_height)); then
    height=$max_visible_height
  fi

  if [[ ! "$default_selected_index" =~ ^[0-9]+$ ]] || ((default_selected_index >= item_count)); then
    default_selected_index=0
  fi
  item_index=$((default_selected_index))

  # Внутри выделения оставляем хотя бы один пробел после самого длинного пункта.
  for el in "${menu_items[@]}"; do
    if ((MaxWindowWidth < ${#el} + 1)); then
      MaxWindowWidth=$((${#el} + 1))
    fi
  done
  ((MaxWindowWidth = ${MaxWindowWidth} + 2))
  # Из двух пробелов после горячей клавиши в выделение входит только второй.
  menu_items=("${menu_items[@]/#/  }")

  if [[ ${ms[1]} == "center" ]]; then
    ((left_x = (${columns} - ${MaxWindowWidth} - 6) / 2))
  fi
  # Если из-за отступа рамка вышла за край на одну колонку, берём её слева.
  if ((left_x > 1 && left_x + MaxWindowWidth + 4 == columns + 1)); then
    left_x=$((left_x - 1))
  fi
  hotkey_x=$(((left_x > 0 ? left_x : 1) + 2))
  label_x=$((hotkey_x + 2))
  if [[ ${ms[0]} == "center" ]]; then
    ((top_y = (${lines} - ${height} - 2) / 2))
  fi

  if [[ ${ms[0]} == "current" || ${ms[0]} == "current_noclear" ]]; then
    is_current_mode=1
    top_y=${current_y}
  fi

  # Для любого режима обеспечиваем место под меню за счет скролла терминала.
  required_bottom=$((top_y + height + 1))
  if ((required_bottom > lines)); then
    scroll_lines=$((required_bottom - lines))
    if ((scroll_lines > 0)); then
      echo -en ${ESC}"[${scroll_lines}S"
      top_y=$((top_y - scroll_lines))
      if ((is_current_mode == 1)); then
        current_y=$top_y
        skip_lines=$((skip_lines + scroll_lines))
      fi
    fi
  fi

  stty_state="$(stty -g 2>/dev/null || true)"
  if [[ -n "$stty_state" ]]; then
    stty -echo
  fi
  # Ensure terminal state is restored if the menu is interrupted while waiting for keys.
  previous_int_trap="$(trap -p INT)"
  previous_term_trap="$(trap -p TERM)"
  previous_hup_trap="$(trap -p HUP)"
  vertical_menu_install_traps
  VERTICAL_MENU_MOUSE_TRACKING_ENABLED=$mouse_tracking_enabled
  if ((VERTICAL_MENU_MOUSE_TRACKING_ENABLED)); then
    mouse_tracking_on
  fi
  cursor_blink_off

  # Сохраняем геометрию окна для последующего позиционирования
  VERTICAL_MENU_LAST_WIDTH=${MaxWindowWidth}
  VERTICAL_MENU_LAST_OUTER_WIDTH=$((MaxWindowWidth + 5))
  VERTICAL_MENU_LAST_HEIGHT=$((height + 2))
  VERTICAL_MENU_LAST_X=${left_x}
  VERTICAL_MENU_LAST_Y=${top_y}
  VERTICAL_MENU_LAST_RIGHT_X=$((left_x + VERTICAL_MENU_LAST_OUTER_WIDTH - 1))

  while true; do
    # item_index — номер во всём списке, selected — строка в видимой части.
    if ((item_index < shift_y)); then
      shift_y=$item_index
    elif ((item_index >= shift_y + height)); then
      shift_y=$((item_index - height + 1))
    fi
    selected=$((item_index - shift_y))

    if ((shift_y != previous_shift_y)); then
      refresh_window "$top_y" "$left_x" "$height" "$MaxWindowWidth" "$shift_y" "${menu_items[@]}"
      print_vertical_menu_hotkeys "$top_y" "$hotkey_x" "$height" "$shift_y" "$hotkeys" 1
    elif ((previous_selected != selected)); then
      print_vertical_menu_label "$((top_y + previous_selected + 1))" "$label_x" "$MaxWindowWidth" "${menu_items[shift_y + previous_selected]}" 0
    fi
    print_vertical_menu_label "$((top_y + selected + 1))" "$label_x" "$MaxWindowWidth" "${menu_items[item_index]}" 1

    if ((activate)); then
      if [[ $ReturnKey == mouse_click:* ]]; then sleep 0.08; fi
      break
    fi
    previous_selected=$selected
    previous_shift_y=$shift_y

    # user key control
    key_input ReturnKey
    case ${ReturnKey} in
    enter) break ;;
    esc)
      selected=255
      item_index=255
      break
      ;;
    up) item_index=$(((item_index + item_count - 1) % item_count)) ;;
    down) item_index=$(((item_index + 1) % item_count)) ;;
    other:[0-9a-z])
      key=${ReturnKey#other:}
      # Длина строки до нажатой клавиши равна индексу пункта.
      key_prefix=${hotkeys%%"$key"*}
      ((${#key_prefix} < ${#hotkeys})) || continue
      item_index=${#key_prefix}
      activate=1
      ;;
    mouse_click:*)
      local mouse_x
      local mouse_y
      IFS=':' read -r _ mouse_x mouse_y <<< "$ReturnKey"
      if ((mouse_x >= left_x && mouse_x <= left_x + MaxWindowWidth + 4 &&
           mouse_y >= top_y + 1 && mouse_y <= top_y + height)); then
        item_index=$((shift_y + mouse_y - top_y - 1))
        activate=1
      fi
      ;;
    esac
  done

  # В оставленном на экране меню сохраняем выделение, но убираем подсказки.
  if [[ ${ms[0]} != "current" ]]; then
    print_vertical_menu_hotkeys "$top_y" "$hotkey_x" "$height" "$shift_y" "$hotkeys" 0
  fi
  VERTICAL_MENU_LAST_VISIBLE_SELECTED=${selected}

  if ((is_current_mode == 1)); then
    printf "\n"
  fi
  vertical_menu_cleanup
  VERTICAL_MENU_MOUSE_TRACKING_ENABLED=$previous_mouse_tracking_enabled
  vertical_menu_restore_traps
  if ((is_current_mode == 1)); then
    if [[ ${ms[0]} == "current" ]]; then
      cursor_to ${current_y} 1
    # очистить выведенное меню
      echo -en ${ESC}"[0J"
    else
      cursor_to $((${top_y} + ${height} + 2)) 1
    fi
  else
    cursor_to ${current_y} 1
  fi
  return "$item_index"
}
