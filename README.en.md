# ZapretBridge for OpenWrt

**ZapretBridge strategies · OpenWrt**

[Русский](README.md)

ZapretBridge uses the official Zapret2 engine and original Flowseal strategies. Its LuCI interface lets you select a capture mode, edit lists, check a new release, and restore the previous configuration. The manager runs on the router and keeps the current and previous configurations.

ZapretBridge is an independent project. The Zapret2 and Flowseal developers maintain their respective upstream projects.

## Compatibility

The installer targets OpenWrt on `aarch64_cortex-a53`. The project's production configuration is a Xiaomi AX3000T RD23 with OpenWrt 25.12.6, Linux 6.12.112, Zapret2 v1.0.8, and Flowseal 2.0.0. Other devices, OpenWrt versions, and architectures require separate testing.

Requirements include root SSH access, nftables/firewall4, NFQUEUE and conntrack kernel modules, `jq`, `flock`, `ucode` with its digest module, `curl`, and trusted root certificates for updates. LuCI and rpcd provide the web interface. Diagnostics use `conntrack` when installed. The rx-gro-list control requires `ethtool` and a supported interface. Normal manager operations require at least 24 MiB of available RAM and 8 MiB in `/tmp`. Installation requires at least 8 MiB of free overlay space.

Keep a single active NFQUEUE processor. Turn off system-wide OpenWrt flow offloading before using selective software or hardware offloading. The manager leaves firewall4 settings under your control.

## Installation and upgrades

Download `zapretbridge-openwrt-0.2.1-aarch64_cortex-a53.tar.gz` and `SHA256SUMS` from the release page. Downloads from a public repository work without a GitHub PAT. See the third-party notices for the licensing status of the published binary package. [GitHub Releases](https://github.com/Valturere/ZapretBridge-OpenWrt/releases) · [Third-party notices](THIRD_PARTY_NOTICES.md)

Save both files in the same directory on your computer. On GNU/Linux, run `sha256sum --ignore-missing -c SHA256SUMS` and check for `OK` next to the installer. In PowerShell, run `Get-FileHash -Algorithm SHA256` with the installer name and compare the result with its entry in `SHA256SUMS`. Back up the router configuration. Transfer the verified archive to a temporary directory on the router, unpack it, and run `./install.sh verify` from that directory. [Backup and recovery](docs/BUILD-RESTORE.md)

On OpenWrt 25.12, refresh the package index with `apk update` and install the dependencies you are missing. The manager requires `jq`, `flock`, `curl`, `ca-bundle`, and `ucode-mod-digest`. Install `kmod-nft-queue` from the feed for your firmware version. The conntrack and ethtool packages are needed only for their respective diagnostic and driver features. [OpenWrt package manager](https://openwrt.org/docs/guide-user/additional-software/apk)

| Scenario | Commands |
|---|---|
| Fresh installation | Run `./install.sh stage`, then `/opt/zapret2/install.sh activate-clean`. |
| Migration from a supported Zapret1 installation | Run `./install.sh stage`, then `/opt/zapret2/install.sh activate`. |
| Upgrading Flowseal-OpenWrt 0.1.0, 0.2.0, or 0.2.1 | Run `./install.sh upgrade` from the extracted archive. The active generation and its settings are retained. |

Verify SSH access, internet access, and **Services → ZapretBridge** in LuCI. Then immediately run `/opt/zapret2/install.sh confirm`. For a manager upgrade, run `/opt/zapret2/install.sh confirm-upgrade`. The installer restores the previous state if the operation is not confirmed within 180 seconds.

Grant access to manager actions in LuCI only to trusted administrators. Zapret2 and Flowseal candidates undergo static checks before confirmation. On confirmation, the manager rechecks the prepared files and uses OpenWrt's `procd-ujail` for runtime checks. Installing either kind of update requires `procd-ujail`. Activation grants the approved generation the privileges of the Zapret2 service. [Update trust model (Russian)](docs/BUILD-RESTORE.md#проверка-обновлений) · [Vulnerability reporting](SECURITY.md)

## Capture modes

| Mode | Capture |
|---|---|
| Performance | TCP 20/10 and UDP 5/3 outgoing and incoming packets. This is the default for fresh installations. |
| Compatibility | Long-running outgoing capture with the original reply settings. Supports YouTube WS. |
| Custom | Choose a packet limit, disabled capture, or long-running capture separately for each direction. |

Existing installations retain their capture policy. To turn on YouTube WS from Performance, confirm the switch to Compatibility in the same dialog. You can leave YouTube WS off when Podkop already routes YouTube.

Performance allows eligible connections to enter flow offload. The available modes are software, hardware, none, and donttouch. Choose donttouch to leave offloading to the system firewall. A flowtable alone does not establish that connections are actively offloaded.

The rx-gro-list setting is independent of capture mode. System default restores the value saved before a manual change. Disabling this feature may help with certain MediaTek kernel panics. Other causes of reboots can persist.

## Lists, strategies, and recovery

Apply list and schedule edits in a single save. Official list updates keep user lists intact. You can discard unsaved drafts. Configure list updates and release checks separately using the router's time zone or a fixed UTC offset. The manager maintains only its own cron tasks. A release check does not install an update.

The custom strategy editor accepts one supported argument per line. A copied official preset is saved in the custom library. Select it on the General tab to apply it. The preview uses the same generator as the apply operation and shows the arguments and capture settings. Choose UDP fake data from the installed files.

Use LuCI or `/opt/zapret2/flowseal/manager.sh revert` to restore the previous generation. Run `/opt/zapret2/flowseal/manager.sh recover` after an interrupted operation. Run `/opt/zapret2/install.sh rollback-upgrade` to cancel an unconfirmed manager upgrade. [Build, backup, and recovery instructions (Russian)](docs/BUILD-RESTORE.md)

Diagnostics show the installed versions, service status, capture settings, observed offload, and the last saved pstore dump. At boot, the manager saves at most one crash bundle of up to 64 KiB. Short tests do not establish long-term stability, behavior on every network, or the effectiveness of every strategy.

## LuCI

![General tab in LuCI](docs/images/general.jpg)

[Capture modes](docs/images/capture-modes.jpg) · [Lists](docs/images/lists.jpg) · [Updates](docs/images/updates.jpg) · [Diagnostics](docs/images/diagnostics.jpg)

## Upstream projects

- [Zapret2](https://github.com/bol-van/zapret2) provides the packet processing engine and DPI circumvention mechanisms.
- [Flowseal](https://github.com/Flowseal/zapret-discord-youtube) provides the original strategies, lists, Lua, and fake files.
- ZapretBridge adds OpenWrt integration, LuCI, updates, and rollback.

ZapretBridge's own code is licensed under MIT. Third-party components retain their own licenses. [Manager license](LICENSE) · [Third-party notices and sources](THIRD_PARTY_NOTICES.md)
