# shellcheck shell=bash disable=SC2034,SC2154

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
