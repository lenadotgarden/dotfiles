{ pkgs, ... }:

# Discord officiel (non libre, nixpkgs.config.allowUnfree est déjà actif dans core/packages.nix).
# Même réglage que Vesktop (home/default.nix, noCsd) : sous NIXOS_OZONE_WL, l'Electron de
# nixpkgs dessine sa propre bordure arrondie avec ombre, ce qui décale le tiling. On la coupe
# pour que le compositeur dessine les bordures carrées.
{
  environment.systemPackages = [
    (pkgs.discord.override {
      commandLineArgs = "--disable-features=WaylandWindowDecorations";
    })
  ];
}
