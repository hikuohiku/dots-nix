{
  config,
  inputs',
  lib,
  options,
  pkgs,
  ...
}:
let
  normalUsers = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser) config.users.users);
  # shojiwm の NixOS モジュールは package に override があるとシステム側 pkgs.xwayland を
  # 差し込んでしまい、システム nixpkgs の更新ごとに再ビルドが走る。shojiwm flake 自身が
  # 同梱した xwayland をそのまま使うため override 属性を外す。
  pinnedShojiPackage = builtins.removeAttrs inputs'.shojiwm.packages.default [ "override" ];
  polkitGnomeAgent = pkgs.writeShellScriptBin "polkit-gnome-authentication-agent-1" ''
    exec ${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1 "$@"
  '';
in
{
  config = lib.optionalAttrs (lib.hasAttrByPath [ "programs" "shojiwm" ] options) (
    lib.mkIf config.mymodule.apps.shojiwm.enable {
      programs.shojiwm = {
        enable = true;
        package = lib.mkIf (inputs' ? shojiwm) pinnedShojiPackage;
        initConfig = {
          enable = true;
          users = lib.mkDefault normalUsers;
        };
      };

      # shoji-bar-4 のバッテリー・電源プロファイル連携に必要なサービス。
      services.upower.enable = true;
      services.power-profiles-daemon.enable = true;

      # shoji-bar-4 の時計アニメーションおよび md3e ウィンドウフレームが参照する可変フォント。
      fonts.packages = [ pkgs.roboto-flex ];

      environment.systemPackages =
        lib.optional (inputs' ? shoji-bar-4) inputs'.shoji-bar-4.packages.default
        ++ (with pkgs; [
          cliphist
          wl-clipboard
          playerctl
          grim
          slurp
          swappy
          zenity
          polkitGnomeAgent
        ]);
    }
  );
}
