# Grafana's native dashboard model. Keep queries here and effective-request rules in monitoring.nix.
# Panels are listed as rows in reading order; positions and ids are computed from that order.
let
  datasource = { type = "prometheus"; uid = "prometheus"; };
  target = expr: legend: { inherit expr; legendFormat = legend; refId = "A"; };
  # description: the hover text of the panel's ⓘ icon (Markdown).
  panel = { title, type, w, h, description, unit ? "short", custom ? { }, targets ? [ ], options ? { }, transformations ? [ ] }: {
    inherit title description type w h targets options transformations datasource;
    fieldConfig = {
      defaults = { inherit unit custom; color.mode = "palette-classic"; };
      overrides = [ ];
    };
  };
  stat = { title, description, expr, unit ? "short" }: panel {
    inherit title description unit;
    type = "stat"; w = 4; h = 4;
    targets = [ (target expr "") ];
    options = { colorMode = "value"; graphMode = "area"; reduceOptions = { calcs = [ "lastNotNull" ]; values = false; }; };
  };
  series = { title, description, unit, targets, w ? 12, h ? 8 }: panel {
    inherit title description unit targets w h;
    type = "timeseries";
    options = {
      legend = { displayMode = "list"; placement = "bottom"; calcs = [ "lastNotNull" ]; };
      tooltip.mode = "multi";
    };
  };
  table = { title, description, expr, unit ? "short" }: panel {
    inherit title description unit;
    type = "table"; w = 12; h = 8;
    # Grafana's default 150 px minimum pushes a fourth column out of a half-width panel.
    custom.minWidth = 60;
    targets = [ ((target expr "") // { instant = true; format = "table"; }) ];
    options = { showHeader = true; cellHeight = "sm"; };
    transformations = [{ id = "filterFieldsByName"; options.include.names = [ "node" "namespace" "pod" "container" "label_ate_dev_worker_pool" "device" "model" "condition" "Value" ]; }];
  };

  # Places each row below the previous one, its panels left to right, then numbers the panels.
  layout = rows:
    let
      sum = builtins.foldl' (a: b: a + b) 0;
      max = builtins.foldl' (a: b: if b > a then b else a) 0;
      heights = map (row: max (map (p: p.h) row)) rows;
      # Element i of the running sums of xs, starting from zero.
      offset = xs: i: sum (builtins.genList (builtins.elemAt xs) i);
      placeRow = r: row: builtins.genList (i:
        let p = builtins.elemAt row i; in
        builtins.removeAttrs p [ "w" "h" ] // {
          gridPos = { x = offset (map (q: q.w) row) i; y = offset heights r; inherit (p) w h; };
        }) (builtins.length row);
      placed = builtins.concatLists (builtins.genList (r: placeRow r (builtins.elemAt rows r)) (builtins.length rows));
    in
    builtins.genList (i: builtins.elemAt placed i // { id = i + 1; }) (builtins.length placed);

  psi = resource: [
    (target ''100 * rate(node_pressure_${resource}_waiting_seconds_total{node=~"$node"}[$__rate_interval])'' "{{node}} some")
    ((target ''100 * rate(node_pressure_${resource}_stalled_seconds_total{node=~"$node"}[$__rate_interval])'' "{{node}} full") // { refId = "B"; })
  ];
in
{
  uid = "amp-capacity";
  title = "Cluster & Orb Capacity";
  description = "Actual load, resource starvation, scheduler reservations, and worker scheduling backlog. Pending workers are not a provider-side orb queue.";
  tags = [ "amp" "k3s" "capacity" ];
  schemaVersion = 39;
  version = 1;
  editable = false;
  timezone = "browser";
  refresh = "30s";
  time = { from = "now-6h"; to = "now"; };
  templating.list = [{
    name = "node";
    label = "Node";
    type = "query";
    inherit datasource;
    definition = "label_values(kube_node_info, node)";
    query = { query = "label_values(kube_node_info, node)"; refId = "node"; };
    refresh = 1;
    includeAll = true;
    multi = true;
    allValue = ".*";
    current = { text = "All"; value = "$__all"; };
  }];
  panels = layout [
    [
      (stat { title = "Ready";
        description = "Nodes whose Ready condition is true, among the nodes picked in the Node filter."; expr = ''sum(kube_node_status_condition{condition="Ready",status="true",node=~"$node"})''; })
      (stat { title = "CPU busy";
        description = "Share of host CPU time that was not idle, averaged over every core of the selected nodes. Includes processes outside Kubernetes."; unit = "percent"; expr = ''100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle",node=~"$node"}[$__rate_interval])))''; })
      (stat { title = "Memory";
        description = "Host memory in use (total minus available) as a share of total memory on the selected nodes. Includes processes outside Kubernetes."; unit = "percent"; expr = ''100 * (1 - sum(node_memory_MemAvailable_bytes{node=~"$node"}) / sum(node_memory_MemTotal_bytes{node=~"$node"}))''; })
      (stat { title = "Workers";
        description = "Running orb worker pods in amp-orbs, including idle warm workers. A worker is not the same as an active orb. Cluster-wide."; expr = ''sum((kube_pod_status_phase{phase="Running"} == 1) and on(namespace,pod) amp:worker:info) or vector(0)''; })
      (stat { title = "Pending";
        description = "Orb worker pods in phase Pending: not yet placed on a node, or still starting (image pull, volumes). This is not the provider's queue of orb requests. Cluster-wide."; expr = ''sum(amp:worker_pending:info) or vector(0)''; })
      (stat { title = "Blocked";
        description = "Pending workers the scheduler marked unschedulable: it could not place them on any node, for lack of CPU or memory or because of taints or affinity. For the reason, a cluster admin runs `kubectl -n <namespace> describe pod <pod>` and reads its Events; Prometheus does not keep them."; expr = ''sum((kube_pod_status_unschedulable == 1) and on(namespace,pod) amp:worker_pending:info) or vector(0)''; })
    ]
    [
      (series { title = "CPU packing — requested / allocatable (per node)";
        description = "CPU reserved by pods' effective requests (the scheduler's own numbers, including init containers and sidecars) as a share of what the node offers. At 100% the scheduler places no more CPU-requesting pods there, however idle the CPU really is."; unit = "percent"; targets = [
        (target ''100 * amp:node_requested:sum{resource="cpu",node=~"$node"} / on(node) group_left kube_node_status_allocatable{resource="cpu",node=~"$node"}'' "{{node}} reserved")
      ]; })
      (series { title = "Memory packing — requested / allocatable (per node)";
        description = "Memory reserved by pods' effective requests as a share of the node's allocatable memory. At 100% no more memory-requesting pods fit, whatever the actual use."; unit = "percent"; targets = [
        (target ''100 * amp:node_requested:sum{resource="memory",node=~"$node"} / on(node) group_left kube_node_status_allocatable{resource="memory",node=~"$node"}'' "{{node}} reserved")
      ]; })
    ]
    [
      (series { title = "Actual CPU busy (per node)";
        description = "Host CPU time that was not idle, averaged over the node's cores. Compare with CPU packing: high packing with low use means pods reserve more than they need."; unit = "percent"; targets = [
        (target ''100 * (1 - avg by(node) (rate(node_cpu_seconds_total{mode="idle",node=~"$node"}[$__rate_interval])))'' "{{node}} busy")
      ]; })
      (series { title = "Actual memory used (per node)";
        description = "Host memory not available to new work (total minus available), including processes outside Kubernetes. Compare with memory packing."; unit = "bytes"; targets = [
        (target ''node_memory_MemTotal_bytes{node=~"$node"} - node_memory_MemAvailable_bytes{node=~"$node"}'' "{{node}} used")
      ]; })
    ]
    [
      (series { title = "CPU throttling — top 10 pods (%)";
        description = "Share of CPU quota periods in which the pod's containers were throttled, weighted across its containers. Only pods with CPU limits appear. High values mean the pod keeps hitting its CPU limit and runs slower; this is not CPU usage."; unit = "percent"; targets = [
        (target ''topk(10, 100 * sum by(namespace,pod) (rate(container_cpu_cfs_throttled_periods_total{pod!="",container!="",container!="POD"}[$__rate_interval])) / (sum by(namespace,pod) (rate(container_cpu_cfs_periods_total{pod!="",container!="",container!="POD"}[$__rate_interval])) > 0))'' "{{namespace}} / {{pod}}")
      ]; })
      (series { title = "Kernel OOM kills in the last hour (per node)";
        description = "Processes the host kernel's OOM killer ended on each node over the last hour. Reboots do not count as kills. An out-of-memory kill inside an orb's sandbox (earlyoom) may not appear here."; unit = "short"; targets = [
        (target ''sum by(node) (increase(node_vmstat_oom_kill{node=~"$node"}[1h]))'' "{{node}} kills")
      ]; })
    ]
    [
      (series { title = "CPU pressure — time waiting (PSI)";
        description = "Share of wall time in which at least one runnable task waited for a CPU (Linux pressure stall information). Sustained values mean CPU contention on the node."; unit = "percent"; targets = [
        (target ''100 * rate(node_pressure_cpu_waiting_seconds_total{node=~"$node"}[$__rate_interval])'' "{{node}} some")
      ]; })
      (series { title = "Memory pressure — time stalled (PSI)";
        description = "**some**: share of time at least one task stalled on memory (reclaim, swap-in). **full**: share of time all non-idle tasks stalled at once; sustained full pressure is serious."; unit = "percent"; targets = psi "memory"; })
    ]
    [
      (series { title = "I/O pressure — time stalled (PSI)";
        description = "**some**: share of time at least one task waited on disk I/O. **full**: share of time all non-idle tasks waited at once."; unit = "percent"; targets = psi "io"; })
      (table { title = "Containers last terminated OOMKilled (not a count)";
        description = "Containers, including init containers and native sidecars, whose most recent exit was OOMKilled: they hit their memory limit. It may be old, and a row stays until the container exits for another reason or the pod is deleted."; expr = ''max by(namespace,pod,container) ((kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1) or (kube_pod_init_container_status_last_terminated_reason{reason="OOMKilled"} == 1))''; })
    ]
    [
      (series { title = "Disk space used (per filesystem)";
        description = "Used share of each local filesystem (ext4, XFS, Btrfs, ZFS, F2FS, bcachefs, vfat), one line per device even if it is mounted several times. Orbs' snapshots, images and both monitoring volumes live on the server's disk."; unit = "percent"; targets = [
        (target ''100 * max by(node,device) (1 - node_filesystem_avail_bytes{fstype=~"ext[234]|xfs|btrfs|zfs|f2fs|bcachefs|vfat",node=~"$node"} / node_filesystem_size_bytes{fstype=~"ext[234]|xfs|btrfs|zfs|f2fs|bcachefs|vfat",node=~"$node"})'' "{{node}} {{device}}")
      ]; })
      (series { title = "SSD wear — rated endurance used";
        description = "Share of each SSD's rated write endurance used, from SMART. Most drives keep working past 100%, but plan a replacement from there. HDDs report none. Written by each machine every 15 minutes (smart-metrics.nix); a machine without the provider module's SMART collector shows nothing."; unit = "percent"; targets = [
        (target ''amp_smart_endurance_used_percent{node=~"$node"}'' "{{node}} {{device}} {{model}}")
      ]; })
    ]
    [
      (series { title = "SSD spare blocks available";
        description = "Spare blocks each SSD has left to replace worn-out ones. A falling value means the drive is retiring blocks; below the vendor's threshold, often 10%, it is near the end. Not every SSD reports it. Written by each machine every 15 minutes (smart-metrics.nix); a machine without the provider module's SMART collector shows nothing."; unit = "percent"; targets = [
        (target ''amp_smart_spare_available_percent{node=~"$node"}'' "{{node}} {{device}} {{model}}")
      ]; })
      (series { title = "Disk temperature";
        description = "Current temperature of each disk, from SMART. NVMe drives usually throttle around 70–80 °C. Written by each machine every 15 minutes (smart-metrics.nix); a machine without the provider module's SMART collector shows nothing."; unit = "celsius"; targets = [
        (target ''amp_smart_temperature_celsius{node=~"$node"}'' "{{node}} {{device}}")
      ]; })
    ]
    [
      (table { title = "SMART health check (1 = passed, 0 = failing)";
        description = "Each disk's own overall SMART verdict. 0 means the drive predicts its failure: back up and replace it. A sleeping disk is skipped rather than woken. Written by each machine every 15 minutes (smart-metrics.nix); a machine without the provider module's SMART collector shows nothing."; expr = ''amp_smart_healthy{node=~"$node"}''; })
      (table { title = "Disk media errors / bad sectors";
        description = "NVMe media and data-integrity errors, or for SATA drives reallocated, pending and uncorrectable sectors added up. Anything above 0 that grows means the drive is degrading. Written by each machine every 15 minutes (smart-metrics.nix); a machine without the provider module's SMART collector shows nothing."; expr = ''amp_smart_media_errors{node=~"$node"}''; })
    ]
    [
      (table { title = "CPU headroom per eligible node (cores)";
        description = "Allocatable CPU minus effective requests on each Ready, uncordoned gVisor node. An orb needing N CPUs fits only if one node has N free; free CPU on different nodes does not add up. Empty when the scheduler scrape fails."; expr = ''amp:node_free:sum{resource="cpu",node=~"$node"}''; })
      (table { title = "Memory headroom per eligible node";
        description = "Allocatable memory minus effective requests on each Ready, uncordoned gVisor node. A worker reserves its size plus 128 MiB. Empty when the scheduler scrape fails."; unit = "bytes"; expr = ''amp:node_free:sum{resource="memory",node=~"$node"}''; })
    ]
    [
      (table { title = "Pending worker age — seconds since creation";
        description = "How long each Pending worker has existed, with its pool. A large age means it is stuck rather than starting."; unit = "s"; expr = ''(time() - kube_pod_created) * on(namespace,pod) group_left(label_ate_dev_worker_pool) amp:worker_pending:info''; })
      (table { title = "Unschedulable workers — effective CPU requests";
        description = "CPU cores each unschedulable worker asks for. Compare with CPU headroom to see whether its size is why it cannot be placed. The exact reason is in `kubectl -n <namespace> describe pod <pod>`, under Events."; expr = ''kube_pod_resource_request{resource="cpu"} * on(namespace,pod) group_left(label_ate_dev_worker_pool) ((kube_pod_status_unschedulable == 1) * on(namespace,pod) group_left(label_ate_dev_worker_pool) amp:worker_pending:info)''; })
    ]
    [
      (series { title = "Worker CPU reservations by node and pool";
        description = "CPU cores reserved by worker pods on each node, split by pool. Includes idle warm workers."; unit = "short"; targets = [
        (target ''sum by(node,label_ate_dev_worker_pool) (kube_pod_resource_request{resource="cpu",node!=""} * on(namespace,pod) group_left(label_ate_dev_worker_pool) amp:worker:info)'' "{{node}} / {{label_ate_dev_worker_pool}}")
      ]; })
      (series { title = "Container restarts in the last hour (all workloads)";
        description = "Container restarts per namespace over the last hour, for all workloads. Spikes point to crashes, failing probes or OOM kills."; unit = "short"; targets = [
        (target ''sum by(namespace) (increase(kube_pod_container_status_restarts_total[1h]))'' "{{namespace}}")
      ]; })
    ]
    [
      (table { title = "Node pressure / NotReady (1 = problem)";
        description = "Nodes reporting memory, disk or PID pressure, or not Ready. Empty means healthy. A burst machine that is powered off on purpose also shows as not Ready."; expr = ''(kube_node_status_condition{condition=~"MemoryPressure|DiskPressure|PIDPressure",status="true",node=~"$node"} == 1) or (kube_node_status_condition{condition="Ready",status=~"false|unknown",node=~"$node"} == 1)''; })
      (table { title = "Failed pods (all workloads)";
        description = "Pods in phase Failed, in any namespace. They stay listed until someone deletes them."; expr = ''kube_pod_status_phase{phase="Failed"} == 1''; })
    ]
    [
      (series { title = "Telemetry health — 1 = scrape healthy, 0 = failed";
        description = "Per scrape job: 1 if every target answered the last scrape, 0 if any failed. Powered-off burst machines make kubelet-cadvisor and node-exporter show 0. Check this before trusting empty tables or zeros: missing data shows as No data, not zero."; unit = "short"; w = 24; h = 7; targets = [
        (target ''min by(job) (up)'' "{{job}}")
      ]; })
    ]
  ];
}
