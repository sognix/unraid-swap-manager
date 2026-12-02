<?PHP
// Docker swap notice: containers with a memory limit but unlimited swap (they can fill all of the swap).
// Computed when the settings page or the dashboard loads, never by the sampler. The result is
// kept for 30 seconds so a page reload does not run the docker CLI again.
//
// dockerd checks for swap limit support in its own cgroup, and a dockerd in the root cgroup never has
// memory.swap.max there, so `docker info` says "No swap limit support" and every container with a
// memory limit gets unlimited swap (MemorySwap -1), whatever --memory-swap says:
// https://github.com/moby/moby/issues/51480

require_once __DIR__.'/sparkline.php';   // swap_manager_usage()

function swap_manager_human(int $bytes): string {
  if ($bytes >= 1073741824) return round($bytes / 1073741824, 1).' GB';
  if ($bytes >= 1048576)    return round($bytes / 1048576).' MB';
  return round($bytes / 1024).' kB';
}

// null: nothing to show (Docker stopped, no swap, or no affected container).
// Otherwise ['warning' => bool, 'containers' => [['name', 'limit' (bytes), 'swap' (bytes or null)], ...]]
//
// A running container is affected when swap is active, its memory.max is a number (it has a memory limit) and its
// memory.swap.max is "max" (unlimited swap). This is read from the container's cgroup, not from docker inspect or
// docker info, so it stays true after dockerd has been fixed (#2865) for containers that were created before:
// they keep MemorySwap -1 until they are recreated. `docker info` is asked only to choose the explanation text:
// 'warning' is true when dockerd says "No swap limit support".
// The cgroup files are the cgroup v2 layout (/sys/fs/cgroup/docker/<id>/memory.max); on cgroup v1 (booted with
// unraidcgroup1) they do not exist, so no container is ever affected and nothing is shown.
function swap_manager_docker_notice(): ?array {
  $cache = '/var/lib/swap-manager/docker-notice.json';
  $pid = (int)trim((string)@file_get_contents('/var/run/dockerd.pid'));
  if ($pid <= 0 || !is_dir("/proc/$pid")) return null;   // Docker is not running: no docker call at all
  if (@filemtime($cache) > time() - 30) {
    $c = json_decode((string)@file_get_contents($cache), true);
    if (is_array($c) && array_key_exists('notice', $c)) return $c['notice'];
  }
  $notice = null;
  [, $total] = swap_manager_usage();                      // swap active: SwapTotal > 0 (sparkline.php)
  if ($total > 0) {
    $list = [];
    $out = shell_exec('timeout 5 docker ps --no-trunc --format '.escapeshellarg('{{.ID}}|{{.Names}}').' 2>/dev/null');
    foreach (explode("\n", trim((string)$out)) as $l) {
      $f = explode('|', $l);
      if (count($f) != 2 || !preg_match('/^[0-9a-f]{64}$/', $f[0])) continue;
      $d = "/sys/fs/cgroup/docker/{$f[0]}";
      $max  = trim((string)@file_get_contents("$d/memory.max"));
      $smax = trim((string)@file_get_contents("$d/memory.swap.max"));
      if (!ctype_digit($max) || $smax !== 'max') continue;
      $s = @file_get_contents("$d/memory.swap.current");
      $list[] = ['name' => $f[1], 'limit' => (int)$max, 'swap' => $s === false ? null : (int)trim($s)];
    }
    if ($list) {
      $info = shell_exec('timeout 5 docker info --format '.escapeshellarg('{{json .Warnings}}').' 2>/dev/null');
      $warn = json_decode((string)$info, true);
      $notice = ['warning' => is_array($warn) && (bool)preg_grep('/No swap limit support/i', $warn), 'containers' => $list];
    }
  }
  @mkdir(dirname($cache), 0755, true);
  @file_put_contents($cache, json_encode(['notice' => $notice]));
  return $notice;
}

// The notice for the settings page (empty string when there is nothing to show)
function swap_manager_docker_notice_html(): string {
  $n = swap_manager_docker_notice();
  if ($n === null) return '';
  $e = fn($s) => htmlspecialchars((string)$s, ENT_QUOTES);
  $html = '<div id="swapdocker" style="border:1px solid #e67e22; padding:8px 12px; margin:12px 0;">'
        . '<strong>&#9888; '._('Containers with a memory limit can use all of the swap').'</strong>';
  if ($n['warning'])
    $html .= '<p style="margin:6px 0">'._('Docker can\'t apply swap limits here (it reports "No swap limit support", dockerd runs in the root cgroup), so a container started with a memory limit can still fill the whole swap, and --memory-swap is ignored (ex. --memory=2g can use all of the swap).').' '
           . '<a href="https://github.com/moby/moby/issues/51480" target="_blank" rel="noopener">moby/moby#51480</a></p>';
  else
    $html .= '<p style="margin:6px 0">'._('These containers were created before swap limits worked, or with --memory-swap -1: recreate a container (Apply in its template) to get Docker\'s default, or add --memory-swap if -1 was intended (ex. --memory=2g --memory-swap=2g keeps it out of swap).').'</p>';
  $html .= '<table style="width:auto"><thead><tr><th>'._('Container').'</th><th>'._('Memory limit').'</th><th>'._('Swap in use now').'</th></tr></thead><tbody>';
  foreach ($n['containers'] as $c)
    $html .= '<tr><td>'.$e($c['name']).'</td><td>'.swap_manager_human($c['limit']).'</td><td>'.($c['swap'] === null ? '-' : swap_manager_human($c['swap'])).'</td></tr>';
  return $html.'</tbody></table>'
    . '<p style="margin:6px 0; opacity:0.85"><a href="https://docs.docker.com/engine/containers/resource_constraints/#--memory-swap-details" target="_blank" rel="noopener">'._('Docker: --memory-swap details').'</a></p>'
    . '</div>';
}
