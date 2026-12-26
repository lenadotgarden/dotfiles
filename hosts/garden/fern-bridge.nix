{ config, lib, pkgs, ... }:

let
  # The Fern <-> Hermes bridge (tools/hermes-bridge.mjs in the Fern repo, docs/AGENTS-BRIDGE.md): it claims the
  # requests Fern queues for the agent and answers them through the Hermes API server (127.0.0.1:8642).
  node = pkgs.nodejs_26;
  repo = "/var/lib/hermes/work/fern-v1";
  # Fern bridge token (FERN_BRIDGE_TOKEN=...), mode 0600, made once with the core CLI. Never in the repo.
  fernEnv = "/var/lib/hermes/.hermes/secrets/fern-bridge.env";
  # The Hermes API key, a sops secret declared in modules/hermes/real-agent.nix (same key as API_SERVER_KEY).
  # A literal path on purpose: this file must evaluate before and after that declaration lands.
  hermesKey = "/run/secrets/hermes_api/server_key";

  start = pkgs.writeShellScript "fern-hermes-bridge-start" ''
    set -eu
    HERMES_API_KEY="$(cat ${hermesKey})"
    export HERMES_API_KEY
    exec ${node}/bin/node ${repo}/tools/hermes-bridge.mjs
  '';
in
{
  systemd.services.fern-hermes-bridge = {
    description = "Fern <-> Hermes bridge (agent outbox worker)";
    # No wantedBy: the path unit below starts it once the Hermes API key exists on the host.
    after = [ "fern.service" "network-online.target" ];
    wants = [ "fern.service" ];
    unitConfig = {
      ConditionPathExists = [ fernEnv hermesKey "${repo}/tools/hermes-bridge.mjs" ];
      StartLimitIntervalSec = 0;
    };
    environment = {
      FERN_URL = "http://100.95.31.43:3172";
      HERMES_API_URL = "http://127.0.0.1:8642/v1";
      BRIDGE_NAME = "hermes-bridge";
    };
    serviceConfig = {
      Type = "simple";
      User = "hermes";
      Group = "hermes";
      EnvironmentFile = fernEnv;
      ExecStart = start;
      Restart = "always";
      RestartSec = 10;

      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      TemporaryFileSystem = [ "/var/lib/hermes:ro" ];
      BindReadOnlyPaths = [ repo ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      UMask = "0077";
      MemoryMax = "256M";
      TasksMax = 64;
    };
  };

  # Start the bridge when the key file appears (the switch that merges the Hermes API server declaration),
  # and again at every boot while it exists.
  systemd.paths.fern-hermes-bridge = {
    description = "Start the Fern bridge once the Hermes API key is on the host";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathExists = hermesKey;
      Unit = "fern-hermes-bridge.service";
    };
  };
}
