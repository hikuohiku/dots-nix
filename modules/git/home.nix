{ config, lib, pkgs, ... }:
{
  config = lib.mkIf config.mymodule.apps.git.enable {
    # git 本体はシステム直結のため単一 nixpkgs に残し、周辺 CLI は mise で導入する。
    home.packages = lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.git;
    mymodule.mise.tools = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      delta = "latest";
      ghq = "latest";
    };

    xdg.configFile = {
      "git/config" = {
        source = ./config;
      };
      "git/ignore" = {
        source = ./ignore;
      };
    };
  };
}
