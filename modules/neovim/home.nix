{ config, lib, pkgs, ... }:
let
  cfg = config.mymodule.apps.neovim;
in
{
  config = lib.mkIf cfg.enable {
    mymodule.mise.tools = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      "aqua:neovim/neovim" = "latest";
    };

    home.file.".config/nvim" = {
      source = config.lib.file.mkOutOfStoreSymlink
        "${config.home.homeDirectory}/ghq/github.com/hikuohiku/dots-nvim";
      recursive = true;
    };

    home.sessionVariables = {
      EDITOR = "nvim";
    };
  };
}
