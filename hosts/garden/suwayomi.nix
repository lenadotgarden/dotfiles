{ config, lib, pkgs, ... }:

let
  port = 4570;
  hostname = "manga.lena.sh";
  # Petit (config, base H2, extensions, miniatures) : 2e volume Oracle, jamais sur /.
  dataDir = "/mnt/storage2/.garden-data/suwayomi";
  # Le gros (chapitres téléchargés en .cbz) : Storage Box Hetzner (chiffrée).
  dlDir = "/mnt/hermes/suwayomi/downloads";
  backupDir = "/mnt/hermes/backups/suwayomi";
  secretDir = "/var/lib/suwayomi-secret";
  docker = config.virtualisation.docker.package;
  # uid/gid de l'utilisateur hermes = propriétaire du montage Storage Box (rclone --uid/--gid)
  uid = "10000:10000";
  # Fournis par Léna (hors dépôt, dépôt public) :
  kiyomiEnv = "/var/lib/hermes/.hermes/secrets/kiyomi.env";
  mangadexEnv = "/var/lib/hermes/.hermes/secrets/mangadex.env";

  composeFile = pkgs.writeText "suwayomi-compose.yml" ''
    services:
      suwayomi:
        image: ghcr.io/suwayomi/suwayomi-server:stable
        restart: unless-stopped
        user: "${uid}"
        logging:
          driver: journald
        ports:
          - "172.30.0.1:${toString port}:4567"
        env_file:
          - ${secretDir}/env
        environment:
          TZ: Europe/Paris
          AUTH_MODE: basic_auth
          # .cbz obligatoire pour Kiyomi
          DOWNLOAD_AS_CBZ: "true"
          # dépôt d'extensions Keiyoushi (Mihon)
          EXTENSION_STORES: '["https://raw.githubusercontent.com/keiyoushi/extensions/repo/index.min.json"]'
          UPDATE_INTERVAL: "12"
          JAVA_TOOL_OPTIONS: "-Xmx1g"
        volumes:
          # l'ordre compte : downloads d'abord (sinon ignoré)
          - ${dlDir}:/home/suwayomi/.local/share/Tachidesk/downloads
          - ${dataDir}/files:/home/suwayomi/.local/share/Tachidesk
  '';

  kiyomiCompose = pkgs.writeText "kiyomi-compose.yml" ''
    services:
      kiyomi:
        # pas d'image publiée : build depuis le dépôt (commit épinglé)
        build:
          context: https://github.com/dhonus/kiyomi.git#b9784442e56e040b941fbe2f3e2d4cc1a025fc38
        image: kiyomi-local:b978444
        restart: unless-stopped
        user: "${uid}"
        logging:
          driver: journald
        env_file:
          - ${kiyomiEnv}
        environment:
          KIYOMI_MANGA_DIR: /manga
          KIYOMI_CACHE_PATH: /cache/kiyomi.cache
          # on garde les .cbz : Suwayomi les considère comme téléchargés
          KIYOMI_DELETE: "false"
          KIYOMI_SIZE_LIMIT_MB: "25"
          RUST_LOG: info
        volumes:
          - ${dlDir}:/manga
          - ${dataDir}/kiyomi-cache:/cache
  '';
in
{
  ############################################################
  # Suwayomi (serveur Mihon) + Kiyomi (.cbz -> Kindle) + synchro MangaDex.
  # Stockage : chapitres sur la Storage Box, données légères sur le 2e volume,
  # rien de volumineux sur /. Accès : Traefik (manga.lena.sh), tailnet seulement.
  ############################################################

  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 root root -"
    "d ${dataDir}/files 0750 10000 10000 -"
    "d ${dataDir}/kiyomi-cache 0750 10000 10000 -"
  ];

  systemd.services.suwayomi-secret = {
    description = "Génère le mot de passe Suwayomi";
    before = [ "suwayomi.service" ];
    requiredBy = [ "suwayomi.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      install -d -m 0755 ${secretDir}
      if [ ! -s ${secretDir}/env ]; then
        umask 077
        pw=$(${pkgs.openssl}/bin/openssl rand -hex 12)
        printf 'AUTH_USERNAME=lena\nAUTH_PASSWORD=%s\n' "$pw" > ${secretDir}/env
        printf '%s' "$pw" > ${secretDir}/admin-password
      fi
      # lisible par l'agent Hermes pour te le communiquer
      chgrp hermes ${secretDir}/admin-password 2>/dev/null || true
      chmod 0640 ${secretDir}/admin-password
    '';
  };

  systemd.services.suwayomi = {
    description = "Suwayomi (docker compose)";
    # Wants (pas Requires) pour la Storage Box : injoignable ne doit pas bloquer le boot.
    after = [ "docker.service" "suwayomi-secret.service" "garden-docker-network.service" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    requires = [ "docker.service" "suwayomi-secret.service" ];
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
      ExecStartPre = pkgs.writeShellScript "suwayomi-pre" ''
        # sans la Storage Box, on ne crée surtout pas /mnt/hermes en local
        mountpoint -q /mnt/hermes
        mkdir -p ${dlDir}
      '';
      ExecStart = "${docker}/bin/docker compose -p suwayomi -f ${composeFile} up -d --remove-orphans";
      ExecStop = "${docker}/bin/docker compose -p suwayomi -f ${composeFile} down";
    };
  };

  # Kiyomi démarre seulement quand Léna a déposé kiyomi.env (SMTP + adresse Kindle).
  # Premier démarrage = compilation Rust (long) : d'où le timeout large.
  systemd.services.kiyomi = {
    description = "Kiyomi (docker compose) : .cbz -> Kindle";
    after = [ "docker.service" "suwayomi.service" "garden-docker-network.service" "mnt-storage2.mount" "rclone-hermes-mount.service" ];
    requires = [ "docker.service" ];
    wants = [ "rclone-hermes-mount.service" ];
    unitConfig = {
      RequiresMountsFor = [ "/mnt/storage2" ];
      ConditionPathExists = kiyomiEnv;
    };
    wantedBy = [ "multi-user.target" ];
    path = [ docker pkgs.git pkgs.coreutils pkgs.util-linux ];
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = 3600;
      Restart = "on-failure";
      RestartSec = 120;
      ExecStartPre = pkgs.writeShellScript "kiyomi-pre" ''
        mountpoint -q /mnt/hermes
        mkdir -p ${dlDir}
      '';
      ExecStart = "${docker}/bin/docker compose -p kiyomi -f ${kiyomiCompose} up -d --build --remove-orphans";
      ExecStop = "${docker}/bin/docker compose -p kiyomi -f ${kiyomiCompose} down";
    };
  };
  # Relance l'unité quand le fichier apparaît après le boot.
  systemd.paths.kiyomi = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathExists = kiyomiEnv;
  };

  # Scrobble Suwayomi -> MangaDex (chapitres lus), toutes les 10 min.
  # Inactif tant que mangadex.env (client API personnel + identifiants) n'existe pas.
  systemd.services.suwayomi-mangadex-sync = {
    description = "Suwayomi -> MangaDex (chapitres lus)";
    after = [ "suwayomi.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = [ mangadexEnv "${secretDir}/env" ];
    environment = {
      SUWAYOMI_URL = "http://172.30.0.1:${toString port}";
      SUWAYOMI_USER = "lena";
      STATE_DIR = "/var/lib/suwayomi-mangadex-sync";
    };
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "suwayomi-mangadex-sync";
      EnvironmentFile = [ mangadexEnv "${secretDir}/env" ];
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./suwayomi-mangadex-sync.py}";
    };
  };
  systemd.timers.suwayomi-mangadex-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitInactiveSec = "10min"; };
  };

  # Sauvegarde nocturne de la config Suwayomi (sans les chapitres) -> Storage Box, 14 jours.
  systemd.services.suwayomi-backup = {
    description = "Sauvegarde Suwayomi vers la Storage Box";
    path = [ pkgs.gnutar pkgs.gzip pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      install -d ${backupDir}
      tar czf ${backupDir}/suwayomi-$(date +%F).tar.gz -C ${dataDir} --exclude=files/downloads files
      find ${backupDir} -name 'suwayomi-*' -mtime +14 -delete
    '';
  };
  systemd.timers.suwayomi-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 04:15:00"; Persistent = true; };
  };

  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  system.activationScripts.traefikSuwayomiRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "suwayomi.yml" ''
        http:
          routers:
            suwayomi-router:
              rule: Host(`${hostname}`)
              service: suwayomi-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            suwayomi-router-secure:
              rule: Host(`${hostname}`)
              service: suwayomi-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - netbird-only
          services:
            suwayomi-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/suwayomi.yml
    fi
  '';
}
