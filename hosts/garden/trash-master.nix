{ config, lib, pkgs, ... }:

let
  # Trash Master (card game of the Trash network): one Node process (TypeScript run directly) + SQLite.
  # Ports in use on garden: 3160 fern-v1, 3170 lilac, 3180 tulip. Trash Master is 3190, https front 8446.
  # Two ways in: the tailnet (tailscale serve :8446 -> 127.0.0.1) and the PUBLIC site https://trash-masters.lena.sh
  # (Traefik, Let's Encrypt HTTP-01, no netbird-only gate -> 172.30.0.1:3190 on br-proxy, like every other route).
  port = 3190;
  magicDns = "garden.tail6e9c9b.ts.net";
  httpsPort = 8446;
  publicHost = "trash-masters.lena.sh";
  node = pkgs.nodejs_24; # the server needs node:sqlite and type stripping, both stable in 24
  # releases/<timestamp>/{apps,packages,node_modules}, `current` = relative symlink, put there by
  # scripts/deploy-garden.sh of the trash-master repo (no sudo: it writes restart.flag).
  baseDir = "/var/lib/hermes/trash-master";
  # Live SQLite (WAL): local disk, never the rclone mount. Nightly VACUUM INTO copy goes to the Storage Box.
  dataDir = "/mnt/storage2/.garden-data/trash-master";
  backupDir = "/mnt/hermes/backups/trash-master";

  start = pkgs.writeShellScript "trash-master-start" ''
    set -eu
    if ${pkgs.util-linux}/bin/mountpoint -q /mnt/hermes && mkdir -p ${backupDir} 2>/dev/null; then
      export TM_BACKUP_DIR=${backupDir}
    else
      echo "trash-master: /mnt/hermes not usable, backups go to ${dataDir}/backups" >&2
      export TM_BACKUP_DIR=${dataDir}/backups
    fi
    exec ${node}/bin/node ${baseDir}/current/apps/server/src/main.ts
  '';

  # tailscale serve terminates TLS for the MagicDNS name (tailnet only) and proxies to loopback.
  serveSetup = pkgs.writeShellScript "trash-master-tailscale-serve" ''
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

  systemd.services.trash-master = {
    description = "Trash Master server (card game: REST, SSE, SQLite)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    wants = [ "network-online.target" "rclone-hermes-mount.service" ];
    unitConfig = {
      RequiresMountsFor = [ "/mnt/storage2" ];
      # Before the first deploy there is no release: skip quietly instead of failing the switch.
      ConditionPathExists = "${baseDir}/current/apps/server/src/main.ts";
    };
    environment = {
      # loopback for tailscale serve, the br-proxy gateway for Traefik; never 0.0.0.0
      TM_LISTEN = "127.0.0.1:${toString port},172.30.0.1:${toString port}";
      TM_DATA_DIR = dataDir;
      TM_WEB_DIR = "${baseDir}/current/apps/web/dist";
      TM_CATALOG = "${baseDir}/current/packages/catalog/dist/catalog.json";
      TM_CATALOG_STRICT = "1";
      TM_PUBLIC_URL = "https://${publicHost}";
      # the tailnet front stays a valid origin for writes (the origin check refuses everything else)
      TM_ALLOWED_ORIGINS = "https://${magicDns}:${toString httpsPort}";
      # proxies whose X-Forwarded-For is believed: tailscale serve (loopback) and Traefik (br-proxy 172.30.0.0/16)
      TM_TRUST_PROXY = "127.0.0.1,::1,172.30.0.0/16";
      TM_MAX_CONNECTIONS = "1000";
      TM_LOG = "info";
      # prints a one-time admin invite and a shared invite to the journal while none exist (idempotent)
      TM_BOOTSTRAP_INVITES = "1";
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

  systemd.services.trash-master-tailscale-serve = {
    description = "Trash Master HTTPS front (tailscale serve :${toString httpsPort} -> 127.0.0.1:${toString port})";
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

  # Traefik (container on br-proxy) reaches the host service on the bridge gateway only.
  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  # Public route, same pattern as koito/readeck (file provider, certResolver letsencrypt, HTTP -> HTTPS redirect) but
  # WITHOUT netbird-only. /metrics is never routed. Per address: 40 req/s (burst 150) and 100 open requests (SSE
  # holds a few per player); the app adds its own rate limits, soft ban, origin check and timeouts.
  system.activationScripts.traefikTrashMasterRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "trash-master.yml" ''
        http:
          routers:
            trash-master-router:
              rule: Host(`${publicHost}`)
              service: trash-master-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            trash-master-router-secure:
              rule: Host(`${publicHost}`) && !PathPrefix(`/metrics`)
              service: trash-master-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - trash-master-ratelimit
                - trash-master-inflight
          middlewares:
            trash-master-ratelimit:
              rateLimit:
                average: 40
                period: 1s
                burst: 150
            trash-master-inflight:
              inFlightReq:
                amount: 100
          services:
            trash-master-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/trash-master.yml
    fi
  '';

  # Restart / stop triggers the agent can pull without sudo (same as lilac).
  systemd.paths.trash-master-restart = {
    description = "Restart Trash Master when a deploy writes ${baseDir}/restart.flag";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${baseDir}/restart.flag";
      Unit = "trash-master-restart.service";
    };
  };
  systemd.services.trash-master-restart = {
    description = "Restart Trash Master (deploy trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl restart trash-master.service";
    };
  };
  systemd.paths.trash-master-stop = {
    description = "Stop Trash Master when ${baseDir}/stop.flag is written";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${baseDir}/stop.flag";
      Unit = "trash-master-stop.service";
    };
  };
  systemd.services.trash-master-stop = {
    description = "Stop Trash Master (restore trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl stop trash-master.service";
    };
  };
}
