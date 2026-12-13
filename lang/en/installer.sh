# shellcheck shell=bash disable=SC2034,SC2154

MSG[installer.cpu.level]='The available CPU instruction level is %s.'
MSG[installer.cpu.baseline]='%s (baseline)'
MSG[installer.cpu.required]='Installing RISH on %s requires %s or higher.'
MSG[installer.cpu.arch_failed]='Could not determine the CPU architecture. RISH installation stopped.'
MSG[installer.cpu.check_failed]='Could not verify support for %s using the %s loader.'
MSG[installer.cpu.unsupported]='The CPU does not support %s.'
MSG[installer.cpu.packages]='On %s, PHP packages from Remi and MariaDB packages from the external repository require %s.'
MSG[installer.cpu.mariadb]='Using the AlmaLinux build of MariaDB for %s does not resolve the compatibility issue with PHP from Remi.'
MSG[installer.cpu.advice]='Use %s or a VPS that supports %s.'
MSG[installer.cpu.stopped]='RISH installation stopped before changing any settings or installing packages.'

MSG[installer.os.release_failed]='Could not determine the Linux distribution ID and major version from %s. RISH installation stopped.'
MSG[installer.os.unknown]='Could not determine the Linux version.'
MSG[installer.os.family]='The system belongs to the %s family.'
MSG[installer.os.unsupported]='The system is not part of the %s family. RISH installation stopped.'

MSG[installer.terminal.stop]='Stop installation'
MSG[installer.terminal.resume]='To resume installation, run %s.'

MSG[installer.firewall.inactive]='The %s service is not installed or is not running.'
MSG[installer.firewall.runtime_failed]='Could not remove the %s rule from the runtime configuration of zone %s. It may already be absent.'
MSG[installer.firewall.apply]='Applying changes to %s.'
MSG[installer.firewall.open]='Access over %s and %s is allowed in zone %s.'
MSG[installer.firewall.unconfirmed]='Could not confirm that access over %s and %s is allowed in zone %s.'
MSG[installer.firewall.active]='The %s rule is still active in zone %s.'
MSG[installer.firewall.closed]='The %s rule is disabled in zone %s.'

MSG[installer.cockpit.confirm]='Block network access to the %s web interface?'
MSG[installer.cockpit.hint]='If you do not use this panel, we recommend blocking access.'
MSG[installer.cockpit.zone_missing]='Zone %s was not found in firewalld. Access to %s is unchanged.'
MSG[installer.cockpit.missing]='The %s service is not defined in firewalld. Skipping this step.'
