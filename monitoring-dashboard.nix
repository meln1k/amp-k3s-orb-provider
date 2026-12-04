# Grafana's native dashboard model. Keep queries here and effective-request rules in monitoring.nix.
# Panels are listed as rows in reading order; positions and ids are computed from that order.
let
  datasource = { type = "prometheus"; uid = "prometheus"; };
  target = expr: legend: { inherit expr; legendFormat = legend; refId = "A"; };
  panel = { title, type, w, h, unit ? "short", targets ? [ ], options ? { }, transformations ? [ ] }: {
    inherit title type w h targets options transformations datasource;
    fieldConfig = {
      defaults = { inherit unit; color.mode = "palette-classic"; };
      overrides = [ ];
    };
  };
  stat = { title, expr, unit ? "short" }: panel {
    inherit title unit;
    type = "stat"; w = 4; h = 4;
    targets = [ (target expr "") ];
    options = { colorMode = "value"; graphMode = "area"; reduceOptions = { calcs = [ "lastNotNull" ]; values = false; }; };
  };
  series = { title, unit, targets, w ? 12, h ? 8 }: panel {
    inherit title unit targets w h;
    type = "timeseries";
    options = {
      legend = { displayMode = "list"; placement = "bottom"; calcs = [ "lastNotNull" ]; };
      tooltip.mode = "multi";
    };
  };
  table = { title, expr, unit ? "short" }: panel {
    inherit title unit;
    type = "table"; w = 12; h = 8;
    targets = [ ((target expr "") // { instant = true; format = "table"; }) ];
    options = { showHeader = true; cellHeight = "sm"; };
    transformations = [{ id = "filterFieldsByName"; options.include.names = [ "node" "namespace" "pod" "container" "label_ate_dev_worker_pool" "condition" "Value" ]; }];
  };
  text = { title, h, content }: panel {
    inherit title h;
    type = "text"; w = 24;
    options = { mode = "markdown"; inherit content; };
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
      (stat { title = "Ready nodes"; expr = ''sum(kube_node_status_condition{condition="Ready",status="true",node=~"$node"})''; })
      (stat { title = "CPU busy"; unit = "percent"; expr = ''100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle",node=~"$node"}[$__rate_interval])))''; })
      (stat { title = "Memory used"; unit = "percent"; expr = ''100 * (1 - sum(node_memory_MemAvailable_bytes{node=~"$node"}) / sum(node_memory_MemTotal_bytes{node=~"$node"}))''; })
      (stat { title = "Workers"; expr = ''sum((kube_pod_status_phase{phase="Running"} == 1) and on(namespace,pod) amp:worker:info) or vector(0)''; })
      (stat { title = "Pending"; expr = ''sum(amp:worker_pending:info) or vector(0)''; })
      (stat { title = "Unschedulable"; expr = ''sum((kube_pod_status_unschedulable == 1) and on(namespace,pod) amp:worker_pending:info) or vector(0)''; })
    ]
    [
      (text { title = "Read this first"; h = 5; content = ''
        **Load ≠ reservations.** Packing uses scheduler-effective requests (including init containers/sidecars). Host load includes non-Kubernetes processes. Running workers include warm workers; Pending is **not** a provider-side orb queue.

        **Headroom is per node, not pooled.** Excludes NotReady, cordoned and non-gVisor nodes; other scheduling constraints still apply. Missing scheduler scrapes hide headroom. Node filter applies to host/node panels; worker panels remain cluster-wide. No data is not zero load.
      ''; })
    ]
    [
      (series { title = "CPU packing — requested / allocatable (per node)"; unit = "percent"; targets = [
        (target ''100 * amp:node_requested:sum{resource="cpu",node=~"$node"} / on(node) group_left kube_node_status_allocatable{resource="cpu",node=~"$node"}'' "{{node}} reserved")
      ]; })
      (series { title = "Memory packing — requested / allocatable (per node)"; unit = "percent"; targets = [
        (target ''100 * amp:node_requested:sum{resource="memory",node=~"$node"} / on(node) group_left kube_node_status_allocatable{resource="memory",node=~"$node"}'' "{{node}} reserved")
      ]; })
    ]
    [
      (series { title = "Actual CPU busy (per node)"; unit = "percent"; targets = [
        (target ''100 * (1 - avg by(node) (rate(node_cpu_seconds_total{mode="idle",node=~"$node"}[$__rate_interval])))'' "{{node}} busy")
      ]; })
      (series { title = "Actual memory used (per node)"; unit = "bytes"; targets = [
        (target ''node_memory_MemTotal_bytes{node=~"$node"} - node_memory_MemAvailable_bytes{node=~"$node"}'' "{{node}} used")
      ]; })
    ]
    [
      (text { title = "Resource starvation — how to read these panels"; h = 5; content = ''
        **CPU throttling** measures quota periods throttled, not CPU utilization or time lost. Weighted across containers; pod panels are cluster-wide.

        **PSI** measures wall time waiting: **some** = at least one task; **full** = all non-idle tasks stalled. CPU shows some only. Node panels follow the Node filter; missing PSI is **No data**, not zero.

        **OOM:** kernel kills over 1h; table = last container termination reason, potentially older, not a count. In-orb earlyoom kills may be invisible. No automatic alerts.
      ''; })
    ]
    [
      (series { title = "CPU throttling — top 10 pods (%)"; unit = "percent"; targets = [
        (target ''topk(10, 100 * sum by(namespace,pod) (rate(container_cpu_cfs_throttled_periods_total{pod!="",container!="",container!="POD"}[$__rate_interval])) / (sum by(namespace,pod) (rate(container_cpu_cfs_periods_total{pod!="",container!="",container!="POD"}[$__rate_interval])) > 0))'' "{{namespace}} / {{pod}}")
      ]; })
      (series { title = "Kernel OOM kills in the last hour (per node)"; unit = "short"; targets = [
        (target ''sum by(node) (increase(node_vmstat_oom_kill{node=~"$node"}[1h]))'' "{{node}} kills")
      ]; })
    ]
    [
      (series { title = "CPU pressure — time waiting (PSI)"; unit = "percent"; targets = [
        (target ''100 * rate(node_pressure_cpu_waiting_seconds_total{node=~"$node"}[$__rate_interval])'' "{{node}} some")
      ]; })
      (series { title = "Memory pressure — time stalled (PSI)"; unit = "percent"; targets = psi "memory"; })
    ]
    [
      (series { title = "I/O pressure — time stalled (PSI)"; unit = "percent"; targets = psi "io"; })
      (table { title = "Containers last terminated OOMKilled (not a count)"; expr = ''max by(namespace,pod,container) ((kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1) or (kube_pod_init_container_status_last_terminated_reason{reason="OOMKilled"} == 1))''; })
    ]
    [
      (table { title = "CPU headroom per eligible node (cores)"; expr = ''amp:node_free:sum{resource="cpu",node=~"$node"}''; })
      (table { title = "Memory headroom per eligible node"; unit = "bytes"; expr = ''amp:node_free:sum{resource="memory",node=~"$node"}''; })
    ]
    [
      (table { title = "Pending worker age — seconds since creation"; unit = "s"; expr = ''(time() - kube_pod_created) * on(namespace,pod) group_left(label_ate_dev_worker_pool) amp:worker_pending:info''; })
      (table { title = "Unschedulable workers — effective CPU requests"; expr = ''kube_pod_resource_request{resource="cpu"} * on(namespace,pod) group_left(label_ate_dev_worker_pool) ((kube_pod_status_unschedulable == 1) * on(namespace,pod) group_left(label_ate_dev_worker_pool) amp:worker_pending:info)''; })
    ]
    [
      (series { title = "Worker CPU reservations by node and pool"; unit = "short"; targets = [
        (target ''sum by(node,label_ate_dev_worker_pool) (kube_pod_resource_request{resource="cpu",node!=""} * on(namespace,pod) group_left(label_ate_dev_worker_pool) amp:worker:info)'' "{{node}} / {{label_ate_dev_worker_pool}}")
      ]; })
      (series { title = "Container restarts in the last hour (all workloads)"; unit = "short"; targets = [
        (target ''sum by(namespace) (increase(kube_pod_container_status_restarts_total[1h]))'' "{{namespace}}")
      ]; })
    ]
    [
      (table { title = "Node pressure / NotReady (1 = problem)"; expr = ''(kube_node_status_condition{condition=~"MemoryPressure|DiskPressure|PIDPressure",status="true",node=~"$node"} == 1) or (kube_node_status_condition{condition="Ready",status=~"false|unknown",node=~"$node"} == 1)''; })
      (table { title = "Failed pods (all workloads)"; expr = ''kube_pod_status_phase{phase="Failed"} == 1''; })
    ]
    [
      (series { title = "Telemetry health — 1 = scrape healthy, 0 = failed"; unit = "short"; w = 24; h = 7; targets = [
        (target ''min by(job) (up)'' "{{job}}")
      ]; })
    ]
    [
      (text { title = "Why is a worker waiting?"; h = 4; content = ''
        For a worker in the tables above, run as cluster admin: `kubectl -n <namespace> describe pod <pod>`.
        Its **Events** contain the actual scheduler message (Insufficient cpu/memory, untolerated taints, affinity, etc.). Prometheus does not retain these messages; no event/log collector is installed.

        Empty problem tables normally mean there are no matching problems. Check **Telemetry health** before trusting an empty table or a zero worker count. Historical metrics live on the provider server's local disk (7 days / 8 GB retention, 10 GiB volume); they are not backed up.
      ''; })
    ]
  ];
}
