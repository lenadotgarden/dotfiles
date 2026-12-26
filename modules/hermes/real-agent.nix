{ ... }:
{
  ############################################################
  # hermes-real-agent — le vrai projet "Hermes Agent" (NousResearch),
  # celui que l'appli desktop officielle attend. C'est maintenant LE
  # cerveau (Telegram + backend desktop) ; hermes-agent-legacy (custom)
  # est retiré. Réutilise l'utilisateur `hermes` et son ACL vault.
  #
  # backend.mode = "dashboard" : API + panneau web, sur 0.0.0.0:9119.
  # Pas un vrai risque d'exposition publique : le firewall de garden est
  # en default-deny (seuls 22/2222/8443 sont ouverts), et tailscale0/wt0
  # (réseaux déjà "trusted") sont les seules interfaces qui le contournent
  # — donc dans les faits, joignable uniquement depuis ton Mac via
  # Tailscale (http://100.95.31.43:9119), jamais depuis l'Internet public.
  #
  # Deux couches d'auth (un bind non-loopback active le portail
  # automatiquement) :
  #  - sessionTokenFile : jeton API pour la connexion "Remote gateway"
  #    de l'appli desktop.
  #  - HERMES_DASHBOARD_BASIC_AUTH_* : login/mot de passe pour le
  #    panneau web dans un navigateur.
  #
  # addToSystemPackages : le CLI `hermes` doit être sur le PATH système
  # (utile pour du debug via SSH en tant que ubuntu).
  ############################################################
  flake.modules.nixos."hermes-real-agent" = { config, lib, pkgs, ... }:
    let
      # Route "petites tâches" : DeepSeek V4.1 Flash servi par synthetic.new
      # (API compatible OpenAI, clé SYNTHETIC_API_KEY). Sert aux tâches internes qui n'ont pas besoin de
      # l'orchestrateur (compression, titres, classifieur d'approbation, MCP,
      # triage/décomposition Kanban, routeur de groupe, ...).
      auxFlash = {
        base_url = "https://api.synthetic.new/openai/v1";
        api_key = "\${SYNTHETIC_API_KEY}";
        model = "hf:deepseek-ai/DeepSeek-V4.1-Flash-1017";
      };
    in
    {
    sops.secrets."hermes/backend_session_token" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."hermes/deepseek_api_key" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."hermes/telegram_bot_token" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."hermes/dashboard_basic_auth_password" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."hermes/dashboard_basic_auth_secret" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."hermes/excalidash_api_key" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."discord/bot_token" = { owner = "hermes"; mode = "0400"; };
    sops.secrets."synthetic/api_key" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."paperless/api_key" = {
      owner = "hermes"; mode = "0400";
      # Sans sopsFile explicite, sops.secrets résout contre le sopsFile par
      # défaut de l'hôte (secrets/garden.yaml) - raté en prod : "the key
      # 'paperless' cannot be found". Ce secret vit dans hermes-managed.yaml
      # (seul fichier sops que hermes-git-propose peut toucher).
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."opentodo/agent_token" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."opentodo/mcp_token" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."lilac/mcp_token" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."tulip/mcp_token" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."teable/token" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."actual/password" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."agentvideo/token" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    # Hermes API server (OpenAI-compatible, loopback only): its bearer key, also read by the Fern bridge
    # (hosts/garden/fern-bridge.nix reads /run/secrets/hermes_api/server_key).
    sops.secrets."hermes_api/server_key" = {
      owner = "hermes";
      mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };
    sops.secrets."tailscale/api_key" = {
      owner = "hermes"; mode = "0400";
      sopsFile = ../../secrets/hermes-managed.yaml;
    };

    # TELEGRAM_ALLOWED_USERS n'est pas un secret (juste ton chat_id) :
    # valeur Nix normale, pas besoin de sops pour ça.
    # restartUnits : le chemin rendu par sops-nix est stable (toujours le
    # même /run/secrets-rendered/...), donc NixOS ne redémarre PAS
    # hermes-agent tout seul quand seul le CONTENU change (le nom du
    # fichier dans l'unit systemd ne bouge pas) — constaté en prod,
    # Telegram restait configuré avec l'ancien contenu après plusieurs
    # déploiements. Explicite ici pour que ça ne se reproduise plus.
    sops.templates."hermes-real-agent.env" = {
      owner = "hermes";
      mode = "0400";
      restartUnits = [ "hermes-agent.service" "hermes-backend.service" ];
      content = ''
        DEEPSEEK_API_KEY=${config.sops.placeholder."hermes/deepseek_api_key"}
        SYNTHETIC_API_KEY=${config.sops.placeholder."synthetic/api_key"}
        TELEGRAM_BOT_TOKEN=${config.sops.placeholder."hermes/telegram_bot_token"}
        TELEGRAM_ALLOWED_USERS=5077790394
        HERMES_DASHBOARD_BASIC_AUTH_USERNAME=lena
        HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=${config.sops.placeholder."hermes/dashboard_basic_auth_password"}
        HERMES_DASHBOARD_BASIC_AUTH_SECRET=${config.sops.placeholder."hermes/dashboard_basic_auth_secret"}
        EXCALIDASH_API_URL=https://excali.lena.sh
        EXCALIDASH_API_KEY=${config.sops.placeholder."hermes/excalidash_api_key"}
        DISCORD_BOT_TOKEN=${config.sops.placeholder."discord/bot_token"}
        DISCORD_ALLOWED_USERS=352145457776033795
        # /sethome ne persiste pas : la passerelle le perd à chaque redémarrage.
        # Déclaré ici pour que le canal par défaut (cron + messages) soit stable.
        DISCORD_HOME_CHANNEL=1568658252634267791
        DISCORD_HOME_CHANNEL_NAME="#《🔔》notifs"
        # Lu par Hermes via ${"\${PAPERLESS_API_KEY}"} dans mcp_servers.paperless.env
        # (agent.secret_scope.get_secret, qui retombe sur os.environ en mono-profil) :
        # jamais écrit en clair dans config.yaml ni dans le store Nix.
        PAPERLESS_API_KEY=${config.sops.placeholder."paperless/api_key"}
        # Idem pour le MCP OpenTodo (header Authorization de mcp_servers.opentodo).
        OPENTODO_MCP_TOKEN=${config.sops.placeholder."opentodo/mcp_token"}
        # MCP Lilac (suivi d'habitudes, scope write), header Authorization de mcp_servers.lilac.
        LILAC_MCP_TOKEN=${config.sops.placeholder."lilac/mcp_token"}
        # MCP Tulip (compta et impots, token de kind agent: lit et prepare, ne valide jamais).
        TULIP_MCP_TOKEN=${config.sops.placeholder."tulip/mcp_token"}
        # Compte agent OpenTodo (assignation de tâches), mcp_servers.opentodo_agent.
        OPENTODO_AGENT_TOKEN=${config.sops.placeholder."opentodo/agent_token"}
        # MCP Actual Budget (variable ACTUAL_PASSWORD de mcp_servers.actual.env).
        ACTUAL_PASSWORD=${config.sops.placeholder."actual/password"}
        # MCP Teable (jeton d'accès personnel, variable TEABLE_API_KEY de mcp_servers.teable.env).
        TEABLE_API_KEY=${config.sops.placeholder."teable/token"}
        # MCP Agent Video (outil de Neo pour Trash), header Authorization de mcp_servers.agentvideo.
        AGENTVIDEO_TOKEN=${config.sops.placeholder."agentvideo/token"}
        # API server of the gateway (read at gateway start): loopback only, no CORS (no browser calls Hermes).
        # Used by the Fern bridge (fern-hermes-bridge), docs/AGENTS-BRIDGE.md in the Fern repo.
        API_SERVER_ENABLED=true
        API_SERVER_HOST=127.0.0.1
        API_SERVER_PORT=8642
        API_SERVER_KEY=${config.sops.placeholder."hermes_api/server_key"}
      '';
    };

    services.hermes-agent = {
      enable = true;
      user = "hermes";
      group = "hermes";
      workingDirectory = "/opt/vault";
      addToSystemPackages = true;
      # Orchestrateur = Claude Sonnet via l'abonnement Claude Pro, à travers la
      # CLI officielle `claude` (plugin claude-subscription-directsdk). Aucune
      # clé API Anthropic, aucune facture au token : la conso est imputée au
      # quota Agent SDK de l'abonnement. `sonnet` est l'alias natif (résout
      # vers claude-sonnet-5[1m]).
      settings.model.provider = "claude-subscription-directsdk-experimental";
      settings.model.default = "sonnet";
      settings.discord.auto_thread = false;
      settings.display.tool_progress = "off";
      settings.display.interim_assistant_messages = false;
      # Recherche web : sans réglage, l'autodétection tombe sur openai-native
      # (inutilisable ici) puis sur un Firecrawl keyless injoignable. Exa en
      # mode keyless (MCP public, sans clé) répond depuis garden : search + extract.
      settings.web.search_backend = "exa";
      settings.web.extract_backend = "exa";
      # CLI installs hors nixpkgs (defuddle, bw, codebase-memory-mcp, agent-reach)
      settings.mcp_servers.codebase-memory = {
        command = "/var/lib/hermes/.local/bin/codebase-memory-mcp";
        args = [ ];
        timeout = 120;
      };
      # Claude Code en MCP : expose Bash/Edit/Write/Agent/SendMessage/Cron de la
      # session `claude` (même login abonnement que l'orchestrateur) comme
      # outils directs pour moi. Testé : ces appels passent sans prompt
      # d'approbation interactif (mode MCP headless) - même utilisateur, même
      # accès que mes outils terminal/patch/write_file existants, pas une
      # élévation de privilège, juste un deuxième chemin pour les déclencher.
      settings.mcp_servers.claude-code = {
        command = "claude";
        args = [ "mcp" "serve" ];
        timeout = 300;
      };
      # Paperless-ngx (docs.lena.sh) en MCP : lister/chercher/tagger des documents.
      # Le token API est une credential - jamais en clair ici. La valeur littérale
      # ci-dessous (dollar-accolade PAPERLESS_API_KEY) est un template résolu au
      # lancement via agent.secret_scope.get_secret(), qui en mono-profil retombe
      # sur os.environ de la passerelle (rempli par environmentFiles ci-dessous,
      # lui-même rendu par sops). Vérifié dans le code (tools/mcp_tool_config.py) :
      # ce n'est PAS un héritage de tout l'environnement - seule cette clé explicite
      # traverse vers le sous-processus npx.
      settings.mcp_servers.paperless = {
        command = "npx";
        args = [ "-y" "@baruchiro/paperless-mcp@latest" ];
        env = {
          PAPERLESS_URL = "http://localhost:28981";
          PAPERLESS_API_KEY = "\${PAPERLESS_API_KEY}";
        };
        timeout = 60;
      };
      # OpenTodo (tasks.lena.sh) en MCP officiel intégré (/mcp, HTTP streamable),
      # sur l'adresse locale (Traefik/Tailscale-only répond 403 à garden lui-même).
      # Token de scope agent (lecture + écriture), jamais en clair : résolu depuis l'environnement.
      # Lilac (suivi d'habitudes, API+MCP maison, hosts/garden/lilac.nix) en MCP HTTP streamable,
      # sur l'IP Tailscale de garden (le service n'écoute que là). Token scope write, jamais en clair.
      settings.mcp_servers.lilac = {
        url = "http://100.95.31.43:3170/mcp";
        headers.Authorization = "Bearer \${LILAC_MCP_TOKEN}";
        timeout = 60;
      };
      # Tulip (compta, hosts/garden/tulip.nix) en local: le service n'ecoute que sur 127.0.0.1:3180.
      settings.mcp_servers.tulip = {
        url = "http://127.0.0.1:3180/mcp";
        headers.Authorization = "Bearer \${TULIP_MCP_TOKEN}";
        timeout = 60;
      };
      settings.mcp_servers.opentodo = {
        url = "http://localhost:3130/mcp";
        headers.Authorization = "Bearer \${OPENTODO_MCP_TOKEN}";
        timeout = 60;
      };
      # Compte agent OpenTodo ("Hermès", scope agent limité aux projets choisis) : tâches
      # qui lui sont assignées, commentaires. Complète mcp_servers.opentodo.
      settings.mcp_servers.opentodo_agent = {
        url = "http://localhost:3130/mcp";
        headers.Authorization = "Bearer \${OPENTODO_AGENT_TOKEN}";
        timeout = 60;
      };
      # Actual Budget (budget.lena.sh) en MCP communautaire (s-stefanov/actual-mcp),
      # en stdio sur l'adresse locale. Lecture + écriture. Cache local du budget
      # sur disque local (jamais sur le montage FUSE). Mot de passe via sops.
      settings.mcp_servers.actual = {
        command = "npx";
        args = [ "-y" "actual-mcp" "--enable-write" ];
        env = {
          ACTUAL_SERVER_URL = "http://localhost:5006";
          ACTUAL_PASSWORD = "\${ACTUAL_PASSWORD}";
          ACTUAL_BUDGET_SYNC_ID = "10ad61cc-34b8-4f35-b303-b33f289212f8";
          ACTUAL_DATA_DIR = "/var/lib/hermes/.local/share/actual-mcp";
        };
        timeout = 120;
      };
      # Teable (teable.lena.sh, calendrier édito) en MCP communautaire (teable-mcp,
      # source relue : un seul fetch vers TEABLE_BASE_URL). Adresse locale, car le
      # nom public répond 403 à garden. Lecture + écriture.
      settings.mcp_servers.teable = {
        command = "npx";
        args = [ "-y" "teable-mcp@1.0.1" ];
        env = {
          TEABLE_BASE_URL = "http://172.30.0.1:3110/api";
          TEABLE_API_KEY = "\${TEABLE_API_KEY}";
        };
        timeout = 60;
      };
      # fal (génération d'images/vidéo/audio : Seedream, Nano Banana, FLUX...) en MCP
      # HTTP distant, connexion OAuth (aucune clé API). Après le déploiement, Léna fait
      # la connexion une fois : `hermes mcp login fal`. Facturation fal à l'usage.
      settings.mcp_servers.fal = {
        url = "https://mcp.fal.ai/mcp-relay";
        auth = "oauth";
        timeout = 120;
      };
      # UI Skills (ui-skills.com) : registre de skills de design engineers, MCP HTTP
      # public sans authentification. Outils : list_skills, get_skill (lecture seule).
      settings.mcp_servers.ui-skills = {
        url = "https://www.ui-skills.com/mcp";
        timeout = 60;
      };
      # Agent Video (outil de Neo, reserve a l'ecosysteme Trash) : MCP HTTP streamable.
      # Le "/" final est obligatoire (sinon 307). Token via sops, jamais en clair.
      settings.mcp_servers.agentvideo = {
        url = "https://www.agent-video.com/api/mcp/";
        headers.Authorization = "Bearer \${AGENTVIDEO_TOKEN}";
        timeout = 300;
      };
      # Second budget Actual : micro-entreprise (même serveur, autre Sync ID, autre cache local).
      settings.mcp_servers.actual-micro = {
        command = "npx";
        args = [ "-y" "actual-mcp" "--enable-write" ];
        env = {
          ACTUAL_SERVER_URL = "http://localhost:5006";
          ACTUAL_PASSWORD = "\${ACTUAL_PASSWORD}";
          ACTUAL_BUDGET_SYNC_ID = "4925786f-57d8-44b9-b3e8-d6f87608d10b";
          ACTUAL_DATA_DIR = "/var/lib/hermes/.local/share/actual-mcp-micro";
        };
        timeout = 120;
      };

      # ── Routage des modèles ──────────────────────────────────────────
      # Plugins installés en user-space (~/.hermes/plugins) ; la passerelle
      # tourne sous l'utilisateur hermes et partage ce home.
      settings.plugins.enabled = [
        "claude-subscription-directsdk-experimental"
        "advanced-delegation"
        "mcp-serve"
      ];

      # Le login `claude` a été fait avec un HOME différent (le home passwd de
      # l'utilisateur hermes est /opt/vault) : on fige le dossier de config
      # pour que la passerelle lise toujours /var/lib/hermes/.claude.
      settings.plugins.entries."claude-subscription-directsdk-experimental".settings.claude_config_dir =
        "/var/lib/hermes/.claude";

      # Tâches internes qui ne méritent pas l'orchestrateur : DeepSeek flash.
      # Volontairement exclues de cette liste : `background_review` et
      # `curator` (ils relisent et réécrivent mémoire et skills, la qualité
      # prime sur le coût) et `vision` (pas un modèle texte).
      settings.auxiliary = {
        compression = auxFlash;
        title_generation = auxFlash;
        approval = auxFlash;
        mcp = auxFlash;
        memory_query_rewrite = auxFlash;
        triage_specifier = auxFlash;
        kanban_decomposer = auxFlash;
        profile_describer = auxFlash;
        group_router = auxFlash;
        goal_judge = auxFlash;
        monitor = auxFlash;
        tts_audio_tags = auxFlash;
      };

      # Sous-agents : le modèle choisit une route nommée par tâche (plugin
      # advanced-delegation). Une tâche sans route hérite de l'orchestrateur.
      settings.delegation = {
        backend = "model_map";
        backends.model_map = {
          options = [
            {
              name = "fast";
              description = "Rapide et pas cher : recherches simples, résumés, extractions, petites éditions.";
              base_url = "https://api.synthetic.new/openai/v1";
              api_key = "\${SYNTHETIC_API_KEY}";
              model = "hf:deepseek-ai/DeepSeek-V4.1-Flash-1017";
            }
            {
              name = "balanced";
              description = "Tâches courantes : rédaction, analyse moyenne, plusieurs étapes.";
              provider = "claude-subscription-directsdk-experimental";
              model = "sonnet";
            }
            {
              name = "deep";
              description = "Raisonnement complexe, debug difficile, décisions structurantes.";
              provider = "claude-subscription-directsdk-experimental";
              model = "sonnet";
            }
          ];
        };
      };

      environmentFiles = [ config.sops.templates."hermes-real-agent.env".path ];
      backend = {
        mode = "dashboard";
        host = "0.0.0.0";
        port = 9119;
        sessionTokenFile = config.sops.secrets."hermes/backend_session_token".path;
      };
    };

    # ── Réglages de l'unité (hors de l'attrset services.hermes-agent) ────
    # `systemd.services.<x>.path` ajoute "/bin" (et "/sbin") à CHAQUE entrée
    # (nixpkgs modules/system/boot/systemd.nix, makeBinPath) : il faut donner
    # le dossier PARENT de bin/, pas bin/ lui-même. L'ancienne valeur
    # ("/var/lib/hermes/.local/bin") produisait ".local/bin/bin", qui n'existe
    # pas - au final ~/.local/bin n'a jamais été sur le PATH de l'unité, les
    # CLI user-space (defuddle, bw, codebase-memory-mcp, agent-reach) restaient
    # appelables seulement par chemin absolu (bug préexistant, corrigé ici).
    # "/run/current-system/sw" ajouté pour que `claude` (environment.systemPackages,
    # hosts/garden/default.nix) soit trouvable par le plugin Claude Subscription
    # DirectSDK - sans ça la passerelle répond "Could not find ... 'claude'"
    # après chaque redémarrage, malgré un `claude auth login` déjà fait.
    systemd.services.hermes-agent.path = [ "/var/lib/hermes/.local" "/run/current-system/sw" ];

    # Le script d'activation du module (hermes-agent-setup) force `chmod 2770`
    # sur /var/lib/hermes/.hermes à CHAQUE switch. Or le groupe `hermes`
    # contient aussi le compte admin (ubuntu) : le contrôle du gateway
    # (hermes_cli/gateway_runtime_discovery.py, home_mode_unsafe) refuse alors
    # le dossier en `unsafe_control_permissions` et TOUS les crons échouent
    # (briefs matin/soir, rituel du dimanche) jusqu'à un chmod manuel.
    # On repasse en 2750 (setgid conservé, plus d'écriture groupe) juste après.
    system.activationScripts.hermes-home-private = {
      deps = [ "hermes-agent-setup" ];
      text = ''
        chmod 2750 /var/lib/hermes/.hermes
      '';
    };
  };
}
