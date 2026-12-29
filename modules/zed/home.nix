{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.zed;
in
{
  config = lib.mkIf cfg.enable {
    # Linux は公式インストーラで ~/.local/bin/zed を導入し、以後の更新は内蔵アップデータに任せる。
    mymodule.nativeInstall = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      zed = {
        binary = "zed";
        install = "curl -fsSL https://zed.dev/install.sh | sh";
      };
    };

    home.file.".config/zed" = {
      source = config.lib.file.mkOutOfStoreSymlink
        "${config.home.homeDirectory}/ghq/github.com/hikuohiku/dots-zed";
      recursive = true;
    };
  };
}
