{ config, lib, pkgs, ... }:
{
  config = lib.mkIf config.mymodule.apps.fzf.enable {
    # macOS では brew(./darwin.nix)、Linux では mise で導入する。
    mymodule.mise.tools = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      fzf = "latest";
    };

    home.sessionVariables.FZF_DEFAULT_OPTS = lib.concatStringsSep " " [
      "--cycle"
      "--layout=reverse"
      "--border"
      "--height=90%"
      "--preview-window=wrap"
      ''--marker="*"''
    ];
  };
}
