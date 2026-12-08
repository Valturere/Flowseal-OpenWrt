#!/bin/sh
set -eu
root=$(pwd -P)
case "$root" in /tmp/flowseal3-test.*) ;; *) exit 1 ;; esac
export FLOWSEAL_STATE=$root/store FLOWSEAL_VOLATILE=$root/volatile FLOWSEAL_LOCK=$root/lock
export FLOWSEAL_SEED=$root/seed FLOWSEAL_DRIVER=$root/driver FLOWSEAL_TEST_WATCHDOG=off
export FLOWSEAL_JOBS=$root/jobs FLOWSEAL_RPC_TOOL=$root/tools
export PATH="$root/replay-bin:$PATH" FLOWSEAL_FIXTURE=$root/replay
mkdir -p "$root/lab"
cat > "$FLOWSEAL_DRIVER" <<'DRIVER'
#!/bin/sh
set -eu
case "$1" in
	binding) echo baseline | sha256sum | cut -d' ' -f1 ;;
	stop|activate|verify|verify-release|restart|metadata) : ;;
	*) exit 1 ;;
esac
DRIVER
chmod 755 "$FLOWSEAL_DRIVER"
manager() { tools/manager.sh "$@"; }
active() { jq -er .active "$FLOWSEAL_STATE/state.json"; }
reject() {
	if "$@" > "$root/lab/expected-error" 2>&1; then
		echo "Unexpected acceptance: $*" >&2
		exit 1
	fi
}

for archive in "$root"/archives/*.tgz; do
	name=${archive##*/}
	dest=$root/lab/aarch64
	case "$name" in
		good.tgz)
			ucode tools/release-archive.uc "$archive" zapret2-v1.0.8/binaries/linux-arm64/nfqws2 "$dest"
			[ "$(sha256sum "$dest" | cut -d' ' -f1)" = 46d2dc2ddb20d103a3675727531068e7c98f637ae69add5ff4d9b0df04915fea ]
			rm -- "$dest"
			;;
		*) reject ucode tools/release-archive.uc "$archive" zapret2-v1.0.8/binaries/linux-arm64/nfqws2 "$dest"
			[ ! -e "$dest" ] ;;
	esac
done
echo ARCHIVE_VALIDATION_OK

manager bootstrap
first=$(active)
manager check-release | jq -e '.core=="v1.0.8" and .flowseal=="2.0.0"'
[ "$(manager update-lists)" = 'NO_CHANGE files=5' ]
[ "$(active)" = "$first" ]

# The fake core reports the expected version only in a read-only, unprivileged,
# network-isolated jail. Running it outside such a jail records a test marker.
marker=/tmp/flowseal-021-probe-ran-outside-jail
[ ! -e "$marker" ]
key=$(manager prepare-core v1.0.9 | tail -n 1)
candidate=$FLOWSEAL_VOLATILE/pending-core
[ ! -e "$marker" ] && [ "$(active)" = "$first" ]
jq -e '.validation=="static-v1" and .kind=="core"' "$candidate/ready.json"
reject manager apply-core 0000000000000000000000000000000000000000000000000000000000000000
test -d "$candidate"
printf 'changed' >> "$candidate/image/nfq2/nfqws2"
reject manager apply-core "$key"
[ ! -e "$candidate" ] && [ ! -e "$marker" ] && [ "$(active)" = "$first" ]
echo VERIFIED_STATIC_CORE_AND_TAMPER_REJECTION_OK

# These Flowseal assets contain an inert test assertion which fails if Lua is
# evaluated. The files and their fixture Git blob hashes still match.
FLOWSEAL_FIXTURE=$root/replay-lua
manager prepare-flow 2.0.0 >/dev/null
[ "$(active)" = "$first" ]
jq -e '.validation=="static-v1" and .kind=="flow"' "$FLOWSEAL_VOLATILE/pending-flow/ready.json"
grep -q FLOWSEAL_TEST_LUA_CHECK "$FLOWSEAL_VOLATILE/pending-flow/image/lua/blobs.lua"
manager cancel-flow
[ "$(active)" = "$first" ] && [ ! -e "$FLOWSEAL_VOLATILE/pending-flow" ]
FLOWSEAL_FIXTURE=$root/replay
key=$(manager prepare-flow 2.0.0 | tail -n 1)
manager apply-flow "$key"
[ ! -e "$FLOWSEAL_VOLATILE/pending-flow" ] && [ ! -e "$marker" ]
echo VERIFIED_STATIC_LUA_CANCEL_AND_APPROVED_DRY_RUN_OK
