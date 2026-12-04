# Writes every disk's SMART health, wear, spare, temperature and media errors as Prometheus
# metrics to <dir>/smart.prom, which node-exporter's textfile collector reads (monitoring.nix).
# Runs on the host as root, so no pod needs raw access to the disks. Field names are smartctl
# 7.5's JSON, the same for ATA and NVMe; a field a disk does not report gives no sample.
{ pkgs, smartctl ? "${pkgs.smartmontools}/bin/smartctl" }:
let
  toMetrics = pkgs.writeText "smart-metrics.jq" ''
    def esc: tostring | gsub("[\\\\\"\n]"; "");
    def labels: "device=\"\(.device.name | esc)\",model=\"\((.model_name // "unknown") | esc)\"";
    [.[] | select(.device.name != null)] as $disks
    | def gauge(name; help; value):
        "# HELP \(name) \(help)", "# TYPE \(name) gauge",
        ($disks[] | (value) as $v | select($v != null) | "\(name){\(labels)} \($v)");
    gauge("amp_smart_healthy"; "1 if the disk passes its SMART overall health check, 0 if it fails.";
      .smart_status.passed | if . == null then null elif . then 1 else 0 end),
    gauge("amp_smart_endurance_used_percent"; "Share of the SSD's rated write endurance used; may exceed 100.";
      .endurance_used.current_percent),
    gauge("amp_smart_spare_available_percent"; "Spare blocks left on the SSD.";
      .spare_available.current_percent),
    gauge("amp_smart_temperature_celsius"; "Current disk temperature.";
      .temperature.current),
    gauge("amp_smart_media_errors"; "NVMe media and integrity errors, or ATA reallocated, pending and uncorrectable sectors.";
      .nvme_smart_health_information_log.media_errors
        // ([.ata_smart_attributes.table[]? | select(.id == 5 or .id == 197 or .id == 198) | .raw.value]
          | if length > 0 then add else null end))
  '';
in
pkgs.writeShellScript "amp-orbs-smart-metrics" ''
  set -euo pipefail
  dir=$1
  tmp=$(${pkgs.coreutils}/bin/mktemp "$dir/.smart.prom.XXXXXX")
  ${smartctl} --scan-open --json | ${pkgs.jq}/bin/jq -r '.devices[]? | [.name, .type] | @tsv' |
    while IFS=$'\t' read -r name type; do
      # A sleeping disk is skipped rather than spun up. The exit status flags disk problems,
      # which the JSON also reports, so it is not a failure here.
      ${smartctl} --json --all --nocheck=standby --device="$type" "$name" || true
    done | ${pkgs.jq}/bin/jq -rs -f ${toMetrics} > "$tmp"
  ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
  ${pkgs.coreutils}/bin/mv "$tmp" "$dir/smart.prom"
''
