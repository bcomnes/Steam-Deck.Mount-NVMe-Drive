#!/bin/bash
set -euo pipefail

# Baseline unit and static tests for automount.sh, udev rules, and systemd unit.
# Runs unprivileged on both Linux and macOS using mocked system binaries.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

MOCK_BIN="${TMP_ROOT}/bin"
VAR_RUN="${TMP_ROOT}/var_run"
RUN_MEDIA="${TMP_ROOT}/run_media"
FAKE_HOME="${TMP_ROOT}/home"
STATE_DIR="${TMP_ROOT}/state"
mkdir -p "${MOCK_BIN}" "${VAR_RUN}" "${RUN_MEDIA}/deck" "${FAKE_HOME}/deck/.steam/root/steamapps" "${STATE_DIR}"

# Build a testable copy of automount.sh with /var/run, /run/media, /run/nvme-automount-pending, and /home redirected into TMP_ROOT.
TEST_SCRIPT="${TMP_ROOT}/automount.sh"
sed \
    -e "s|/var/run/jupiter-automount-|${VAR_RUN}/jupiter-automount-|g" \
    -e "s|/run/nvme-automount-pending|${VAR_RUN}/nvme-automount-pending|g" \
    -e "s|\"/home/|\"${FAKE_HOME}/|g" \
    -e "s|find /run/media|find ${RUN_MEDIA}|g" \
    -e "s|\"/run/media/|\"${RUN_MEDIA}/|g" \
    "${REPO_ROOT}/automount.sh" > "${TEST_SCRIPT}"
chmod +x "${TEST_SCRIPT}"

# Write mock commands controlled via MOCK_* environment variables.
cat > "${MOCK_BIN}/findmnt" <<'EOF'
#!/bin/bash
printf '%s\n' "${MOCK_FINDMNT_ARGS_LOG:-}" >/dev/null
if [[ "${@: -1}" == "/" ]]; then
    if [[ -n "${MOCK_ROOT_SRC+x}" ]]; then
        printf '%s\n' "${MOCK_ROOT_SRC}"
    else
        printf '/dev/nvme0n1p4\n'
    fi
    exit "${MOCK_FINDMNT_RC:-0}"
fi
if [[ -n "${MOCK_FINDMNT_TARGET:-}" ]]; then
    printf '%s\n' "${MOCK_FINDMNT_TARGET}"
    exit 0
fi
exit 1
EOF

cat > "${MOCK_BIN}/lsblk" <<'EOF'
#!/bin/bash
if [[ "$*" == *"-nlso NAME,TYPE"* ]]; then
    if [[ -n "${MOCK_ROOT_LSBLK+x}" ]]; then
        printf '%b' "${MOCK_ROOT_LSBLK}"
    else
        printf 'nvme0n1p4 part\nnvme0n1 disk\n'
    fi
    exit 0
fi
if [[ "$*" == *"--json"* ]]; then
    label="${MOCK_FS_LABEL:-TestDrive}"
    fstype="${MOCK_FS_TYPE:-ext4}"
    printf '{"blockdevices":[{"path":"%s","label":"%s","fstype":"%s"}]}\n' "${@: -1}" "${label}" "${fstype}"
    exit 0
fi
exit 1
EOF

cat > "${MOCK_BIN}/flock" <<'EOF'
#!/bin/bash
exit "${MOCK_FLOCK_RC:-0}"
EOF

cat > "${MOCK_BIN}/busctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_LOG_FILE}"
if [[ "${MOCK_BUSCTL_RC:-0}" -ne 0 ]]; then
    exit "${MOCK_BUSCTL_RC}"
fi
printf '{"type":"s","data":["%s"]}\n' "${MOCK_MOUNT_POINT}"
EOF

cat > "${MOCK_BIN}/pgrep" <<'EOF'
#!/bin/bash
exit "${MOCK_PGREP_RC:-0}"
EOF

cat > "${MOCK_BIN}/systemd-run" <<'EOF'
#!/bin/bash
printf 'systemd-run %s\n' "$*" >> "${MOCK_LOG_FILE}"
exit 0
EOF

cat > "${MOCK_BIN}/chown" <<'EOF'
#!/bin/bash
printf 'chown %s\n' "$*" >> "${MOCK_LOG_FILE}"
exit 0
EOF

cat > "${MOCK_BIN}/id" <<'EOF'
#!/bin/bash
if [[ "$1" == "-u" ]]; then
    printf '%s\n' "${MOCK_UID:-1000}"
    exit 0
fi
if [[ "$1" == "-g" ]]; then
    printf '%s\n' "${MOCK_GID:-1000}"
    exit 0
fi
exit 1
EOF

cat > "${MOCK_BIN}/fsck.ext4" <<'EOF'
#!/bin/bash
printf 'fsck.ext4 %s\n' "$*" >> "${MOCK_LOG_FILE}"
exit "${MOCK_FSCK_RC:-0}"
EOF

cat > "${MOCK_BIN}/setpriv" <<'EOF'
#!/bin/bash
printf 'setpriv %s\n' "$*" >> "${MOCK_LOG_FILE}"
exit "${MOCK_SETPRIV_RC:-0}"
EOF

cat > "${MOCK_BIN}/chmod" <<'EOF'
#!/bin/bash
printf 'chmod %s\n' "$*" >> "${MOCK_LOG_FILE}"
exit 0
EOF

cat > "${MOCK_BIN}/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${MOCK_BIN}/"*

PASS=0
FAIL=0
SKIP=0

# Detect Bash 4.4+ (for ${var@Q} in automount.sh) and GNU find (-lname).
HAS_BASH44=0
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    HAS_BASH44=1
fi

HAS_GNU_FIND=0
if find "${TMP_ROOT}" -maxdepth 0 -lname '' >/dev/null 2>&1; then
    HAS_GNU_FIND=1
fi

if [[ "${REQUIRE_FULL_SUITE:-0}" == "1" ]] && (( HAS_BASH44 == 0 || HAS_GNU_FIND == 0 )); then
    echo "FAIL: REQUIRE_FULL_SUITE=1 requires Bash 4.4+ and GNU find"
    exit 1
fi

skip_test() {
    echo "SKIP: $1"
    SKIP=$((SKIP + 1))
}

assert_eq() {
    local desc="$1"
    local expected="$2"
    local actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "PASS: ${desc}"
        PASS=$((PASS + 1))
    else
        echo "FAIL: ${desc} (expected '${expected}', got '${actual}')"
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local desc="$1"
    local needle="$2"
    local haystack="$3"
    if grep -Fq -- "${needle}" <<< "${haystack}"; then
        echo "PASS: ${desc}"
        PASS=$((PASS + 1))
    else
        echo "FAIL: ${desc} (expected output to contain '${needle}')"
        echo "  actual: ${haystack}"
        FAIL=$((FAIL + 1))
    fi
}

assert_not_contains() {
    local desc="$1"
    local needle="$2"
    local haystack="$3"
    if ! grep -Fq -- "${needle}" <<< "${haystack}"; then
        echo "PASS: ${desc}"
        PASS=$((PASS + 1))
    else
        echo "FAIL: ${desc} (did not expect output to contain '${needle}')"
        echo "  actual: ${haystack}"
        FAIL=$((FAIL + 1))
    fi
}

run_case() {
    local log_file="${STATE_DIR}/case.log"
    : > "${log_file}"
    LAST_OUT=""
    LAST_RC=0
    LAST_OUT=$(PATH="${MOCK_BIN}:${PATH}" MOCK_LOG_FILE="${log_file}" "${TEST_SCRIPT}" "$@" 2>&1) || LAST_RC=$?
    LAST_LOG=$(cat "${log_file}")
}

echo "=== Static checks ==="
grep -Fq 'ENV{PARTNAME}=="esp|efi-*|rootfs-*|var-*|home", GOTO="steamos_automount_supplement_end"' "${REPO_ROOT}/lib/100-steamos-automount-supplement.rules"
assert_eq "udev rule skips SteamOS OS PARTNAME labels" "0" "$?"

grep -Eq '^KERNEL=="nvme\[0-9\]n1\|.*ENV\{ID_FS_USAGE\}=="filesystem", ACTION=="add"' "${REPO_ROOT}/lib/100-steamos-automount-supplement.rules"
assert_eq "udev add rule matches nvme0-9 with ID_FS_USAGE=filesystem" "0" "$?"

grep -Eq '^KERNEL=="nvme\[0-9\]n1\|.*ENV\{ID_FS_USAGE\}=="filesystem", ACTION=="remove"' "${REPO_ROOT}/lib/100-steamos-automount-supplement.rules"
assert_eq "udev remove rule matches nvme0-9 with ID_FS_USAGE=filesystem" "0" "$?"

grep -Fq 'ExecStart=/home/deck/.local/share/scawp/SDMED/automount.sh add %i' "${REPO_ROOT}/lib/external-drive-mount@.service"
assert_eq "systemd unit ExecStart points to automount.sh add" "0" "$?"

grep -Fq 'ExecStop=/home/deck/.local/share/scawp/SDMED/automount.sh remove %i' "${REPO_ROOT}/lib/external-drive-mount@.service"
assert_eq "systemd unit ExecStop points to automount.sh remove" "0" "$?"

grep -Fq 'ConditionPathExists=/run/nvme-automount-pending' "${REPO_ROOT}/lib/external-drive-mount-retrigger.service"
assert_eq "retrigger unit gated on ConditionPathExists=/run/nvme-automount-pending" "0" "$?"

grep -Fq 'Type=simple' "${REPO_ROOT}/lib/external-drive-mount-retrigger.service"
assert_eq "retrigger unit uses Type=simple" "0" "$?"

grep -Fq 'ExecStart=/home/deck/.local/share/scawp/SDMED/automount.sh retrigger-all' "${REPO_ROOT}/lib/external-drive-mount-retrigger.service"
assert_eq "retrigger unit runs automount.sh retrigger-all" "0" "$?"

echo "=== Argument validation ==="
run_case
assert_eq "no args exits 1" "1" "${LAST_RC}"
assert_contains "no args prints usage" "Usage:" "${LAST_OUT}"

echo "=== Root drive detection ==="
run_case add nvme0n1p5
assert_eq "skips partition on root drive nvme0n1" "0" "${LAST_RC}"
assert_contains "logs root skip message" "Skipping nvme0n1p5: device is on root drive (nvme0n1)" "${LAST_OUT}"
assert_eq "does not invoke busctl on root drive" "" "${LAST_LOG}"

MOCK_ROOT_SRC="/dev/nvme1n1p4" MOCK_ROOT_LSBLK=$'nvme1n1p4 part\nnvme1n1 disk\n' \
    run_case add nvme1n1p8
assert_eq "skips swapped root drive nvme1n1" "0" "${LAST_RC}"
assert_contains "logs swapped root skip message" "Skipping nvme1n1p8: device is on root drive (nvme1n1)" "${LAST_OUT}"

MOCK_ROOT_SRC="/dev/mapper/root" MOCK_ROOT_LSBLK=$'root crypt\nnvme0n1p2 part\nnvme0n1 disk\n' \
    run_case add nvme0n1p1
assert_eq "skips LUKS/LVM stacked root drive" "0" "${LAST_RC}"
assert_eq "does not invoke busctl on stacked root drive" "" "${LAST_LOG}"

MOCK_ROOT_SRC="" MOCK_ROOT_LSBLK="" \
    run_case add nvme1n1p1
assert_eq "fails closed when root drive cannot be determined" "1" "${LAST_RC}"
assert_contains "logs root detection error" "could not determine root drive" "${LAST_OUT}"
assert_eq "does not invoke busctl when root detection fails" "" "${LAST_LOG}"

MNT_PARTIAL="${RUN_MEDIA}/deck/PartialTest"
mkdir -p "${MNT_PARTIAL}"
touch "${MNT_PARTIAL}/libraryfolder.vdf"
MOCK_PGREP_RC="1" MOCK_ROOT_SRC="/dev/nvme0n10p4" MOCK_ROOT_LSBLK=$'nvme0n10p4 part\nnvme0n10 disk\n' \
    MOCK_FS_TYPE="ext4" MOCK_MOUNT_POINT="${MNT_PARTIAL}" \
    run_case add nvme0n1p1
assert_eq "does not falsely skip nvme0n1 when root is nvme0n10" "0" "${LAST_RC}"
assert_contains "mounts nvme0n1p1 when root is nvme0n10" "org.freedesktop.UDisks2.Filesystem Mount" "${LAST_LOG}"
rm -f "${VAR_RUN}/nvme-automount-pending" "${VAR_RUN}/nvme-automount-pending.lock"

echo "=== Filesystem handling ==="
MOCK_FS_TYPE="vfat" run_case add nvme1n1p1
assert_eq "rejects unsupported fstype vfat with exit 2" "2" "${LAST_RC}"
assert_contains "logs unsupported fstype" "unsupported fstype: vfat" "${LAST_OUT}"
assert_eq "does not invoke busctl on unsupported fstype" "" "${LAST_LOG}"

MNT_EXFAT="${RUN_MEDIA}/deck/ExfatDrive"
mkdir -p "${MNT_EXFAT}"
MOCK_FS_TYPE="exfat" MOCK_MOUNT_POINT="${MNT_EXFAT}" run_case add nvme1n1p1
assert_eq "mounts exfat and exits 0" "0" "${LAST_RC}"
assert_contains "calls busctl Mount for exfat" "org.freedesktop.UDisks2.Filesystem Mount" "${LAST_LOG}"
assert_not_contains "does not register exfat library in Steam" "addlibraryfolder" "${LAST_LOG}"

MNT_EXT4="${RUN_MEDIA}/deck/Ext4RootLib"
mkdir -p "${MNT_EXT4}"
touch "${MNT_EXT4}/libraryfolder.vdf"
if (( HAS_BASH44 == 1 )); then
    MOCK_FS_TYPE="ext4" MOCK_MOUNT_POINT="${MNT_EXT4}" run_case add nvme1n1p1
    assert_eq "mounts ext4 with root libraryfolder.vdf" "0" "${LAST_RC}"
    assert_contains "registers root mount point in Steam" "Sent URL to steam: steam://addlibraryfolder/${MNT_EXT4}" "${LAST_OUT}"
else
    MOCK_PGREP_RC="1" MOCK_FS_TYPE="ext4" MOCK_MOUNT_POINT="${MNT_EXT4}" run_case add nvme1n1p1
    assert_eq "mounts ext4 with root libraryfolder.vdf (steam not running)" "0" "${LAST_RC}"
    assert_contains "queues root libraryfolder.vdf when steam not running" "Queued ${MNT_EXT4} for Steam library registration" "${LAST_OUT}"
    skip_test "systemd-run addlibraryfolder assertion (requires Bash 4.4+)"
fi

MNT_NTFS="${RUN_MEDIA}/deck/NtfsDrive"
mkdir -p "${MNT_NTFS}"
if (( HAS_BASH44 == 1 )); then
    MOCK_FS_TYPE="ntfs" MOCK_MOUNT_POINT="${MNT_NTFS}" run_case add nvme1n1p2
    assert_eq "mounts ntfs without libraryfolder.vdf" "0" "${LAST_RC}"
    assert_eq "creates SteamLibrary directory" "true" "$( [[ -d "${MNT_NTFS}/SteamLibrary" ]] && echo true || echo false )"
    assert_contains "chowns SteamLibrary to 1000:1000" "chown 1000:1000 ${MNT_NTFS}/SteamLibrary" "${LAST_LOG}"
    assert_contains "registers SteamLibrary subfolder in Steam" "Sent URL to steam: steam://addlibraryfolder/${MNT_NTFS}/SteamLibrary" "${LAST_OUT}"
else
    MOCK_PGREP_RC="1" MOCK_FS_TYPE="ntfs" MOCK_MOUNT_POINT="${MNT_NTFS}" run_case add nvme1n1p2
    assert_eq "mounts ntfs without libraryfolder.vdf" "0" "${LAST_RC}"
    assert_eq "creates SteamLibrary directory" "true" "$( [[ -d "${MNT_NTFS}/SteamLibrary" ]] && echo true || echo false )"
    assert_contains "chowns SteamLibrary to 1000:1000" "chown 1000:1000 ${MNT_NTFS}/SteamLibrary" "${LAST_LOG}"
    assert_contains "queues SteamLibrary when steam not running" "Queued ${MNT_NTFS}/SteamLibrary for Steam library registration" "${LAST_OUT}"
fi

echo "=== ext4 fsck & root permissions ==="
MNT_EXT4_PERM="${RUN_MEDIA}/deck/Ext4Perm"
mkdir -p "${MNT_EXT4_PERM}"
MOCK_PGREP_RC="1" MOCK_FS_TYPE="ext4" MOCK_FSCK_RC="1" MOCK_SETPRIV_RC="1" MOCK_MOUNT_POINT="${MNT_EXT4_PERM}" \
    run_case add nvme1n1p4
assert_eq "mounts ext4 rw when fsck corrects errors (rc=1)" "0" "${LAST_RC}"
assert_contains "runs fsck.ext4 -y" "fsck.ext4 -y /dev/nvme1n1p4" "${LAST_LOG}"
assert_contains "mounts with noatime,rw" "options s noatime,rw" "${LAST_LOG}"
assert_contains "chmod 777 applied when root not writable by deck" "chmod 777 ${MNT_EXT4_PERM}" "${LAST_LOG}"

MNT_EXT4_RO="${RUN_MEDIA}/deck/Ext4ReadOnly"
mkdir -p "${MNT_EXT4_RO}"
MOCK_PGREP_RC="1" MOCK_FS_TYPE="ext4" MOCK_FSCK_RC="4" MOCK_SETPRIV_RC="1" MOCK_MOUNT_POINT="${MNT_EXT4_RO}" \
    run_case add nvme1n1p5
assert_eq "falls back to ro mount when fsck fails (rc=4)" "0" "${LAST_RC}"
assert_contains "reports FSCK_ERROR (1) to Steam" "steam://system/devicemountresult/nvme1n1p5/1" "${LAST_OUT}"
assert_contains "mounts with noatime,ro on fsck failure" "options s noatime,ro" "${LAST_LOG}"
assert_not_contains "does not chmod 777 on read-only mount" "chmod 777 ${MNT_EXT4_RO}" "${LAST_LOG}"
assert_eq "does not create SteamLibrary on read-only mount" "false" "$( [[ -d "${MNT_EXT4_RO}/SteamLibrary" ]] && echo true || echo false )"

MNT_BTRFS="${RUN_MEDIA}/deck/BtrfsDrive"
mkdir -p "${MNT_BTRFS}"
if (( HAS_BASH44 == 1 )); then
    MOCK_FS_TYPE="btrfs" MOCK_MOUNT_POINT="${MNT_BTRFS}" run_case add nvme1n1p3
    assert_eq "mounts btrfs without libraryfolder.vdf" "0" "${LAST_RC}"
    assert_contains "registers btrfs SteamLibrary in Steam" "Sent URL to steam: steam://addlibraryfolder/${MNT_BTRFS}/SteamLibrary" "${LAST_OUT}"
else
    MOCK_PGREP_RC="1" MOCK_FS_TYPE="btrfs" MOCK_MOUNT_POINT="${MNT_BTRFS}" run_case add nvme1n1p3
    assert_eq "mounts btrfs without libraryfolder.vdf" "0" "${LAST_RC}"
    assert_contains "queues btrfs SteamLibrary when steam not running" "Queued ${MNT_BTRFS}/SteamLibrary for Steam library registration" "${LAST_OUT}"
fi

echo "=== Boot retrigger pending queue ==="
rm -f "${VAR_RUN}/nvme-automount-pending" "${VAR_RUN}/nvme-automount-pending.lock"
MNT_KNOWN="${RUN_MEDIA}/deck/AlreadyRegistered"
mkdir -p "${MNT_KNOWN}/SteamLibrary"
printf '"path"\t\t"%s/SteamLibrary"\n' "${MNT_KNOWN}" > "${FAKE_HOME}/deck/.steam/root/steamapps/libraryfolders.vdf"
MOCK_PGREP_RC="1" MOCK_FS_TYPE="ext4" MOCK_MOUNT_POINT="${MNT_KNOWN}" run_case add nvme1n1p4
assert_eq "mounts already-registered drive when steam not running" "0" "${LAST_RC}"
assert_eq "does not create pending file for already-registered library" "false" "$( [[ -f "${VAR_RUN}/nvme-automount-pending" ]] && echo true || echo false )"

MNT_NEW="${RUN_MEDIA}/deck/NewDrive"
mkdir -p "${MNT_NEW}"
MOCK_PGREP_RC="1" MOCK_FS_TYPE="ext4" MOCK_MOUNT_POINT="${MNT_NEW}" run_case add nvme1n1p5
assert_eq "mounts unregistered drive when steam not running" "0" "${LAST_RC}"
assert_eq "creates pending file for unregistered library" "true" "$( [[ -f "${VAR_RUN}/nvme-automount-pending" ]] && echo true || echo false )"
assert_contains "pending file contains new SteamLibrary path" "${MNT_NEW}/SteamLibrary" "$(cat "${VAR_RUN}/nvme-automount-pending")"

if (( HAS_BASH44 == 1 )); then
    MOCK_PGREP_RC="0" run_case retrigger-all
    assert_eq "retrigger-all exits 0" "0" "${LAST_RC}"
    assert_contains "retrigger-all registers queued library in Steam" "Sent URL to steam: steam://addlibraryfolder/${MNT_NEW}/SteamLibrary" "${LAST_OUT}"
    assert_eq "retrigger-all clears pending file after draining" "false" "$( [[ -f "${VAR_RUN}/nvme-automount-pending" ]] && echo true || echo false )"
else
    skip_test "retrigger-all steam URL delivery (requires Bash 4.4+)"
fi
rm -f "${VAR_RUN}/nvme-automount-pending" "${VAR_RUN}/nvme-automount-pending.lock"

echo "=== Already-mounted & error/lock handling ==="
MOCK_FINDMNT_TARGET="/run/media/deck/ExistingMount" run_case add nvme1n1p1
assert_eq "exits 0 when device is already mounted" "0" "${LAST_RC}"
assert_contains "logs already mounted skip" "already mounted at /run/media/deck/ExistingMount" "${LAST_OUT}"
assert_eq "does not invoke busctl when already mounted" "" "${LAST_LOG}"
if (( HAS_BASH44 == 1 )); then
    MOCK_FS_TYPE="ext4" MOCK_BUSCTL_RC="1" run_case add nvme1n1p1
    assert_eq "exits 1 when busctl Mount fails" "1" "${LAST_RC}"
    assert_contains "notifies Steam of MOUNT_ERROR (2)" "Sent URL to steam: steam://system/devicemountresult/nvme1n1p1/2" "${LAST_OUT}"
else
    MOCK_PGREP_RC="1" MOCK_FS_TYPE="ext4" MOCK_BUSCTL_RC="1" run_case add nvme1n1p1
    assert_eq "exits 1 when busctl Mount fails" "1" "${LAST_RC}"
    assert_contains "attempts MOUNT_ERROR (2) Steam URL" "steam://system/devicemountresult/nvme1n1p1/2" "${LAST_OUT}"
fi

MOCK_FLOCK_RC="1" run_case add nvme1n1p1
assert_eq "exits 1 when lock is already held" "1" "${LAST_RC}"
assert_contains "logs active lock" "is active: ignoring action add" "${LAST_OUT}"
assert_eq "does not call busctl when locked" "" "${LAST_LOG}"

echo "=== Remove action ==="
if (( HAS_GNU_FIND == 1 )); then
    MNT_RM="${RUN_MEDIA}/deck/RemoveDrive"
    mkdir -p "${MNT_RM}"
    ln -s "${MNT_RM}" "${RUN_MEDIA}/RemoveDrive"
    MOCK_FINDMNT_TARGET="${MNT_RM}" run_case remove nvme1n1p1
    assert_eq "remove exits 0" "0" "${LAST_RC}"
    assert_eq "removes symlink pointing to unmounted target" "false" "$( [[ -L "${RUN_MEDIA}/RemoveDrive" ]] && echo true || echo false )"
else
    skip_test "remove symlink cleanup (requires GNU find -lname)"
fi

echo "=== Summary: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped ==="
(( FAIL == 0 ))
