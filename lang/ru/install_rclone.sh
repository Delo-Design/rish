# shellcheck shell=bash disable=SC2034,SC2154

MSG[install_rclone.unsupported_arch]='Официальный RPM-пакет rclone не поддерживает архитектуру %s.'
MSG[install_rclone.el8_missing]='Пакет rclone недоступен в системном репозитории EL8.'
MSG[install_rclone.downloading]='Скачиваем и проверяем официальный RPM-пакет rclone…'
MSG[install_rclone.download_retry]='Не удалось скачать %s. Повторяем попытку.'
MSG[install_rclone.version_failed]='Не удалось определить актуальную версию rclone.'
MSG[install_rclone.invalid_version]='Получена некорректная версия rclone «%s».'
MSG[install_rclone.download_failed]='Не удалось скачать официальный RPM-пакет rclone или данные для его проверки.'

MSG[install_rclone.import_failed]='Не удалось импортировать ключ подписи rclone.'
MSG[install_rclone.invalid_signature]='Подпись файла SHA256SUMS для rclone недействительна.'
MSG[install_rclone.unknown_key]='Файл SHA256SUMS подписан неизвестным ключом.'
MSG[install_rclone.extract_failed]='Не удалось извлечь подписанные контрольные суммы rclone.'
MSG[install_rclone.checksum_missing]='Контрольная сумма для %s не найдена.'
MSG[install_rclone.checksum_failed]='Не удалось вычислить контрольную сумму для %s.'
MSG[install_rclone.checksum_mismatch]='Контрольная сумма для %s не совпадает с указанной в SHA256SUMS.'
MSG[install_rclone.verified]='Подпись файла SHA256SUMS и контрольная сумма для %s проверены.'
