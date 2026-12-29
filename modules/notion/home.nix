{
  config,
  lib,
  ...
}:
{
  # 公式 Linux 版（Flatpak）を導入する。未導入時のみ入れ、以後の更新は
  # modules/flatpak の日次タイマーとアプリ内蔵の更新に任せる。
  config = lib.mkIf config.mymodule.apps.notion.enable {
    mymodule.flatpak.refs."com.notion.app.desktop.notion" =
      "https://app.linux-packages.notion.com/notion.flatpakref";
  };
}
