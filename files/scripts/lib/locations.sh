# locations.sh — candidate swapfile locations for the settings page list (sourced, not executed)
# Prints one line per mounted location, tab separated:
#   path  kind  media  fs  layout  free_gb  verdict  reason
# kind: pool | ud | array | user | boot | remote. verdict: recommended | possible | discouraged | not possible.
# The verdict comes from location_check() in utils.sh, the same check Create runs in load(), so the
# list and Create cannot disagree. This file only adds what the list shows: the media type, which
# splits "ok" into recommended (NVMe/SSD) and possible (HDD), the layout and the free space.

# disks.ini: the device behind array disk N ("device" in the ["diskN"] section, e.g. sdb)
loc_md_disk() { # $1=N
  WANT="[\"disk$1\"]" awk '$0==ENVIRON["WANT"] {f=1; next} /^\[/ {f=0} f && /^device=/ {gsub(/"/, ""); sub(/^device=/, ""); print; exit}' /var/local/emhttp/disks.ini 2>/dev/null
}

# Whole disk(s) behind a kernel device name: a partition -> its disk, md<N>/md<N>p1 -> the array
# disk's device (/dev/mdXp1 is array disk X), dm-* (encrypted) -> its slaves. Prints "?" when unknown.
loc_base() { # $1=sdb1 | nvme0n1p1 | md1p1 | dm-0 | loop3
  local n=${1#/dev/} p d
  if [[ $n == dm-* ]]; then
    [ -d "/sys/class/block/$n/slaves" ] || { echo "?"; return; }
    for p in "/sys/class/block/$n/slaves/"*; do [ -e "$p" ] && loc_base "${p##*/}"; done
    return
  fi
  if [[ $n =~ ^md([0-9]+)(p[0-9]+)?$ ]]; then
    d=$(loc_md_disk "${BASH_REMATCH[1]}")
    if [ -n "$d" ]; then loc_base "$d"; else echo "?"; fi
    return
  fi
  if [ -e "/sys/class/block/$n/partition" ]; then
    p=$(readlink -f "/sys/class/block/$n")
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
    *) r=$(cat "/sys/block/$1/queue/rotational" 2>/dev/null)
       case $r in 0) echo SSD ;; 1) echo HDD ;; *) echo unknown ;; esac ;;
  esac
}

# Member devices of the filesystem (kernel names): btrfs = all devices of the pool (sysfs),
# zfs = the leaf devices of the zpool, anything else = the one source device
loc_members() { # $1=source $2=fstype $3=uuid
  local m src=${1%%\[*}
  case $2 in
    btrfs)
      if [ -n "$3" ] && [ -d "/sys/fs/btrfs/$3/devices" ]; then
        for m in "/sys/fs/btrfs/$3/devices/"*; do [ -e "$m" ] && echo "${m##*/}"; done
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

locations() {
  local re='^TARGET="([^"]*)" SOURCE="([^"]*)" FSTYPE="([^"]*)" UUID="([^"]*)" AVAIL="([^"]*)"'
  local line t src fs uuid avail kind members media layout row
  local pool=() ud=() array=() other=()
  local bind; bind=$(cfg bind_mode)   # the saved Binding, as Create uses it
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
    media=-; layout=
    case $kind in pool|ud|array)
      members=$(loc_members "$src" "$fs" "$uuid")
      # shellcheck disable=SC2086
      media=$(loc_media $members); [ -n "$media" ] || media=unknown
      [ "$fs" = zfs ] && layout=$(loc_zfs_layout "${src%%/*}") ;;
    esac
    location_check "$t" "$bind"
    [ -n "$BTRFS_DEVICES" ] && layout="${BTRFS_PROFILES:-?}, $BTRFS_DEVICES device" && [ "$BTRFS_DEVICES" -ne 1 ] && layout+=s
    if [ "$VERDICT" = ok ]; then
      case $media in
        NVMe|SSD|NVMe+SSD) VERDICT=recommended REASON="$media on $fs: fast, no parity writes, no spin-up (e.g. $t/.swap)" ;;
        HDD) VERDICT=possible REASON="HDD only: works, but slow and the disk stays spun up while swap is in use (e.g. $t/.swap). Prefer an SSD or NVMe" ;;
        *) VERDICT=possible REASON="$fs, but the media type could not be detected ($media): check the drive type before relying on it (e.g. $t/.swap)" ;;
      esac
    fi
    row=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$t" "$kind" "$media" "$fs" "${layout:--}" "$(awk -v a="${avail:-0}" 'BEGIN { printf "%.2f", a / 1073741824 }')" "$VERDICT" "$REASON")
    case $kind in pool) pool+=("$row") ;; ud) ud+=("$row") ;; array) array+=("$row") ;; *) other+=("$row") ;; esac
  done < <(findmnt -Pbn -o TARGET,SOURCE,FSTYPE,UUID,AVAIL)   # key="value" form: empty fields stay in place
  # pools first, then unassigned devices, array disks, and last the locations that cannot work
  for row in pool ud array other; do
    local -n grp=$row
    [ "${#grp[@]}" -gt 0 ] && printf '%s\n' "${grp[@]}" | sort -V
  done
  return 0
}
