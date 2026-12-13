# Moves the server's system and app state from the RAID 5 (PERC virtual disk, the
# current root filesystem) to the Kingston A400 SSD on the motherboard SATA. Media stay
# on the RAID, mounted at /mnt/raid and bind-mounted on /srv/media (see
# hosts/server/hardware-configuration.nix).
#
# Nothing on the RAID is changed: the former system keeps booting from it (its own GRUB,
# on the PERC virtual disk) as long as the BIOS lists the RAID first. Rolling back is
# putting the RAID back first in the BIOS hard-disk sequence.
#
# Keep that former system: it is also the way back if the SSD dies. Boot it, restore
# /srv from the local backup, and run this script again for the new SSD (its by-id path
# here and in the configuration, see docs/disaster-recovery.md).
#
# Built by Nix with its tools (shellcheck runs at build time), then run as root:
#
#   nix build --impure --expr 'let pkgs = (builtins.getFlake "/etc/nixos").inputs.nixpkgs.legacyPackages.x86_64-linux;
#     in pkgs.writeShellApplication { name = "migrate-ssd"; runtimeInputs = with pkgs; [ rsync util-linux e2fsprogs nixos-install-tools ];
#     text = builtins.readFile /etc/nixos/scripts/migrate-ssd.sh; }'
#   nix copy --to ssh://server ./result <system>      # <system>: the new configuration's toplevel
#   ssh -t server sudo <result>/bin/migrate-ssd <system>
#
# Steps, each confirmed first; running it again resumes (a filesystem with the expected
# UUID is not formatted again, rsync only copies what changed):
#   1. partition and format the SSD (GPT: BIOS boot + ext4 with a fixed UUID)
#   2. first copy, services running
#   3. stop Docker and the monitoring, final copy
#   4. install the new system and GRUB on the SSD
# The services are not started again on the RAID afterwards: the SSD copy would fall
# behind. Reboot and set the BIOS sequence (SSD first) right away.

SSD=/dev/disk/by-id/ata-KINGSTON_SA400S37480G_50026B7380CA06D1
NEW_UUID=60b3ed0f-b8ab-4f6a-a703-f04a30ae2e28
RAID_UUID=975502a9-0f78-4e7c-93c5-cbda62706a69
WORK=/run/migrate-ssd
OLD=$WORK/old # the current root, bind-mounted without its submounts (/boot, /proc...)
NEW=$WORK/new

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() {
  printf '\033[31merror: %s\033[0m\n' "$*" >&2
  exit 1
}
confirm() {
  local answer
  printf '%s [o/N] ' "$1"
  read -r answer < /dev/tty
  [[ $answer == [oOyY] ]] || die "stopped, nothing more done"
}

# Same file list both times: everything on the current root except the media, the
# local backup (/backups, /mnt/raid/backups on the SSD system), the temporary files and
# the mountpoints' contents (/boot is the old boot partition, on
# the SSD it is filled by nixos-install). Exit code 24, files that vanished during the
# copy, is expected while the services run.
copy() {
  local rc=0
  rsync -aHAXS --numeric-ids --info=progress2 "$@" \
    --exclude='/srv/media/*' \
    --exclude='/backups' \
    --exclude='/lost+found' \
    --exclude='/tmp/*' \
    --exclude='/var/tmp/*' \
    --exclude='/mnt/*' \
    --exclude='/boot/*' \
    "$OLD/" "$NEW/" || rc=$?
  ((rc == 0 || rc == 24)) || die "rsync failed ($rc)"
}

# --- Checks -------------------------------------------------------------------------

[[ $EUID -eq 0 ]] || die "run as root"
[[ $(hostname) == server ]] || die "not the server"
SYSTEM=${1:-}
[[ -n $SYSTEM && -x $SYSTEM/bin/switch-to-configuration ]] ||
  die "usage: migrate-ssd /nix/store/...-nixos-system-server-... (the new configuration)"
grep -q "$NEW_UUID" "$SYSTEM/etc/fstab" ||
  die "$SYSTEM does not mount $NEW_UUID on /: not the SSD configuration"
[[ -b $SSD ]] || die "SSD not found: $SSD"
[[ $(findmnt -no UUID /) == "$RAID_UUID" ]] ||
  die "/ is not the RAID ($RAID_UUID): already running from the SSD?"

mkdir -p "$OLD" "$NEW"
mountpoint -q "$OLD" || mount --bind -o ro / "$OLD"

# --- 1. Partition and format ------------------------------------------------------------

PART=$SSD-part2
if [[ -b $PART && $(blkid -s UUID -o value "$PART") == "$NEW_UUID" ]]; then
  say "1. SSD already formatted ($NEW_UUID), kept"
else
  say "1. Partition and format the SSD"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$SSD"
  confirm "Erase EVERYTHING on $(readlink -f "$SSD") ($SSD)?"
  wipefs -a "$SSD"
  sfdisk --wipe always "$SSD" <<'EOF'
label: gpt
size=1MiB, type=21686148-6449-6E6F-744E-656564454649, name=bios
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=nixos
EOF
  udevadm settle
  [[ -b $PART ]] || die "$PART did not appear"
  mkfs.ext4 -F -L nixos -U "$NEW_UUID" "$PART"
fi
mountpoint -q "$NEW" || mount -o noatime "$PART" "$NEW"

# Room: everything but the media must fit, with a margin
need=$({ du -sxk --exclude="$OLD/srv/media" --exclude="$OLD/backups" --exclude="$OLD/tmp" --exclude="$OLD/var/tmp" "$OLD" 2>/dev/null || true; } | cut -f1)
have=$(df -k --output=avail "$NEW" | tail -1)
used=$(df -k --output=used "$NEW" | tail -1)
say "To copy: $((need / 1024 / 1024)) GiB, SSD: $(((have + used) / 1024 / 1024)) GiB"
((need < (have + used) * 85 / 100)) || die "not enough room on the SSD"

# --- 2. First copy, services running ---------------------------------------------------

say "2. First copy (services running; the longest step)"
copy

# --- 3. Final copy, services stopped ---------------------------------------------------

say "3. Final copy"
echo "Stops Docker (every app), Prometheus and Grafana. They stay stopped until the reboot."
confirm "Stop the services now?"
systemctl stop docker-compose.service jellyfin-branding.service || true
systemctl stop docker.service docker.socket prometheus.service grafana.service
copy --delete
sync

# --- 4. Install the system and GRUB --------------------------------------------------------

say "4. Install the new system and GRUB on the SSD"
nixos-install --root "$NEW" --system "$SYSTEM" --no-root-passwd --no-channel-copy

say "Checks"
grep -q "$NEW_UUID" "$NEW/boot/grub/grub.cfg" || die "grub.cfg on the SSD does not boot $NEW_UUID"
dd if="$SSD" bs=512 count=1 2>/dev/null | grep -qa GRUB || die "no GRUB in the SSD's boot sector"
du -sh "$NEW"
umount "$NEW" "$OLD"

say "Done"
cat <<EOF
Next:
  1. reboot, F2 at boot: System BIOS > Boot Settings > BIOS Boot Settings >
     Hard-Disk Drive Sequence: the SSD (KINGSTON) first
  2. once up: findmnt / /srv/media and cat /sys/block/sd*/device/scsi_disk/*/cache_type

To give up instead (the services start again on the RAID; the SSD copy goes stale):
  systemctl start docker.service docker-compose.service prometheus.service grafana.service
EOF
