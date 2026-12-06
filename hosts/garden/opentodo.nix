{ config, lib, pkgs, ... }:

let
  port = 3130;
  hostname = "tasks.lena.sh"; # même nom que l'ancien Vikunja : DNS et certificat déjà en place
  version = "1.16.0";
  # Données sur le volume Oracle (le disque de boot est presque plein).
  dataDir = "/mnt/storage2/.garden-data/opentodo";
  backupDir = "/mnt/hermes/backups/opentodo"; # Storage Box Hetzner (chiffré)

  # Binaire officiel unique (Go, statique, web app embarquée), épinglé par hash
  # (SHA256SUMS de la release v${version}). Pas de paquet nixpkgs.
  opentodo = pkgs.stdenvNoCC.mkDerivation {
    pname = "opentodo";
    inherit version;
    src = pkgs.fetchurl {
      url = "https://github.com/OpenTodoApp/OpenTodo/releases/download/v${version}/opentodo-linux-arm64";
      hash = "sha256-hQXVsZ82ZbQ/3nNA8iNXOFpXD5D524L2yE20CuP7Wuo=";
    };
    dontUnpack = true;
    installPhase = ''
      install -Dm755 $src $out/bin/opentodo
    '';
  };
in
{
  ############################################################
  # OpenTodo - gestionnaire de tâches local-first (remplace Vikunja).
  # Binaire de la release GitHub, SQLite dans ${dataDir}.
  # MCP intégré sur /mcp (lecture + écriture agent, activé au premier
  # démarrage par OPENTODO_MCP / OPENTODO_MCP_WRITES).
  # Accès : Tailscale uniquement via Traefik (tasks.lena.sh), et en direct
  # sur localhost:${toString port} pour l'agent Hermes (MCP).
  ############################################################

  users.users.opentodo = { isSystemUser = true; group = "opentodo"; };
  users.groups.opentodo = { };

  systemd.tmpfiles.rules = [
    "d ${dataDir} 0700 opentodo opentodo -"
  ];

  systemd.services.opentodo = {
    description = "OpenTodo";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    unitConfig.RequiresMountsFor = [ "/mnt/storage2" ];
    environment = {
      OPENTODO_ADDR = "0.0.0.0:${toString port}"; # joignable via Tailscale, port non ouvert publiquement
      OPENTODO_DATA_DIR = dataDir;
      OPENTODO_BASE_URL = "https://${hostname}";
      OPENTODO_MCP = "true";
      OPENTODO_MCP_WRITES = "true";
      TZ = "Europe/Paris";
    };
    serviceConfig = {
      ExecStart = "${opentodo}/bin/opentodo";
      User = "opentodo";
      Group = "opentodo";
      Restart = "on-failure";
      RestartSec = 10;
      ReadWritePaths = [ dataDir ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  # Sauvegarde nocturne -> Storage Box (rclone crypt), 14 jours de rétention.
  systemd.services.opentodo-backup = {
    description = "Sauvegarde OpenTodo vers la Storage Box";
    path = [ pkgs.gnutar pkgs.gzip pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      install -d ${backupDir}
      tar czf ${backupDir}/opentodo-$(date +%F).tar.gz -C ${dataDir} .
      find ${backupDir} -name 'opentodo-*.tar.gz' -mtime +14 -delete
    '';
  };
  systemd.timers.opentodo-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 03:45:00"; Persistent = true; };
  };

  # Traefik (br-proxy) doit pouvoir atteindre OpenTodo pour tasks.lena.sh.
  networking.firewall.interfaces.br-proxy.allowedTCPPorts = [ port ];

  # Route Traefik versionnée ici (sans secret), copiée à chaque activation
  # dans le dossier dynamic. Même fichier (tasks.yml) que l'ancien Vikunja :
  # il est simplement remplacé.
  system.activationScripts.traefikTasksRoute = ''
    if [ -d /srv/garden/traefik/dynamic ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${pkgs.writeText "tasks.yml" ''
        http:
          routers:
            tasks-router:
              rule: Host(`${hostname}`)
              service: tasks-service
              entryPoints:
                - web
              middlewares:
                - redirect-to-https
            tasks-router-secure:
              rule: Host(`${hostname}`)
              service: tasks-service
              entryPoints:
                - websecure
              tls:
                certResolver: letsencrypt
              middlewares:
                - netbird-only
          services:
            tasks-service:
              loadBalancer:
                servers:
                  - url: http://172.30.0.1:${toString port}
                passHostHeader: true
      ''} /srv/garden/traefik/dynamic/tasks.yml
    fi
  '';

  # Nettoyage de l'ancien Vikunja (données, secret de session). Sans effet
  # une fois les dossiers disparus.
  system.activationScripts.removeVikunja = ''
    ${pkgs.coreutils}/bin/rm -rf /var/lib/vikunja /var/lib/private/vikunja /var/lib/vikunja-secret
    ${pkgs.coreutils}/bin/rm -f /srv/garden/traefik/dynamic/vikunja.yml
  '';
}
