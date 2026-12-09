# Steam Deck NVMe Auto Mount

A supplemental automount script for SteamOS that adds support for additional NVMe drives.

This script **supplements** Valve's built-in automount functionality by adding support for additional NVMe drives (matching `nvme0n1-nvme9n1` while dynamically detecting and skipping the OS root drive) that aren't handled by the default system. It's designed to work alongside Valve's existing automount system without interfering with it.

NTFS & BTRFS partitions containing a SteamLibrary at root level or in a folder named `SteamLibrary` will automatically be added to Steam. exFAT drives will be mounted for use with other launchers or for media/ROMs but cannot be used as Steam libraries.

## About This Project

This project is a derivative of the original [Steam-Deck.Mount-External-Drive](https://github.com/scawp/Steam-Deck.Mount-External-Drive) by scawp, modified to work as a supplement to Valve's built-in automount system rather than replacing it and focusing on internal nVME drives only.
This intended use of this was for a SteamMachine build: [bret.io/blog/2025/you-can-just-build-a-steam-machine/](https://bret.io/blog/2025/you-can-just-build-a-steam-machine/)

## Requirements & Compatibility

This project specifically targets **SteamOS 3.5+**:
- Uses the `deck` user by default (UID/GID resolved dynamically via `id`, overridable via `MOUNT_USER`).
- Relies on SteamOS's patched `udisks2` supporting the `as-user` mount option so drives mount under `/run/media/deck/` with `deck` access. On non-SteamOS distributions (such as Arch or Bazzite) whose `udisks2` does not support `as-user`, mounts may fail or fall back to `/run/media/root/`.

## How It Works

This script supplements Valve's built-in automount system (`/usr/lib/hwsupport/steamos-automount.sh` on SteamOS 3.5–3.8; renamed to `holo-automount.sh` in SteamOS 3.9+) by adding support for devices and filesystems that Valve's system doesn't handle.

**Valve's built-in system handles:**
- External USB drives (`sd*` devices) with ext4 format
- SD cards (`mmcblk*` devices) with ext4 format

**This script adds support for:**
- Additional NVMe drives (`nvme0n1-nvme9n1`, dynamically skipping whichever drive holds the OS root since NVMe numbering can change across boots) — useful for additional internal drives or external NVMe enclosures
- `ext4`, `ntfs`, `btrfs`, and `exfat` filesystem support on these drives

The script installs a udev rule at `/etc/udev/rules.d/99-z-steamos-automount-supplement.rules` that runs after `60-persistent-storage.rules` and Valve's built-in rules (`/usr/lib/udev/rules.d/99-steamos-automount.rules` / `99-holo-automount.rules`) without overriding them.

**System components:**
- udev rule: `/etc/udev/rules.d/99-z-steamos-automount-supplement.rules`
- systemd mount service: `/etc/systemd/system/external-drive-mount@.service`
- systemd boot retrigger service: `/etc/systemd/system/external-drive-mount-retrigger.service`
- mount script: `/home/deck/.local/share/scawp/SDMED/automount.sh`

No `/etc/fstab` entries are required, though existing fstab entries will continue to work.

## Installation

### One-line Install

You'll need to enter your sudo password (run `passwd` first if you haven't set one).

Open Konsole and run:

```bash
curl -fsSL https://raw.githubusercontent.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/supplemental/curl_install.sh | bash
```

### Updating an Existing Installation

#### Via One-line Installer

Re-run the one-line installer above—it safely overwrites `automount.sh` (preserving `555` permissions), the udev rule, and the systemd unit, then reloads udev and systemd.

#### From a Local Git Clone

If you cloned this repository locally on your SteamOS machine:

```bash
git pull
sudo install -m 555 automount.sh /home/deck/.local/share/scawp/SDMED/automount.sh
sudo cp lib/99-z-steamos-automount-supplement.rules /etc/udev/rules.d/99-z-steamos-automount-supplement.rules
sudo rm -f /etc/udev/rules.d/100-steamos-automount-supplement.rules
sudo cp lib/external-drive-mount@.service /etc/systemd/system/external-drive-mount@.service
sudo cp lib/external-drive-mount-retrigger.service /etc/systemd/system/external-drive-mount-retrigger.service
sudo tee /etc/atomic-update.conf.d/external-drive-mount.conf > /dev/null <<EOF
/etc/udev/rules.d/99-z-steamos-automount-supplement.rules
/etc/systemd/system/external-drive-mount@.service
/etc/systemd/system/external-drive-mount-retrigger.service
/etc/systemd/system/graphical.target.wants/external-drive-mount-retrigger.service
EOF
sudo udevadm control --reload
sudo systemctl daemon-reload
sudo systemctl enable external-drive-mount-retrigger.service
```

Reboot to apply cleanly across all NVMe devices. If a secondary NVMe drive is currently unmounted on this boot (for example, because it enumerated as `nvme0n1`), you can also trigger it without rebooting:

```bash
sudo udevadm trigger --action=add /dev/nvme0n1p1
```

> **Note:** If a machine previously booted with the OS drive at `nvme1n1` under an older version of this script, check **Steam → Settings → Storage** and `/run/media/deck/` to remove any SteamOS system partitions (such as `rootfs-B` or `var-B`) that may have been registered as library folders.

### Persistence Across Updates

The installer automatically configures your system to preserve the automount functionality across SteamOS updates using the atomic update configuration system.

## Operation

Drives will be auto-mounted to `/run/media/deck/[LABEL]`. For example:
- Labeled drive: `/run/media/deck/External-SSD/`
- Unlabeled drive: `/run/media/deck/a12332-12bf-a33ab-eef/`

## Uninstall

### One-line Uninstall

Open Konsole and run:

```bash
curl -fsSL https://raw.githubusercontent.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/supplemental/curl_uninstall.sh | bash
```

### Manual Uninstall

Alternatively, you can manually remove the components:

```bash
sudo systemctl disable external-drive-mount-retrigger.service
sudo rm -f /etc/udev/rules.d/99-z-steamos-automount-supplement.rules /etc/udev/rules.d/100-steamos-automount-supplement.rules
sudo rm /etc/systemd/system/external-drive-mount@.service
sudo rm /etc/systemd/system/external-drive-mount-retrigger.service
sudo rm /etc/atomic-update.conf.d/external-drive-mount.conf
sudo rm -r /home/deck/.local/share/scawp/SDMED
sudo udevadm control --reload
sudo systemctl daemon-reload
```

Note: This only removes the supplemental NVMe drive mounting. Valve's built-in external drive mounting will continue to work normally.

## Troubleshooting

### Checking Mount Logs

To inspect automount activity and errors:

```bash
journalctl -u 'external-drive-mount@*.service' -b
```

### NTFS Drive Fails to Mount ("volume is dirty")

Linux's `ntfs3` kernel driver refuses to mount NTFS partitions that have the dirty bit set (commonly caused by Windows Fast Startup or an unclean shutdown). If mounting fails, check kernel messages:

```bash
dmesg | grep -i ntfs
```

If you see:

```text
ntfs3: nvme1n1p1: volume is dirty and "force" flag is not set!
```

This script intentionally does **not** pass the `force` mount option, because force-mounting a dirty NTFS volume read-write risks data corruption. To fix it safely:

1. **Recommended (Windows):** Attach the drive to Windows, run `chkdsk X: /f` (replacing `X:` with the drive letter), disable Windows **Fast Startup**, and cleanly shut down or eject the drive.
2. **Fallback (Linux):** If you don't have access to Windows, you can clear the dirty flag with `ntfsfix` (if installed):
   ```bash
   sudo ntfsfix -d /dev/nvme1n1p1
   ```
   *(Replace `/dev/nvme1n1p1` with your actual partition device from `lsblk`.)*

## Upstream Tracking

This fork tracks two upstream sources:

### 1. Fork Origin (`scawp/Steam-Deck.Mount-External-Drive`)

- **Repository:** [scawp/Steam-Deck.Mount-External-Drive](https://github.com/scawp/Steam-Deck.Mount-External-Drive)
- **Last checked commit (`main`):** [`a32922d`](https://github.com/scawp/Steam-Deck.Mount-External-Drive/commit/a32922d7025d583db02938a21bb1dd053beffdd4) (*Merge pull request #28 from scawp/ext4-fix*, Nov 23, 2023)
- **Status:** Fully synced; no newer upstream commits since Nov 2023.

### 2. SteamOS Built-in Automount (`jupiter-hw-support`)

- **Official upstream repo (private Valve GitLab):** `https://gitlab.steamos.cloud/jupiter/jupiter-hw-support`
- **Official public source tarballs (`.src.tar.gz`):**
  - All branches: [steamdeck-packages.steamos.cloud/archlinux-mirror/sources/](https://steamdeck-packages.steamos.cloud/archlinux-mirror/sources/)
  - Stable (`jupiter-rel`): [sources/jupiter-rel/](https://steamdeck-packages.steamos.cloud/archlinux-mirror/sources/jupiter-rel/)
  - SteamOS 3.9 (`jupiter-3.9`): [sources/jupiter-3.9/](https://steamdeck-packages.steamos.cloud/archlinux-mirror/sources/jupiter-3.9/)
  - Next (`jupiter-main`): [sources/jupiter-main/](https://steamdeck-packages.steamos.cloud/archlinux-mirror/sources/jupiter-main/)
- **Unofficial community git mirrors** (unpacked from Valve's official tarballs for browsing/diffing):
  - GitHub: [Jovian-Experiments/jupiter-hw-support](https://github.com/Jovian-Experiments/jupiter-hw-support/tags)
  - GitLab: [evlaV/jupiter-hw-support](https://gitlab.com/evlaV/jupiter-hw-support)

The vendored reference files in `valve/` were captured from SteamOS 3.5+ on 2025-07-26 (commit `67cf06e2c646cb42ec2ec6923805a999e8a86b85`).

| SteamOS Branch | Official Package / Unofficial Mirror Ref | Automount Files (via GitHub mirror) | Status / Notes |
|---|---|---|---|
| **SteamOS 3.9** | `jupiter-hw-support 3.9.20260930.1-1` (verified on 3.9.5) / [`jupiter-3.9-20261028.1`](https://github.com/Jovian-Experiments/jupiter-hw-support/tree/jupiter-3.9-20261028.1) (`c198c59`) | [`99-holo-automount.rules`](https://github.com/Jovian-Experiments/jupiter-hw-support/blob/jupiter-3.9-20261028.1/usr/lib/udev/rules.d/99-holo-automount.rules), [`holo-automount.sh`](https://github.com/Jovian-Experiments/jupiter-hw-support/blob/jupiter-3.9-20261028.1/usr/lib/hwsupport/holo-automount.sh) | Renamed from `steamos-automount`; still only matches `mmcblk*\|sd*` (`ext4` only). This project is still required for NVMe drives on 3.9. |
| **SteamOS `main` / next** | `sources/jupiter-main/` / [`jupiter-20261028.1`](https://github.com/Jovian-Experiments/jupiter-hw-support/tree/98440ed32c85b6fd38eb4a0ce84bd335393ec5a4) (`98440ed`) | [`99-holo-automount.rules`](https://github.com/Jovian-Experiments/jupiter-hw-support/blob/98440ed32c85b6fd38eb4a0ce84bd335393ec5a4/usr/lib/udev/rules.d/99-holo-automount.rules), [`holo-automount.sh`](https://github.com/Jovian-Experiments/jupiter-hw-support/blob/98440ed32c85b6fd38eb4a0ce84bd335393ec5a4/usr/lib/hwsupport/holo-automount.sh), [`block-device-event.sh`](https://github.com/Jovian-Experiments/jupiter-hw-support/blob/98440ed32c85b6fd38eb4a0ce84bd335393ec5a4/usr/lib/hwsupport/block-device-event.sh), [`common-functions`](https://github.com/Jovian-Experiments/jupiter-hw-support/blob/98440ed32c85b6fd38eb4a0ce84bd335393ec5a4/usr/lib/hwsupport/common-functions) | Expands native automount to `mmcblk*\|sd*\|nvme*\|vd*` (`ext4` only) with `ENV{PARTNAME}` + `/efi/SteamOS/partsets/all` OS filtering. Our script mirrors `PARTNAME` filtering, skips already-mounted drives, and uses cooperative `flock -w 10` locking to coexist cleanly. |

## Support

If you encounter issues, please report them in the [GitHub Issues](https://github.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/issues) section.

## License

This project maintains the same DBAD (Don't Be A Dick) license as the original project.
