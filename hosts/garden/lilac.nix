{ config, lib, pkgs, ... }:

let
  # 3160 is taken by another process on the tailnet IP (fern-v1 dev server), so Lilac uses 3170.
  port = 3170;
  tailnetIp = "100.95.31.43";
  # Static musl binary + built web app, put there by scripts/deploy-garden.sh from the lilac repo
  # (releases/<timestamp>/{lilac-server,web}, `current` = relative symlink to the active release).
  baseDir = "/var/lib/hermes/lilac";
  # Live SQLite file: local disk (WAL needs a real POSIX fs). The reference copy is the nightly backup below.
  dataDir = "/mnt/storage2/.garden-data/lilac";
  backupDir = "/mnt/hermes/backups/lilac"; # Storage Box Hetzner (chiffré), nightly VACUUM INTO + rotation 30
  # Bootstrap admin token (LILAC_BOOTSTRAP_TOKEN=<32+ chars>), never in this public repo.
  envFile = "/var/lib/hermes/.hermes/secrets/lilac.env";

  # The server has one listen address: the tailnet IP. Backups go to the Storage Box when it is mounted,
  # otherwise to the data dir (never fail the service because the mount is late).
  start = pkgs.writeShellScript "lilac-start" ''
    set -eu
    if ${pkgs.util-linux}/bin/mountpoint -q /mnt/hermes && mkdir -p ${backupDir} 2>/dev/null; then
      export LILAC_BACKUP_DIR=${backupDir}
    else
      echo "lilac: /mnt/hermes not usable, backups go to ${dataDir}/backups" >&2
      export LILAC_BACKUP_DIR=${dataDir}/backups
    fi
    exec ${baseDir}/current/lilac-server serve
  '';

  # Wait (max 60 s) for the tailnet address: binding before tailscaled is up fails with EADDRNOTAVAIL.
  waitTailnet = pkgs.writeShellScript "lilac-wait-tailnet" ''
    for _ in $(seq 1 60); do
      ${pkgs.iproute2}/bin/ip -4 addr show dev tailscale0 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q "inet ${tailnetIp}/" && exit 0
      sleep 1
    done
    echo "lilac: ${tailnetIp} not on tailscale0 after 60 s" >&2
    exit 1
  '';
in
{
  ############################################################
  # Lilac (suivi d'habitudes) : binaire statique natif, pas de docker.
  # Écoute sur l'IP Tailscale uniquement (http://${tailnetIp}:${toString port}),
  # tailscale0 est déjà "trusted" dans le firewall.
  # Déploiement sans sudo : l'agent copie une release dans ${baseDir}/releases,
  # bascule le lien `current`, écrit ${baseDir}/restart.flag -> lilac-restart.path
  # redémarre le service (scripts/deploy-garden.sh du dépôt lilac).
  # Tourne sous l'utilisateur hermes : le montage rclone de la Storage Box
  # n'est inscriptible que par lui (--uid/--gid hermes, dirs 0770).
  ############################################################

  systemd.tmpfiles.rules = [
    "d ${baseDir} 0755 hermes hermes -"
    "d ${baseDir}/releases 0755 hermes hermes -"
    "d ${dataDir} 0750 hermes hermes -"
    "d ${dataDir}/backups 0750 hermes hermes -"
  ];

  systemd.services.lilac = {
    description = "Lilac server (habit tracker: REST, MCP, sync)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "tailscaled.service" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    wants = [ "network-online.target" "tailscaled.service" "rclone-hermes-mount.service" ];
    unitConfig = {
      RequiresMountsFor = [ "/mnt/storage2" ];
      # Before the first deploy there is no binary: skip quietly instead of failing the NixOS switch.
      ConditionPathExists = "${baseDir}/current/lilac-server";
    };
    environment = {
      LILAC_LISTEN = "${tailnetIp}:${toString port}";
      LILAC_DATA_DIR = dataDir;
      LILAC_WEB_DIR = "${baseDir}/current/web";
      LILAC_TIMEZONE = "Europe/Paris";
      LILAC_BACKUP_KEEP = "30";
      # DNS-rebinding guard (also checked on /mcp Origin) and a bound on the op log (a write replays the log).
      LILAC_ALLOWED_HOSTS = "${tailnetIp}:${toString port},garden:${toString port}";
      LILAC_MAX_OPS = "300000";
      LILAC_LOG_JSON = "1";
      RUST_LOG = "info";
    };
    serviceConfig = {
      Type = "simple";
      User = "hermes";
      Group = "hermes";
      # Optional file (the "-"): without it the server still starts, tokens come from `lilac-server token create`.
      EnvironmentFile = "-${envFile}";
      # "+" = run this one outside the sandbox: `ip` needs AF_NETLINK, which RestrictAddressFamilies denies.
      ExecStartPre = "+${waitTailnet}";
      ExecStart = start;
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 20; # the server drains for 10 s on SIGTERM

      # Sandbox. Only the data dir and the backup mount are writable; the rest of hermes' home
      # (agent state, secrets) is hidden, except the read-only release directory.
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
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      UMask = "0077";
      MemoryMax = "1G";
      TasksMax = 512;
    };
  };

  # Restart trigger the agent can pull without sudo: writing the flag file restarts the service.
  systemd.paths.lilac-restart = {
    description = "Restart Lilac when a deploy writes ${baseDir}/restart.flag";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${baseDir}/restart.flag";
      Unit = "lilac-restart.service";
    };
  };
  systemd.services.lilac-restart = {
    description = "Restart Lilac (deploy trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl restart lilac.service";
    };
  };

  # Same idea to STOP the service (backup restore needs the server down): write ${baseDir}/stop.flag,
  # then restore, then write restart.flag.
  systemd.paths.lilac-stop = {
    description = "Stop Lilac when ${baseDir}/stop.flag is written";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${baseDir}/stop.flag";
      Unit = "lilac-stop.service";
    };
  };
  systemd.services.lilac-stop = {
    description = "Stop Lilac (restore trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl stop lilac.service";
    };
  };
}
