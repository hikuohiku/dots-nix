{
  config,
  lib,
  pkgs,
  inputs',
  ...
}:
let
  cfg = config.mymodule.apps.helium;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
in
{
  config = lib.mkIf (cfg.enable && isLinux && (inputs' ? helium-browser)) {
    home.packages = [
      inputs'.helium-browser.packages.default
    ];
  };
}
