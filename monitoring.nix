# Optional provider component, not an apps-platform app: exporters need cluster-wide reads
# and node-exporter mounts host filesystems. No rights are added to the apps namespace.
# Two pinned charts and no operator: prometheus (with kube-state-metrics and node-exporter) and
# Grafana. Scrape jobs and recording rules are plain Prometheus config, written below.
{ appsDomain, nodeIP }:
let
  ns = "monitoring";
  onServer.nodeSelector."node-role.kubernetes.io/control-plane" = "true";
  resources = cpu: memory: limit: {
    requests = { inherit cpu memory; };
    limits.memory = limit;
  };
  dashboard = import ./monitoring-dashboard.nix;
  grafanaHost = "grafana.${appsDomain}";
  token = "/var/run/secrets/kubernetes.io/serviceaccount/token";

  # Public recording rules used by the capacity dashboard; test with promtool (tests/monitoring.nix).
  rules = [
    {
      record = "amp:node_requested:sum";
      # The scheduler uses cores/bytes, kube-state-metrics core/byte. Values have the same
      # scale, so match by resource rather than by their incompatible unit labels.
      expr = ''sum by (node, resource) (kube_pod_resource_request{node!=""})'';
    }
    {
      record = "amp:node_free:sum";
      # Zero requested resources is valid on an empty node, but not when the scheduler scrape
      # failed. Hide capacity then, rather than claiming the entire cluster is free.
      expr = ''
        clamp_min(kube_node_status_allocatable{resource=~"cpu|memory"}
          - on (node, resource) (amp:node_requested:sum
            or on (node, resource) (0 * kube_node_status_allocatable)), 0)
        and on (node) (kube_node_status_condition{condition="Ready",status="true"} == 1)
        and on (node) (kube_node_spec_unschedulable == 0)
        and on (node) kube_node_labels{label_ate_dev_sandbox_class=~"gvisor|microvm"}
        and on () (max(up{job="amp-scheduler-resources"}) == 1)
      '';
    }
    {
      record = "amp:worker:info";
      expr = ''max by (namespace, pod, label_ate_dev_worker_pool) (kube_pod_labels{namespace="amp-orbs",label_ate_dev_worker_pool!=""})'';
    }
    {
      record = "amp:worker_pending:info";
      expr = ''(kube_pod_status_phase{phase="Pending"} == 1) * on (namespace, pod) group_left (label_ate_dev_worker_pool) amp:worker:info'';
    }
  ];

  # Every job carries a node label where the dashboard filters by node.
  scrapeConfigs = [
    {
      job_name = "kubelet-cadvisor";
      kubernetes_sd_configs = [{ role = "node"; }];
      scheme = "https";
      metrics_path = "/metrics/cadvisor";
      authorization.credentials_file = token;
      # K3s's kubelet serving certificates are not signed by the CA mounted with the token.
      tls_config.insecure_skip_verify = true;
      relabel_configs = [{ source_labels = [ "__meta_kubernetes_node_name" ]; target_label = "node"; }];
      # Only the CFS counters the dashboard reads; cAdvisor exports hundreds of series per container.
      metric_relabel_configs = [{
        source_labels = [ "__name__" ];
        action = "keep";
        regex = "container_cpu_cfs_(throttled_)?periods_total";
      }];
    }
    {
      job_name = "node-exporter";
      kubernetes_sd_configs = [{ role = "pod"; namespaces.names = [ ns ]; }];
      relabel_configs = [
        {
          source_labels = [ "__meta_kubernetes_pod_label_app_kubernetes_io_name" "__meta_kubernetes_pod_container_port_name" ];
          action = "keep";
          regex = "prometheus-node-exporter;metrics";
        }
        { source_labels = [ "__meta_kubernetes_pod_node_name" ]; target_label = "node"; }
      ];
    }
    {
      job_name = "kube-state-metrics";
      static_configs = [{ targets = [ "amp-monitoring-kube-state-metrics.${ns}:8080" ]; }];
    }
    {
      job_name = "amp-scheduler-resources";
      scheme = "https";
      metrics_path = "/metrics/resources";
      authorization.credentials_file = token;
      # K3s's scheduler cert names loopback, not nodeIP. Authentication still uses a rotated,
      # projected ServiceAccount token; this port is not opened in the LAN firewall.
      tls_config.insecure_skip_verify = true;
      static_configs = [{ targets = [ "${nodeIP}:10259" ]; }];
    }
  ];

  helmChart = { name, repo, chart, version, values }: {
    apiVersion = "helm.cattle.io/v1";
    kind = "HelmChart";
    metadata = { inherit name; namespace = "kube-system"; };
    spec = { inherit repo chart version; targetNamespace = ns; valuesContent = builtins.toJSON values; };
  };
  binding = kind: name: {
    apiVersion = "rbac.authorization.k8s.io/v1";
    inherit kind;
    metadata = { inherit name; } // (if kind == "RoleBinding" then { namespace = ns; } else { });
    roleRef = { apiGroup = "rbac.authorization.k8s.io"; kind = if kind == "RoleBinding" then "Role" else "ClusterRole"; inherit name; };
    subjects = [{ kind = "ServiceAccount"; inherit name; namespace = ns; }];
  };
in
[
  {
    apiVersion = "v1";
    kind = "Namespace";
    metadata.name = ns;
    # No namespace node selector: node-exporter must also run on server and burst nodes.
  }
  {
    apiVersion = "networking.k8s.io/v1";
    kind = "NetworkPolicy";
    metadata = { name = "monitoring-ingress"; namespace = ns; };
    spec = {
      podSelector = { };
      policyTypes = [ "Ingress" ];
      ingress = [{ from = [{ podSelector = { }; }]; }];
    };
  }
  {
    apiVersion = "networking.k8s.io/v1";
    kind = "NetworkPolicy";
    metadata = { name = "grafana-from-traefik"; namespace = ns; };
    spec = {
      podSelector.matchLabels."app.kubernetes.io/name" = "grafana";
      policyTypes = [ "Ingress" ];
      ingress = [{
        from = [{ namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "traefik"; }];
        ports = [{ port = 3000; protocol = "TCP"; }];
      }];
    };
  }
  # Only Grafana may serve its host: an Ingress elsewhere, such as an agent's app, could
  # otherwise capture the login page.
  {
    apiVersion = "admissionregistration.k8s.io/v1";
    kind = "ValidatingAdmissionPolicy";
    metadata.name = "grafana-host";
    spec = {
      failurePolicy = "Fail";
      matchConstraints.resourceRules = [{
        apiGroups = [ "networking.k8s.io" ];
        apiVersions = [ "v1" ];
        operations = [ "CREATE" "UPDATE" ];
        resources = [ "ingresses" ];
      }];
      validations = [{
        expression = "!has(object.spec.rules) || !object.spec.rules.exists(r, has(r.host) && r.host == '${grafanaHost}')";
        message = "${grafanaHost} is reserved for the provider's monitoring.";
      }];
    };
  }
  {
    apiVersion = "admissionregistration.k8s.io/v1";
    kind = "ValidatingAdmissionPolicyBinding";
    metadata.name = "grafana-host";
    spec = {
      policyName = "grafana-host";
      validationActions = [ "Deny" ];
      matchResources.namespaceSelector.matchExpressions = [{
        key = "kubernetes.io/metadata.name";
        operator = "NotIn";
        values = [ ns ];
      }];
    };
  }
  # Prometheus, read-only: node and pod discovery for the jobs above, and the metrics of the
  # kubelets (nodes/metrics) and the scheduler. The chart's own ClusterRole also reads every
  # ConfigMap, so it is off.
  {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRole";
    metadata.name = "amp-monitoring-prometheus";
    rules = [
      { apiGroups = [ "" ]; resources = [ "nodes" ]; verbs = [ "list" "watch" ]; }
      { apiGroups = [ "" ]; resources = [ "nodes/metrics" ]; verbs = [ "get" ]; }
      { nonResourceURLs = [ "/metrics/resources" ]; verbs = [ "get" ]; }
    ];
  }
  {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "Role";
    metadata = { name = "amp-monitoring-prometheus"; namespace = ns; };
    rules = [{ apiGroups = [ "" ]; resources = [ "pods" ]; verbs = [ "list" "watch" ]; }];
  }
  (binding "ClusterRoleBinding" "amp-monitoring-prometheus")
  (binding "RoleBinding" "amp-monitoring-prometheus")
  (helmChart {
    name = "amp-prometheus";
    repo = "https://prometheus-community.github.io/helm-charts";
    chart = "prometheus";
    version = "31.0.2";
    values = {
      rbac.create = false;
      serviceAccounts.server.name = "amp-monitoring-prometheus";
      alertmanager.enabled = false;
      prometheus-pushgateway.enabled = false;
      # null drops the chart's default jobs, which scrape through the API server's node proxy.
      scrapeConfigs = null;
      serverFiles = {
        "prometheus.yml".scrape_configs = scrapeConfigs;
        "recording_rules.yml".groups = [{ name = "amp-capacity"; inherit rules; }];
      };
      server = onServer // {
        fullnameOverride = "amp-monitoring-prometheus";
        # The kubelet and scheduler scrapes authenticate with this rotated token.
        automountServiceAccountToken = true;
        global = { scrape_interval = "30s"; evaluation_interval = "30s"; };
        retention = "7d";
        retentionSize = "8GB";
        resources = resources "200m" "512Mi" "2Gi";
        persistentVolume = { size = "10Gi"; storageClass = "local-path"; };
      };
      "kube-state-metrics" = onServer // {
        fullnameOverride = "amp-monitoring-kube-state-metrics";
        resources = resources "50m" "64Mi" "256Mi";
        # Do not watch Secrets or expose arbitrary workload labels.
        collectors = [ "nodes" "pods" "namespaces" "deployments" "daemonsets" "statefulsets" "persistentvolumeclaims" "resourcequotas" ];
        # Exported as label_ate_dev_worker_pool and label_ate_dev_sandbox_class: KSM
        # replaces invalid characters with _ and converts camelCase to snake_case.
        metricLabelsAllowlist = [ "pods=[ate.dev/worker-pool]" "nodes=[ate.dev/sandboxClass]" ];
      };
      "prometheus-node-exporter" = {
        fullnameOverride = "amp-monitoring-node-exporter";
        # Reach exporters by pod IP without opening a listening port on every machine's LAN.
        hostNetwork = false;
        # Host-wide /proc/pressure and vmstat come from the mounted host /proc, not its PID namespace.
        hostPID = false;
        # Disk SMART metrics the host writes (smart-metrics.nix, nixos.nix), read through the
        # read-only host root mount.
        extraArgs = [ "--collector.textfile.directory=/host/root/var/lib/amp-orbs-metrics" ];
        tolerations = [{ operator = "Exists"; }];
        resources = resources "20m" "32Mi" "128Mi";
      };
    };
  })
  (helmChart {
    name = "amp-grafana";
    repo = "https://grafana-community.github.io/helm-charts";
    chart = "grafana";
    version = "14.6.1";
    values = onServer // {
      fullnameOverride = "amp-monitoring-grafana";
      testFramework.enabled = false;
      admin = { existingSecret = "grafana-admin"; userKey = "admin-user"; passwordKey = "admin-password"; };
      # Fixed files need neither discovery sidecars nor Kubernetes API access.
      rbac.create = false;
      automountServiceAccountToken = false;
      resources = resources "100m" "128Mi" "512Mi";
      deploymentStrategy.type = "Recreate";
      persistence = { enabled = true; size = "1Gi"; storageClassName = "local-path"; };
      # The chart's root chown init container is unnecessary with fsGroup on local-path.
      initChownData.enabled = false;
      dashboardProviders."dashboardproviders.yaml" = {
        apiVersion = 1;
        providers = [{
          name = "default";
          orgId = 1;
          type = "file";
          allowUiUpdates = false;
          # Poll mounted ConfigMaps: Kubernetes updates their symlink, not the file inode.
          updateIntervalSeconds = 30;
          options.path = "/var/lib/grafana/dashboards/default";
        }];
      };
      dashboardsConfigMaps.default = "amp-capacity-dashboard";
      datasources."datasources.yaml" = {
        apiVersion = 1;
        datasources = [{
          name = "Prometheus";
          type = "prometheus";
          uid = "prometheus";
          url = "http://amp-monitoring-prometheus.${ns}:80";
          access = "proxy";
          isDefault = true;
          editable = false;
          jsonData = { httpMethod = "POST"; timeInterval = "30s"; };
        }];
      };
      "grafana.ini" = {
        server.root_url = "https://${grafanaHost}";
        users.allow_sign_up = false;
        # No login needed to view: anyone who reaches this host, including orbs and apps through
        # Traefik, sees the dashboards and can query Prometheus through Grafana. Changes need admin.
        "auth.anonymous" = { enabled = true; org_name = "Main Org."; org_role = "Viewer"; };
        dashboards.default_home_dashboard_path = "/var/lib/grafana/dashboards/default/amp-capacity.json";
      };
      ingress = {
        enabled = true;
        ingressClassName = "traefik";
        hosts = [ grafanaHost ];
      };
    };
  })
  {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = { name = "amp-capacity-dashboard"; namespace = ns; };
    data."amp-capacity.json" = builtins.toJSON dashboard;
  }
]
