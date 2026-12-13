# shellcheck shell=bash disable=SC2034,SC2154

MSG[postupdate.incomplete]='Установка RISH неполная.'
MSG[postupdate.reinstall]='Откройте меню F2 → 7 и переустановите RISH.'

MSG[postupdate.monthly.title]='Месячные резервные копии'
MSG[postupdate.monthly.summary]='В дополнение к обычным копиям RISH сохранит последнюю доступную копию за прошлый месяц.'
MSG[postupdate.monthly.added]='В файл %s добавлена настройка %s.'
MSG[postupdate.monthly.space]='Чтобы ограничить расход места, по умолчанию выбран один месяц.'
MSG[postupdate.monthly.extend]='Можно оставить этот срок. Перед его увеличением проверьте свободное место в хранилище.'
MSG[postupdate.monthly.disabled]='  %s — не сохранять месячные копии'
MSG[postupdate.monthly.count]='  %s — хранить по одной копии за каждый из N предыдущих месяцев'

MSG[postupdate.cron.title]='Резервное копирование заданий CRON'
MSG[postupdate.cron.users]='Теперь можно сохранять задания CRON пользователей, включая %s.'
MSG[postupdate.cron.open]='В меню F2 откройте «%s».'
MSG[postupdate.cron.choose]='Если список уже есть, выберите «%s».'
MSG[postupdate.cron.create]='Если списка ещё нет, выберите «%s».'

MSG[postupdate.legacy.title]='В CRON используется старый скрипт резервного копирования.'
MSG[postupdate.legacy.unsupported]='Скрипт зависит от утилиты %s, которую автор больше не поддерживает.'
MSG[postupdate.legacy.replace]='В задании CRON замените %s на %s.'

MSG[postupdate.fpm.title]='Усиление изоляции %s'
MSG[postupdate.fpm.access]='Процессы PHP потеряют доступ к %s и физическим устройствам.'
MSG[postupdate.fpm.privileges]='Они не смогут повышать привилегии через %s.'
MSG[postupdate.fpm.sites]='Каталоги сайтов RISH в %s останутся доступны.'
MSG[postupdate.fpm.restart]='RISH по очереди перезапустит работающие службы %s, для которых изменятся настройки.'
MSG[postupdate.fpm.confirm]='Применить защиту сейчас?'
MSG[postupdate.fpm.applying]='Применяем настройки защиты…'
MSG[postupdate.fpm.cleanup_pending]='  Для %s настройки сохранены, но не удалось удалить временный файл отката.'
MSG[postupdate.fpm.inactive]='  Служба %s остановлена. Защита вступит в силу при следующем запуске.'
MSG[postupdate.fpm.done]='Настройки защиты PHP-FPM сохранены.'
MSG[postupdate.fpm.partial]='Не все изменения завершены. RISH повторит проверку при следующем обновлении.'
MSG[postupdate.fpm.skipped]='Настройки защиты PHP-FPM не изменены. RISH предложит их снова при следующем обновлении.'

MSG[postupdate.cron_access.title]='Ограничение доступа к %s'
MSG[postupdate.cron_access.configured]='Файл %s настроен.'
MSG[postupdate.cron_access.retry]='RISH повторит настройку доступа к CRON при следующем обновлении.'
