{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.claude-desktop;
in
{
  # Linux 専用（macOS では modules/brew/darwin.nix の cask を使う）。
  # 上流リリースの AppImage を直接取得・日次更新する。
  config = lib.mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isLinux) {
    mymodule.appimage.claude-desktop = {
      repo = "aaddrick/claude-desktop-debian";
      assetRegex = "^claude-desktop-.*-amd64\\.AppImage$";
      binary = "claude-desktop";
      env.CLAUDE_USE_WAYLAND = "1";
      desktop = {
        name = "Claude";
        comment = "Claude Desktop";
        categories = [
          "Office"
          "Utility"
        ];
        mimeType = [ "x-scheme-handler/claude" ];
        startupWMClass = "Claude";
      };
    };
  };
}
