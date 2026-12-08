#!/bin/sh
set -eu

# Размещается в корне комплекта. Создаёт отсутствующие списки до запуска.
base=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
dir=$base/ipset
[ -d "$dir" ] && [ ! -L "$dir" ]

umask 022
for name in zapret-hosts-user.txt zapret-hosts-google.txt zapret-hosts-user-exclude.txt zapret-ip-user-exclude.txt; do
	path=$dir/$name
	if [ -L "$path" ]; then
		printf 'Недопустимая ссылка %s\n' "$name" >&2
		exit 1
	fi
	if [ -e "$path" ]; then
		[ -f "$path" ]
	elif ! ( set -C; : > "$path" ); then
		[ -f "$path" ] && [ ! -L "$path" ] || exit 1
	fi
done
