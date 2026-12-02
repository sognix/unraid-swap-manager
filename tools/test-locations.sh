#!/bin/bash
# test-locations.sh — checks the location picker logic (files/scripts/lib/locations.sh) and the mover recheck
# against a fake sysfs, fake findmnt output and fake btrfs/zpool commands. Needs no Unraid.
# Usage: tools/test-locations.sh   (prints "N passed" and exits 0, or the failing case and exits 1)
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export SWAP_SYSFS=$T/sys SWAP_DISKS_INI=$T/disks.ini SWAP_MOUNTS_FILE=$T/mounts
mkdir -p "$T/bin" "$T/data"
export PATH=$T/bin:$PATH
pass=0 fail=0

# --- fake sysfs: name, rotational (partition parents are real directories, class/block entries are symlinks)
disk() { mkdir -p "$T/sys/block/$1/queue"; [ -n "${2:-}" ] && echo "$2" >"$T/sys/block/$1/queue/rotational"; ln -sfn "../../block/$1" "$T/sys/class/block/$1" 2>/dev/null || { mkdir -p "$T/sys/class/block"; ln -sfn "../../block/$1" "$T/sys/class/block/$1"; }; }
part() { mkdir -p "$T/sys/block/$1/$2"; touch "$T/sys/block/$1/$2/partition"; mkdir -p "$T/sys/class/block"; ln -sfn "../../block/$1/$2" "$T/sys/class/block/$2"; }
mkdir -p "$T/sys/class/block"
disk nvme0n1 0; part nvme0n1 nvme0n1p1
disk sda 0;     part sda sda1            # SSD (SATA)
disk sdb 1;     part sdb sdb1            # HDD, array disk 1 (md1p1)
disk sdc 1;     part sdc sdc1            # HDD, unassigned
disk sdd 0;     part sdd sdd1            # btrfs RAID1 member 1 (SSD)
disk sde 0;     part sde sde1            # btrfs RAID1 member 2 (SSD)
disk sdf 0;     part sdf sdf1            # single-device btrfs SSD
disk sdg;       part sdg sdg1            # no rotational file at all
disk sdh 1;     part sdh sdh1            # HDD in the md-less ZFS mirror
disk sdi 1;     part sdi sdi1
disk sdj 0;     part sdj sdj1            # luks container under array disk 2
mkdir -p "$T/sys/class/block/dm-0/slaves"; ln -sfn "../../../../block/sdj/sdj1" "$T/sys/class/block/dm-0/slaves/sdj1"
# btrfs members come from /sys/fs/btrfs/<uuid>/devices
mkdir -p "$T/sys/fs/btrfs/UUID-R1/devices" "$T/sys/fs/btrfs/UUID-S1/devices" "$T/sys/fs/btrfs/UUID-SS/devices"
touch "$T/sys/fs/btrfs/UUID-R1/devices/sdd1" "$T/sys/fs/btrfs/UUID-R1/devices/sde1" "$T/sys/fs/btrfs/UUID-S1/devices/sdf1" \
      "$T/sys/fs/btrfs/UUID-SS/devices/sdd1" "$T/sys/fs/btrfs/UUID-SS/devices/sde1"
cat >"$T/disks.ini" <<'INI'
["parity"]
idx="0"
device="sda"
["disk1"]
idx="1"
device="sdb"
["disk2"]
idx="2"
device="sdj"
["disk3"]
idx="3"
device=""
INI
# fake commands. btrfs: profile by mountpoint; zpool: a mirror pool
cat >"$T/bin/btrfs" <<'EOS'
#!/bin/bash
[ "$1 $2" = "filesystem df" ] || exit 1
case $3 in
  /mnt/raid1) echo "Data, RAID1: total=1.00GiB, used=0.00B" ;;
  /mnt/multisingle) echo "Data, single: total=1.00GiB, used=0.00B" ;;
  /mnt/single) echo "Data, single: total=1.00GiB, used=0.00B" ;;
  *) exit 1 ;;
esac
EOS
cat >"$T/bin/zpool" <<'EOS'
#!/bin/bash
cat <<'OUT'
  pool: tank
 state: ONLINE
config:

	NAME           STATE     READ WRITE CKSUM
	tank           ONLINE       0     0     0
	  mirror-0     ONLINE       0     0     0
	    /dev/sdh1  ONLINE       0     0     0
	    /dev/sdi1  ONLINE       0     0     0
OUT
EOS
chmod +x "$T/bin/btrfs" "$T/bin/zpool"

# --- fake findmnt -P output: TARGET SOURCE FSTYPE UUID AVAIL
m() { printf 'TARGET="%s" SOURCE="%s" FSTYPE="%s" UUID="%s" AVAIL="%s"\n' "$@" >>"$T/mounts"; }
G=$((1024 * 1024 * 1024))
m /mnt/nvmepool /dev/nvme0n1p1 xfs u1 $((100 * G))
m /mnt/ssdpool /dev/sda1 ext4 u2 $((50 * G))
m /mnt/disk1 /dev/md1p1 xfs u3 $((20 * G))
m /mnt/disk2 /dev/mapper/dm-0 xfs u4 $((30 * G))
m /mnt/disk3 /dev/md3p1 xfs u9 $((30 * G))
m /mnt/disks/udhdd /dev/sdc1 xfs u5 $((10 * G))
m /mnt/raid1 /dev/sdd1 btrfs UUID-R1 $((40 * G))
m /mnt/multisingle /dev/sdd1 btrfs UUID-SS $((40 * G))
m /mnt/single /dev/sdf1 btrfs UUID-S1 $((40 * G))
m /mnt/nomedia /dev/sdg1 xfs u6 $((5 * G))
m /mnt/tank tank/data zfs "" $((60 * G))
m /mnt/user shfs fuse.shfs "" $((70 * G))
m /mnt/user0 shfs fuse.shfs "" $((70 * G))
m /boot /dev/sdz1 vfat u7 $((1 * G))
m /mnt/remotes/NAS //nas/share cifs "" $((900 * G))
m /mnt/disks/udfat /dev/sdc2 exfat u8 $((9 * G))
m /mnt/disks/swapfile /dev/loop9[/x] btrfs "" 0
m /mnt/disks/with.dot /dev/sdc1 xfs u5 $((10 * G))
m /mnt/rootshare/x //x/y nfs "" 0
m /mnt/disks /dev/sdc1 xfs u5 1
m /proc proc proc "" 0

source files/scripts/lib/locations.sh
OUT=$(locations)
row() { grep -P "^$1\t" <<<"$OUT"; }
check() { # path kind media fs verdict [reason-substring]
  local r; r=$(row "$1")
  local want="$1	$2	$3	$4"
  if [[ $r == "$want"*"	$5	"* ]] && [[ -z ${6:-} || $r == *"$6"* ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: wanted [$2 $3 $4 -> $5 ${6:-}]"; echo "   got: $r"; fi
}
# every row has 8 tab separated fields and a reason that contains an example ("ex.") or a "(...)" hint
nbad=$(awk -F'\t' 'NF != 8 || $8 !~ /ex\.|e\.g\./ {print}' <<<"$OUT" | wc -l)
if [ "$nbad" -eq 0 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $nbad rows without 8 fields or without an example"; awk -F'\t' 'NF != 8 || $8 !~ /ex\.|e\.g\./ {print}' <<<"$OUT"; fi

check /mnt/nvmepool pool NVMe xfs recommended
check /mnt/ssdpool pool SSD ext4 recommended
check /mnt/disk1 array HDD xfs discouraged "parity"
check /mnt/disk2 array SSD xfs discouraged "parity"        # luks (dm-0) -> sdj1 -> sdj, SSD
check /mnt/disk3 array unknown xfs discouraged             # array disk 3 has no device
check /mnt/disks/udhdd ud HDD xfs possible "HDD only"
check /mnt/raid1 pool SSD btrfs "not possible" "single data profile"
check /mnt/multisingle pool SSD btrfs discouraged "all swap extents"
check /mnt/single pool SSD btrfs recommended "nocow"
check /mnt/nomedia pool unknown xfs possible "could not be detected"
check /mnt/tank pool HDD zfs "not possible" "zvol"
check /mnt/user user - fuse.shfs "not possible" "FUSE"
check /boot boot - vfat "not possible"
check /mnt/remotes/NAS remote - cifs "not possible" "network"
check /mnt/disks/udfat ud unknown exfat "not possible" "exfat"
# member counts and layouts
[[ $(row /mnt/raid1) == *"raid1, 2 devices"* ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL raid1 layout"; row /mnt/raid1; }
[[ $(row /mnt/single) == *"single, 1 device"$'\t'* ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL single layout"; row /mnt/single; }
[[ $(row /mnt/tank) == *$'\t'"mirror"$'\t'* ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL zfs layout"; row /mnt/tank; }
# free space in GB
[[ $(row /mnt/nvmepool) == *$'\t'"100"$'\t'* ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL free space"; row /mnt/nvmepool; }
# not listed: /mnt/user0, /proc, the bare /mnt/disks, mounts that are not under the known roots
if grep -qP '^(/mnt/user0|/proc|/mnt/disks)\t' <<<"$OUT"; then fail=$((fail + 1)); echo "FAIL: user0/proc/disks listed"; else pass=$((pass + 1)); fi
# order: pools, then ud, then array, then the rest
order=$(awk -F'\t' '{print $2}' <<<"$OUT" | uniq | paste -sd' ')
[[ $order == "pool ud array boot remote user" || $order == "pool ud array ud boot remote user" ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL order: $order"; }
# empty mount list: no output, exit 0
: >"$T/mounts"; E=$(locations); rc=$?
[ -z "$E" ] && [ $rc -eq 0 ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL empty mounts: rc=$rc out=[$E]"; }
# garbage line is skipped
echo 'garbage' >"$T/mounts"; E=$(locations)
[ -z "$E" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL garbage line: [$E]"; }

# --- mover recheck: share cfg in a fake /boot/config/shares is hard-wired in mover_movable, so test it with a function override
source files/scripts/lib/utils.sh >/dev/null 2>&1
mkdir -p "$T/shares"
mm() { # location use p1 p2 -> exit status of mover_movable with a fake share cfg
  LOCATION=$1; local share; IFS=/ read -r _ _ _ share _ <<<"$1"
  rm -f "$T/shares/$share.cfg"
  [ "$2" != none ] && printf 'shareUseCache="%s"\nshareCachePool="%s"\nshareCachePool2="%s"\n' "$2" "$3" "$4" >"$T/shares/$share.cfg"
  # run the real function against the fake directory (LOCATION is read by mover_movable)
  # shellcheck disable=SC2034
  ( sed "s#/boot/config/shares#$T/shares#" files/scripts/lib/utils.sh >"$T/utils.fake.sh"; source "$T/utils.fake.sh" >/dev/null 2>&1; LOCATION=$1; mover_movable )
}
t() { local want=$1; shift; mm "$@"; local got=$?; [ "$got" -eq "$want" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL mover_movable want=$want got=$got: $*"; }; }
t 0 /mnt/cache/appdata/swap yes cache ""         # cache=yes: primary pool -> moved
t 1 /mnt/cache/.swap yes cache ""                # hidden top-level folder: never moved
t 1 /mnt/cache2/appdata/swap yes cache ""        # other pool: not moved by yes
t 0 /mnt/disk1/system/swap prefer cache ""       # prefer without 2nd pool: array disks -> primary
t 1 /mnt/cache/system/swap prefer cache ""       # prefer: files on the primary pool stay
t 1 /mnt/cache/system/swap only cache ""
t 1 /mnt/cache/system/swap no cache ""
t 1 /mnt/cache/system/swap none                  # share cfg file missing
t 0 /mnt/pool2/system/swap prefer cache pool2    # prefer with a secondary pool: moved from there
t 1 /mnt/cache yes cache ""                      # swapfile directly in the pool root: no share
t 1 /mnt/disks/ud1/swap yes cache ""             # UD path: no share
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
