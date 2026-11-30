{ config, lib, pkgs, ... }:

let
  port = 3120;
  hostname = "tube.lena.sh";
  # Bibliothèque (petits JSON) sur le 2e volume Oracle, pas sur / ni dans le store.
  dataDir = "/mnt/storage2/.garden-data/tubehaus";
  # Espace de travail des sauvegardes hors-ligne (gros fichiers temporaires) :
  # Storage Box Hetzner, pour ne rien écrire sur les disques locaux.
  dlDir = "/mnt/hermes/tubehaus/dl";
  backupDir = "/mnt/hermes/backups/tubehaus";
  docker = config.virtualisation.docker.package;

  composeFile = pkgs.writeText "tubehaus-compose.yml" ''
    services:
      web:
        # pages + Caddy (route tout vers le serveur), un seul port
        image: ghcr.io/biolend83/tubehaus-web:latest
        restart: unless-stopped
        ports:
          - "172.30.0.1:${toString port}:8080"
        environment:
          TUBEHAUS_AUTH: auto
        logging:
          driver: json-file
          options: { max-size: "5m", max-file: "2" }
        depends_on:
          - tubehaus
      tubehaus:
        image: ghcr.io/biolend83/tubehaus:latest
        restart: unless-stopped
        cap_add: [NET_ADMIN]
        init: true
        environment:
          TZ: Europe/Paris
          HT_PUBLIC_URL: https://${hostname}
          HT_DOWNLOAD_DIR: /dl
          HT_SAVED_MAX_GB: "5"
          HT_VID_PREFETCH: "2"
        volumes:
          - ${dataDir}/data:/data
          - ${dataDir}/warp:/var/lib/cloudflare-warp
          - ${dlDir}:/dl
        logging:
          driver: json-file
          options: { max-size: "5m", max-file: "2" }
      bgutil:
        image: brainicism/bgutil-ytdlp-pot-provider
        restart: unless-stopped
        network_mode: "service:tubehaus"
        logging:
          driver: json-file
          options: { max-size: "5m", max-file: "2" }
  '';
in
{
  ############################################################
  # TubeHaus (client YouTube privé, web). Données sur le 2e volume Oracle,
  # fichiers temporaires de téléchargement sur la Storage Box, rien sur /.
  # Accès : Traefik (tube.lena.sh), tailnet seulement (middleware netbird-only).
  # Code de première configuration : journalctl -u tubehaus / docker compose logs.
  ############################################################

  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 root root -"
    "d ${dataDir}/data 0755 root root -"
    "d ${dataDir}/warp 0755 root root -"
  ];

  systemd.services.tubehaus = {
    description = "TubeHaus (docker compose)";
    # Wants (pas Requires) pour la Storage Box : injoignable ne doit pas bloquer le boot.
    after = [ "docker.service" "garden-docker-network.service" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    requires = [ "docker.service" ];
    wants = [ "rclone-hermes-mount.service" ];
    unitConfig.RequiresMountsFor = [ "/mnt/storage2" ];
    wantedBy = [ "multi-user.target" ];
    path = [ docker pkgs.coreutils pkgs.util-linux ];
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = 900;
      Restart = "on-failure"; # DNS pas encore prêt au premier démarrage
      RestartSec = 60;
      ExecStartPre = pkgs.writeShellScript "tubehaus-pre" ''
        # sans la Storage Box, on ne crée surtout pas /mnt/hermes en local
        mountpoint -q /mnt/hermes
        mkdir -p ${dlDir}
      '';
      ExecStart = "${docker}/bin/docker compose -p tubehaus -f ${composeFile} up -d --remove-orphans";
      ExecStop = "${docker}/bin/docker compose -p tubehaus -f ${composeFile} down";
    };
  };

  # Sauvegarde nocturne de la bibliothèque (petite) vers la Storage Box, 14 jours.
  systemd.services.tubehaus-backup = {
    description = "Sauvegarde TubeHaus vers la Storage Box";
    path = [ pkgs.gnutar pkgs.gzip pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      install -d ${backupDir}
      tar czf ${backupDir}/tubehaus-data-$(date +%F).tar.gz -C ${dataDir} data
      find ${backupDir} -name 'tubehaus-*' -mtime +14 -delete
    '';
  };
  systemd.timers.tubehaus-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 04:05:00"; Persistent = true; };
  };

  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  system.activationScripts.traefikTubehausRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "tubehaus.yml" ''
        http:
          routers:
            tubehaus-router:
              rule: Host(`${hostname}`)
              service: tubehaus-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            tubehaus-router-secure:
              rule: Host(`${hostname}`)
              service: tubehaus-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - netbird-only
          services:
            tubehaus-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/tubehaus.yml
    fi
  '';
}
