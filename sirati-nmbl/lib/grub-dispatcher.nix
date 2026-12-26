{ pkgs, lib, cfg, loaderArgs }:

let
  generation = cfg.generationImage;
  storeMount = if generation.stage1Store == null then "/boot" else generation.stage1Store.targetMountPoint;
  relativeState = lib.removePrefix "${if storeMount == "/" then "" else storeMount}/" generation.stateRoot;
  lockEditing = cfg.bootstrapper.grubLockEditing or false;
in

pkgs.writeText "nmbl-grub.cfg" ''
  set timeout=${toString loaderArgs.timeout}
  set default=${loaderArgs.default}
  ${lib.optionalString lockEditing ''
  set superusers="nmbl-locked"
  password_pbkdf2 nmbl-locked grub.pbkdf2.sha512.10000.00.00
  ''}
  ${loaderArgs.extraConfig}

  menuentry "NMBL Bootloader"${lib.optionalString lockEditing " --unrestricted"} {
  ${if generation.enable && generation.bootstrapUpdates then ''
    search --file --set=nmblroot /${relativeState}/active/bootstrap-kernel
    set root=$nmblroot
    linux /${relativeState}/active/bootstrap-kernel ${lib.concatStringsSep " " cfg.kernelParams}
    initrd /${relativeState}/active/bootstrap-initrd
  '' else if cfg.bootUpdate.enable or false then ''
    # The fixed GRUB image is only a dispatcher. Mutable boot material lives
    # in complete A/B sets, and a missing or malformed selector fails closed.
    search --file --set=nmblroot /nmbl-boot-sets/active
    set root=$nmblroot
    if [ -f /nmbl-boot-sets/active ]; then
      source /nmbl-boot-sets/active
    fi
    if [ "$nmbl_slot" = "A" -o "$nmbl_slot" = "B" ]; then
      if [ -f /nmbl-boot-sets/$nmbl_slot/bootloader ]; then
        source /nmbl-boot-sets/$nmbl_slot/bootloader
      fi
      if [ "$nmbl_kernel" = "kernel" -a "$nmbl_initrd" = "initrd" -a "$nmbl_config" = "config" ]; then
        linux /nmbl-boot-sets/$nmbl_slot/$nmbl_kernel ${lib.concatStringsSep " " cfg.kernelParams} nmbl.config=/nmbl-boot-sets/$nmbl_slot/$nmbl_config
        initrd /nmbl-boot-sets/$nmbl_slot/$nmbl_initrd
      else
        echo "Invalid NMBL boot-set metadata; refusing legacy fallback"
      fi
    else
      echo "Missing or invalid NMBL boot-set selector; refusing legacy fallback"
    fi
  '' else ''
    linux /nmbl-kernel ${lib.concatStringsSep " " cfg.kernelParams}
    initrd /nmbl-initrd
  ''}
  }
  ${loaderArgs.extraEntries}
''
