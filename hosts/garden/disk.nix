{
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/sda"; # boot volume OCI (virtio-scsi), 50 GB
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            extraArgs = [ "-L" "nixos-root" ];
            mountpoint = "/";
            mountOptions = [ "noatime" ];
          };
        };
      };
    };
  };

  # Second volume Oracle Cloud (Always Free, 50 Go, détachable
  # indépendamment du disque de boot) — /nix/store y est relocalisé
  # car le disque de boot (45 Go) est structurellement trop juste
  # pour les rebuilds complets du système (ex: bascule de channel).
  # Pas géré par disko (disque déjà formaté/peuplé à la main — on
  # ne veut surtout pas qu'un apply disko le reformate).
  #
  # IMPORTANT (cf. commit 30074cf qui avait dû revert ça) : ce mount
  # ne doit prendre effet qu'après un rsync FINAL de /nix/store fait
  # juste avant le reboot — aucun build ne doit avoir lieu entre ce
  # rsync et le reboot, sinon la génération active peut se retrouver
  # absente de la copie et le boot reste bloqué en emergency mode
  # (root est verrouillé, pas de shell de secours possible).
  fileSystems."/nix/store" = {
    device = "/dev/disk/by-uuid/56087f50-7a26-4939-953d-5901bd9ae179";
    fsType = "ext4";
    options = [ "noatime" ];
  };

  # Troisième volume Oracle (Block Volume 2, 50 Go) : espace de travail général
  # de l'agent, pour tous les projets (toolchains, builds, dépôts, scratch). Formaté À LA MAIN une fois (label pollen-work
  # historique, sans lien avec Pollen) ; monté par UUID, jamais formaté par la config.
  # nofail : un volume absent ou non formaté ne doit pas bloquer le boot.
  fileSystems."/mnt/work" = {
    device = "/dev/disk/by-uuid/648f3d2c-bda3-4f80-bfec-94b7cbf275f2";
    fsType = "ext4";
    options = [ "noatime" "nofail" "x-systemd.device-timeout=10s" ];
  };

  systemd.services.workvol-perms = {
    description = "Give the agent user ownership of the work volume";
    after = [ "mnt-work.mount" ];
    bindsTo = [ "mnt-work.mount" ];
    wantedBy = [ "mnt-work.mount" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      chown hermes:hermes /mnt/work
      chmod 755 /mnt/work
    '';
  };
}
