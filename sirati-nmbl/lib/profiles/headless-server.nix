# Hardened headless-server defaults preset for NMBL (Doc 02 §1.3).
{ config, lib, ... }:
{
  boot.nmbl = {
    tui.enableEditor = lib.mkDefault false;
    paths.shell = lib.mkDefault null;
    debug.allowKeyEcho = lib.mkDefault false;
    bootstrapper = {
      failOnLoaderError = lib.mkDefault true;
      grubLockEditing = lib.mkDefault (config.boot.nmbl.bootstrapper.bootMode == "bios");
    };
    rescue = {
      automatic = lib.mkDefault true;
      mode = lib.mkDefault "external";
      fullSystem = {
        enable = lib.mkDefault true;
        minimal = lib.mkDefault true;
      };
    };
    instantBoot.enable = lib.mkDefault true;
    splash.enable = lib.mkDefault false;
  };
}
