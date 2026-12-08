(
	case "${ACTION:-}" in
		add|register|move|ifup|ifupdate)
			[ ! -s /opt/zapret2/managed/rx-gro.json ] ||
				/opt/zapret2/flowseal/rx-gro.sh apply ||
				logger -t flowseal 'rx-gro-list could not be reapplied'
			;;
	esac
)
