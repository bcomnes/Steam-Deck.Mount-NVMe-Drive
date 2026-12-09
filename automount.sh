#!/bin/bash

set -euo pipefail

# Originally from https://serverfault.com/a/767079

# This script is called from our systemd unit file to mount or unmount
# an NVMe drive.

usage()
{
    echo "Usage: $0 {add|remove|retrigger} device_name (e.g. nvme1n1p1) | $0 retrigger-all"
    exit 1
}

if [[ $# -eq 1 && $1 == "retrigger-all" ]]; then
    ACTION=$1
    DEVBASE=""
    DEVICE=""
elif [[ $# -eq 2 ]]; then
    ACTION=$1
    DEVBASE=$2
    DEVICE="/dev/${DEVBASE}"
else
    usage
fi

PENDING_FILE="/run/nvme-automount-pending"

if [[ "${ACTION}" != "retrigger-all" ]]; then
    # Skip devices belonging to the OS root drive before acquiring any mount lock.
    # Linux enumerates NVMe controllers asynchronously across PCIe probing, so the OS
    # drive is not guaranteed to stay at nvme0n1 between boots on multi-NVMe systems.
    # Checking here (before MOUNT_LOCK) also avoids creating lock files for OS partitions.

    # -v (--nofsroot) strips btrfs subvolume suffixes (e.g. /dev/nvme0n1p4[/@] -> /dev/nvme0n1p4)
    # so lsblk receives a valid block device path.
    ROOT_SRC=$(findmnt -v -n -o SOURCE / || true)
    ROOT_DEVS=""
    if [[ -n "${ROOT_SRC}" ]]; then
        # Walk the inverse block dependency tree (-s) in list format (-l, no tree art) to find
        # the underlying physical disk(s). This handles plain partitions, whole-disk roots,
        # stacked devices (LUKS/LVM), and multi-disk roots where PKNAME alone only walks one level.
        ROOT_DEVS=$(lsblk -nlso NAME,TYPE -- "${ROOT_SRC}" 2>/dev/null | awk '$2 == "disk" {print $1}' || true)
    fi

    # Fail closed: if we cannot identify the OS disk, refuse to proceed rather than
    # risking mounting SteamOS A/B system partitions.
    if [[ -z "${ROOT_DEVS}" ]]; then
        echo "Error: could not determine root drive (source: '${ROOT_SRC}'); refusing to process ${DEVBASE}"
        exit 1
    fi

    # Derive the parent NVMe disk name via string stripping (e.g. nvme1n1p3 -> nvme1n1)
    # rather than querying /dev/${DEVBASE}, so this still works on 'remove' events after
    # the device node is gone. Use whole-line exact matching (-Fxq) to support multi-disk
    # roots without partial-name matches.
    DEV_DISK="${DEVBASE%%p[0-9]*}"
    if grep -Fxq "${DEV_DISK}" <<< "${ROOT_DEVS}"; then
        echo "Skipping ${DEVBASE}: device is on root drive (${DEV_DISK})"
        exit 0
    fi

    # Shared between this, Valve's block-device-event.sh, and steamos-format-device so we
    # don't double-trigger or automount while formatting (or vice-versa).
    # Wait briefly (-w 10) rather than failing immediately (-n) so that on SteamOS versions
    # where Valve's 99-holo-automount.rules also matches nvme* (ext4 only), we wait for Valve
    # to release the lock before handling ntfs/btrfs/exfat (or seeing ext4 is already mounted).
    # Note: intentionally do NOT unlink MOUNT_LOCK on exit (matching Valve's common-functions),
    # because removing an active flock file can break mutual exclusion across concurrent callers;
    # /var/run is tmpfs and cleared on reboot.
    MOUNT_LOCK="/var/run/jupiter-automount-${DEVBASE//\//_}.lock"

    # Obtain lock
    exec 9<>"$MOUNT_LOCK"
    if ! flock -w 10 9; then
        echo "$MOUNT_LOCK is active: ignoring action $ACTION"
        # Do not return a success exit code: it could end up putting the service in 'started' state without doing the mount
        # work (further start commands will be ignored after that)
        exit 1
    fi
fi

# Target SteamOS user (defaults to 'deck', matching valve/steamos-automount.sh).
# Resolved dynamically instead of hardcoding UID 1000.
MOUNT_USER="${MOUNT_USER:-deck}"
DECK_UID=$(id -u "${MOUNT_USER}")
DECK_GID=$(id -g "${MOUNT_USER}")

# Wait N seconds for steam
wait_steam()
{
    local i=0
    local wait=$1
    echo "Waiting up to $wait seconds for steam to load"
    while ! pgrep -x steamwebhelper &>/dev/null && (( i++ < wait )); do
        sleep 1
    done
}

send_steam_url()
{
  local command="$1"
  local arg="$2"
  local encoded=$(urlencode "$arg")
  if pgrep -x "steam" > /dev/null; then
      # TODO use -ifrunning and check return value - if there was a steam process and it returns -1, the message wasn't sent
      # need to retry until either steam process is gone or -ifrunning returns 0, or timeout i guess
      systemd-run -M "${DECK_UID}@" --user --collect --wait sh -c "./.steam/root/ubuntu12_32/steam steam://${command}/${encoded@Q}"
      echo "Sent URL to steam: steam://${command}/${arg} (steam://${command}/${encoded})"
  else
      echo "Could not send steam URL steam://${command}/${arg} (steam://${command}/${encoded}) -- steam not running"
  fi
}

# From https://gist.github.com/HazCod/da9ec610c3d50ebff7dd5e7cac76de05
urlencode()
{
    [ -z "$1" ] || echo -n "$@" | hexdump -v -e '/1 "%02x"' | sed 's/\(..\)/%\1/g'
}

is_library_registered()
{
    local lib_path="$1"
    local candidate
    for candidate in \
        "/home/${MOUNT_USER}/.steam/root/steamapps/libraryfolders.vdf" \
        "/home/${MOUNT_USER}/.local/share/Steam/steamapps/libraryfolders.vdf"; do
        if [[ -f "${candidate}" ]] && grep -Fq "\"${lib_path}\"" "${candidate}"; then
            return 0
        fi
    done
    return 1
}

queue_pending_library()
{
    local lib_path="$1"
    # If Steam already knows about this library from a prior boot, leave PENDING_FILE
    # untouched so external-drive-mount-retrigger.service is skipped by ConditionPathExists.
    if is_library_registered "${lib_path}"; then
        return 0
    fi
    (
        flock 8
        if [[ ! -f "${PENDING_FILE}" ]] || ! grep -Fxq "${lib_path}" "${PENDING_FILE}"; then
            printf '%s\n' "${lib_path}" >> "${PENDING_FILE}"
        fi
    ) 8>"${PENDING_FILE}.lock"
    echo "Queued ${lib_path} for Steam library registration once Steam starts"
}

register_steam_library()
{
    local mount_point="$1"
    local fs_type="$2"
    local create_if_missing="${3:-0}"
    local lib_path=""

    if [[ "${fs_type}" == "exfat" ]]; then
        echo "exFat does not support symlinks, skipping Steam library registration for ${mount_point}"
        return 0
    fi

    if [ -f "${mount_point}/libraryfolder.vdf" ]; then
        lib_path="${mount_point}"
    elif [ -d "${mount_point}/SteamLibrary" ]; then
        lib_path="${mount_point}/SteamLibrary"
    elif [[ "${create_if_missing}" == "1" ]]; then
        mkdir -p "${mount_point}/SteamLibrary"
        chown "${DECK_UID}:${DECK_GID}" "${mount_point}/SteamLibrary"
        lib_path="${mount_point}/SteamLibrary"
    else
        return 0
    fi

    if pgrep -x "steam" > /dev/null; then
        send_steam_url "addlibraryfolder" "${lib_path}"
    else
        queue_pending_library "${lib_path}"
    fi
}

do_mount()
{
    declare -i ret
    # NOTE: these values are ABI, since they are sent to the Steam client
    readonly FSCK_ERROR=1
    readonly MOUNT_ERROR=2

    # Skip if the device is already mounted (e.g. via /etc/fstab, steamos-format-device,
    # or SteamOS's native holo-automount on future SteamOS releases).
    local existing_mount
    existing_mount=$(findmnt -fno TARGET "${DEVICE}" || true)
    if [[ -n "${existing_mount}" ]]; then
        echo "Skipping ${DEVICE}: already mounted at ${existing_mount}"
        exit 0
    fi

    # Get info for this drive: $ID_FS_LABEL, and $ID_FS_TYPE
    dev_json=$(lsblk -o PATH,LABEL,FSTYPE --json -- "$DEVICE" | jq '.blockdevices[0]')
    ID_FS_LABEL=$(jq -r '.label | select(type == "string")' <<< "$dev_json")
    ID_FS_TYPE=$(jq -r '.fstype | select(type == "string")' <<< "$dev_json")

    # Global mount options
    OPTS="noatime"
    local read_only=0

    # File system type specific mount options
    #if [[ ${ID_FS_TYPE} == "vfat" ]]; then
    #    OPTS+=",users,gid=100,umask=000,shortname=mixed,utf8=1,flush"
    #fi

        case "${ID_FS_TYPE}" in
                "ntfs")
          echo "FSType is NTFS"
          OPTS+=",rw"
          #Extra Opts don't seem necessary anymore? add if required
                    ;;
                "exfat")
          echo "FSType is exFat"
          OPTS+=",rw"
                    #OPTS+=",users,gid=100,umask=000,shortname=mixed,utf8=1,flush"
                    ;;
                "btrfs")
          echo "FSType is btrfs"
          OPTS+=",rw"
                    ;;
                "ext4")
                    echo "FSType is ext4"
                    # Mirror Valve's steamos-automount.sh: repair ext4 if needed, falling back
                    # to read-only if fsck reports unrecoverable errors (ret != 0 and != 1).
                    ret=0
                    fsck.ext4 -y "${DEVICE}" || ret=$?
                    if (( ret != 0 && ret != 1 )); then
                        send_steam_url "system/devicemountresult" "${DEVBASE}/${FSCK_ERROR}"
                        echo "Error running fsck on ${DEVICE} (status = $ret)"
                        OPTS+=",ro"
                        read_only=1
                    else
                        OPTS+=",rw"
                    fi
                    ;;
                *)
                    echo "Error mounting ${DEVICE}: unsupported fstype: ${ID_FS_TYPE} - ${dev_json}"
                    # Note: Lock cleanup previously done here with rm "${MOUNT_LOCK}"
                    # Now handled automatically by trap cleanup_lock EXIT
                    exit 2
                    ;;
        esac

    # Prior to talking to udisks, we need all udev hooks (we were started by one) to finish, so we know it has knowledge
    # of the drive.  Our own rule starts us as a service with --no-block, so we can wait for rules to settle here
    # safely.
    #if ! udevadm settle; then
    #  echo "Failed to wait for \`udevadm settle\`"
    #  exit 1
    #fi

    # Ask udisks to auto-mount. This needs a version of udisks that supports the 'as-user' option.
    ret=0
    reply=$(busctl call --allow-interactive-authorization=false --expect-reply=true --json=short   \
                org.freedesktop.UDisks2                                                            \
                /org/freedesktop/UDisks2/block_devices/"${DEVBASE}"                                \
                org.freedesktop.UDisks2.Filesystem                                                 \
                Mount 'a{sv}' 3                                                                    \
                  as-user s "${MOUNT_USER}"                                                        \
                  auth.no_user_interaction b true                                                  \
                  options                  s "$OPTS") || ret=$?

    if (( ret != 0 )); then
        send_steam_url "system/devicemountresult" "${DEVBASE}/${MOUNT_ERROR}"
        echo "Error mounting ${DEVICE} (status = $ret)"
        if [[ "${ID_FS_TYPE}" == "ntfs" ]]; then
            echo "Hint: if kernel logs (dmesg | grep -i ntfs) report a dirty NTFS volume, run chkdsk on Windows or 'sudo ntfsfix -d ${DEVICE}' before retrying."
        fi
        exit 1
    fi

    # Expected reply is of the format
    #  {"type":"s","data":["/run/media/deck/home"]}
    mount_point=$(jq -r '.data[0] | select(type == "string")' <<< "$reply" || true)
    if [[ -z $mount_point ]]; then
        echo "Error when mounting ${DEVICE}: udisks returned success but could not parse reply:"
        echo "---"$'\n'"$reply"$'\n'"---"
        exit 1
    fi

    if [[ ${ID_FS_TYPE} == "exfat" ]]; then
        echo "exFat does not support symlinks, do not add library to Steam"
        exit 0
    fi

    # Mirror Valve's steamos-automount.sh: ensure the target user can write to the root
    # directory of freshly formatted ext4 drives (mkfs.ext4 defaults to root:root 0755).
    if [[ ${ID_FS_TYPE} == "ext4" ]] && (( read_only == 0 )); then
        if ! setpriv --clear-groups --reuid "${DECK_UID}" --regid "${DECK_GID}" test -w "${mount_point}"; then
            chmod 777 "${mount_point}" || true
        fi
    fi

    # Create a symlink from /run/media to keep compatibility with apps
    # that use the older mount point (for SD cards only).
    case "${DEVBASE}" in
        mmcblk0p*)
            if [[ -z "${ID_FS_LABEL}" ]]; then
                old_mount_point="/run/media/${DEVBASE}"
            else
                old_mount_point="/run/media/${mount_point##*/}"
            fi
            if [[ ! -d "${old_mount_point}" ]]; then
                rm -f -- "${old_mount_point}"
                ln -s -- "${mount_point}" "${old_mount_point}"
            fi
            ;;
    esac

    echo "**** Mounted ${DEVICE} at ${mount_point} ****"

    if (( read_only == 0 )); then
        register_steam_library "${mount_point}" "${ID_FS_TYPE}" 1
    else
        echo "Skipping SteamLibrary creation on read-only mount ${mount_point}"
        register_steam_library "${mount_point}" "${ID_FS_TYPE}" 0
    fi
}

do_unmount()
{
    local mount_point=$(findmnt -fno TARGET "${DEVICE}" || true)
    if [[ -n $mount_point ]]; then
        # Remove symlink to the mount point that we're unmounting
        find /run/media -maxdepth 1 -xdev -type l -lname "${mount_point}" -exec rm -- {} \;
    else
        # If we don't know the mount point then remove all broken symlinks
        find /run/media -maxdepth 1 -xdev -xtype l -exec rm -- {} \;
    fi
}

do_retrigger()
{
    local mount_point
    local fs_type
    mount_point=$(findmnt -fno TARGET "${DEVICE}" || true)
    [[ -n $mount_point ]] || return 0
    fs_type=$(findmnt -fno FSTYPE "${DEVICE}" || true)

    # In retrigger mode, we want to wait a bit for steam as the common pattern is starting in parallel with a retrigger
    wait_steam 10
    if ! pgrep -x "steam" > /dev/null; then
        echo "Steam did not start in time; skipping library retrigger for ${DEVICE}"
        return 0
    fi
    # This is a truly gnarly way to ensure steam is ready for commands.
    # TODO literally anything else
    sleep 6
    register_steam_library "${mount_point}" "${fs_type}" 0
}

do_retrigger_all()
{
    [[ -s "${PENDING_FILE}" ]] || return 0

    # At least one newly mounted NVMe library was queued during early boot before Steam started.
    wait_steam 60
    if ! pgrep -x "steam" > /dev/null; then
        echo "Steam is not running after waiting; skipping NVMe library retrigger"
        return 0
    fi
    sleep 6

    local -a pending_libs=()
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && pending_libs+=("${line}")
    done < <(
        (
            flock 8
            if [[ -f "${PENDING_FILE}" ]]; then
                cat "${PENDING_FILE}"
                rm -f "${PENDING_FILE}"
            fi
        ) 8>"${PENDING_FILE}.lock"
    )

    local lib_path
    for lib_path in "${pending_libs[@]}"; do
        send_steam_url "addlibraryfolder" "${lib_path}"
    done
}

case "${ACTION}" in
    add)
        do_mount
        ;;
    remove)
        do_unmount
        ;;
    retrigger)
        do_retrigger
        ;;
    retrigger-all)
        do_retrigger_all
        ;;
    *)
        usage
        ;;
esac
