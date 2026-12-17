{ config, lib, pkgs, ... }:

let
  port = 3140;
  hostname = "grist.lena.sh";
  # Live copy of the Grist documents: local disk (SQLite needs a real POSIX fs).
  # Treated as a disposable cache, the reference copy is the hourly backup on the Storage Box.
  dataDir = "/mnt/storage2/.garden-data/grist";
  secretDir = "/var/lib/grist-secret";
  backupDir = "/mnt/hermes/backups/grist"; # Storage Box Hetzner (chiffré)
  docker = config.virtualisation.docker.package;

  composeFile = pkgs.writeText "grist-compose.yml" ''
    services:
      grist:
        image: gristlabs/grist-oss:latest
        container_name: grist
        restart: always
        ports:
          - "172.30.0.1:${toString port}:8484"
          - "100.95.31.43:${toString port}:8484"
        volumes:
          - ${dataDir}/persist:/persist:rw
        env_file:
          - ${secretDir}/env
        environment:
          - TZ=Europe/Paris
          - APP_HOME_URL=http://${hostname}:${toString port}
          - GRIST_DEFAULT_EMAIL=lena@lena.sh
          - GRIST_SANDBOX_FLAVOR=pyodide
          - GRIST_ORG_IN_PATH=true
          - GRIST_IN_SERVICE=true
        networks:
          - grist
      lilac-studio:
        image: node:22-alpine
        container_name: lilac-studio
        restart: always
        working_dir: /app
        command: ["node", "server.js"]
        ports:
          - "100.95.31.43:3150:3150"
        volumes:
          - /var/lib/hermes/work/lilac/studio:/app:ro
          - /var/lib/hermes/.hermes/secrets/grist.env:/run/lilac.env:ro
          - /var/lib/hermes/.hermes/secrets/radicale.env:/run/radicale.env:ro
        environment:
          - TZ=Europe/Paris
          - HOST=0.0.0.0
          - PORT=3150
          - LILAC_ENV=/run/lilac.env
          - CALDAV_ENV=/run/radicale.env
          - LILAC_BUILD=2026-12-17-v0.10
          - GRIST_URL=http://grist:8484
        depends_on:
          - grist
        networks:
          - grist
          - proxy
    networks:
      grist:
        name: grist-network
        driver: bridge
      proxy:
        external: true
  '';
in
{
  ############################################################
  # Grist (Lilac, dashboard de créations). Remplace Teable.
  # Accès : tailnet seulement via Traefik. Sauvegarde horaire cohérente
  # (API sqlite backup) vers la Storage Box, 30 jours.
  ############################################################

  systemd.tmpfiles.rules = [ "d ${dataDir} 0755 root root -" "d ${dataDir}/persist 0755 root root -" ];

  systemd.services.grist-secret = {
    description = "Génère les secrets Grist";
    before = [ "grist.service" ];
    requiredBy = [ "grist.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      install -d -m 0700 ${secretDir}
      if [ ! -s ${secretDir}/env ]; then
        umask 077
        echo "GRIST_SESSION_SECRET=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > ${secretDir}/env
      fi
    '';
  };

  systemd.services.grist = {
    description = "Grist (docker compose)";
    after = [ "docker.service" "tailscaled.service" "grist-secret.service" "garden-docker-network.service" "mnt-storage2.mount" ];
    requires = [ "docker.service" "grist-secret.service" ];
    unitConfig.RequiresMountsFor = [ "/mnt/storage2" ];
    wantedBy = [ "multi-user.target" ];
    path = [ docker ];
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = 900;
      ExecStart = "${docker}/bin/docker compose -p grist -f ${composeFile} up -d --remove-orphans";
      ExecStop = "${docker}/bin/docker compose -p grist -f ${composeFile} down";
    };
  };

  # Hourly consistent copy of every document (sqlite backup API, safe while open).
  systemd.services.grist-backup = {
    description = "Sauvegarde Grist vers la Storage Box";
    path = [ docker pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      d=$(date +%F-%H)
      install -d ${backupDir}/$d
      docker exec -i grist python3 - <<'PY'
import glob, os, sqlite3
os.makedirs('/tmp/gb', exist_ok=True)
for f in glob.glob('/persist/docs/*.grist'):
    dst = '/tmp/gb/' + os.path.basename(f)
    s = sqlite3.connect('file:' + f + '?mode=ro', uri=True); t = sqlite3.connect(dst)
    s.backup(t); t.close(); s.close()
PY
      docker cp grist:/tmp/gb/. ${backupDir}/$d/
      docker exec grist rm -rf /tmp/gb
      find ${backupDir} -mindepth 1 -maxdepth 1 -mtime +30 -exec rm -rf {} +
    '';
  };
  systemd.timers.grist-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "hourly"; Persistent = true; };
  };

  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  system.activationScripts.traefikGristRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "grist.yml" ''
        http:
          routers:
            grist-router:
              rule: Host(`${hostname}`)
              service: grist-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            grist-router-secure:
              rule: Host(`${hostname}`)
              service: grist-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - netbird-only
          services:
            grist-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/grist.yml
    fi
  '';
}
