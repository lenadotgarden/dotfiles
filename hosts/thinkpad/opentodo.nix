{ pkgs, ... }:

# OpenTodo sur le ThinkPad : le client en ligne de commande `ot`.
# L'app elle-même est le serveur de garden (https://tasks.lena.sh, joignable par
# Tailscale) : rien à héberger ici. L'appli de bureau s'installe depuis Helium
# (menu > Installer OpenTodo), voir la note dans le message de commit.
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
in
{
  environment.systemPackages = [ ot ];
}
