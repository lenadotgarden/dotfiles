{ config, lib, pkgs, ... }:

let
  port = 3160;
  # Adresse Tailscale de garden : Fern n'écoute QUE là (FERN_BIND). Jamais 0.0.0.0.
  bindAddress = "100.95.31.43";
  stateDir = "/var/lib/fern";
  appDir = "${stateDir}/app"; # checkout épinglé, peuplé par fern-update
  dataDir = "${stateDir}/data"; # base SQLite
  backupDir = "${stateDir}/backups";
  vaultDir = "/opt/vault";
  # Secrets FERN_* (clé de l'API Hermes). Hors dépôt et hors store, créé à la main.
  envFile = "/var/lib/hermes/.hermes/secrets/fern.env";
  node = pkgs.nodejs_26; # Fern exige node >= 26 (node:sqlite, TypeScript natif)
  mainTs = "${appDir}/apps/server/src/main.ts";

  # Configuration non secrète. fern.env peut tout surcharger (EnvironmentFile
  # l'emporte sur Environment=), par exemple FERN_ALLOWED_HOSTS.
  fernEnv = {
    FERN_DB = "${dataDir}/fern.sqlite";
    FERN_VAULT = vaultDir;
    FERN_BIND = bindAddress;
    FERN_PORT = toString port;
    FERN_WEB_DIST = "${appDir}/apps/web/dist";
    FERN_BACKUP_DIR = backupDir;
    # API server de Hermes (modules/hermes/real-agent.nix), loopback seulement.
    FERN_HERMES_URL = "http://127.0.0.1:8642";
    FERN_ALLOWED_HOSTS = "garden";
    FERN_TIME_ZONE = "Europe/Paris";
  };

  # Commande `fern-cli ...` pour l'admin (token create, doctor, backup now...) :
  # même environnement que le service, lancée en tant que hermes.
  fernCli = pkgs.writeShellScriptBin "fern-cli" ''
    set -eu
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") fernEnv)}
    if [ -r ${envFile} ]; then set -a; . ${envFile}; set +a; fi
    cd ${appDir}
    exec ${node}/bin/node ${mainTs} "$@"
  '';

  # Met le checkout sur une ref (branche, tag ou sha), installe et construit.
  # Appelé par le service fern-update ou à la main : `fern-update [ref]`.
  fernUpdate = pkgs.writeShellScriptBin "fern-update" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ node pkgs.git pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.bash ]}:/var/lib/hermes/.local/bin
    export HOME=${stateDir}/home
    export npm_config_cache=${stateDir}/home/.npm
    export GH_CONFIG_DIR=/var/lib/hermes/.config/gh
    export GIT_TERMINAL_PROMPT=0
    repo=https://github.com/lenadotgarden/fern-app.git
    ref="''${1:-}"
    if [ -z "$ref" ]; then ref="$(cat ${stateDir}/REF 2>/dev/null || echo main)"; fi

    mkdir -p "$HOME" ${appDir}
    cd ${appDir}
    if [ ! -d .git ]; then git init -q .; git remote add origin "$repo"; fi
    # Identifiants GitHub du compte hermes (gh), jamais écrits dans le checkout.
    git_ro() { git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }
    git_ro fetch -q --prune --tags origin '+refs/heads/*:refs/remotes/origin/*'
    sha="$(git rev-parse --verify -q "origin/$ref^{commit}" || git rev-parse --verify -q "refs/tags/$ref^{commit}" || git rev-parse --verify -q "$ref^{commit}" || true)"
    if [ -z "$sha" ]; then echo "fern-update: unknown ref '$ref'" >&2; exit 1; fi

    previous="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
    # Copie cohérente de la base avant de changer le code (migrations possibles).
    if [ -n "$previous" ] && [ -f ${dataDir}/fern.sqlite ] && [ -r ${envFile} ]; then
      ${fernCli}/bin/fern-cli backup now || echo "fern-update: pre-update backup failed" >&2
    fi

    git checkout -q --force --detach "$sha"
    git clean -fdq -e node_modules
    npm ci --ignore-scripts --no-audit --no-fund
    npm run build -w @fern/web
    test -f apps/web/dist/index.html
    [ -z "$previous" ] || echo "$previous" > ${stateDir}/PREVIOUS
    echo "$sha" > ${stateDir}/DEPLOYED
    echo "fern-update: now at $sha (previous: ''${previous:-none}). Restart with: sudo systemctl restart fern"
  '';
in
{
  ############################################################
  # Fern - tâches, vault Markdown, agents (github.com/lenadotgarden/fern-app).
  # Service systemd `fern` sous l'utilisateur hermes, depuis un checkout épinglé
  # (/var/lib/fern/app) mis à jour À LA DEMANDE par `fern-update` (jamais au
  # boot). Joignable sur http://${bindAddress}:${toString port} (tailnet
  # seulement : pas de route Traefik, pas de port sur br-proxy).
  # Procédure complète : docs/DEPLOY.md du dépôt fern-app.
  ############################################################

  environment.systemPackages = [ fernCli fernUpdate ];

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0750 hermes hermes -"
    "d ${appDir} 0750 hermes hermes -"
    "d ${dataDir} 0750 hermes hermes -"
    "d ${backupDir} 0750 hermes hermes -"
    "d ${stateDir}/home 0750 hermes hermes -"
  ];

  # Mise à jour à la demande : `sudo systemctl start fern-update` (ref dans
  # ${stateDir}/REF, défaut main) ou, sans sudo, `fern-update <ref>` en tant que hermes.
  systemd.services.fern-update = {
    description = "Fern : checkout de la ref demandée, npm ci, build web";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = "hermes";
      Group = "hermes";
      ExecStart = "${fernUpdate}/bin/fern-update";
      # Redémarre Fern seulement si la mise à jour a réussi (+ = privilégié).
      ExecStartPost = "+${pkgs.systemd}/bin/systemctl try-restart fern.service";
      TimeoutStartSec = 900;
      ReadWritePaths = [ stateDir ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      MemoryMax = "2G";
    };
    # Pas de wantedBy : jamais au boot.
  };

  systemd.services.fern = {
    description = "Fern (serveur de tâches et d'agents)";
    after = [ "network-online.target" "tailscaled.service" "hermes-agent.service" ];
    wants = [ "network-online.target" "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    # Tant que fern-update n'a pas tourné, le service est simplement sauté.
    unitConfig.ConditionPathExists = [ mainTs "${appDir}/apps/web/dist/index.html" envFile ];
    environment = fernEnv;
    serviceConfig = {
      User = "hermes";
      Group = "hermes";
      WorkingDirectory = appDir;
      EnvironmentFile = envFile;
      # Attend que l'adresse Tailscale existe (bind refusé sinon), 60 s max.
      ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 60); do ${pkgs.iproute2}/bin/ip -4 addr show to ${bindAddress} | ${pkgs.gnugrep}/bin/grep -q inet && exit 0; sleep 1; done; exit 1'";
      ExecStart = "${node}/bin/node ${mainTs} serve";
      Restart = "on-failure";
      RestartSec = 5;
      # Le serveur s'arrête proprement sur SIGTERM (5 s max).
      TimeoutStopSec = 15;
      # Hardening. Écriture : état Fern et vault, rien d'autre.
      ReadWritePaths = [ stateDir vaultDir ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      SystemCallArchitectures = "native";
      # Pas de MemoryDenyWriteExecute : le JIT de V8 en a besoin.
      MemoryMax = "1G";
      TasksMax = 256;
    };
  };

  # Sauvegarde nocturne : commande `backup now` de l'appli (VACUUM INTO, la copie
  # est rouverte et vérifiée), puis contrôle du fichier le plus récent. Le serveur
  # fait aussi ses propres copies horaires/nocturnes dans le même dossier.
  systemd.services.fern-backup = {
    description = "Sauvegarde de la base Fern";
    environment = fernEnv;
    unitConfig.ConditionPathExists = mainTs;
    onSuccess = [ "fern-backup-offsite.service" ];
    path = [ pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      User = "hermes";
      Group = "hermes";
      WorkingDirectory = appDir;
      EnvironmentFile = envFile;
      ReadWritePaths = [ stateDir vaultDir ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
      MemoryMax = "512M";
    };
    script = ''
      set -eu
      ${node}/bin/node ${mainTs} backup now
      latest="$(ls -1t ${backupDir}/fern-*.db | head -n 1)"
      ${node}/bin/node ${mainTs} backup verify "$latest"
    '';
  };
  systemd.timers.fern-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 03:30:00"; Persistent = true; RandomizedDelaySec = "5m"; };
  };

  # Copie hors machine vers la Storage Box (rclone crypt), 30 jours. Séparée pour
  # qu'une Storage Box absente ne marque pas la sauvegarde locale en échec.
  systemd.services.fern-backup-offsite = {
    description = "Copie des sauvegardes Fern vers la Storage Box";
    path = [ pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      set -eu
      mountpoint -q /mnt/hermes
      install -d /mnt/hermes/backups/fern
      cp -n --no-preserve=ownership ${backupDir}/fern-*.db /mnt/hermes/backups/fern/
      find /mnt/hermes/backups/fern -name 'fern-*.db' -mtime +30 -delete
    '';
  };

  # Port ouvert seulement sur tailscale0 (déjà "trusted" dans default.nix : la règle
  # documente l'intention et résiste à un retrait de trustedInterfaces). Rien sur
  # l'interface publique ni sur br-proxy.
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ port ];
}
