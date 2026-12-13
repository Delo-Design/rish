# shellcheck shell=bash disable=SC2034,SC2154

MSG[installer.cpu.level]='Доступный уровень инструкций CPU — %s.'
MSG[installer.cpu.baseline]='%s (базовый)'
MSG[installer.cpu.required]='Для установки RISH на %s нужен уровень инструкций не ниже %s.'
MSG[installer.cpu.arch_failed]='Не удалось определить архитектуру CPU. Установка RISH остановлена.'
MSG[installer.cpu.check_failed]='Не удалось проверить поддержку %s через загрузчик %s.'
MSG[installer.cpu.unsupported]='Процессор не поддерживает %s.'
MSG[installer.cpu.packages]='Для %s пакеты PHP из Remi и MariaDB из внешнего репозитория требуют %s.'
MSG[installer.cpu.mariadb]='Сборка MariaDB для %s из репозитория AlmaLinux не решает проблему совместимости PHP из Remi.'
MSG[installer.cpu.advice]='Используйте %s или VPS с поддержкой %s.'
MSG[installer.cpu.stopped]='Установка RISH остановлена до изменения настроек и установки пакетов.'

MSG[installer.os.release_failed]='Не удалось определить идентификатор и основную версию Linux по файлу %s. Установка RISH остановлена.'
MSG[installer.os.unknown]='Не удалось определить версию Linux.'
MSG[installer.os.family]='Система относится к семейству %s.'
MSG[installer.os.unsupported]='Система не относится к семейству %s. Установка RISH остановлена.'

MSG[installer.terminal.stop]='Остановить установку'
MSG[installer.terminal.resume]='Чтобы продолжить установку, запустите %s.'

MSG[installer.firewall.inactive]='Служба %s не установлена или не запущена.'
MSG[installer.firewall.runtime_failed]='Не удалось удалить правило %s из действующих настроек зоны %s. Возможно, его там уже нет.'
MSG[installer.firewall.apply]='Применяем изменения в %s.'
MSG[installer.firewall.open]='Доступ по %s и %s открыт в зоне %s.'
MSG[installer.firewall.unconfirmed]='Не удалось подтвердить, что доступ по %s и %s открыт в зоне %s.'
MSG[installer.firewall.active]='Правило %s по-прежнему действует в зоне %s.'
MSG[installer.firewall.closed]='Правило %s в зоне %s отключено.'

MSG[installer.cockpit.confirm]='Закрыть сетевой доступ к веб-интерфейсу %s?'
MSG[installer.cockpit.hint]='Если вы не пользуетесь этой панелью, рекомендуем закрыть доступ.'
MSG[installer.cockpit.zone_missing]='Зона %s не найдена в firewalld. Настройки доступа к %s не изменены.'
MSG[installer.cockpit.missing]='В firewalld нет сервиса %s. Пропускаем шаг.'
