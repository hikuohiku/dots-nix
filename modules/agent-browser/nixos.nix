{
  config,
  lib,
  pkgs,
  ...
}:
{
  config = lib.mkIf config.mymodule.apps.agent-browser.enable {
    # Camoucat（Firefox 系 C++ Stealth ブラウザの上流ビルド済みバイナリ）が要求する共有ライブラリを nix-ld に追加する。
    programs.nix-ld.libraries = with pkgs; [
      stdenv.cc.cc
      zlib
      gtk3
      gdk-pixbuf
      pango
      cairo
      libdrm
      mesa
      libxcursor
      libxrender
      libxtst
      libxscrnsaver
      libxshmfence
      pciutils
      libpulseaudio
      cups
      fuse3
    ];
  };
}
