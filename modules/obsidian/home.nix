{
  config,
  lib,
  pkgs,
  ...
}:
{
  # Linux は公式 GitHub Releases の AppImage を直接取得・日次更新する。
  # 設定・Vault パスは既存の ~/.config/obsidian をそのまま引き継ぐ。
  config = lib.mkIf (config.mymodule.apps.obsidian.enable && pkgs.stdenv.hostPlatform.isLinux) {
    mymodule.appimage.obsidian = {
      repo = "obsidianmd/obsidian-releases";
      assetRegex = "^Obsidian-[0-9.]+\\.AppImage$";
      binary = "obsidian";
      desktop = {
        name = "Obsidian";
        comment = "Knowledge base";
        categories = [ "Office" ];
        mimeType = [ "x-scheme-handler/obsidian" ];
        startupWMClass = "obsidian";
      };
    };
  };
}
