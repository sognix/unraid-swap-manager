# locations.sh — the Path field on the settings page (sourced, not executed)
# locations: the suggestions of the Path field, one line per mounted location, tab separated:
#   path  kind  media  fs  layout  free_gb  verdict  reason
# kind: pool | ud | array | user | boot | remote. verdict: recommended | possible | discouraged | not possible.
# check_location: the verdict for the path typed into the field, shown next to it.
# Both use the checks Create runs (location_check and location_unsafe in utils.sh), so the page and Create
# cannot disagree. This file only adds the media type, which splits "ok" into recommended (NVMe/SSD) and
# possible (HDD), the layout and the free space.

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

# "ok" from location_check, split by the media type: sets VERDICT and REASON
loc_rate() { # $1=media $2=fs
  case $1 in
    NVMe|SSD|NVMe+SSD) VERDICT=recommended REASON="$1 on $2: fast, no parity writes, no spin-up" ;;
    HDD) VERDICT=possible REASON="HDD: works, but slow, and the disk stays spun up while swap is in use. Prefer an SSD or NVMe" ;;
    *) VERDICT=possible REASON="$2, but the media type could not be detected ($1): check the drive type before relying on it" ;;
  esac
}

# Verdict for one path, the one typed into the Path field: the same rules as Create, i.e. what
# location_new_check() and load() would refuse, then the media type. Prints "verdict<TAB>reason".
check_location() { # $1=path $2=bind_mode (direct|loop), the Binding selected on the page
  local p why src media
  p=$(printf '%s' "$1" | sed -e 's/[[:space:]]*$//' -e 's|/*$||')   # as load() tolerates them
  if ! valid_location "$p"; then
    printf 'not possible\t%s\n' "path: absolute path of A-Z a-z 0-9 _ . - segments only, no '..'"; return 0
  fi
  if why=$(LOCATION=$p location_unsafe); then
    printf 'not possible\t%s\n' "$why. Use a hidden folder that is no share, e.g. /mnt/$(location_pool "$p")/.swap"; return 0
  fi
  location_check "$p" "$2"
  if [ "$VERDICT" = ok ]; then
    src=$(fs_of "$p" SOURCE)
    # shellcheck disable=SC2046
    media=$(loc_media $(loc_members "$src" "$FS" "$(fs_of "$p" UUID)")); [ -n "$media" ] || media=unknown
    loc_rate "$media" "$FS"
  fi
  printf '%s\t%s\n' "$VERDICT" "$REASON"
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
    [ "$VERDICT" = ok ] && loc_rate "$media" "$fs"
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
