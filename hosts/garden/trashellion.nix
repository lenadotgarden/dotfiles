{ config, lib, pkgs, ... }:

let
  # Trashellion (daily rarity game of the Trash network): one Node process (TypeScript run directly) + SQLite.
  # Ports in use on garden: 3160 fern-v1, 3170 lilac, 3180 tulip, 3190 trash-master. Trashellion is 3191, https front 8447.
  port = 3191;
  magicDns = "garden.tail6e9c9b.ts.net";
  httpsPort = 8447;
  node = pkgs.nodejs_24; # the server needs node:sqlite and type stripping, both stable in 24
  # releases/<timestamp>/{apps,packages,node_modules}, `current` = relative symlink, put there by
  # scripts/deploy-garden.sh of the trashellion repo (no sudo: it writes restart.flag).
  baseDir = "/var/lib/hermes/trashellion";
  # Live SQLite (WAL): local disk, never the rclone mount. Nightly VACUUM INTO copy goes to the Storage Box.
  dataDir = "/mnt/storage2/.garden-data/trashellion";
  backupDir = "/mnt/hermes/backups/trashellion";

  start = pkgs.writeShellScript "trashellion-start" ''
    set -eu
    if ${pkgs.util-linux}/bin/mountpoint -q /mnt/hermes && mkdir -p ${backupDir} 2>/dev/null; then
      export TL_BACKUP_DIR=${backupDir}
    else
      echo "trashellion: /mnt/hermes not usable, backups go to ${dataDir}/backups" >&2
      export TL_BACKUP_DIR=${dataDir}/backups
    fi
    exec ${node}/bin/node ${baseDir}/current/apps/server/src/main.ts
  '';

  # tailscale serve terminates TLS for the MagicDNS name (tailnet only) and proxies to loopback.
  serveSetup = pkgs.writeShellScript "trashellion-tailscale-serve" ''
    set -eu
    ts=${config.services.tailscale.package}/bin/tailscale
    for _ in $(seq 1 60); do $ts status >/dev/null 2>&1 && break; sleep 1; done
    exec ${pkgs.coreutils}/bin/timeout 45 $ts serve --bg --yes --https=${toString httpsPort} http://127.0.0.1:${toString port}
  '';
in
{
  systemd.tmpfiles.rules = [
    "d ${baseDir} 0755 hermes hermes -"
    "d ${baseDir}/releases 0755 hermes hermes -"
    "d ${dataDir} 0750 hermes hermes -"
    "d ${dataDir}/backups 0750 hermes hermes -"
  ];

  systemd.services.trashellion = {
    description = "Trashellion server (daily rarity trivia: REST, SSE, SQLite)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    wants = [ "network-online.target" "rclone-hermes-mount.service" ];
    unitConfig = {
      RequiresMountsFor = [ "/mnt/storage2" ];
      # Before the first deploy there is no release: skip quietly instead of failing the switch.
      ConditionPathExists = "${baseDir}/current/apps/server/src/main.ts";
    };
    environment = {
      TL_LISTEN = "127.0.0.1:${toString port}";
      TL_DATA_DIR = dataDir;
      TL_WEB_DIR = "${baseDir}/current/apps/web/dist";
      TL_PUBLIC_URL = "https://${magicDns}:${toString httpsPort}";
      TL_TRUST_PROXY = "127.0.0.1";
      TL_LOG = "info";
      # prints a one-time admin invite and a shared invite to the journal while none exist (idempotent)
      TL_BOOTSTRAP_INVITES = "1";
      NODE_ENV = "production";
    };
    serviceConfig = {
      Type = "simple";
      User = "hermes";
      Group = "hermes";
      ExecStart = start;
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 20;

      # Sandbox (no MemoryDenyWriteExecute: V8 needs a JIT). Only the data dir and the backup mount are writable.
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      TemporaryFileSystem = [ "/var/lib/hermes:ro" ];
      BindReadOnlyPaths = [ baseDir ];
      ReadWritePaths = [ dataDir "-/mnt/hermes/backups" ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      UMask = "0077";
      MemoryMax = "768M";
      TasksMax = 256;
    };
  };

  systemd.services.trashellion-tailscale-serve = {
    description = "Trashellion HTTPS front (tailscale serve :${toString httpsPort} -> 127.0.0.1:${toString port})";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" "network-online.target" ];
    wants = [ "tailscaled.service" "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = serveSetup;
      Restart = "on-failure";
      RestartSec = 300;
    };
  };

  # Restart / stop triggers the agent can pull without sudo (same as lilac).
  systemd.paths.trashellion-restart = {
    description = "Restart Trashellion when a deploy writes ${baseDir}/restart.flag";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${baseDir}/restart.flag";
      Unit = "trashellion-restart.service";
    };
  };
  systemd.services.trashellion-restart = {
    description = "Restart Trashellion (deploy trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl restart trashellion.service";
    };
  };
  systemd.paths.trashellion-stop = {
    description = "Stop Trashellion when ${baseDir}/stop.flag is written";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${baseDir}/stop.flag";
      Unit = "trashellion-stop.service";
    };
  };
  systemd.services.trashellion-stop = {
    description = "Stop Trashellion (restore trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl stop trashellion.service";
    };
  };
}
