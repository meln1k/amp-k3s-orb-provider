# No KVM needed: evaluate the opt-in contract and execute the dashboard's recording rules.
{ pkgs }:
let
  inherit (pkgs) lib;
  manifests = import ../monitoring.nix { appsDomain = "apps.test"; nodeIP = "192.0.2.10"; };
  charts = builtins.filter (r: r.kind == "HelmChart") manifests;
  chart = name: lib.findFirst (r: r.spec.chart == name) (throw "no ${name} chart") charts;
  values = name: builtins.fromJSON (chart name).spec.valuesContent;
  prometheusValues = values "prometheus";
  grafanaValues = values "grafana";
  dashboardConfig = builtins.head (builtins.filter
    (r: r.kind == "ConfigMap" && r.metadata.name == "amp-capacity-dashboard") manifests);
  dashboard = builtins.fromJSON dashboardConfig.data."amp-capacity.json";
  inherit (prometheusValues.serverFiles."recording_rules.yml") groups;
  rules = pkgs.writeText "capacity-rules.json" (builtins.toJSON { inherit groups; });
  queries = lib.concatMap (p: map (t: {
    record = "dashboard_panel_${toString p.id}_${t.refId}";
    expr = builtins.replaceStrings [ "$node" "$__rate_interval" ] [ ".*" "2m" ] t.expr;
  }) p.targets) dashboard.panels;
  queryRules = pkgs.writeText "dashboard-queries.json" (builtins.toJSON {
    groups = [{ name = "dashboard-queries"; rules = queries; }];
  });
  # Recording-rule names of the starvation panels' queries, found by title: q.<panel>.<refId>.
  q = builtins.mapAttrs (_: title:
    let id = toString (lib.findFirst (p: p.title == title) (throw "no panel ${title}") dashboard.panels).id;
    in { A = "dashboard_panel_${id}_A"; B = "dashboard_panel_${id}_B"; }) {
    throttling = "CPU throttling — top 10 pods (%)";
    oomKills = "Kernel OOM kills in the last hour (per node)";
    cpuPsi = "CPU pressure — time waiting (PSI)";
    memoryPsi = "Memory pressure — time stalled (PSI)";
    ioPsi = "I/O pressure — time stalled (PSI)";
    oomKilled = "Containers last terminated OOMKilled (not a count)";
    diskUsed = "Disk space used (per filesystem)";
  };
  series = name: value: { series = name; values = value; };
  # alpha is CPU-constrained, beta memory-constrained. An empty node is valid capacity;
  # offline, cordoned and non-gVisor nodes must not contribute, however much room they have.
  node = name: cpu: memory: ready: cordoned: sandbox: [
    (series ''kube_node_status_allocatable{node="${name}",resource="cpu",unit="core"}'' "${cpu} ${cpu}")
    (series ''kube_node_status_allocatable{node="${name}",resource="memory",unit="byte"}'' "${memory} ${memory}")
    (series ''kube_node_status_condition{node="${name}",condition="Ready",status="true"}'' "${ready} ${ready}")
    (series ''kube_node_spec_unschedulable{node="${name}"}'' "${cordoned} ${cordoned}")
    (series ''kube_node_labels{node="${name}",label_ate_dev_sandbox_class="${sandbox}"}'' "1 1")
  ];
  input = lib.concatLists [
    (node "alpha" "8" "16000" "1" "0" "gvisor")
    (node "beta" "16" "8000" "1" "0" "gvisor")
    (node "empty" "4" "4000" "1" "0" "gvisor")
    (node "offline" "32" "64000" "0" "0" "gvisor")
    (node "cordoned" "32" "64000" "1" "1" "gvisor")
    (node "other" "32" "64000" "1" "0" "other")
    [
      (series ''up{job="amp-scheduler-resources"}'' "1 0")
      # Scheduler units are plural (cores/bytes); kube-state-metrics uses core/byte.
      (series ''kube_pod_resource_request{namespace="amp-orbs",pod="warm",node="alpha",resource="cpu",unit="cores"}'' "6.25 6.25")
      (series ''kube_pod_resource_request{namespace="amp-orbs",pod="warm",node="alpha",resource="memory",unit="bytes"}'' "4000 4000")
      (series ''kube_pod_resource_request{namespace="apps",pod="app",node="beta",resource="cpu",unit="cores"}'' "2 2")
      (series ''kube_pod_resource_request{namespace="apps",pod="app",node="beta",resource="memory",unit="bytes"}'' "7500 7500")
      # Must not book an unassigned worker against any node, or count it as a running orb.
      (series ''kube_pod_resource_request{namespace="amp-orbs",pod="waiting",node="",resource="cpu",unit="cores"}'' "8 8")
      (series ''kube_pod_labels{namespace="amp-orbs",pod="waiting",label_ate_dev_worker_pool="large"}'' "1 1")
      (series ''kube_pod_labels{namespace="amp-orbs",pod="warm",label_ate_dev_worker_pool="tiny"}'' "1 1")
      (series ''kube_pod_status_phase{namespace="amp-orbs",pod="waiting",phase="Pending"}'' "1 1")
      (series ''kube_pod_status_phase{namespace="amp-orbs",pod="warm",phase="Pending"}'' "0 0")
      # An app with a worker-pool label still reserves node capacity, but is not a worker.
      (series ''kube_pod_labels{namespace="apps",pod="app",label_ate_dev_worker_pool="tiny"}'' "1 1")
      (series ''kube_pod_status_phase{namespace="apps",pod="app",phase="Pending"}'' "1 1")
    ]
  ];
  sample = labels: value: { inherit labels value; };
  tests = pkgs.writeText "capacity-tests.json" (builtins.toJSON {
    rule_files = [ rules queryRules ];
    evaluation_interval = "1m";
    fuzzy_compare = true;
    tests = [{
      interval = "1m";
      input_series = input;
      promql_expr_test = [
        {
          expr = ''amp:node_free:sum{resource="cpu"}'';
          eval_time = "0m";
          exp_samples = [
            (sample ''amp:node_free:sum{node="alpha",resource="cpu"}'' 1.75)
            (sample ''amp:node_free:sum{node="beta",resource="cpu"}'' 14)
            (sample ''amp:node_free:sum{node="empty",resource="cpu"}'' 4)
          ];
        }
        {
          expr = ''amp:node_free:sum{resource="memory"}'';
          eval_time = "0m";
          exp_samples = [
            (sample ''amp:node_free:sum{node="alpha",resource="memory"}'' 12000)
            (sample ''amp:node_free:sum{node="beta",resource="memory"}'' 500)
            (sample ''amp:node_free:sum{node="empty",resource="memory"}'' 4000)
          ];
        }
        { expr = "amp:node_free:sum"; eval_time = "1m"; exp_samples = [ ]; }
        {
          expr = "amp:worker_pending:info";
          eval_time = "0m";
          exp_samples = [
            (sample ''amp:worker_pending:info{namespace="amp-orbs",pod="waiting",phase="Pending",label_ate_dev_worker_pool="large"}'' 1)
          ];
        }
      ];
    } {
      interval = "1m";
      input_series = [
        # Weighted periods: (12 + 108) / (60 + 180) = 50%, not the mean of 20% and 60%.
        (series ''container_cpu_cfs_periods_total{namespace="apps",pod="build",container="main"}'' "0+60x60")
        (series ''container_cpu_cfs_throttled_periods_total{namespace="apps",pod="build",container="main"}'' "0+12x60")
        (series ''container_cpu_cfs_periods_total{namespace="apps",pod="build",container="sidecar"}'' "0+180x60")
        (series ''container_cpu_cfs_throttled_periods_total{namespace="apps",pod="build",container="sidecar"}'' "0+108x60")
        (series ''container_cpu_cfs_periods_total{namespace="amp-orbs",pod="build",container="worker"}'' "0+240x60")
        (series ''container_cpu_cfs_throttled_periods_total{namespace="amp-orbs",pod="build",container="worker"}'' "0+24x60")
        # Exclude sandbox/parent cgroups and zero-period containers, not NaN/Inf results.
        (series ''container_cpu_cfs_periods_total{namespace="apps",pod="build",container="POD"}'' "0+100x60")
        (series ''container_cpu_cfs_throttled_periods_total{namespace="apps",pod="build",container="POD"}'' "0+100x60")
        (series ''container_cpu_cfs_periods_total{namespace="apps",pod="build",container=""}'' "0+100x60")
        (series ''container_cpu_cfs_throttled_periods_total{namespace="apps",pod="build",container=""}'' "0+100x60")
        (series ''container_cpu_cfs_periods_total{namespace="apps",pod="idle",container="main"}'' "0x60")
        (series ''container_cpu_cfs_throttled_periods_total{namespace="apps",pod="idle",container="main"}'' "0x60")
        (series ''node_pressure_cpu_waiting_seconds_total{node="alpha"}'' "0+15x60")
        (series ''node_pressure_memory_waiting_seconds_total{node="alpha"}'' "0+3.75x60")
        (series ''node_pressure_memory_stalled_seconds_total{node="alpha"}'' "0+1.875x60")
        (series ''node_pressure_io_waiting_seconds_total{node="alpha"}'' "0+30x60")
        (series ''node_pressure_io_stalled_seconds_total{node="alpha"}'' "0+7.5x60")
        (series ''node_pressure_cpu_waiting_seconds_total{node="empty"}'' "0x60")
        (series ''node_vmstat_oom_kill{node="alpha"}'' "0x29 2x30")
        # A node reboot resets the counter; do not turn it into negative or extra kills.
        (series ''node_vmstat_oom_kill{node="beta"}'' "0x14 5x14 0x14 1x15")
        (series ''node_vmstat_oom_kill{node="empty"}'' "0x60")
        (series ''kube_pod_container_status_last_terminated_reason{namespace="apps",pod="build",container="main",reason="OOMKilled"}'' "1x60")
        (series ''kube_pod_init_container_status_last_terminated_reason{namespace="amp-orbs",pod="build",container="sidecar",reason="OOMKilled"}'' "1x60")
        (series ''kube_pod_container_status_last_terminated_reason{namespace="apps",pod="ok",container="main",reason="Completed"}'' "1x60")
        (series ''kube_pod_container_status_last_terminated_reason{namespace="apps",pod="ok",container="main",reason="OOMKilled"}'' "0x60")
      ];
      promql_expr_test = [
        {
          expr = q.throttling.A;
          eval_time = "1h";
          exp_samples = [
            (sample ''${q.throttling.A}{namespace="apps",pod="build"}'' 50)
            (sample ''${q.throttling.A}{namespace="amp-orbs",pod="build"}'' 10)
          ];
        }
        {
          expr = q.oomKills.A;
          eval_time = "1h";
          exp_samples = [
            (sample ''${q.oomKills.A}{node="alpha"}'' 2)
            (sample ''${q.oomKills.A}{node="beta"}'' 6)
            (sample ''${q.oomKills.A}{node="empty"}'' 0)
          ];
        }
        {
          expr = q.cpuPsi.A;
          eval_time = "1h";
          exp_samples = [
            (sample ''${q.cpuPsi.A}{node="alpha"}'' 25)
            (sample ''${q.cpuPsi.A}{node="empty"}'' 0)
          ];
        }
        { expr = q.memoryPsi.A; eval_time = "1h"; exp_samples = [ (sample ''${q.memoryPsi.A}{node="alpha"}'' 6.25) ]; }
        { expr = q.memoryPsi.B; eval_time = "1h"; exp_samples = [ (sample ''${q.memoryPsi.B}{node="alpha"}'' 3.125) ]; }
        { expr = q.ioPsi.A; eval_time = "1h"; exp_samples = [ (sample ''${q.ioPsi.A}{node="alpha"}'' 50) ]; }
        { expr = q.ioPsi.B; eval_time = "1h"; exp_samples = [ (sample ''${q.ioPsi.B}{node="alpha"}'' 12.5) ]; }
        {
          expr = q.oomKilled.A;
          eval_time = "1h";
          exp_samples = [
            (sample ''${q.oomKilled.A}{namespace="apps",pod="build",container="main"}'' 1)
            (sample ''${q.oomKilled.A}{namespace="amp-orbs",pod="build",container="sidecar"}'' 1)
          ];
        }
      ];
    } {
      # A healthy scrape without the optional kernel/runtime series must remain No data.
      interval = "1m";
      input_series = [ (series ''up{job="node-exporter"}'' "1x2") ];
      promql_expr_test = [{
        expr = ''{__name__=~"${lib.concatMapStringsSep "|" (p: "${p.A}|${p.B}") (builtins.attrValues q)}"}'';
        eval_time = "2m";
        exp_samples = [ ];
      }];
    } {
      # One line per device, however often it is mounted (NixOS bind-mounts /nix/store), and
      # no tmpfs or other virtual filesystems.
      interval = "1m";
      input_series = map (f: series ''node_filesystem_${f.m}_bytes{node="alpha",device="${f.d}",fstype="${f.t}",mountpoint="${f.p}"}'' "${toString f.v}x5") (lib.concatMap (f: [ (f // { m = "size"; v = f.size; }) (f // { m = "avail"; v = f.avail; }) ]) [
        { d = "/dev/nvme0n1p2"; t = "ext4"; p = "/"; size = 400; avail = 100; }
        { d = "/dev/nvme0n1p2"; t = "ext4"; p = "/nix/store"; size = 400; avail = 100; }
        { d = "/dev/nvme0n1p1"; t = "vfat"; p = "/boot"; size = 8; avail = 6; }
        { d = "tmpfs"; t = "tmpfs"; p = "/run"; size = 10; avail = 0; }
      ]);
      promql_expr_test = [{
        expr = q.diskUsed.A;
        eval_time = "4m";
        exp_samples = [
          (sample ''${q.diskUsed.A}{node="alpha",device="/dev/nvme0n1p2"}'' 75)
          (sample ''${q.diskUsed.A}{node="alpha",device="/dev/nvme0n1p1"}'' 25)
        ];
      }];
    }];
  });
  # The SMART collector against a fake smartctl: an NVMe SSD, a failing SATA SSD whose model has a
  # quote, and a sleeping disk, with smartctl's problem bits in its exit status. Fields as in 7.5.
  smartFixtures = pkgs.writeTextDir "fixtures/scan.json" (builtins.toJSON { devices = [
    { name = "/dev/nvme0"; type = "nvme"; } { name = "/dev/sda"; type = "sat"; } { name = "/dev/sdb"; type = "sat"; }
  ]; });
  fakeSmartctl = pkgs.writeShellScript "smartctl" ''
    case "$*" in *--scan-open*) cat ${smartFixtures}/fixtures/scan.json; exit 0;; esac
    for a; do last=$a; done
    case "$last" in
      /dev/nvme0) echo ${lib.escapeShellArg (builtins.toJSON {
        device = { name = "/dev/nvme0"; type = "nvme"; }; model_name = "Samsung SSD 980 PRO 1TB";
        smart_status.passed = true; endurance_used.current_percent = 3; temperature.current = 41;
        spare_available = { current_percent = 97; threshold_percent = 10; };
        nvme_smart_health_information_log = { percentage_used = 3; media_errors = 0; };
      })};;
      /dev/sda) echo ${lib.escapeShellArg (builtins.toJSON {
        device = { name = "/dev/sda"; type = "sat"; }; model_name = ''CT500MX500SSD1 "rev"'';
        smart_status.passed = false; endurance_used.current_percent = 12; temperature.current = 35;
        ata_smart_attributes.table = map (a: { inherit (a) id; raw.value = a.v; })
          [ { id = 5; v = 8; } { id = 9; v = 20000; } { id = 197; v = 2; } { id = 198; v = 0; } ];
      })};;
      *) echo '{"device":{"name":"/dev/sdb","type":"sat"},"smartctl":{"exit_status":2}}';;
    esac
    exit 4
  '';
  smartScript = import ../smart-metrics.nix { inherit pkgs; smartctl = fakeSmartctl; };
  smartDir = "/var/lib/${enabled.systemd.services.amp-orbs-smart-metrics.serviceConfig.StateDirectory}";
  config = enabled: role: (import (pkgs.path + "/nixos/lib/eval-config.nix") {
    inherit pkgs;
    inherit (pkgs.stdenv.hostPlatform) system;
    modules = [ ../nixos.nix {
      services.amp-orbs = {
        enable = true;
        inherit role;
        monitoring.enable = enabled;
        nodeIP = "192.0.2.10";
        appsDomain = "apps.test";
        serverAddr = "https://192.0.2.10:6443";
        tokenFile = "/root/k3s-token";
      };
    } ];
  }).config;
  enabled = config true "server";
  disabled = config false "server";
  burst = config true "burst";
  # The pinned charts (the versions monitoring.nix's HelmCharts name), rendered with their values,
  # plus the module's own resources: the checks below hold them to what is actually installed.
  release = r: hash: {
    name = r.metadata.name;
    values = pkgs.writeText "${r.metadata.name}.json" r.spec.valuesContent;
    tgz = pkgs.fetchurl {
      url = "https://github.com/${if r.spec.chart == "grafana" then "grafana-community" else "prometheus-community"}/helm-charts/releases/download/${r.spec.chart}-${r.spec.version}/${r.spec.chart}-${r.spec.version}.tgz";
      inherit hash;
    };
  };
  releases = [
    (release (chart "prometheus") "sha256-sOwUsF5tNEJikq4BXASCeS6AaoqHJWoscx1DhXTMBJU=")
    (release (chart "grafana") "sha256-G2ki40G4U9Z6dPYVFf2LUjS2200KGckQdApe9nezj2I=")
  ];
  moduleResources = pkgs.writeText "module.json" (builtins.toJSON (builtins.filter (r: r.kind != "HelmChart") manifests));
  grafanaDatasource = builtins.head grafanaValues.datasources."datasources.yaml".datasources;
  dashboardPath = (builtins.head grafanaValues.dashboardProviders."dashboardproviders.yaml".providers).options.path;
  # Only Grafana's own namespace may claim its host, and the policy must actually deny.
  hostPolicy = lib.findFirst (r: r.kind == "ValidatingAdmissionPolicy" && r.metadata.name == "grafana-host") null manifests;
  hostBinding = lib.findFirst (r: r.kind == "ValidatingAdmissionPolicyBinding" && r.spec.policyName == "grafana-host") null manifests;
in
assert enabled.services.k3s.manifests ? amp-monitoring;
# Anonymous visitors only view; they must never get an editing role.
assert grafanaValues."grafana.ini"."auth.anonymous" == { enabled = true; org_name = "Main Org."; org_role = "Viewer"; };
assert !(disabled.services.k3s.manifests ? amp-monitoring);
assert builtins.elem "--kube-scheduler-arg=bind-address=192.0.2.10" enabled.services.k3s.extraFlags;
assert !(builtins.elem "--kube-scheduler-arg=bind-address=192.0.2.10" disabled.services.k3s.extraFlags);
assert lib.any (a: a.message == "services.amp-orbs.monitoring.enable is for the server only." && !a.assertion) burst.assertions;
assert lib.hasInfix "'grafana.apps.test'" (builtins.head hostPolicy.spec.validations).expression;
assert hostBinding.spec.validationActions == [ "Deny" ];
assert hostBinding.spec.matchResources.namespaceSelector.matchExpressions
  == [{ key = "kubernetes.io/metadata.name"; operator = "NotIn"; values = [ "monitoring" ]; }];
pkgs.runCommand "amp-monitoring-tests" {
  nativeBuildInputs = [ pkgs.prometheus.cli pkgs.kubernetes-helm pkgs.yq-go pkgs.jq ];
} ''
  promtool check rules ${rules} ${queryRules}
  promtool test rules ${tests}

  mkdir smart && ${smartScript} smart
  promtool check metrics < smart/smart.prom
  nvme='device="/dev/nvme0",model="Samsung SSD 980 PRO 1TB"' sata='device="/dev/sda",model="CT500MX500SSD1 rev"'
  diff <(grep -v '^#' smart/smart.prom) - <<EOF
  amp_smart_healthy{$nvme} 1
  amp_smart_healthy{$sata} 0
  amp_smart_endurance_used_percent{$nvme} 3
  amp_smart_endurance_used_percent{$sata} 12
  amp_smart_spare_available_percent{$nvme} 97
  amp_smart_temperature_celsius{$nvme} 41
  amp_smart_temperature_celsius{$sata} 35
  amp_smart_media_errors{$nvme} 0
  amp_smart_media_errors{$sata} 10
  EOF

  export HOME=$TMPDIR
  {
    ${lib.concatMapStrings (r: "helm template ${r.name} ${r.tgz} --namespace monitoring --values ${r.values}\n") releases}
  } | yq eval-all -o=json -I=0 '[.] | map(select(. != null))' > chart.json
  jq -s '.[0] + .[1]' chart.json ${moduleResources} > rendered.json
  # The config and rules the Prometheus server actually loads, from the chart's ConfigMap.
  jq -r '.[] | select(.kind == "ConfigMap" and .metadata.name == "amp-monitoring-prometheus") | .data["prometheus.yml"]' rendered.json > prometheus.yml
  jq -r '.[] | select(.kind == "ConfigMap" and .metadata.name == "amp-monitoring-prometheus") | .data["recording_rules.yml"]' rendered.json > recording_rules.yml
  promtool check config --syntax-only prometheus.yml
  yq -o=json prometheus.yml > prometheus.json
  yq -o=json recording_rules.yml > rules.json

  check() {
    jq -e --arg url ${lib.escapeShellArg grafanaDatasource.url} --arg path ${lib.escapeShellArg dashboardPath} \
      "$2" "''${3:-rendered.json}" >/dev/null || { echo "FAIL: $1" >&2; exit 1; }
  }
  check "Prometheus loads exactly the module's scrape jobs, not the chart's defaults" \
    '[.scrape_configs[].job_name] == ${builtins.toJSON (map (j: j.job_name) prometheusValues.serverFiles."prometheus.yml".scrape_configs)}' prometheus.json
  check "Prometheus loads the tested recording rules" \
    '(.rule_files | index("/etc/config/recording_rules.yml")) != null' prometheus.json
  jq -e --slurpfile tested ${rules} '. == {groups: $tested[0].groups}' rules.json >/dev/null ||
    { echo "FAIL: the rendered recording rules differ from the tested ones" >&2; exit 1; }
  check "node-exporter and cAdvisor series carry a node label" \
    'all(.scrape_configs[] | select(.job_name == "node-exporter" or .job_name == "kubelet-cadvisor");
      any(.relabel_configs[]; .target_label == "node" and (.source_labels[0] | test("^__meta_kubernetes_(pod_)?node_name$"))))' prometheus.json
  check "Grafana's datasource URL names the rendered Prometheus Service and port" \
    'any(.[] | select(.kind == "Service"); "http://\(.metadata.name).\(.metadata.namespace):\(.spec.ports[].port)" == $url)'
  check "the dashboard ConfigMap is mounted where the dashboard provider reads" \
    'any(.[] | select(.kind == "Deployment" and .metadata.name == "amp-monitoring-grafana") | .spec.template.spec;
      (.volumes[] | select(.configMap.name == "amp-capacity-dashboard") | .name) as $v
      | any(.containers[0].volumeMounts[]; .name == $v and .mountPath == $path))'
  check "the Grafana pod has no Kubernetes API token" \
    'all(.[] | select(.kind == "Deployment" and .metadata.name == "amp-monitoring-grafana"); .spec.template.spec.automountServiceAccountToken == false)'
  check "the Prometheus pod mounts the token its kubelet and scheduler scrapes read" \
    '[.[] | select(.kind == "Deployment" and .metadata.name == "amp-monitoring-prometheus") | .spec.template.spec] as [$pod]
      | $pod.automountServiceAccountToken != false
      and all(.[] | select(.kind == "ServiceAccount" and .metadata.name == $pod.serviceAccountName); .automountServiceAccountToken != false)'
  check "no lasting ServiceAccount token Secret" \
    'all(.[] | select(.kind == "Secret"); .type != "kubernetes.io/service-account-token")'
  check "every Role and ClusterRole only reads" \
    'all(.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[].verbs[]; IN("get", "list", "watch"))'
  check "the charts' only RBAC is kube-state-metrics'; monitoring.nix grants Prometheus its rights" \
    '([.[] | select(.kind | test("Role")) | .metadata.name] | unique) == ["amp-monitoring-kube-state-metrics"]' chart.json
  check "every bound ServiceAccount exists, in monitoring" \
    '[.[] | select(.kind == "ServiceAccount") | .metadata.name] as $sa
      | all(.[] | select(.kind | test("Binding$")) | .subjects[]?; .namespace == "monitoring" and IN(.name; $sa[]))'
  check "kube-state-metrics exports the labels the rules use, and never Secrets" \
    'any(.[] | select(.kind == "Deployment" and .metadata.name == "amp-monitoring-kube-state-metrics") | .spec.template.spec.containers[0].args;
      any(.[]; . == "--metric-labels-allowlist=pods=[ate.dev/worker-pool],nodes=[ate.dev/sandboxClass]")
      and all(.[]; (startswith("--resources=") | not) or (test("secrets") | not)))'
  check "node-exporter reads the SMART metrics where the host writes them" \
    'any(.[] | select(.kind == "DaemonSet") | .spec.template.spec.containers[0].args[]; . == "--collector.textfile.directory=/host/root${smartDir}")'
  check "no pod shares the host network or PID namespace, or opens a host port" \
    'all(.[] | select(.kind == "DaemonSet" or .kind == "Deployment") | .spec.template.spec;
      .hostNetwork != true and .hostPID != true and all(.containers[].ports[]?; .hostPort == null))'
  check "Grafana, Prometheus and kube-state-metrics run on the server" \
    '[.[] | select(.kind == "Deployment") | .spec.template.spec.nodeSelector["node-role.kubernetes.io/control-plane"]] | length == 3 and all(. == "true")'
  touch $out
''
