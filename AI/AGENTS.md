# Swap Manager — notes for AI agents

Read this before changing code. `README.md` is the user documentation; this file is about how the
code works, why it is built this way, and how the maintainer wants changes made.

## What it is

An Unraid plugin (Unraid 6.12+, developed against 7.x) that creates and manages one swapfile (xfs, ext4,
btrfs) or one ZFS zvol from the webGUI, follows the array lifecycle (on after array start, off before
array stop), records a usage history, and shows which Docker containers use swap.

## Layout

```
swap-manager.plg              installer manifest; downloads files/ from the git tag of its version
tools/update-sha256.sh        release helper: writes <SHA256> child elements into the plg
files/default.cfg             default settings (user cfg overrides: /boot/config/plugins/swap-manager/swap-manager.cfg)
files/SwapManager.page        settings page (Settings -> User Utilities)
files/SwapManagerDash.page    dashboard tile
files/include/exec.php        AJAX endpoint (POST only)
files/include/sparkline.php   usage, ring, cfg/threshold helpers, history data
files/include/docker.php      containers table data + Docker notice
files/include/history.js      history graph (settings page and dashboard)
files/scripts/swapctl.sh      CLI entry point: sources lib/*, dispatches commands
files/scripts/sampler.sh      history sampler (background loop, only when history=yes)
files/scripts/lib/utils.sh    cfg, validation (load), location rules, state checks, lock
files/scripts/lib/swapon.sh   create, delete, on, autostart
files/scripts/lib/swapoff.sh  off, autostop, abort_create
files/scripts/lib/locations.sh Path field: suggestions (locations) and the note (check_location)
files/event/*                 emhttpd event hooks (call swapctl.sh)
```

Runtime: the plg copies everything to `/usr/local/emhttp/plugins/swap-manager/` (RAM) from a cache on the
flash drive (`/boot/config/plugins/swap-manager/<version>/`), so a boot works without network.
State in RAM, `/var/lib/swap-manager/`: `active` (device enabled by the plugin), `manual_off` (autostart
paused until Enable or reboot), `pending` (exec.php started an action), `create.pid`, `lock`,
`sampler.pid`/`sampler.lock`, `history` ("epoch used_kb total_kb"), `docker-notice.json` (30 s cache).
Log: `/var/log/swap-manager.log` (rotated at 1 MB by `rotate_log`, no logrotate/cron).

## swapctl.sh commands

`status`, `state` (busy/swap/file for the buttons), `recorded`, `create`, `on`, `off`, `delete`,
`autostart [final]`, `autostop`, `history` (start/stop sampler), `locations` (TSV for the Path
suggestions), `check <path> <bind_mode>` (verdict TAB reason for the Path note), `selftest`.
create/on/delete/off take the lock; their EXIT trap removes `pending` and `docker-notice.json`.

## exec.php actions

`status`, `state`, `ring`, `history`, `history_settings`, `swappiness`, `priority`, `check`,
`containers`, and `create`/`on`/`off`/`delete` (started detached with setsid; the page polls `state`).
`swap_cfg_write()` merges keys into the cfg: `/update.php` rewrites the whole file from POST, so writers
must keep the other keys.

## Settings and validation

- Form fields named `#...` are ignored by `/update.php`: Apply/Default of the top form never touch the
  swap settings. Swap settings are written only by exec.php (Create writes size/location/name/fs/zpool/
  bind_mode; swappiness, priority and history have their own Save buttons).
- Trust boundary: the cfg can contain anything. `load()` in utils.sh validates every value strictly and
  `die`s; validate the same way in exec.php before writing.
- `priority` is the priority of the plugin's own swapfile (`swapon -p`). It does not detect or touch zram
  or any other swap; it only matters when more than one swap is active.

## Location rules (important)

Two levels, on purpose:

1. `location_check()` (utils.sh) runs in `load()`, i.e. for EVERY action: filesystem must be xfs/ext4/
   btrfs; loop binding only on btrfs; btrfs direct binding needs the `single` data profile AND one device
   (kernel `btrfs_swap_activate()`: "swapfile must have single data profile", "swapfile must be on one
   device"; btrfs spreads data over devices in 1 GiB chunks, so multi-device practically always fails);
   array disk (`/mnt/diskN`) = discouraged (warning only).
2. `location_unsafe()` / `location_new_check()` run only in `create()`: share folders and `/mnt/user`.
   Existing swapfiles there keep working (Enable/autostart still run `mover_check`), and `status` prints
   `location_note()`. Never move such a rule into `load()`: after an update, autostart and Enable of
   existing installs would fail. Rule of thumb: new restrictions apply to new swapfiles only.

Facts these rules rely on (verified on Unraid 7.3):
- The mover (`/usr/local/sbin/mover`) only moves `/mnt/<pool>/<share>` and `/mnt/diskN/<share>` for shares
  that have `/boot/config/shares/<share>.cfg`, plus share folders on a disk being emptied (glob `*`, so no
  hidden dirs). A hidden top-level folder such as `/mnt/cache/.swap` is never moved. That is why it is the
  default and the suggestion. Every visible top-level dir of a pool/disk is a share, with or without cfg.
- `/mnt/user/<share>` can be a symlink to a pool (exclusive share); `findmnt -T` follows it, so a pure
  filesystem check lets it through. Hence the explicit path rule.
- `/mnt/disk<N>` is always an array disk: pool names are validated with `^[a-z]([a-z0-9~._-]*[a-z_-])*$`
  (no trailing digit) and `disk`, `disk0`-`disk31`, `disks`, ... are in `reservedNames` (var.ini).
- `/mnt/disks/<name>` is Unassigned Devices (no mover); `/mnt/remotes`, `/mnt/rootshare`, `/mnt/addons`,
  `/mnt/RecycleBin` hold no shares. `share_of()` excludes them; keep that list in sync when touching it.

The Path note and suggestions (`check_location`, `locations` in locations.sh) use exactly these
functions, plus the media type (`loc_media`, `loc_rate`): page and Create must never disagree. Do not
write a second implementation of a check for the UI.

## Array lifecycle (event hooks)

Plugins run in alphabetical order and emhttpd waits for each hook.
- `disks_mounted`: autostart. Unassigned Devices mounts its disks later in the same event
  ("unassigned.devices" sorts after "swap-manager"), so `started` runs autostart again (`final` reports a
  missing swapfile).
- autostart reads the autostart setting before `load()`: with `no` it returns at once, so a location that
  `load()` refuses is no failure there. With `yes`, a refusal by `load()` is reported by the `final` call
  only, as one alert that carries the reason.
- `stopping_svcs`: autostop (Docker/VMs already stopped, before UD unmounts). `unmounting_disks`: autostop
  again as a safety net. autostop never calls `load()` (a broken cfg must not break the array stop),
  waits for the lock, and aborts a running create.
- One-shot design: no polling, no self-healing; failures notify the user.

## Docker

- Unraid's `rc.docker` starts dockerd in the root cgroup, so Docker reports "No swap limit support" and
  stores MemorySwap -1: every container with a memory limit gets unlimited swap (moby/moby#51480,
  proposed fix unraid/webgui#2865). Containers created before a fix keep it until recreated.
- `swap_manager_docker_containers()` reads each running container's cgroup v2 files
  (`/sys/fs/cgroup/docker/<id>/memory.*`); memory = `memory.current - inactive_file` (same as
  `docker stats`). Not cached: the table fetches it again on Refresh and on every sort.
- `swap_manager_docker_notice()` = the containers with a limit but `memory.swap.max = max`, plus
  `docker info` only to choose the text. Cached 30 s; swapctl clears the cache after create/on/off/delete.
  Nothing runs in the sampler or in the background.
- cgroup v1 (unraidcgroup1): no table, no notice.

## Settings page (webGUI) pitfalls

- The page is Markdown: `_(Label)_:` + `: value` builds a two-column definition list; `> ...` after it is
  the help text that opens when the label is clicked. Raw HTML blocks break out of that grid (full width).
- Unraid's CSS gives table cells a fixed height and `white-space: nowrap`. Use the webGUI's own markup:
  `<div class="TableContainer"><table class="unraid">` with `<thead><tr><td>` headers; add `legacy` for
  automatic column widths/row heights when cells must wrap.
- Every `<a href>` that is not `#`, `javascript:` or starting with `/` triggers the "External Link"
  dialog. For in-page jumps use `href="#"` + onclick (or class `localURL`).
- jQuery and `swal` are available; `_('...')` / `_(...)_` are the translation hooks; UI text is English.

## How the maintainer wants changes

- UI and code comments in English; "e.g." (not "ex."); decimal point (e.g. "0.80 GB").
- One feature per PR. No code duplication: extend the existing function or check instead of adding a
  second one next to it.
- No background jobs (cron, polling loops) without asking.
- Never break existing installations with an update (see "Location rules").
- Version, `CHANGES` and the SHA256 pins in `swap-manager.plg` are done by the maintainer at release time:
  do not change them and do not raise them in reviews.
- Do not create branches, commit or push without the maintainer's OK. Say beforehand what you are about
  to do in git.
- Explain things plainly; the maintainer decides product questions (ask, give a recommendation).

## Testing

- Test on a real Unraid system (a VM without an array is enough for most things): copy `files/` over
  `/usr/local/emhttp/plugins/swap-manager/` (e.g. `git archive <branch> files | ssh root@<host> tar -x ...`,
  keep a backup of the installed files), then run swapctl.sh commands, call PHP functions with `php -r`
  (define `_()` yourself), or include exec.php with a prepared `$_POST`. Everything outside `/boot` is in
  RAM: a reboot restores the installed version.
- Without an array, Docker can be started by hand like `rc.docker` does: `DOCKER_RAMDISK=true` (otherwise
  `pivot_root` fails on the RAM rootfs), `-p /var/run/dockerd.pid` (the plugin detects Docker by it) and a
  `--data-root` on a mounted disk. Started from an SSH session dockerd lands in that session's cgroup and
  swap limits work; for Unraid's stock behaviour move the shell to the root cgroup first
  (`echo $$ > /sys/fs/cgroup/cgroup.procs`).
- Checks before handing over: `bash -n` / shellcheck on scripts, `php -l` on PHP, and for the page script:
  extract the `<script>` block, replace `<?=...?>` with a literal, `node --check` it.
- The webGUI itself cannot be opened by an agent (no login): ask the maintainer for a screenshot.

## Release (maintainer)

1. Merge/change files. 2. `tools/update-sha256.sh`. 3. Bump version in the plg, add CHANGES: newest
entry on top, right below `<CHANGES>` (Community Applications and the plugin manager show it in file
order); write `&lt;SHA256&gt;`, not `<SHA256>`. 4. Commit, push and immediately tag exactly that version: Unraid offers
the update as soon as the new version is on main and downloads the files from the tag.

Watch out: the plg is loaded from main, the files from the tag of its version (`&raw;` =
`.../&version;/files`). A change on main that adds or renames a file in the plg (or changes a hash) without
a new version and tag breaks every new install (404 or "bad file SHA256") until the next release. Changes
under `files/` alone are harmless until then (the old tag still has the old files and hashes). So: after
merging a PR that touches the plg's file list, release soon, or keep such plg changes for the release.
