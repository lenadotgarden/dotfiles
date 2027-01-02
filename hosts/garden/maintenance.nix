{ config, lib, pkgs, ... }:

let
  docker = config.virtualisation.docker.package;
  bin = lib.makeBinPath [ docker pkgs.jq pkgs.zstd pkgs.coreutils pkgs.gnused pkgs.gnugrep pkgs.gawk pkgs.findutils pkgs.gnutar pkgs.sqlite pkgs.util-linux config.services.postgresql.package ];

  # Images suivies automatiquement (mise à jour + test de santé + retour arrière).
  # Format : projet = "image:tag-suivi image:tag-suivi"
  autoProjects = {
    pihole = "pihole/pihole:latest klutchell/unbound:latest";
    syncthing = "syncthing/syncthing:latest";
    traefik = "traefik:v3.6";
    excalidash = "zimengxiong/excalidash-backend:latest zimengxiong/excalidash-frontend:latest";
  };
  # Images épinglées, signalées mais mises à jour à la main (migrations de base de données).
  manualProjects = {
    netbird = "netbirdio/netbird-server:latest netbirdio/dashboard:latest";
  };
  mkAssoc = name: attrs: "declare -A ${name}=(${lib.concatStringsSep " " (lib.mapAttrsToList (k: v: "[${k}]=\"${v}\"") attrs)})";

  garden-update = pkgs.writeShellScriptBin "garden-update" ''
    set -uo pipefail
    export PATH=${bin}:$PATH
    export HOME=/root
    MODE="''${1:-apply}"            # apply | check
    ROOT=/srv/garden
    BK=/var/backups/garden/pre-update
    STAMP=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$BK"
    ${mkAssoc "AUTO" autoProjects}
    ${mkAssoc "MANUAL" manualProjects}
    RC=0
    log() { echo "[garden-update] $*"; }

    upstream_digest() { docker buildx imagetools inspect --raw "$1" 2>/dev/null | sha256sum | awk '{print "sha256:"$1}'; }
    current_pin() {  # $1 = projet  $2 = repo (sans tag)
      grep -hE "image:[[:space:]]*$2[:@]" "$ROOT/$1/docker-compose.yml" | head -1 | sed -E 's/.*@(sha256:[0-9a-f]{64}).*/\1/'
    }
    wait_healthy() {  # $1 = projet ; max 240 s
      local end=$((SECONDS+240))
      while [ $SECONDS -lt $end ]; do
        sleep 10
        local bad
        bad=$(cd "$ROOT/$1" && docker compose ps -a --format json 2>/dev/null | jq -s 'flatten | map(select(.State!="running" or ((.Health//"")!="" and .Health!="healthy"))) | length')
        [ "''${bad:-1}" = "0" ] && return 0
      done
      return 1
    }

    report_manual() {
      for p in "''${!MANUAL[@]}"; do
        for track in ''${MANUAL[$p]}; do
          repo="''${track%:*}"; cur=$(current_pin "$p" "$repo"); new=$(upstream_digest "$track")
          [ -n "$new" ] && [ "$new" != "$cur" ] && log "MANUEL : mise à jour disponible pour $track ($p) -> à appliquer à la main"
        done
      done
    }

    update_project() {
      local p="$1" changes=()
      for track in ''${AUTO[$p]}; do
        local repo="''${track%:*}" cur new
        cur=$(current_pin "$p" "$repo"); new=$(upstream_digest "$track")
        if [ -z "$new" ]; then log "$p : digest amont introuvable pour $track (registre injoignable ?)"; continue; fi
        [ "$new" != "$cur" ] && changes+=("$track|$repo|$new")
      done
      [ ''${#changes[@]} -eq 0 ] && { log "$p : à jour"; return 0; }
      log "$p : ''${#changes[@]} mise(s) à jour disponible(s)"
      [ "$MODE" = check ] && return 0

      cd "$ROOT/$p" || return 1
      local name; name=$(docker compose config --format json | jq -r .name)
      cp -p docker-compose.yml "$BK/$p.compose.$STAMP"
      docker compose stop >/dev/null
      local vols; vols=$(docker volume ls -q --filter "label=com.docker.compose.project=$name")
      if [ -n "$vols" ]; then
        # shellcheck disable=SC2086
        tar --xattrs --acls --numeric-owner -C /var/lib/docker/volumes -cf - $vols | zstd -3 -q -o "$BK/$p-$STAMP.tar.zst"
      fi
      for c in "''${changes[@]}"; do
        IFS='|' read -r track repo new <<<"$c"
        sed -i -E "s|(image:[[:space:]]*)$repo:[^@[:space:]]*@sha256:[0-9a-f]{64}|\1$track@$new|" docker-compose.yml
        log "$p : $track -> $new"
      done
      if docker compose pull -q && docker compose up -d --remove-orphans && wait_healthy "$p"; then
        log "$p : OK"
        ls -1t "$BK"/"$p"-*.tar.zst 2>/dev/null | tail -n +4 | xargs -r rm -f
      else
        log "$p : ÉCHEC -> retour arrière"
        docker compose down >/dev/null 2>&1 || true
        cp -p "$BK/$p.compose.$STAMP" docker-compose.yml
        [ -f "$BK/$p-$STAMP.tar.zst" ] && zstd -dc "$BK/$p-$STAMP.tar.zst" | tar --xattrs --acls --numeric-owner -C /var/lib/docker/volumes -xf -
        docker compose up -d --remove-orphans
        wait_healthy "$p" && log "$p : retour arrière OK" || log "$p : retour arrière INCOMPLET, intervention requise"
        RC=1
      fi
    }

    for p in "''${!AUTO[@]}"; do update_project "$p"; done
    report_manual
    [ "$MODE" = apply ] && docker image prune -a -f --filter "until=336h" >/dev/null 2>&1
    exit $RC
  '';

  dumpScript = pkgs.writeShellScript "garden-dumps" ''
    set -euo pipefail
    export PATH=${bin}:$PATH
    d=/var/backups/garden/dumps; mkdir -p "$d"; chmod 700 /var/backups/garden "$d"
    runuser -u postgres -- pg_dump matrix-synapse | zstd -q -o "$d/matrix-synapse.sql.zst.new"
    mv "$d/matrix-synapse.sql.zst.new" "$d/matrix-synapse.sql.zst"
    for f in netbird_netbird_data/store.db netbird_netbird_data/idp.db netbird_netbird_data/events.db excalidash_backend-data/dev.db; do
      src="/var/lib/docker/volumes/''${f%%/*}/_data/''${f#*/}"
      [ -f "$src" ] && sqlite3 "$src" ".backup '$d/''${f%%/*}-$(basename "$f")'"
    done
    docker exec -w /tmp pihole sh -c 'rm -f /tmp/*teleporter*.zip; pihole-FTL --teleporter >/dev/null 2>&1; ls /tmp/*teleporter*.zip' \
      | head -1 | xargs -r -I{} docker cp pihole:{} "$d/pihole-teleporter.zip" || echo "WARN: export Pi-hole ignoré"
  '';
in
{
  environment.systemPackages = [ garden-update ];

  ############################################################
  # Pas d'auto-upgrade local : comin déploie main (hosts/garden/comin.nix).
  # L'ancien autoUpgrade reconstruisait depuis /etc/nixos (copie périmée) et
  # écrasait le déploiement comin (Teable/Actual arrêtés le 2026-11-29).
  ############################################################
  system.autoUpgrade.enable = false;

  ############################################################
  # Mises à jour des conteneurs (digest épinglé, test de santé, retour arrière)
  ############################################################
  systemd.services.garden-update = {
    description = "Mise à jour des conteneurs (avec retour arrière)";
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${garden-update}/bin/garden-update apply"; TimeoutStartSec = "1h"; };
  };
  systemd.timers.garden-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "Sun 05:00"; RandomizedDelaySec = "20min"; Persistent = true; };
  };

  ############################################################
  # Nettoyage Docker hebdomadaire (images inutilisées + cache de build) —
  # jamais --volumes, les données des conteneurs restent intactes. Jusqu'ici
  # fait à la main (disque plein à 100% le 2026-11-06), maintenant automatique.
  ############################################################
  systemd.services.garden-docker-prune = {
    description = "Nettoyage Docker (images inutilisées, cache de build)";
    after = [ "docker.service" ];
    path = [ docker ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      docker image prune -af
      docker builder prune -af
    '';
  };
  systemd.timers.garden-docker-prune = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "Sat 04:00"; RandomizedDelaySec = "20min"; Persistent = true; };
  };

  ############################################################
  # Sauvegardes chiffrées quotidiennes (restic) — directement sur la
  # Storage Box Hetzner en SFTP (même clé que le montage musique dans
  # media.nix), plutôt que de s'accumuler sur le disque local de garden
  # (45 Go, serré). restic chiffre déjà tout lui-même (passwordFile) —
  # le transport SFTP est en plus chiffré par SSH.
  ############################################################
  services.restic.backups.garden = {
    initialize = true;
    repository = "sftp:u709640@u709640.your-storagebox.de:restic-garden";
    passwordFile = "/var/lib/garden/restic-password";
    paths = [ "/srv/garden" "/var/lib/radicale" "/var/lib/netbird" "/opt/vault" "/opt/syncthing" "/opt/unbound" "/etc/ssh" "/etc/nixos" "/var/backups/garden/dumps" "/var/lib/matrix-synapse" "/var/lib/hermes/trash-master/data/backups" "/var/lib/hermes/trashellion/data/backups" ];
    extraBackupArgs = [ "--exclude-caches" ];
    backupPrepareCommand = "${dumpScript}";
    pruneOpts = [ "--keep-daily 7" "--keep-weekly 5" "--keep-monthly 6" ];
    timerConfig = { OnCalendar = "03:00"; RandomizedDelaySec = "10min"; Persistent = true; };
  };

  # restic (root) utilise la clé SSH de la Storage Box (secret déjà
  # présent pour le montage musique, media.nix) sur le port SFTP 23.
  programs.ssh.extraConfig = ''
    Host u709640.your-storagebox.de
      User u709640
      Port 23
      IdentityFile ${config.sops.secrets."media/storagebox_ssh_key".path}
      StrictHostKeyChecking accept-new
  '';

  # Rapport d'espace disque lisible par l'agent Hermes (le disque / est à
  # ~97 %, les gros consommateurs sont dans des dossiers root).
  systemd.services.garden-disk-report = {
    description = "Rapport d'usage disque pour Hermes";
    path = [ pkgs.coreutils pkgs.findutils pkgs.gawk ];
    serviceConfig = { Type = "oneshot"; };
    script = ''
      out=/var/lib/hermes/disk-report.txt
      {
        date
        df -h /
        du -xh --max-depth=2 /var /srv /root /home /opt 2>/dev/null | sort -rh | head -40
        echo "--- plus gros fichiers"
        find / -xdev -type f -size +200M -printf '%s %p\n' 2>/dev/null | sort -rn | head -20
      } > "$out.tmp"
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
    '';
  };
  systemd.timers.garden-disk-report = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2min"; OnCalendar = "hourly"; };
  };

  # Les builds Rust de Lilac (agent Hermes) laissent 2,5 Go dans .target :
  # purge quand aucun build ne tourne (toutes les 20 min).
  systemd.services.hermes-target-clean = {
    description = "Purge work/*/.target et caches hors build";
    path = [ pkgs.coreutils pkgs.procps ];
    serviceConfig = { Type = "oneshot"; User = "hermes"; };
    script = ''
      if pgrep -x -u hermes 'cargo|rustc|cc1|ld|tauri|wasm-pack|trunk' >/dev/null; then exit 0; fi
      for t in /var/lib/hermes/work/*/.target; do
        [ -d "$t" ] && rm -rf "$t"
      done
      rm -rf /var/lib/hermes/.cargo/registry/cache /var/lib/hermes/.npm/_cacache /var/lib/hermes/.cache/uv
      exit 0
    '';
  };
  systemd.timers.hermes-target-clean = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "20min"; };
  };

  # Reprise unique (2027-01-02) : apres la panne disque/Docker, Pi-hole (DNS), Grist et Teable
  # ne repondent plus. Relance une seule fois (tampon dans /var/lib) puis ne fait plus rien.
  systemd.services.garden-recover-20270102 = {
    description = "Relance unique de Pi-hole, Grist et Teable apres la panne Docker";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ pkgs.systemd pkgs.coreutils ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      stamp=/var/lib/garden-recover-20270102.done
      [ -e "$stamp" ] && exit 0
      systemctl restart garden-compose-pihole.service || true
      sleep 20
      systemctl restart grist.service teable.service || true
      touch "$stamp"
    '';
  };

  # Reprise unique n°2 (2027-01-02) : le conteneur Pi-hole tourne mais ne sert plus le DNS
  # (`compose up` ne recree pas un conteneur deja "Running"). Rapport lisible par Hermes + `docker restart`.
  systemd.services.garden-recover2-20270102 = {
    description = "Diagnostic Docker + restart Pi-hole/unbound (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.iptables ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      stamp=/var/lib/garden-recover2-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/docker-report.txt
      {
        echo "== avant"; date
        docker ps -a --format '{{.Names}}\t{{.Status}}' 2>&1
        echo "== pihole logs"; docker logs --tail 25 pihole 2>&1
        echo "== unbound logs"; docker logs --tail 10 unbound 2>&1
        echo "== dig local"; dig +time=3 +tries=1 google.com @127.0.0.1 2>&1 | tail -3
        docker restart unbound pihole 2>&1
        sleep 25
        echo "== apres"; date
        docker ps -a --format '{{.Names}}\t{{.Status}}' 2>&1
        dig +time=3 +tries=1 music.lena.sh @127.0.0.1 2>&1 | tail -4
        df -h /mnt/storage2 | tail -1
        docker system df 2>&1
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Reprise unique n°3 (2027-01-02) : diagnostic reseau du DNS (port 53) + droits des donnees
  # Readeck/Suwayomi recreees en root. Rapport dans ~hermes/net-report.txt.
  systemd.services.garden-recover3-20270102 = {
    description = "Diagnostic reseau DNS + droits donnees (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.iptables pkgs.iproute2 pkgs.gnugrep pkgs.systemd ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      stamp=/var/lib/garden-recover3-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/net-report.txt
      {
        date
        echo "== docker port pihole"; docker port pihole 2>&1
        echo "== pihole network"; docker inspect pihole --format '{{json .NetworkSettings.Networks}}' 2>&1 | cut -c1-600
        echo "== ss 53"; ss -lunp 2>&1 | grep ':53 '; ss -ltnp 2>&1 | grep ':53 '
        echo "== nat 53"; iptables -t nat -S 2>&1 | grep -E 'dpt:53|--dport 53' 
        echo "== DOCKER-USER"; iptables -S DOCKER-USER 2>&1
        echo "== INPUT 53"; iptables -S INPUT 2>&1 | grep -E '53|DROP|REJECT' | head
        echo "== dig via container ip"
        ip=$(docker inspect pihole --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>&1); echo "$ip"
        for i in $ip; do dig +time=3 +tries=1 music.lena.sh @$i 2>&1 | tail -3; done
        echo "== firewall unit log"; journalctl -u garden-docker-firewall -n 12 --no-pager 2>&1 | cut -c1-200
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      # droits des donnees recreees en root (conteneurs en uid 10000)
      chown -R 10000:10000 /mnt/storage2/.garden-data/readeck /mnt/storage2/.garden-data/suwayomi 2>/dev/null || true
      docker restart readeck-readeck-1 suwayomi-suwayomi-1 >/dev/null 2>&1 || true
      touch "$stamp"
    '';
  };

  # Diagnostic n°4 (unique) : pourquoi Pi-hole (FTL) ne repond pas au DNS.
  systemd.services.garden-recover4-20270102 = {
    description = "Diagnostic FTL Pi-hole (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.gnugrep pkgs.systemd ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      stamp=/var/lib/garden-recover4-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/ftl-report.txt
      {
        date
        echo "== FTL.log"; docker exec pihole tail -n 40 /var/log/pihole/FTL.log 2>&1 | cut -c1-220
        echo "== listeners"; docker exec pihole sh -c 'ss -lunp 2>/dev/null || netstat -lunp 2>/dev/null' 2>&1 | head
        echo "== upstreams"; docker exec pihole pihole-FTL --config dns.upstreams 2>&1; docker exec pihole pihole-FTL --config dns.interface 2>&1; docker exec pihole pihole-FTL --config dns.listeningMode 2>&1
        echo "== dig dans le conteneur"; docker exec pihole dig +time=3 +tries=1 google.com @127.0.0.1 2>&1 | tail -4
        echo "== unbound ip"; docker inspect unbound --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>&1
        for i in $(docker inspect unbound --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}'); do dig +time=3 +tries=1 google.com @$i 2>&1 | tail -3; done
        echo "== stats"; docker stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}' 2>&1 | head -30
        uptime
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Diagnostic n°5 (unique) : unbound ne repond pas.
  systemd.services.garden-recover6-20270102 = {
    description = "Diagnostic unbound (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.gnugrep pkgs.iptables ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      stamp=/var/lib/garden-recover6-20270102.done
      [ -e "$stamp" ] && exit 0
      set +e
      out=/var/lib/hermes/unbound-report.txt
      {
        date
        echo "== logs"; docker logs --tail 30 unbound 2>&1 | cut -c1-220
        echo "== inspect"; docker inspect unbound --format 'image={{.Config.Image}} cmd={{.Config.Cmd}} entry={{.Config.Entrypoint}} ports={{.NetworkSettings.Ports}} health={{json .State.Health}}' 2>&1 | cut -c1-500
        echo "== processus"; docker top unbound 2>&1
        echo "== ecoute"; docker exec unbound sh -c 'netstat -lunt 2>/dev/null || ss -lunt 2>/dev/null || cat /proc/net/udp' 2>&1 | head -12
        echo "== conf"; docker exec unbound sh -c 'ls /opt/unbound/etc/unbound/ 2>/dev/null; grep -E "port|interface|access-control" /opt/unbound/etc/unbound/unbound.conf 2>/dev/null' 2>&1 | head -15
        echo "== dig interne"; docker exec unbound sh -c 'drill -p 53 google.com @127.0.0.1 2>&1 | tail -5; drill -p 5335 google.com @127.0.0.1 2>&1 | tail -3' 2>&1
        echo "== sortie internet depuis unbound"; docker exec unbound sh -c 'drill google.com @1.1.1.1 2>&1 | tail -3' 2>&1
        echo "== nat masquerade"; iptables -t nat -S POSTROUTING 2>&1 | grep -E '172.19|MASQ' | head -5
        echo "== FORWARD"; iptables -S FORWARD 2>&1 | head -12
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Reprise n°7 (unique) : le bridge Docker de Pi-hole/unbound ne route plus (host unreachable vers
  # 172.19.0.x). On recree conteneurs + reseau, puis on rapporte.
  systemd.services.garden-recover7-20270102 = {
    description = "Recreation Pi-hole/unbound et de leur reseau (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.gnugrep pkgs.systemd ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; TimeoutStartSec = 300; };
    script = ''
      set +e
      stamp=/var/lib/garden-recover7-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/recreate-report.txt
      {
        date
        net=$(docker inspect pihole --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' | cut -d' ' -f1)
        echo "reseau: $net"
        systemctl stop garden-compose-pihole.service
        docker rm -f pihole unbound 2>&1
        [ -n "$net" ] && docker network rm "$net" 2>&1
        systemctl start garden-compose-pihole.service 2>&1
        sleep 30
        docker ps --format '{{.Names}}\t{{.Status}}' | grep -E 'pihole|unbound'
        echo "== dig"; dig +time=4 +tries=1 +short music.lena.sh @127.0.0.1 2>&1
        dig +time=4 +tries=1 +short google.com @127.0.0.1 2>&1
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Reprise n°8 (unique) : un ancien reseau Docker (bridge DOWN) garde le meme sous-reseau
  # 172.19.0.0/16 que le reseau actuel de Pi-hole et capte le trafic DNS. On supprime les reseaux inutilises.
  systemd.services.garden-recover8-20270102 = {
    description = "Purge des reseaux Docker orphelins (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.gnugrep pkgs.iproute2 ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; TimeoutStartSec = 300; };
    script = ''
      set +e
      stamp=/var/lib/garden-recover8-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/prune-report.txt
      {
        date
        echo "== avant"; ip route | grep 172.19
        docker network prune -f 2>&1
        sleep 5
        echo "== apres"; ip route | grep 172.19; ip -br link | grep -c 'NO-CARRIER'
        docker ps --format '{{.Names}}\t{{.Status}}' | grep -E 'pihole|unbound'
        echo "== dig via IP tailnet"; dig +time=4 +tries=1 +short music.lena.sh @100.95.31.43 2>&1
        ip=$(docker inspect pihole --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' | cut -d' ' -f1)
        echo "== dig via conteneur $ip"; dig +time=4 +tries=1 +short music.lena.sh @$ip 2>&1
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Reprise n°9 (unique) : identifier et retirer le reseau qui double le sous-reseau 172.19.0.0/16.
  systemd.services.garden-recover9-20270102 = {
    description = "Reseau Docker en double 172.19.0.0/16 (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.gnugrep pkgs.iproute2 ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; TimeoutStartSec = 300; };
    script = ''
      set +e
      stamp=/var/lib/garden-recover9-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/dupnet-report.txt
      {
        date
        echo "== reseaux"
        for n in $(docker network ls -q); do
          docker network inspect $n --format '{{.Id | printf "%.12s"}} {{.Name}} subnet={{range .IPAM.Config}}{{.Subnet}} {{end}} conteneurs={{range $k,$v := .Containers}}{{$v.Name}} {{end}}'
        done
        echo "== route get"; ip route get 172.19.0.3
        echo "== suppression de 8a761ef6ec4b"
        docker network inspect 8a761ef6ec4b --format '{{.Name}} -> {{len .Containers}} conteneur(s)' 2>&1
        docker network rm 8a761ef6ec4b 2>&1
        sleep 3
        ip route | grep 172.19
        echo "== dig"; dig +time=4 +tries=1 +short music.lena.sh @100.95.31.43 2>&1
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Reprise n°10 (unique) : pont orphelin br-8a761ef6ec4b (sans reseau Docker) qui capte 172.19.0.0/16.
  systemd.services.garden-recover10-20270102 = {
    description = "Suppression du pont orphelin br-8a761ef6ec4b (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.dnsutils pkgs.iproute2 ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      set +e
      stamp=/var/lib/garden-recover10-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/delbr-report.txt
      {
        date
        ip link del br-8a761ef6ec4b 2>&1
        ip route get 172.19.0.3
        sleep 2
        dig +time=4 +tries=1 +short music.lena.sh @100.95.31.43 2>&1
        dig +time=4 +tries=1 +short google.com @100.95.31.43 2>&1
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };

  # Diagnostic n°11 (unique) : enregistrements DNS locaux de Pi-hole et filtre IP de Traefik.
  systemd.services.garden-recover11-20270102 = {
    description = "Diagnostic DNS locaux + filtre Traefik (unique)";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" ];
    path = [ config.virtualisation.docker.package pkgs.coreutils pkgs.gnugrep pkgs.findutils ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      set +e
      stamp=/var/lib/garden-recover11-20270102.done
      [ -e "$stamp" ] && exit 0
      out=/var/lib/hermes/dnsrec-report.txt
      {
        date
        echo "== pihole dns.hosts"; docker exec pihole pihole-FTL --config dns.hosts 2>&1
        echo "== pihole cname"; docker exec pihole pihole-FTL --config dns.cnameRecords 2>&1
        echo "== pihole conf.d"; docker exec pihole sh -c 'ls /etc/dnsmasq.d 2>/dev/null; cat /etc/dnsmasq.d/*.conf 2>/dev/null' 2>&1 | head -20
        echo "== traefik dynamic (fichiers)"; ls -la /srv/garden/traefik/dynamic 2>&1
        echo "== middleware netbird-only"; grep -rn -B2 -A8 "netbird-only:" /srv/garden/traefik 2>/dev/null | grep -vE "password|secret|key" | head -30
        echo "== route music"; grep -rln "music.lena.sh" /srv/garden/traefik/dynamic 2>/dev/null
      } > "$out.tmp" 2>&1
      chown hermes:hermes "$out.tmp"; chmod 644 "$out.tmp"; mv "$out.tmp" "$out"
      touch "$stamp"
    '';
  };
}
