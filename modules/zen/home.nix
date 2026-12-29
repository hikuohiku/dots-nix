{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.zen;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
in
{
  # Linux は公式 tarball インストーラで ~/.tarball-installations/zen と ~/.local/bin/zen を導入し、
  # 以後の更新はアプリ内蔵の自動アップデータに任せる。
  config = lib.mkIf (cfg.enable && isLinux) {
    mymodule.nativeInstall.zen = {
      binary = "zen";
      install = ''
        curl -fsSL https://github.com/zen-browser/updates-server/raw/refs/heads/main/install.sh | bash
        # 公式インストーラが生成するラッパーは #!/bin/bash を書くため NixOS で動くよう書き換える。
        sed -i '1s|^#!/bin/bash$|#!/usr/bin/env bash|' "$HOME/.local/bin/zen"
      '';
    };

    xdg.mimeApps.defaultApplications = {
      "text/html" = "zen.desktop";
      "application/xhtml+xml" = "zen.desktop";
      "x-scheme-handler/http" = "zen.desktop";
      "x-scheme-handler/https" = "zen.desktop";
      "x-scheme-handler/ftp" = "zen.desktop";
      "x-scheme-handler/about" = "zen.desktop";
    };
  };
}
