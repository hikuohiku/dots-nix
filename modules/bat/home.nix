{ config, lib, pkgs, ... }:
{
  # macOS では brew(./darwin.nix)、Linux では mise で導入する。
  config = lib.mkIf (config.mymodule.apps.bat.enable && pkgs.stdenv.hostPlatform.isLinux) {
    mymodule.mise.tools.bat = "latest";
  };
}
