{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.notion;
  appId = "com.notion.app.desktop.notion";
  flatpakRef = "https://app.linux-packages.notion.com/notion.flatpakref";
in
{
  # 公式 Linux 版（Flatpak）を導入する。未導入時のみ入れ、以後の更新は
  # アプリ内蔵の Flatpak アップデータに任せる。
  config = lib.mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isLinux) {
    home.activation.installNotion = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if ! ${lib.getExe pkgs.flatpak} --user info ${lib.escapeShellArg appId} >/dev/null 2>&1; then
        verboseEcho "Installing Notion (Flatpak)"
        run ${lib.getExe pkgs.flatpak} --user install -y --noninteractive --from ${lib.escapeShellArg flatpakRef}
      fi
    '';
  };
}
