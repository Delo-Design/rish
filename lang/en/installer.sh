# shellcheck shell=bash disable=SC2034,SC2154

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
