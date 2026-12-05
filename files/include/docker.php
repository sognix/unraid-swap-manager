<?PHP
// Docker: the containers table on the settings page (memory and swap per running container) and the notice
// for containers with a memory limit but unlimited swap (they can fill all of the swap).
// Computed when the settings page or the dashboard loads, never by the sampler. The notice is kept for
// 30 seconds so a page reload does not run the docker CLI again; swapctl.sh deletes that cache when
// create/on/off/delete is done. The table is read fresh each time (Refresh and sorting fetch it again).
//
// dockerd checks for swap limit support in its own cgroup, and a dockerd in the root cgroup never has
// memory.swap.max there, so `docker info` says "No swap limit support" and every container with a
// memory limit gets unlimited swap (MemorySwap -1), whatever --memory-swap says:
// https://github.com/moby/moby/issues/51480

require_once __DIR__.'/sparkline.php';   // swap_manager_usage()

// All running containers with their memory and swap, read from each container's cgroup. Not cached:
// the containers table on the settings page calls it on load, on Refresh and on every sort.
// null when there is nothing to show: Docker not running, no swap active, or cgroup v1 (booted with
// unraidcgroup1: no memory.swap.* files, so no swap per container).
// Per container: 'name', 'limit' (memory limit in bytes, null without one), 'mem' (bytes in use, as
// `docker stats` shows it: memory.current minus inactive_file), 'swap' (bytes in swap) and 'unlimited'
// (true when it has a memory limit but memory.swap.max is "max": it can fill all of the swap).
// Values are null when the cgroup file cannot be read.
function swap_manager_docker_containers(): ?array {
  $pid = (int)trim((string)@file_get_contents('/var/run/dockerd.pid'));
  if ($pid <= 0 || !is_dir("/proc/$pid")) return null;   // Docker is not running: no docker call at all
  [, $total] = swap_manager_usage();                      // swap active: SwapTotal > 0 (sparkline.php)
  if ($total <= 0 || !is_file('/sys/fs/cgroup/cgroup.controllers')) return null;
  $num = fn($v) => ctype_digit($v = trim((string)$v)) ? (int)$v : null;
  $list = [];
  $out = shell_exec('timeout 5 docker ps --no-trunc --format '.escapeshellarg('{{.ID}}|{{.Names}}').' 2>/dev/null');
  foreach (explode("\n", trim((string)$out)) as $l) {
    $f = explode('|', $l);
    if (count($f) != 2 || !preg_match('/^[0-9a-f]{64}$/', $f[0])) continue;
    $d = "/sys/fs/cgroup/docker/{$f[0]}";
    $limit = $num(@file_get_contents("$d/memory.max"));       // "max" without a limit -> null
    $mem = $num(@file_get_contents("$d/memory.current"));
    if ($mem !== null && preg_match('/^inactive_file (\d+)$/m', (string)@file_get_contents("$d/memory.stat"), $m))
      $mem = max($mem - (int)$m[1], 0);
    $list[] = ['name' => $f[1], 'limit' => $limit, 'mem' => $mem, 'swap' => $num(@file_get_contents("$d/memory.swap.current")),
               'unlimited' => $limit !== null && trim((string)@file_get_contents("$d/memory.swap.max")) === 'max'];
  }
  return $list;
}

// The notice: null when there is nothing to show (Docker stopped, no swap, or no affected container).
// Otherwise ['warning' => bool, 'containers' => [the entries of swap_manager_docker_containers() with 'unlimited']]
//
// A running container is affected when swap is active, its memory.max is a number (it has a memory limit) and its
// memory.swap.max is "max" (unlimited swap). This is read from the container's cgroup, not from docker inspect or
// docker info, so it stays true after dockerd has been fixed (#2865) for containers that were created before:
// they keep MemorySwap -1 until they are recreated. `docker info` is asked only to choose the explanation text:
// 'warning' is true when dockerd says "No swap limit support".
// $containers: the result of swap_manager_docker_containers() when the caller has it already (one docker call less).
function swap_manager_docker_notice(?array $containers = null): ?array {
  $cache = '/var/lib/swap-manager/docker-notice.json';
  $pid = (int)trim((string)@file_get_contents('/var/run/dockerd.pid'));
  if ($pid <= 0 || !is_dir("/proc/$pid")) return null;   // Docker is not running: no docker call at all
  if (@filemtime($cache) > time() - 30) {
    $c = json_decode((string)@file_get_contents($cache), true);
    if (is_array($c) && array_key_exists('notice', $c)) return $c['notice'];
  }
  $notice = null;
  $list = array_values(array_filter($containers ?? swap_manager_docker_containers() ?? [], fn($c) => $c['unlimited']));
  if ($list) {
    $info = shell_exec('timeout 5 docker info --format '.escapeshellarg('{{json .Warnings}}').' 2>/dev/null');
    $warn = json_decode((string)$info, true);
    $notice = ['warning' => is_array($warn) && (bool)preg_grep('/No swap limit support/i', $warn), 'containers' => $list];
  }
  @mkdir(dirname($cache), 0755, true);
  @file_put_contents($cache, json_encode(['notice' => $notice]));
  return $notice;
}

// The notice for the settings page (empty string when there is nothing to show). The containers themselves
// are in the containers table further down: "Show containers" jumps there and puts the affected ones first.
function swap_manager_docker_notice_html(?array $containers = null): string {
  $n = swap_manager_docker_notice($containers);
  if ($n === null) return '';
  $html = '<div id="swapdocker" style="border:1px solid #e67e22; padding:8px 12px; margin:12px 0;">'
        . '<strong>&#9888; '._('Containers with a memory limit can use all of the swap').'</strong>';
  if ($n['warning'])
    $html .= '<p style="margin:6px 0">'._('Docker can\'t apply swap limits here (it reports "No swap limit support", dockerd runs in the root cgroup), so a container started with a memory limit can still fill the whole swap, and --memory-swap is ignored (e.g. --memory=2g can use all of the swap).').' '
           . '<a href="https://github.com/moby/moby/issues/51480" target="_blank" rel="noopener">moby/moby#51480</a></p>';
  else
    $html .= '<p style="margin:6px 0">'._('These containers were created before swap limits worked, or with --memory-swap -1: recreate a container (Apply in its template) to get Docker\'s default, or add --memory-swap if -1 was intended (e.g. --memory=2g --memory-swap=2g keeps it out of swap).').'</p>';
  return $html
    . '<p style="margin:6px 0"><a href="#" onclick="swapContainersShowWarn(); return false;">&#9888; '.sprintf(_('Show containers (%d)'), count($n['containers'])).'</a>'
    . ' &nbsp; <a href="https://docs.docker.com/engine/containers/resource_constraints/#--memory-swap-details" target="_blank" rel="noopener" style="opacity:0.85">'._('Docker: --memory-swap details').'</a></p>'
    . '</div>';
}
