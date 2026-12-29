{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.flatpak;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  hasAny = cfg.packages != [ ] || cfg.refs != { };
  flatpakExe = lib.getExe pkgs.flatpak;

  installPackagesCmd = lib.concatMapStringsSep "\n" (appId: ''
    if ! ${flatpakExe} --user info ${lib.escapeShellArg appId} >/dev/null 2>&1; then
      verboseEcho ${lib.escapeShellArg "Installing Flatpak ${appId}"}
      run ${flatpakExe} --user install -y --noninteractive flathub ${lib.escapeShellArg appId}
    fi
  '') cfg.packages;

  installRefsCmd = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (appId: refUrl: ''
      if ! ${flatpakExe} --user info ${lib.escapeShellArg appId} >/dev/null 2>&1; then
        verboseEcho ${lib.escapeShellArg "Installing Flatpak ${appId}"}
        run ${flatpakExe} --user install -y --noninteractive --from ${lib.escapeShellArg refUrl}
      fi
    '') cfg.refs
  );
in
{
  # ユーザー単位の Flatpak アプリを宣言する。未導入時のみ activation で導入し、
  # 以後の更新は日次の systemd user timer に任せる。
  options.mymodule.flatpak = {
    packages = lib.mkOption {
      default = [ ];
      type = lib.types.listOf lib.types.str;
      description = "Flathub から --user で導入する Flatpak App ID 一覧";
    };

    refs = lib.mkOption {
      default = { };
      type = lib.types.attrsOf lib.types.str;
      description = "App ID -> .flatpakref URL のマップ（Flathub 外の公式配布向け）";
    };
  };

  config = lib.mkIf (isLinux && hasAny) {
    home.activation.installFlatpaks = lib.hm.dag.entryAfter [ "writeBoundary" ] (
      lib.optionalString (cfg.packages != [ ]) ''
        run ${flatpakExe} --user remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
      ''
      + "\n"
      + installPackagesCmd
      + "\n"
      + installRefsCmd
    );

    systemd.user.services.flatpak-update = {
      Unit.Description = "Update user Flatpak applications";
      Service = {
        Type = "oneshot";
        ExecStart = "${flatpakExe} --user update -y --noninteractive";
      };
    };

    systemd.user.timers.flatpak-update = {
      Unit.Description = "Daily update for user Flatpak applications";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "30m";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
