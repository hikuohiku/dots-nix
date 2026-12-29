{
  config,
  lib,
  pkgs,
  ...
}:
let
  pnpmHome = "${config.xdg.dataHome}/pnpm";
in
{
  config = lib.mkIf config.mymodule.apps.pnpm.enable {
    mymodule.mise.tools = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      pnpm = "latest";
    };

    home.sessionVariables.PNPM_HOME = pnpmHome;
    home.sessionPath = [
      "${pnpmHome}/bin"
      pnpmHome
    ];
  };
}
