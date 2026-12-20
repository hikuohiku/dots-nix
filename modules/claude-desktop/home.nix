{
  config,
  lib,
  pkgs,
  inputs',
  ...
}:
let
  cfg = config.mymodule.apps.claude-desktop;
in
{
  # Linux 専用パッケージ (machines の apps.nix は darwin スコープにも import されるため
  # isLinux で絞る)。macOS では modules/brew/darwin.nix の cask を使う。
  # default は Cowork VM 用の OVMF / qemu_kvm / virtiofsd を含む FHS 版。
  config = lib.mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isLinux) {
    home.packages = [ inputs'.claude-desktop.packages.default ];
  };
}
