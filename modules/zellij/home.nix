{ config, lib, pkgs, ... }:
{
  config = lib.mkIf config.mymodule.apps.zellij.enable {
    mymodule.mise.tools = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      zellij = "latest";
    };

    xdg.configFile."zellij/config.kdl" = {
      source = ./config.kdl;
    };
  };
}
