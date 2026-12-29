{
  config,
  lib,
  pkgs,
  ...
}:
let
  goPath = "${config.home.homeDirectory}/go";
in
{
  config = lib.mkIf config.mymodule.apps.go.enable {
    # go 本体は mise で導入し、公式単体バイナリが無い gopls のみ単一 nixpkgs に残す。
    mymodule.mise.tools = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      go = "latest";
    };
    home.packages = lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.gopls;

    # go install の配置先
    home.sessionPath = [ "${goPath}/bin" ];
  };
}
