{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.helium;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
in
{
  # Linux は公式 GitHub Releases の AppImage を直接取得・自動更新する。
  config = lib.mkIf (cfg.enable && isLinux) {
    mymodule.appimage.helium = {
      repo = "imputnet/helium-linux";
      assetRegex = "^helium-.*-x86_64\\.AppImage$";
      binary = "helium";
      desktop = {
        name = "Helium";
        comment = "Helium Browser";
        categories = [
          "Network"
          "WebBrowser"
        ];
        mimeType = [
          "text/html"
          "application/xhtml+xml"
          "x-scheme-handler/http"
          "x-scheme-handler/https"
        ];
        startupWMClass = "helium";
      };
    };
  };
}
