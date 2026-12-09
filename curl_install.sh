#!/bin/bash
#Steam Deck Mount NVMe Drive (supplemental fork of scawp/Steam-Deck.Mount-External-Drive by bcomnes)
#License: DBAD: https://github.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/blob/supplemental/LICENSE.md
#Source: https://github.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/tree/supplemental
# Use at own Risk!

#curl -fsSL https://raw.githubusercontent.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/supplemental/curl_install.sh | bash

#stop running script if anything returns an error (non-zero exit )
set -e

repo_url="https://raw.githubusercontent.com/bcomnes/Steam-Deck.Mount-NVMe-Drive/supplemental"
repo_lib_dir="$repo_url/lib"

tmp_dir="/tmp/scawp.SDMED.install"
trap 'rm -rf "$tmp_dir"' EXIT

rules_install_dir="/etc/udev/rules.d"
service_install_dir="/etc/systemd/system"
script_install_dir="/home/deck/.local/share/scawp/SDMED"

is_steamos=0
if [ -r /etc/os-release ] && grep -qx 'ID=steamos' /etc/os-release; then
  is_steamos=1
fi

if [ "$is_steamos" -ne 1 ] || ! id -u deck >/dev/null 2>&1; then
  if ! zenity --question --width=400 \
  --text="This script is written for SteamOS with user deck. \
  \nIt appears you are running on a different OS or non-standard configuration. \
  \nAre you sure you want to continue?"; then
    echo "bye then! xxx"
    exit 1
  fi
fi

function install_automount () {
  if ! zenity --question --width=400 \
    --text="Read $repo_url/README.md before proceeding. \
  \nDo you want to install or update the Auto-Mount Service?"; then
    echo "bye then! xxx"
    exit 0
  fi

  echo "Making tmp folder $tmp_dir"
  mkdir -p "$tmp_dir"

  echo "Downloading Required Files"
  curl -fsSL -o "$tmp_dir/automount.sh" "$repo_url/automount.sh"
  curl -fsSL -o "$tmp_dir/external-drive-mount@.service" "$repo_lib_dir/external-drive-mount@.service"
  curl -fsSL -o "$tmp_dir/external-drive-mount-retrigger.service" "$repo_lib_dir/external-drive-mount-retrigger.service"
  curl -fsSL -o "$tmp_dir/99-z-steamos-automount-supplement.rules" "$repo_lib_dir/99-z-steamos-automount-supplement.rules"

  echo "Making script folder $script_install_dir"
  mkdir -p "$script_install_dir"

  echo "Installing $script_install_dir/automount.sh (mode 555)"
  sudo install -m 555 "$tmp_dir/automount.sh" "$script_install_dir/automount.sh"

  echo "Copying $tmp_dir/99-z-steamos-automount-supplement.rules to $rules_install_dir/99-z-steamos-automount-supplement.rules"
  sudo cp "$tmp_dir/99-z-steamos-automount-supplement.rules" "$rules_install_dir/99-z-steamos-automount-supplement.rules"

  #remove old rules if installed
  if [ -f "$rules_install_dir/100-steamos-automount-supplement.rules" ]; then
    sudo rm "$rules_install_dir/100-steamos-automount-supplement.rules"
  fi

  if [ -f "$rules_install_dir/99-steamos-automount.rules" ]; then
    sudo rm "$rules_install_dir/99-steamos-automount.rules"
  fi

  if [ -f "$rules_install_dir/99-external-drive-mount.rules" ]; then
    sudo rm "$rules_install_dir/99-external-drive-mount.rules"
  fi

  if [ -f "$rules_install_dir/98-external-drive-mount.rules" ]; then
    sudo rm "$rules_install_dir/98-external-drive-mount.rules"
  fi

  echo "Copying $tmp_dir/external-drive-mount@.service to $service_install_dir/external-drive-mount@.service"
  sudo cp "$tmp_dir/external-drive-mount@.service" "$service_install_dir/external-drive-mount@.service"

  echo "Copying $tmp_dir/external-drive-mount-retrigger.service to $service_install_dir/external-drive-mount-retrigger.service"
  sudo cp "$tmp_dir/external-drive-mount-retrigger.service" "$service_install_dir/external-drive-mount-retrigger.service"

  echo "Adding atomic-update configuration to preserve files across SteamOS updates"
  sudo mkdir -p /etc/atomic-update.conf.d
  sudo tee /etc/atomic-update.conf.d/external-drive-mount.conf > /dev/null <<EOF
/etc/udev/rules.d/99-z-steamos-automount-supplement.rules
/etc/systemd/system/external-drive-mount@.service
/etc/systemd/system/external-drive-mount-retrigger.service
/etc/systemd/system/graphical.target.wants/external-drive-mount-retrigger.service
EOF

  echo "Reloading Services"
  sudo udevadm control --reload
  sudo systemctl daemon-reload
  sudo systemctl enable external-drive-mount-retrigger.service
}

install_automount

if ! zenity --question --width=400 \
  --text="Restart Required to take effect, \
\nDo you want to Restart Now?"; then
  echo "bye then! xxx"
  exit 0
fi

reboot

echo "Done."
