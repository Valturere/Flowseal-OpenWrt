#!/bin/sh
set -eu
umask 077
file=/etc/crontabs/root
entry=/opt/zapret2/flowseal/scheduled.sh
mode=$1
case "$mode" in
	fingerprint)
		[ ! -f "$file" ] || awk -v cmd="$entry" '$6==cmd && ($7=="lists" || $7=="releases") {print}' "$file"
		exit 0
		;;
	sync|remove) ;;
	*) exit 1 ;;
esac
tmp=$(mktemp -d /tmp/flowseal-cron.XXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
if [ -f "$file" ]; then cat "$file" > "$tmp/before"; else : > "$tmp/before"; fi
awk -v cmd="$entry" '!($6==cmd && ($7=="lists" || $7=="releases"))' "$tmp/before" > "$tmp/next"
if [ "$mode" = sync ]; then
	time=$(jq -er '.update_at // "05:30" | strings' "$2/settings.json")
	printf '%s\n' "$time" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]$'
	zone=$(jq -er '.schedule_zone // "+04:00" | strings' "$2/settings.json")
	router=$(date +%z)
	case "$zone" in
		system) selected=$router ;;
		*) printf '%s\n' "$zone" | grep -Eq '^([+-](0[0-9]|1[0-3]):[0-5][0-9]|[+-]14:00)$'
		   selected=$(printf '%s' "$zone" | tr -d ':') ;;
	esac
	awk -v cmd="$entry" -v wanted="$selected" -v localzone="$router" -v t="$time" '
		function offset(s) {
			return (substr(s,2,2)*60+substr(s,4,2)) * (substr(s,1,1)=="-"?-1:1)
		}
		function add_job(minutes, job, localtime) {
			localtime=(minutes+offset(localzone)-offset(wanted)+2880)%1440
			printf "%d %d * * * %s %s\n", localtime%60, int(localtime/60), cmd, job
		}
		BEGIN { add_job(substr(t,1,2)*60+substr(t,4,2),"lists"); add_job(345,"releases") }
	' >> "$tmp/next"
fi
cmp -s "$tmp/before" "$tmp/next" && exit 0
if [ -f "$file" ]; then cmp -s "$file" "$tmp/before"; else [ ! -s "$tmp/before" ]; fi
crontab "$tmp/next"
