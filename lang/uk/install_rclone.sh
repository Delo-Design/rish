# shellcheck shell=bash disable=SC2034,SC2154

MSG[install_rclone.unsupported_arch]='Офіційний RPM-пакет rclone не підтримує архітектуру %s.'
MSG[install_rclone.el8_missing]='Пакет rclone недоступний у системному репозиторії EL8.'
MSG[install_rclone.downloading]='Завантажуємо й перевіряємо офіційний RPM-пакет rclone…'
MSG[install_rclone.download_retry]='Не вдалося завантажити %s. Повторюємо спробу.'
MSG[install_rclone.version_failed]='Не вдалося визначити актуальну версію rclone.'
MSG[install_rclone.invalid_version]='Отримано некоректну версію rclone «%s».'
MSG[install_rclone.download_failed]='Не вдалося завантажити офіційний RPM-пакет rclone або дані для його перевірки.'

MSG[install_rclone.import_failed]='Не вдалося імпортувати ключ підпису rclone.'
MSG[install_rclone.invalid_signature]='Підпис файлу SHA256SUMS для rclone недійсний.'
MSG[install_rclone.unknown_key]='Файл SHA256SUMS підписано невідомим ключем.'
MSG[install_rclone.extract_failed]='Не вдалося видобути підписані контрольні суми rclone.'
MSG[install_rclone.checksum_missing]='Контрольної суми для %s не знайдено.'
MSG[install_rclone.checksum_failed]='Не вдалося обчислити контрольну суму для %s.'
MSG[install_rclone.checksum_mismatch]='Контрольна сума для %s не збігається із зазначеною в SHA256SUMS.'
MSG[install_rclone.verified]='Підпис файлу SHA256SUMS і контрольну суму для %s перевірено.'
