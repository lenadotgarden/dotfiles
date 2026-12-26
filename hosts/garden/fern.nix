{ config, lib, pkgs, ... }:

let
  # Fern (tasks and notes app of Lena): one Node process, SQLite, the built web app served by the same process.
  # Runs the checkout that Hermes keeps at /var/lib/hermes/work/fern-v1 (tools/deploy-garden.sh pulls and builds it,
  # then touches .deploy-trigger, which restarts this unit without sudo). See docs/DEPLOY.md in the Fern repo.
  # Needs Node >= 26 (apps/core runs TypeScript directly and uses node:sqlite): nixpkgs has nodejs_26.
  node = pkgs.nodejs_26;
  repo = "/var/lib/hermes/work/fern-v1";
  # The database and the vault mirror live on the LOCAL disk, never on the rclone mount (/mnt/hermes).
  dataDir = "/var/lib/hermes/work/fern-v2-data";
  bind = "100.95.31.43"; # garden's Tailscale address: reachable from the tailnet only
  port = 3172;
  backupDir = "/mnt/hermes/backups/fern";

  waitForTailscale = pkgs.writeShellScript "fern-wait-tailscale" ''
    # The address only exists once tailscaled is up; binding earlier fails with EADDRNOTAVAIL.
    for _ in $(seq 1 60); do
      ${pkgs.iproute2}/bin/ip -4 addr show | ${pkgs.gnugrep}/bin/grep -q "inet ${bind}/" && exit 0
      sleep 1
    done
    echo "fern: ${bind} not present after 60 s, starting anyway (systemd will retry)" >&2
  '';
in
{
  systemd.services.fern = {
    description = "Fern (tasks and notes, core + web) on the tailnet";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "tailscaled.service" ];
    wants = [ "network-online.target" "tailscaled.service" ];
    # Before the first checkout/build there is nothing to run: skip quietly instead of failing a switch.
    unitConfig = {
      ConditionPathExists = [ "${repo}/apps/core/src/main.ts" "${repo}/apps/web2/dist/index.html" ];
      StartLimitIntervalSec = 0;
    };
    environment = {
      FERN_DB = "${dataDir}/fern.db";
      FERN_BIND = bind;
      FERN_PORT = toString port;
      FERN_WEB_DIST = "${repo}/apps/web2/dist";
      FERN_ALLOWED_HOSTS = "${bind},localhost,127.0.0.1";
      FERN_TIME_ZONE = "Europe/Paris";
      FERN_VAULT = "${dataDir}/vault";
      NODE_ENV = "production";
    };
    serviceConfig = {
      Type = "simple";
      User = "hermes";
      Group = "hermes";
      WorkingDirectory = "${repo}/apps/core";
      ExecStartPre = waitForTailscale;
      ExecStart = "${node}/bin/node src/main.ts serve";
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 20;

      # Sandbox (no MemoryDenyWriteExecute: V8 needs a JIT). The checkout is read-only, only the data dir is writable.
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      TemporaryFileSystem = [ "/var/lib/hermes:ro" ];
      BindReadOnlyPaths = [ repo ];
      BindPaths = [ dataDir ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      UMask = "0077";
      MemoryMax = "1G";
      TasksMax = 256;
    };
  };

  # Deploy trigger without sudo: tools/deploy-garden.sh touches ${repo}/.deploy-trigger, systemd restarts fern.
  systemd.paths.fern-deploy = {
    description = "Restart Fern when ${repo}/.deploy-trigger changes";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${repo}/.deploy-trigger";
      Unit = "fern-deploy.service";
    };
  };
  systemd.services.fern-deploy = {
    description = "Restart Fern (deploy trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl restart fern.service";
    };
  };

  # Nightly consistent copy of the database (sqlite3 .backup, safe with WAL) to the Storage Box, 14 days kept.
  systemd.services.fern-backup = {
    description = "Fern database backup to the Storage Box";
    path = [ pkgs.sqlite pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    unitConfig.RequiresMountsFor = [ "/mnt/hermes" ];
    serviceConfig = {
      Type = "oneshot";
      User = "hermes";
      Group = "hermes";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      TemporaryFileSystem = [ "/var/lib/hermes:ro" ];
      BindPaths = [ dataDir ];
      ReadWritePaths = [ "-/mnt/hermes/backups" ];
      UMask = "0077";
    };
    script = ''
      set -eu
      # Without the Storage Box, do not create /mnt/hermes locally.
      mountpoint -q /mnt/hermes
      install -d -m 0700 ${backupDir}
      [ -f ${dataDir}/fern.db ]
      tmp=${backupDir}/.fern-$(date +%F).db.tmp
      rm -f "$tmp"
      sqlite3 ${dataDir}/fern.db ".backup '$tmp'"
      [ "$(sqlite3 "$tmp" 'PRAGMA integrity_check;')" = ok ]
      mv "$tmp" ${backupDir}/fern-$(date +%F).db
      find ${backupDir} -name 'fern-*.db' -mtime +14 -delete
    '';
  };
  systemd.timers.fern-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 03:40:00"; Persistent = true; RandomizedDelaySec = "5m"; };
  };
}
