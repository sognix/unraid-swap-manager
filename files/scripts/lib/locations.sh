# locations.sh — candidate swapfile locations with media detection and a verdict (sourced, not executed)
# Prints one line per mounted location, tab separated:
#   path  kind  media  fs  layout  free_gb  verdict  reason
# kind: pool | ud | array | user | boot | remote. verdict: recommended | possible | discouraged | not possible.
# The verdicts follow the table in the README ("Filesystem compatibility"). The paths below are
# overridable so the logic can be tested against a fake sysfs and fake findmnt/btrfs/zpool output
# (tools/test-locations.sh).
SYSFS=${SWAP_SYSFS:-/sys}
DISKS_INI=${SWAP_DISKS_INI:-/var/local/emhttp/disks.ini}

# disks.ini: the device behind array disk N ("device" in the ["diskN"] section, e.g. sdb)
loc_md_disk() { # $1=N
  WANT="[\"disk$1\"]" awk '$0==ENVIRON["WANT"] {f=1; next} /^\[/ {f=0} f && /^device=/ {gsub(/"/, ""); sub(/^device=/, ""); print; exit}' "$DISKS_INI" 2>/dev/null
}

# Whole disk(s) behind a kernel device name: a partition -> its disk, md<N>/md<N>p1 -> the array
# disk's device (/dev/mdXp1 is array disk X), dm-* (encrypted) -> its slaves. Prints "?" when unknown.
loc_base() { # $1=sdb1 | nvme0n1p1 | md1p1 | dm-0 | loop3
  local n=${1#/dev/} p d
  if [[ $n == dm-* ]]; then
    [ -d "$SYSFS/class/block/$n/slaves" ] || { echo "?"; return; }
    for p in "$SYSFS/class/block/$n/slaves/"*; do [ -e "$p" ] && loc_base "${p##*/}"; done
    return
  fi
  if [[ $n =~ ^md([0-9]+)(p[0-9]+)?$ ]]; then
    d=$(loc_md_disk "${BASH_REMATCH[1]}")
    if [ -n "$d" ]; then loc_base "$d"; else echo "?"; fi
    return
  fi
  if [ -e "$SYSFS/class/block/$n/partition" ]; then
    p=$(readlink -f "$SYSFS/class/block/$n")
    n=$(basename "$(dirname "$p")")
  fi
  echo "$n"
}

# NVMe from the device name, otherwise SSD or HDD from queue/rotational
loc_media_one() { # $1=disk name
  local r
  case $1 in
    '?') echo unknown ;;
    nvme*) echo NVMe ;;
    *) r=$(cat "$SYSFS/block/$1/queue/rotational" 2>/dev/null)
       case $r in 0) echo SSD ;; 1) echo HDD ;; *) echo unknown ;; esac ;;
  esac
}

# Member devices of the filesystem (kernel names): btrfs = all devices of the pool (sysfs),
# zfs = the leaf devices of the zpool, anything else = the one source device
loc_members() { # $1=source $2=fstype $3=uuid
  local m src=${1%%\[*}
  case $2 in
    btrfs)
      if [ -n "$3" ] && [ -d "$SYSFS/fs/btrfs/$3/devices" ]; then
        for m in "$SYSFS/fs/btrfs/$3/devices/"*; do [ -e "$m" ] && echo "${m##*/}"; done
        return
      fi ;;
    zfs)
      zpool status -LP "${src%%/*}" 2>/dev/null | grep -o '/dev/[^ ]*' | while read -r m; do basename "$m"; done
      return ;;
  esac
  basename "$(readlink -f "$src")"
}

# NVMe, SSD, HDD of all members, e.g. "NVMe", "SSD+HDD"
loc_media() { # names...
  local n b
  for n in "$@"; do
    for b in $(loc_base "$n"); do echo "$(loc_media_one "$b")"; done
  done | sort -u | awk 'BEGIN{o["NVMe"]=1; o["SSD"]=2; o["HDD"]=3; o["unknown"]=4} {print o[$0], $0}' | sort -n | cut -d' ' -f2 | paste -sd+
}

# btrfs data profile from `btrfs filesystem df` ("Data, single: ..." / "Data, RAID1: ...")
loc_btrfs_profile() { # $1=mountpoint
  btrfs filesystem df "$1" 2>/dev/null | sed -n 's/^Data[^,]*, \([^:]*\):.*/\1/p' | head -n1 | tr 'A-Z' 'a-z'
}

# zpool layout: "mirror", "raidz1", "2x mirror", "single disk", "3 disks (stripe)"
loc_zfs_layout() { # $1=pool
  zpool status -LP "$1" 2>/dev/null | awk '
    { gsub(/\t/, " ") }
    /^ *NAME +STATE/ { go = 1; next }
    go && !base && NF { base = match($0, /[^ ]/); next }
    go && base && NF {
      i = match($0, /[^ ]/)
      if (i == base + 2) {
        if ($1 ~ /^(mirror|raidz[0-9]?|draid[0-9a-z:]*)-[0-9]+$/) { t = $1; sub(/-[0-9]+$/, "", t); c[t]++ }
        else if ($1 ~ /^\//) disks++
      }
    }
    END {
      out = ""
      for (t in c) out = out (out ? ", " : "") (c[t] > 1 ? c[t] "x " : "") t
      if (!out && disks == 1) out = "single disk"
      else if (!out && disks > 1) out = disks " disks (stripe)"
      print out
    }'
}

# Verdict and reason for one location. Sets VERDICT and REASON. Every reason says why and gives an example.
loc_verdict() { # $1=path $2=kind $3=fs $4=media $5=btrfs data profile $6=device count
  local path=$1 kind=$2 fs=$3 media=$4 prof=$5 ndev=$6 ex
  ex="$path/.swap"
  case $kind in
    user)
      VERDICT="not possible"; REASON="FUSE overlay (shfs), not a block filesystem: the kernel refuses a swapfile there (ex. /mnt/user/system/swap). Use the pool path instead, e.g. /mnt/cache/.swap"; return ;;
    boot)
      VERDICT="not possible"; REASON="FAT on the USB stick has no swapfile support and swap writes would wear the flash (ex. /boot/swap). Use a pool or an unassigned SSD instead"; return ;;
    remote)
      VERDICT="not possible"; REASON="network share: no fixed block mapping, the kernel refuses a swapfile (ex. /mnt/remotes/NAS_share). Use a local disk instead"; return ;;
  esac
  case $fs in
    zfs) VERDICT="not possible"; REASON="ZFS cannot hold a swapfile (ex. a file in /mnt/tank). Set Filesystem to zfs (zvol) below instead, and read the deadlock warning there"; return ;;
    xfs|ext4|btrfs) ;;
    *) VERDICT="not possible"; REASON="$fs does not support swapfiles; only xfs, ext4 and btrfs do (ex. a UD disk formatted exfat or ntfs)"; return ;;
  esac
  if [ "$fs" = btrfs ] && [ "${ndev:-1}" -gt 1 ]; then
    if [ "$prof" = single ]; then
      VERDICT="discouraged"; REASON="btrfs with $ndev devices, data profile single: works only if all swap extents happen to sit on one device, which cannot be controlled (ex. a pool that grew from one disk to two; kernel: 'swapfile must be on one device')"
    else
      VERDICT="not possible"; REASON="btrfs with $ndev devices, data profile ${prof:-unknown}: the kernel refuses it ('swapfile must have single data profile'), e.g. a RAID1 cache pool. Use a single-device pool"
    fi
    return
  fi
  if [ "$kind" = array ]; then
    VERDICT="discouraged"; REASON="array disk: every swap write goes through the parity write path and the disk has to spin up (ex. $ex). Use a pool or an unassigned SSD instead"
    return
  fi
  case $media in
    NVMe|SSD|NVMe+SSD)
      VERDICT="recommended"
      REASON="$media on $fs: fast, no parity writes, no spin-up (ex. $ex)"
      [ "$fs" = btrfs ] && REASON="$media on single-device btrfs: fast, no parity writes; the plugin sets nocow itself (ex. $ex)" ;;
    HDD)
      VERDICT="possible"; REASON="HDD only: works, but slow and the disk stays spun up while swap is in use (ex. $ex). Prefer an SSD or NVMe" ;;
    *)
      VERDICT="possible"; REASON="$fs, but the media type could not be detected ($media): check the drive type before relying on it (ex. $ex)" ;;
  esac
}

# findmnt in key="value" form (so empty fields stay in place); SWAP_MOUNTS_FILE replaces it in tests
loc_mounts() {
  if [ -n "$SWAP_MOUNTS_FILE" ]; then cat "$SWAP_MOUNTS_FILE"; else
    findmnt -Pbn -o TARGET,SOURCE,FSTYPE,UUID,AVAIL 2>/dev/null
  fi
}

locations() {
  local re='^TARGET="([^"]*)" SOURCE="([^"]*)" FSTYPE="([^"]*)" UUID="([^"]*)" AVAIL="([^"]*)"'
  local line t src fs uuid avail kind members media prof ndev layout row
  local pool=() ud=() array=() other=()
  local -A seen
  while IFS= read -r line; do
    [[ $line =~ $re ]] || continue
    t=${BASH_REMATCH[1]}; src=${BASH_REMATCH[2]}; fs=${BASH_REMATCH[3]}; uuid=${BASH_REMATCH[4]}; avail=${BASH_REMATCH[5]}
    [ -n "${seen[$t]:-}" ] && continue
    case $t in
      /mnt/user) kind=user ;;
      /boot) kind=boot ;;
      /mnt/disk[0-9]*) [[ $t =~ ^/mnt/disk[0-9]+$ ]] || continue; kind=array ;;
      /mnt/disks/*) [[ $t =~ ^/mnt/disks/[^/]+$ ]] || continue; kind=ud ;;
      /mnt/remotes/*|/mnt/rootshare/*) [[ $t =~ ^/mnt/(remotes|rootshare)/[^/]+$ ]] || continue; kind=remote ;;
      /mnt/user0|/mnt/disks|/mnt/remotes|/mnt/rootshare|/mnt/addons) continue ;;
      /mnt/*) [[ $t =~ ^/mnt/[^/]+$ ]] || continue; kind=pool ;;
      *) continue ;;
    esac
    seen[$t]=1
    media=-; prof=; ndev=1; layout=
    case $kind in pool|ud|array)
      members=$(loc_members "$src" "$fs" "$uuid")
      # shellcheck disable=SC2086
      media=$(loc_media $members); [ -n "$media" ] || media=unknown
      ndev=$(grep -c . <<<"$members")
      case $fs in
        btrfs) prof=$(loc_btrfs_profile "$t"); layout="${prof:-?}, $ndev device"; [ "$ndev" -ne 1 ] && layout+=s ;;
        zfs) layout=$(loc_zfs_layout "${src%%/*}") ;;
      esac ;;
    esac
    loc_verdict "$t" "$kind" "$fs" "$media" "$prof" "$ndev"
    row=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$t" "$kind" "$media" "$fs" "${layout:--}" "$(( ${avail:-0} / 1073741824 ))" "$VERDICT" "$REASON")
    case $kind in pool) pool+=("$row") ;; ud) ud+=("$row") ;; array) array+=("$row") ;; *) other+=("$row") ;; esac
  done < <(loc_mounts)
  # pools first, then unassigned devices, array disks, and last the locations that cannot work
  for row in pool ud array other; do
    local -n grp=$row
    [ "${#grp[@]}" -gt 0 ] && printf '%s\n' "${grp[@]}" | sort -V
  done
  return 0
}
