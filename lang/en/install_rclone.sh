# shellcheck shell=bash disable=SC2034,SC2154

MSG[install_rclone.unsupported_arch]='The official rclone RPM does not support the %s architecture.'
MSG[install_rclone.el8_missing]='The rclone package is unavailable in the EL8 system repository.'
MSG[install_rclone.downloading]='Downloading and verifying the official rclone RPM…'
MSG[install_rclone.download_retry]='Could not download %s. Retrying.'
MSG[install_rclone.version_failed]='Could not determine the latest rclone version.'
MSG[install_rclone.invalid_version]='Received an invalid rclone version “%s”.'
MSG[install_rclone.download_failed]='Could not download the official rclone RPM or the files needed to verify it.'

MSG[install_rclone.import_failed]='Could not import the rclone signing key.'
MSG[install_rclone.invalid_signature]='The signature on the rclone SHA256SUMS file is invalid.'
MSG[install_rclone.unknown_key]='The SHA256SUMS file was signed with an unknown key.'
MSG[install_rclone.extract_failed]='Could not extract the signed rclone checksums.'
MSG[install_rclone.checksum_missing]='No checksum found for %s.'
MSG[install_rclone.checksum_failed]='Could not calculate the checksum for %s.'
MSG[install_rclone.checksum_mismatch]='The checksum for %s does not match the value in SHA256SUMS.'
MSG[install_rclone.verified]='Verified the SHA256SUMS signature and the checksum for %s.'
