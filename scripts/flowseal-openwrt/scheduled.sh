#!/bin/sh
set -eu
tool=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
case "$1" in
	lists) exec "$tool/job.sh" start update-lists scheduled ;;
	releases) exec "$tool/job.sh" start check-release ;;
	*) exit 1 ;;
esac
