{ config, lib, pkgs, ... }:

let
  port = 4110;
  hostname = "koito.lena.sh";
  # Postgres sur le 2e volume Oracle (disque bloc local), comme Teable.
  dataDir = "/mnt/storage2/.garden-data/koito";
  secretDir = "/var/lib/koito-secret";
  backupDir = "/mnt/hermes/backups/koito"; # Storage Box Hetzner (chiffré)
  docker = config.virtualisation.docker.package;
  # Identifiants Last.fm (pseudo, clé API) : hors dépôt (dépôt public), lus par root.
  lastfmEnv = "/var/lib/hermes/.hermes/secrets/lastfm.env";

  composeFile = pkgs.writeText "koito-compose.yml" ''
    services:
      koito:
        image: gabehf/koito:latest
        restart: always
        logging:
          driver: journald
        ports:
          - "172.30.0.1:${toString port}:4110"
          - "100.95.31.43:${toString port}:4110"
        volumes:
          - ${dataDir}/config:/etc/koito:rw
        environment:
          - TZ=Europe/Paris
          - KOITO_SQLITE_ENABLED=true
          # MusicBrainz coupé : trop lent/instable pour l'import de 22 000 écoutes (pas d'alias d'artistes)
          - KOITO_DISABLE_MUSICBRAINZ=true
          - KOITO_DEFAULT_USERNAME=admin
          - KOITO_DEFAULT_PASSWORD=''${KOITO_ADMIN_PASSWORD}
          - KOITO_ALLOWED_HOSTS=${hostname},172.30.0.1:${toString port},garden.tail6e9c9b.ts.net:8448,100.95.31.43:${toString port},${hostname}:${toString port}
   '';
in
{
  ############################################################
  # Koito (scrobbler ListenBrainz-compatible, SQLite, remplace Maloja) + synchro Last.fm.
  # koito-lastfm-sync : 1er passage = import de tout l'historique Last.fm,
  # ensuite relève les nouvelles écoutes toutes les 2 min.
  # Accès : Traefik (koito.lena.sh), même protection que Teable.
  ############################################################

  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 root root -"
    "d ${dataDir}/config 0755 root root -"
    "d ${dataDir}/db 0755 root root -"
  ];

  systemd.services.koito-secret = {
    description = "Génère les secrets Koito";
    before = [ "koito.service" ];
    requiredBy = [ "koito.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      install -d -m 0755 ${secretDir}
      if [ ! -s ${secretDir}/env ]; then
        umask 077
        pg=$(${pkgs.openssl}/bin/openssl rand -hex 24)
        ad=$(${pkgs.openssl}/bin/openssl rand -hex 12)
        printf 'POSTGRES_PASSWORD=%s\nKOITO_ADMIN_PASSWORD=%s\n' "$pg" "$ad" > ${secretDir}/env
        printf '%s' "$ad" > ${secretDir}/admin-password
      fi
      # lisible par l'agent Hermes (groupe hermes) pour te le communiquer
      chgrp hermes ${secretDir}/admin-password 2>/dev/null || true
      chmod 0640 ${secretDir}/admin-password
    '';
  };

  systemd.services.koito = {
    description = "Koito (docker compose)";
    after = [ "tailscaled.service" "docker.service" "koito-secret.service" "garden-docker-network.service" "mnt-storage2.mount" ];
    requires = [ "docker.service" "koito-secret.service" ];
    unitConfig.RequiresMountsFor = [ "/mnt/storage2" ];
    wantedBy = [ "multi-user.target" ];
    path = [ docker ];
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = 900;
      Restart = "on-failure";
      RestartSec = 30;
      ExecStart = "${docker}/bin/docker compose -p koito --env-file ${secretDir}/env -f ${composeFile} up -d --remove-orphans";
      ExecStop = "${docker}/bin/docker compose -p koito --env-file ${secretDir}/env -f ${composeFile} down";
    };
  };

  systemd.services.koito-lastfm-sync = {
    description = "Last.fm -> Koito (import + synchro)";
    after = [ "koito.service" "network-online.target" ];
    requires = [ "koito.service" ];
    wants = [ "network-online.target" ];
    environment = {
      KOITO_URL = "http://172.30.0.1:${toString port}";
      KOITO_PASSWORD_FILE = "${secretDir}/admin-password";
      STATE_DIR = "/var/lib/koito-sync";
    };
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "koito-sync";
      EnvironmentFile = lastfmEnv;
      # l'import initial dépend du débit MusicBrainz (1 req/s) : pas de limite
      TimeoutStartSec = "infinity";
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./koito-lastfm-sync.py}";
    };
  };
  systemd.timers.koito-lastfm-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "3min"; OnUnitInactiveSec = "2min"; };
  };

  # Sauvegarde nocturne : dump Postgres -> Storage Box, 14 jours.
  systemd.services.koito-backup = {
    description = "Sauvegarde Koito vers la Storage Box";
    path = [ pkgs.sqlite pkgs.gzip pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      install -d ${backupDir}
      d=$(date +%F)
      f=$(find ${dataDir}/config -maxdepth 2 \( -name "*.db" -o -name "*.sqlite*" \) | head -1)
      if [ -n "$f" ]; then sqlite3 "$f" ".backup '${backupDir}/koito-$d.sqlite'"; fi
      find ${backupDir} -name 'koito-*' -mtime +14 -delete
    '';
  };
  systemd.timers.koito-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 03:55:00"; Persistent = true; };
  };

  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  system.activationScripts.traefikKoitoRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "koito.yml" ''
        http:
          routers:
            koito-router:
              rule: Host(`${hostname}`)
              service: koito-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            koito-router-secure:
              rule: Host(`${hostname}`)
              service: koito-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - netbird-only
          services:
            koito-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/koito.yml
    fi
  '';

  # HTTPS pour les clients mobiles (Mornye refuse http hors reseau local) :
  # `tailscale serve` termine le TLS (certificat MagicDNS) et proxy vers Koito.
  # Adresse : https://garden.tail6e9c9b.ts.net:8448
  systemd.services.koito-tailscale-serve = {
    description = "Koito HTTPS front (tailscale serve :8448 -> 172.30.0.1:${toString port})";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" "network-online.target" "koito.service" ];
    wants = [ "tailscaled.service" "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = 300;
      ExecStart = pkgs.writeShellScript "koito-tailscale-serve" ''
        set -eu
        ts=${config.services.tailscale.package}/bin/tailscale
        for _ in $(seq 1 60); do $ts status >/dev/null 2>&1 && break; sleep 1; done
        exec ${pkgs.coreutils}/bin/timeout 45 $ts serve --bg --yes --https=8448 http://172.30.0.1:${toString port}
      '';
    };
  };
}
