{ config, lib, pkgs, upstream, ... }:
let
  cfg = config.mymodule.apps.herdr;

  # コミュニティ製の GUI クライアント Sheprd（macOS は brew の cask）。上流の tarball を展開して配置し、
  # NixOS では nix-ld で動かす。同梱の herdr-core は公式アプリが導入・更新するものと衝突するため除外する。
  herdrGpui = pkgs.runCommand "herdr-gpui-${upstream.herdr-gpui.version}" { } ''
    mkdir -p $out
    tar -xzf ${upstream.herdr-gpui.src} -C $out --strip-components=1
    rm $out/bin/herdr-core
  '';
in
{
  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      # Linux は nixpkgs から、macOS は brew(./darwin.nix) で導入する。
      # macOS 側で nixpkgs 版も入れると brew と二重導入になるため isLinux で絞る
      # (machines の apps.nix は darwin と home-manager の両スコープに import される)。
      home.packages = lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.herdr;
    }
    (lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      # 公式のネイティブアプリ。TUI（上の herdr）とは別のプログラムで、サーバー（herdr-core）が
      # 無ければ一緒に入れ、以後の herdr-core の更新はアプリが行う。
      mymodule.nativeInstall.herdr-app = {
        binary = "herdr-app";
        install = "curl -fsSL https://releases.herdr.dev/app/install.sh | sh";
      };

      home.packages = [ herdrGpui ];
    })
  ]);
}
