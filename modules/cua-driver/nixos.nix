{
  config,
  lib,
  pkgs,
  ...
}:
{
  config = lib.mkIf config.mymodule.apps.cua-driver.enable {
    # 上流の Linux バイナリがリンク・実行時ロードする共有ライブラリを nix-ld に追加する。
    programs.nix-ld.libraries = [
      pkgs.libx11
      pkgs.libxi
      pkgs.pipewire
    ];
  };
}
