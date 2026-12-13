# shellcheck shell=bash disable=SC2034,SC2154

MSG[postupdate.incomplete]='The RISH installation is incomplete.'
MSG[postupdate.reinstall]='Open F2 → 7 and reinstall RISH.'

MSG[postupdate.monthly.title]='Monthly backups'
MSG[postupdate.monthly.summary]='In addition to regular backups, RISH will keep the last available backup from the previous month.'
MSG[postupdate.monthly.added]='Updated %s with %s.'
MSG[postupdate.monthly.space]='To limit storage use, the default retention period is one month.'
MSG[postupdate.monthly.extend]='You can keep this setting. Check free space in your backup storage before extending the period.'
MSG[postupdate.monthly.disabled]='  %s — disable monthly backups'
MSG[postupdate.monthly.count]='  %s — keep one backup for each of the previous N months'

MSG[postupdate.cron.title]='Cron job backups'
MSG[postupdate.cron.users]='You can now back up user cron jobs, including those for %s.'
MSG[postupdate.cron.open]='Open “%s” in the F2 menu.'
MSG[postupdate.cron.choose]='If you already have a list, select “%s”.'
MSG[postupdate.cron.create]='If you do not have a list yet, select “%s”.'

MSG[postupdate.legacy.title]='A cron job still uses the old backup script.'
MSG[postupdate.legacy.unsupported]='The script depends on %s, which is no longer maintained.'
MSG[postupdate.legacy.replace]='In the cron job, replace %s with %s.'

MSG[postupdate.fpm.title]='Stronger isolation for %s'
MSG[postupdate.fpm.access]='PHP processes will lose access to %s and physical devices.'
MSG[postupdate.fpm.privileges]='They will no longer be able to gain privileges through %s.'
MSG[postupdate.fpm.sites]='RISH site directories under %s will remain accessible.'
MSG[postupdate.fpm.restart]='RISH will restart the affected running %s services one at a time.'
MSG[postupdate.fpm.confirm]='Apply the security settings now?'
MSG[postupdate.fpm.applying]='Applying security settings…'
MSG[postupdate.fpm.cleanup_pending]='  Saved the settings for %s, but could not delete the temporary rollback file.'
MSG[postupdate.fpm.inactive]='  The %s service is stopped. The security settings will take effect the next time it starts.'
MSG[postupdate.fpm.done]='PHP-FPM security settings saved.'
MSG[postupdate.fpm.partial]='Some changes are incomplete. RISH will check again on the next update.'
MSG[postupdate.fpm.skipped]='PHP-FPM security settings are unchanged. RISH will ask again on the next update.'

MSG[postupdate.cron_access.title]='Restricting access to %s'
MSG[postupdate.cron_access.configured]='Configured %s.'
MSG[postupdate.cron_access.retry]='RISH will try to configure cron access again on the next update.'
