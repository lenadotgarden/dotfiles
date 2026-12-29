{ config, lib, pkgs, ... }:

let
  # Tulip (comptabilite et fiscalite, micro-entreprise): static musl binary, same shape as lilac.nix.
  # Ports in use on garden: 3160 fern-v1, 3170 lilac. Tulip is 3180, https front 8445
  # (443 Traefik, 8443 sshd, 8444 lilac).
  port = 3180;
  # The server listens on loopback only. Hermes (same host) reaches /mcp there; every other client goes through
  # `tailscale serve` (TLS, tailnet only, no funnel). Binding loopback means no wait for tailscale0 is needed
  # (lilac binds the tailnet IP, hence its ExecStartPre "+" wait: `ip` needs AF_NETLINK, which the sandbox denies,
  # so that step must run outside it with the "+" prefix. Not needed here, and not copied on purpose).
  tailnetIp = "100.95.31.43";
  magicDns = "garden.tail6e9c9b.ts.net";
  httpsPort = 8445;

  # Static musl binary + web app, installed by ROOT from a tarball whose sha256 is pinned below, in this reviewed repo
  # (security review r1, AUD-15): releases/<sha256>/{tulip-server,web}, `current` = relative symlink to the active
  # release. Everything under baseDir that gets executed is root-owned and not writable by hermes or tulip: the agent
  # user cannot replace the binary that holds the books. Compare lilac.nix, where hermes writes the release
  # directory on purpose (fast deploys, no PR): for the books the safer variant was chosen, at the price of one
  # merged PR per release (see docs/OPERATIONS.md, "Releases").
  baseDir = "/var/lib/tulip";
  # hermes can only drop a candidate tarball here and touch the flags; it cannot make the installer accept it.
  # Under /var/lib/hermes on purpose: the agent gateway runs with ProtectSystem=strict and only /var/lib/hermes and
  # /opt/vault writable, so a hermes-owned dir in baseDir would be read-only for it (same reason lilac lives there).
  agentDir = "/var/lib/hermes/tulip"; # (inbox + flags; see docs/OPERATIONS.md in the tulip repo)
  inboxDir = "${agentDir}/inbox";
  flagDir = "${agentDir}/flags";
  # THE PIN. `scripts/pack-release.sh` in the tulip repo prints the sha256 of the tarball it makes; a release is a PR
  # that changes this line (and nothing else), merged by Lena, deployed by comin. Empty = no release is accepted.
  releaseSha256 = "19cf33f911eb1b262ffd662e2d68c4a39cb34c6d385265be3cdf67d3185d4553";
  # Live SQLite file (WAL) on the local volume, never on the rclone/FUSE mount (WAL needs a POSIX fs with mmap and
  # fsync; the Storage Box mount has neither). Same choice as lilac, actual and opentodo. 0700 tulip: the books are
  # not readable by the agent user.
  dataDir = "/mnt/storage2/.garden-data/tulip";
  # Provisioned by hand once, 0600 tulip (see docs/OPERATIONS.md in the tulip repo): backup recipients (age public
  # keys, one per line) and, optional, the Paperless token and `backup-mac-key` (a random secret that signs the anchor
  # of each backup: restore then detects a forged or rolled back backup). Never in this public repo.
  secretsDir = "/var/lib/tulip-secrets";
  # Offsite copy of the ALREADY ENCRYPTED backups (the server holds no age identity): Storage Box, written by root.
  offsiteDir = "/mnt/hermes/backups/tulip";

  # Flip to true once `tulip/age_recipients` (and, optionally, `tulip/paperless_token`) exist in secrets/garden.yaml:
  # the files then come from sops-nix instead of ${secretsDir}. Left false so that merging this module cannot break
  # the sops activation of the whole host (a declared secret missing from the yaml fails the switch).
  useSops = false;
  # Backup recipients: PUBLIC age key(s), inlined and written by Nix (no root step). The identity lives only on the
  # owner Mac (~/Documents/tulip-backup-identity.txt) and in Bitwarden, never on garden.
  ageRecipientsFile = pkgs.writeText "tulip-age-recipients" "age17yyu43et83akxzyzy97h9p9zxdt6kqjjr8r6cdhgzz9v02646v7su2g2ad\n";
  ageFile = if useSops then config.sops.secrets."tulip/age_recipients".path else "${ageRecipientsFile}";
  macKeyFile = "${secretsDir}/backup-mac-key";
  paperlessTokenFile =
    if useSops then config.sops.secrets."tulip/paperless_token".path else "${secretsDir}/paperless-token";

  # Typst 0.15.x, the renderer the invoice templates are tested with, pinned by hash (release asset digest of
  # typst/typst v0.15.1, aarch64 musl; sha256 5aa8d74a...dcee as published and checked). The server refuses to start
  # with another minor version. Static binary: nothing else to package.
  typstVersion = "0.15.1";
  typst = pkgs.stdenvNoCC.mkDerivation {
    pname = "typst-pinned";
    version = typstVersion;
    src = pkgs.fetchurl {
      url = "https://github.com/typst/typst/releases/download/v${typstVersion}/typst-aarch64-unknown-linux-musl.tar.xz";
      hash = "sha256-WqjXSj2QbmDqEqZqwvN/ju8bFMutcYKnReOToQwj3O4=";
    };
    nativeBuildInputs = [ pkgs.xz ];
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      install -Dm755 typst $out/bin/typst
      runHook postInstall
    '';
  };

  # Optional integrations are switched on by the presence of their secret file, so the unit starts without them.
  start = pkgs.writeShellScript "tulip-start" ''
    set -eu
    # optional: a secret that signs the anchor of every backup, so that a restore detects a forged or rolled back one
    if [ -s ${macKeyFile} ]; then
      export TULIP_BACKUP_MAC_KEY_FILE=${macKeyFile}
    fi
    if [ -s ${paperlessTokenFile} ]; then
      export TULIP_PAPERLESS_URL=http://127.0.0.1:28981
      export TULIP_PAPERLESS_TOKEN_FILE=${paperlessTokenFile}
    fi
    exec ${baseDir}/current/tulip-server serve
  '';

  # Configure `tailscale serve` as root (hermes is not the tailscale operator). Needs, once, in the Tailscale admin
  # console: DNS > HTTPS Certificates enabled AND Serve enabled for the tailnet (already done for lilac). Until then
  # `serve` waits for the console (hence the timeout) and the unit retries every 5 minutes.
  serveSetup = pkgs.writeShellScript "tulip-tailscale-serve" ''
    set -eu
    ts=${config.services.tailscale.package}/bin/tailscale
    for _ in $(seq 1 60); do $ts status >/dev/null 2>&1 && break; sleep 1; done
    exec ${pkgs.coreutils}/bin/timeout 45 $ts serve --bg --yes --https=${toString httpsPort} http://127.0.0.1:${toString port}
  '';

  # Root installer: the only path from a tarball to `current`. It copies the candidate out of the hermes-owned inbox
  # FIRST (no time-of-check/time-of-use swap), hashes the copy, refuses anything but the pinned hash, unpacks as root
  # with no ownership or special files from the archive, checks the layout, makes it read-only for everyone, then
  # flips `current` atomically and restarts the service. The previous release stays for a manual rollback.
  install = pkgs.writeShellScript "tulip-install-release" ''
    set -eu
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnutar pkgs.gzip pkgs.findutils pkgs.systemd ]}
    umask 077
    pin='${releaseSha256}'
    cand=${inboxDir}/release.tar.gz
    [ -f "$cand" ] || exit 0
    if [ -z "$pin" ]; then echo "tulip: no release is pinned in hosts/garden/tulip.nix, refusing the inbox file" >&2; exit 1; fi
    work=$(mktemp -d ${baseDir}/.install.XXXXXX)
    trap 'rm -rf "$work"' EXIT
    cp -- "$cand" "$work/r.tar.gz"
    got=$(sha256sum "$work/r.tar.gz" | cut -d' ' -f1)
    if [ "$got" != "$pin" ]; then
      echo "tulip: inbox file is $got, the pinned release is $pin: refused" >&2
      exit 1
    fi
    dest=${baseDir}/releases/$got
    if [ ! -d "$dest" ]; then
      mkdir "$work/x"
      tar -xzf "$work/r.tar.gz" -C "$work/x" --no-same-owner --no-same-permissions --no-overwrite-dir
      [ -x "$work/x/tulip-server" ] && [ -d "$work/x/web" ] || { echo "tulip: bad layout (need tulip-server and web/)" >&2; exit 1; }
      if find "$work/x" \( -type l -o -type b -o -type c -o -type p \) | grep -q .; then echo "tulip: links or device files in the release" >&2; exit 1; fi
      chown -R root:root "$work/x"
      chmod -R u=rwX,go=rX "$work/x"
      chmod 0755 "$work/x/tulip-server"
      mv "$work/x" "$dest"
    fi
    ln -sfn "releases/$got" ${baseDir}/current.new
    mv -T ${baseDir}/current.new ${baseDir}/current
    rm -f "$cand"
    # keep the five newest releases
    ls -1dt ${baseDir}/releases/*/ | tail -n +6 | xargs -r rm -rf
    systemctl restart tulip.service
    systemctl start --no-block tulip-bootstrap.service || true
    systemctl start --no-block tulip-grant-classify.service || true
    echo "tulip: release $got installed"
  '';

  # Where root hands over what the agent must relay: the Hermes API token and the owner pairing link (0440 root:hermes).
  # The admin token never goes here: it stays 0400 tulip in ${secretsDir}.
  handoffDir = "${baseDir}/handoff";
  publicUrl = "https://${magicDns}:${toString httpsPort}";
  # CLI as the service user (setpriv: no PAM needed), on the live data dir.
  cli = ''
    tulip() {
      setpriv --reuid=tulip --regid=tulip --clear-groups env TULIP_DATA_DIR=${dataDir} TULIP_TIMEZONE=Europe/Paris ${baseDir}/current/tulip-server "$@"
    }
  '';
  pairlink = pkgs.writeShellScript "tulip-pairlink" ''
    set -eu
    umask 077
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.curl ]}
    ${cli}
    # a link for a human device (a write token that may commit), single use, valid 24 h; printed on stdout only
    tulip pair --ttl 86400 --url ${publicUrl} > ${handoffDir}/owner-pairing-link.new
    chown root:hermes ${handoffDir}/owner-pairing-link.new
    chmod 0440 ${handoffDir}/owner-pairing-link.new
    mv -f ${handoffDir}/owner-pairing-link.new ${handoffDir}/owner-pairing-link
    echo "tulip: owner pairing link written to ${handoffDir}/owner-pairing-link (24 h, single use)"
  '';
  # One time, after the first release is installed: the three tokens and the first pairing link. Nothing is printed.
  bootstrap = pkgs.writeShellScript "tulip-bootstrap" ''
    set -eu
    umask 077
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.curl ]}
    ${cli}
    ok=0
    for _ in $(seq 1 120); do
      if curl -fsS http://127.0.0.1:${toString port}/healthz >/dev/null 2>&1; then ok=1; break; fi
      sleep 1
    done
    [ "$ok" = 1 ] || { echo "tulip: server not healthy, bootstrap postponed" >&2; exit 1; }
    # agent tier for Hermes: read, draft, prepare, never commit. Readable by hermes only.
    if [ ! -s ${handoffDir}/hermes-token ]; then
      tulip token create --name hermes --scope write --kind agent --can-commit false > ${handoffDir}/hermes-token.new
      chown root:hermes ${handoffDir}/hermes-token.new; chmod 0440 ${handoffDir}/hermes-token.new
      mv -f ${handoffDir}/hermes-token.new ${handoffDir}/hermes-token
    fi
    # admin token for the owner (entities, locks, backups): 0400 tulip, never readable by hermes
    if [ ! -s ${secretsDir}/root-token ]; then
      tulip token create --name root --scope admin --kind human > ${secretsDir}/root-token.new
      chown tulip:tulip ${secretsDir}/root-token.new; chmod 0400 ${secretsDir}/root-token.new
      mv -f ${secretsDir}/root-token.new ${secretsDir}/root-token
    fi
    ${pairlink}
    touch ${secretsDir}/.bootstrapped
    echo "tulip: bootstrap done (tokens hermes[agent] and root[admin], owner pairing link)"
  '';

  # AUD-19, once: the agent token `hermes` gets the narrow `classify` capability (confirm bulk classification and import
  # category hints, nothing else; the rails are enforced by the server). In place: no new token, the secret does not
  # change. A release without `token update` waits (exit 0, no marker): tulip-install starts this unit again after
  # the next release. Revoke: `tulip token update --name hermes --remove-capability classify` and delete the marker.
  grantClassify = pkgs.writeShellScript "tulip-grant-classify" ''
    set -eu
    umask 077
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.curl ]}
    ${cli}
    ok=0
    for _ in $(seq 1 120); do
      if curl -fsS http://127.0.0.1:${toString port}/healthz >/dev/null 2>&1; then ok=1; break; fi
      sleep 1
    done
    [ "$ok" = 1 ] || { echo "tulip: server not healthy, classify grant postponed" >&2; exit 1; }
    if ! tulip token update --help >/dev/null 2>&1; then
      echo "tulip: this release has no \`token update\`, classify grant waits for the next release" >&2
      exit 0
    fi
    tulip token update --name hermes --capability classify
    touch ${secretsDir}/.classify-granted
    echo "tulip: capability classify granted to the token hermes"
  '';

  offsite = pkgs.writeShellScript "tulip-backup-offsite" ''
    set -eu
    ${pkgs.util-linux}/bin/mountpoint -q /mnt/hermes || { echo "tulip: /mnt/hermes is not mounted, skipping" >&2; exit 0; }
    install -d -m 0770 ${offsiteDir}
    n=0
    for f in ${dataDir}/backups/*.age; do
      [ -e "$f" ] || continue
      b=$(basename "$f")
      if [ ! -e ${offsiteDir}/"$b" ]; then cp "$f" ${offsiteDir}/"$b"; n=$((n+1)); fi
    done
    # keep 60 offsite copies, the local rotation is the server's
    ls -1t ${offsiteDir}/*.age 2>/dev/null | tail -n +61 | xargs -r rm -f
    echo "tulip: $n new encrypted backup(s) copied offsite"
  '';
in
{
  ############################################################
  # Tulip: REST + MCP + sync + PDF/Factur-X, binaire statique natif, pas de docker.
  # Utilisateur systeme dedie `tulip` (les comptes ne sont PAS lisibles par l'agent hermes). hermes ne fait que
  # deposer un candidat dans ${inboxDir} (installe par root seulement s'il porte le sha256 epingle ci-dessus) et ecrire
  # les flags restart/stop.
  # Ecoute 127.0.0.1:${toString port}; acces tailnet en https via tailscale serve :${toString httpsPort}.
  ############################################################

  users.users.tulip = { isSystemUser = true; group = "tulip"; };
  users.groups.tulip = { };

  systemd.tmpfiles.rules = [
    # root owns the tree that is executed; hermes can write the inbox (a candidate, never trusted) and the flags only
    "d ${baseDir} 0755 root root -"
    "d ${baseDir}/releases 0755 root root -"
    "d ${agentDir} 0755 hermes root -"
    "d ${inboxDir} 0750 hermes root -"
    "d ${flagDir} 0770 hermes root -"
    "d ${dataDir} 0700 tulip tulip -"
    "d ${dataDir}/backups 0700 tulip tulip -"
    "d ${secretsDir} 0700 tulip tulip -"
    "d ${handoffDir} 0750 root hermes -"
  ];

  systemd.services.tulip = {
    description = "Tulip server (accounting and tax: REST, MCP, sync, invoices)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "mnt-storage2.mount" ];
    wants = [ "network-online.target" ];
    unitConfig = {
      RequiresMountsFor = [ "/mnt/storage2" ];
      # Before the first deploy there is no binary, and before the backup recipients exist the server must not run
      # (an unencrypted backup of the books is worse than no server): skip quietly instead of failing the switch.
      ConditionPathExists = [ "${baseDir}/current/tulip-server" ageFile ];
    };
    environment = {
      TULIP_LISTEN = "127.0.0.1:${toString port}";
      TULIP_DATA_DIR = dataDir;
      TULIP_WEB_DIR = "${baseDir}/current/web";
      TULIP_TIMEZONE = "Europe/Paris";
      TULIP_BACKUP_DIR = "${dataDir}/backups";
      TULIP_BACKUP_KEEP = "30";
      TULIP_BACKUP_MONTHLY = "12";
      TULIP_AGE_RECIPIENTS_FILE = ageFile;
      TULIP_TYPST = "${typst}/bin/typst";
      # DNS-rebinding guard (REST, docs and /mcp Origin) and a bound on the op log (a write replays the log).
      TULIP_ALLOWED_HOSTS = "127.0.0.1:${toString port},localhost:${toString port},${tailnetIp}:${toString port},garden:${toString port},${magicDns}:${toString httpsPort}";
      TULIP_PUBLIC_HTTPS_URL = "https://${magicDns}:${toString httpsPort}";
      TULIP_MAX_OPS = "300000";
      TULIP_LOG_JSON = "1";
      RUST_LOG = "info";
      # Bank connector (Enable Banking, read only, round 10). The application is registered with the redirect URL
      # https://${magicDns}:${toString httpsPort}/ (the app root); the key is the sops secret below (0400 tulip).
      TULIP_ENABLEBANKING_APP_ID = "03123cf1-3907-4795-8b96-fc834a9f1f2b";
      TULIP_ENABLEBANKING_KEY_FILE = config.sops.secrets."tulip/enablebanking_key".path;
      TULIP_ENABLEBANKING_REDIRECT_URL = "https://${magicDns}:${toString httpsPort}/";
      TULIP_BANK_SYNC_MINUTES = "120";
    };
    serviceConfig = {
      Type = "simple";
      User = "tulip";
      Group = "tulip";
      ExecStart = start;
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 20; # the server drains for 10 s on SIGTERM

      # Sandbox. Only the data dir (and the secrets dir, read) are reachable; the release directory is read-only.
      NoNewPrivileges = true;
      PrivateTmp = true; # typst job directories live here (0700, removed after each render)
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ dataDir ];
      ReadOnlyPaths = [ baseDir secretsDir ];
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
      # server + at most two typst processes (about 25 MiB each) + the replayed op log
      MemoryMax = "768M";
      TasksMax = 256;
    };
  };

  systemd.services.tulip-tailscale-serve = {
    description = "Tulip HTTPS front (tailscale serve :${toString httpsPort} -> 127.0.0.1:${toString port})";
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

  # Restart / stop triggers the deploy user can pull without sudo (same as lilac).
  systemd.paths.tulip-restart = {
    description = "Restart Tulip when a deploy writes ${flagDir}/restart.flag";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${flagDir}/restart.flag";
      Unit = "tulip-restart.service";
    };
  };
  systemd.services.tulip-restart = {
    description = "Restart Tulip (deploy trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl restart tulip.service";
    };
  };
  systemd.paths.tulip-stop = {
    description = "Stop Tulip when ${flagDir}/stop.flag is written (restore needs the server down)";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${flagDir}/stop.flag";
      Unit = "tulip-stop.service";
    };
  };
  systemd.services.tulip-stop = {
    description = "Stop Tulip (restore trigger)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl stop tulip.service";
    };
  };

  # Installs the pinned release when hermes drops a candidate in the inbox. Root, so that the executed tree is root-owned.
  systemd.paths.tulip-install = {
    description = "Install a Tulip release when a tarball lands in ${inboxDir}";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${inboxDir}";
      Unit = "tulip-install.service";
    };
  };
  systemd.services.tulip-install = {
    description = "Install the pinned Tulip release (root, hash checked)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = install;
      # root, but boxed: it only touches baseDir
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ baseDir inboxDir ];
      NoNewPrivileges = true;
    };
  };

  # Offsite copy of the encrypted backups to the Storage Box. Root: tulip owns the data dir (0700) and the
  # Storage Box mount is written through rclone allow-other.
  systemd.services.tulip-backup-offsite = {
    description = "Copy Tulip's encrypted backups to the Storage Box";
    path = [ pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    unitConfig.ConditionPathExists = dataDir;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = offsite;
    };
  };
  systemd.timers.tulip-backup-offsite = {
    description = "Nightly offsite copy of Tulip's encrypted backups";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:40:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };

  # One-time bootstrap of the tokens (no sudo for the agent): runs once the first release is installed (tulip-install
  # starts it) and at every boot until the marker exists. Root script, boxed; the CLI runs as the service user.
  systemd.services.tulip-bootstrap = {
    description = "Tulip first-run tokens and owner pairing link (once)";
    wantedBy = [ "multi-user.target" ];
    after = [ "tulip.service" ];
    unitConfig.ConditionPathExists = [ "${baseDir}/current/tulip-server" "!${secretsDir}/.bootstrapped" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = bootstrap;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ dataDir secretsDir handoffDir ];
      NoNewPrivileges = true;
    };
  };
  systemd.services.tulip-grant-classify = {
    description = "Tulip: grant the classify capability to the agent token (once, AUD-19)";
    wantedBy = [ "multi-user.target" ];
    after = [ "tulip.service" ];
    unitConfig.ConditionPathExists = [ "${baseDir}/current/tulip-server" "!${secretsDir}/.classify-granted" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = grantClassify;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ dataDir secretsDir ];
      NoNewPrivileges = true;
    };
  };
  # New owner pairing link on demand (the first one expires after 24 h): `sudo systemctl start tulip-pairlink`.
  # Deliberately not triggerable by the agent: a pairing link is a human token with commit rights.
  systemd.services.tulip-pairlink = {
    description = "New Tulip owner pairing link (24 h, single use)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pairlink;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ dataDir handoffDir ];
      NoNewPrivileges = true;
    };
  };
}
// {
  # The Enable Banking application key is a hermes-managed secret (secrets/hermes-managed.yaml, added and merged first).
  sops.secrets = {
    "tulip/enablebanking_key" = { owner = "tulip"; mode = "0400"; sopsFile = ../../secrets/hermes-managed.yaml; };
  } // lib.optionalAttrs useSops {
    "tulip/age_recipients" = { owner = "tulip"; mode = "0400"; sopsFile = ../../secrets/garden.yaml; };
    "tulip/paperless_token" = { owner = "tulip"; mode = "0400"; sopsFile = ../../secrets/garden.yaml; };
  };
}
