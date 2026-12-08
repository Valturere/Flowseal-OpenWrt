#!/bin/sh /etc/rc.common
START=19
boot() {
	local tool=/opt/zapret2/flowseal
	if [ -f /opt/zapret2/manager-upgrade/pending ]; then
		/opt/zapret2/manager-upgrade/guard.sh expire
		return
	fi
	"$tool/pstore.sh" || logger -t flowseal 'pstore capture failed'
	[ ! -s /opt/zapret2/managed/rx-gro.json ] || "$tool/rx-gro.sh" apply ||
		logger -t flowseal 'rx-gro-list could not be reapplied'
	"$tool/manager.sh" before-start || logger -t flowseal 'boot settings could not be restored'
}
