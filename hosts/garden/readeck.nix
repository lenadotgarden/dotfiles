{ config, lib, pkgs, ... }:

let
  port = 8100;
  hostname = "readeck.lena.sh";
  # Base SQLite + config sur le 2e volume (jamais de SQLite sur un montage réseau).
  stateDir = "/mnt/storage2/.garden-data/readeck";
  # Contenu des favoris (archives, images) sur la Storage Box Hetzner (chiffré).
  dataDir = "/mnt/hermes/readeck/data";
  backupDir = "/mnt/hermes/backups/readeck";
  secretDir = "/var/lib/readeck-secret";
  docker = config.virtualisation.docker.package;

  composeFile = pkgs.writeText "readeck-compose.yml" ''
    services:
      readeck:
        image: codeberg.org/readeck/readeck:latest
        restart: always
        user: "10000:10000"
        logging:
          driver: journald
        ports:
          - "172.30.0.1:${toString port}:8000"
          - "100.95.31.43:${toString port}:8000"
        volumes:
          - ${stateDir}/config:/readeck
          - ${stateDir}/db:/db
          - ${dataDir}:/data
        environment:
          - TZ=Europe/Paris
          - READECK_LOG_FORMAT=text
          - READECK_SERVER_HOST=0.0.0.0
          - READECK_SERVER_PORT=8000
          - READECK_DATA_DIRECTORY=/data
          - READECK_DATABASE_SOURCE=sqlite3:/db/db.sqlite3
          - READECK_SECRET_KEY=''${READECK_SECRET_KEY}
          - READECK_ALLOWED_HOSTS=${hostname},172.30.0.1,100.95.31.43
  '';
in
{
  ############################################################
  # Readeck (lecture différée : sauvegarde les pages web en local).
  # Fichiers des favoris sur /mnt/hermes (Storage Box), base SQLite sur /mnt/storage2.
  # Accès : Traefik (readeck.lena.sh), réservé au réseau privé (netbird-only).
  ############################################################

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0755 hermes hermes -"
    "d ${stateDir}/config 0755 hermes hermes -"
    "d ${stateDir}/db 0755 hermes hermes -"
  ];

  systemd.services.readeck-secret = {
    description = "Génère la clé secrète Readeck";
    before = [ "readeck.service" ];
    requiredBy = [ "readeck.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      install -d -m 0700 ${secretDir}
      if [ ! -s ${secretDir}/env ]; then
        umask 077
        printf 'READECK_SECRET_KEY=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 48)" > ${secretDir}/env
      fi
    '';
  };

  systemd.services.readeck = {
    description = "Readeck (docker compose)";
    after = [ "tailscaled.service" "docker.service" "readeck-secret.service" "garden-docker-network.service" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    requires = [ "docker.service" "readeck-secret.service" ];
    wants = [ "rclone-hermes-mount.service" ];
    unitConfig.RequiresMountsFor = [ "/mnt/storage2" ];
    wantedBy = [ "multi-user.target" ];
    path = [ docker pkgs.coreutils pkgs.util-linux ];
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = 900;
      Restart = "on-failure";
      RestartSec = 60;
      ExecStartPre = pkgs.writeShellScript "readeck-pre" ''
        # sans la Storage Box, on ne crée surtout pas /mnt/hermes en local
        mountpoint -q /mnt/hermes
        mkdir -p ${dataDir}
        chown 10000:10000 ${stateDir} ${stateDir}/config ${stateDir}/db 2>/dev/null || true
      '';
      ExecStart = "${docker}/bin/docker compose -p readeck --env-file ${secretDir}/env -f ${composeFile} up -d --remove-orphans";
      ExecStop = "${docker}/bin/docker compose -p readeck --env-file ${secretDir}/env -f ${composeFile} down";
    };
  };

  # Sauvegarde nocturne de la base -> Storage Box, 14 jours.
  systemd.services.readeck-backup = {
    description = "Sauvegarde Readeck vers la Storage Box";
    path = [ pkgs.sqlite pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      install -d ${backupDir}
      [ -f ${stateDir}/db/db.sqlite3 ] && sqlite3 ${stateDir}/db/db.sqlite3 ".backup '${backupDir}/readeck-$(date +%F).sqlite'"
      find ${backupDir} -name 'readeck-*' -mtime +14 -delete
    '';
  };
  systemd.timers.readeck-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 04:05:00"; Persistent = true; };
  };

  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  system.activationScripts.traefikReadeckRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "readeck.yml" ''
        http:
          routers:
            readeck-router:
              rule: Host(`${hostname}`)
              service: readeck-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            readeck-router-secure:
              rule: Host(`${hostname}`)
              service: readeck-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - netbird-only
          services:
            readeck-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/readeck.yml
    fi
  '';
}
