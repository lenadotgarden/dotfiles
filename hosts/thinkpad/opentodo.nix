{ pkgs, ... }:

# OpenTodo sur le ThinkPad.
# - L'appli : une fenêtre à part (sans barre de navigateur) qui ouvre le serveur
#   de garden, https://tasks.lena.sh (joignable par Tailscale). Entrée "OpenTodo"
#   dans le lanceur, via Helium en mode appli. Rien à héberger ici : un second
#   serveur ferait des données séparées.
# - `ot` : le client en ligne de commande.
let
  # Même version que le serveur (hosts/garden/opentodo.nix).
  version = "1.18.0";
  ot = pkgs.stdenvNoCC.mkDerivation {
    pname = "opentodo-cli";
    inherit version;
    src = pkgs.fetchurl {
      url = "https://github.com/OpenTodoApp/OpenTodo/releases/download/v${version}/ot-linux-amd64";
      # SHA256SUMS de la release v${version}
      hash = "sha256-UeAe9MQmFSc/xg8GVBrTIXZ3LCI2HhKMntstJvLwMNg=";
    };
    dontUnpack = true;
    installPhase = ''
      install -Dm755 $src $out/bin/ot
    '';
  };

  # `helium` vient de home/default.nix (flake input helium) : il est sur le PATH
  # de l'utilisateur, donc l'entrée de lanceur l'appelle par son nom.
  opentodoApp = pkgs.makeDesktopItem {
    name = "opentodo";
    desktopName = "OpenTodo";
    comment = "Gestionnaire de tâches (tasks.lena.sh)";
    exec = "helium --app=https://tasks.lena.sh --class=opentodo";
    icon = ./opentodo.png;
    terminal = false;
    startupWMClass = "opentodo";
    categories = [ "Office" "ProjectManagement" ];
  };
in
{
  environment.systemPackages = [ ot opentodoApp ];
}
