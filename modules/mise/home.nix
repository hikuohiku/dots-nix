{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.mise;
  appCfg = config.mymodule.apps.mise;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  tomlFormat = pkgs.formats.toml { };
  shimsDir = "${config.home.homeDirectory}/.local/share/mise/shims";
  miseBin = "${config.home.homeDirectory}/.local/bin/mise";

  miseConfig =
    {
      settings.all_compile = false;
    }
    // lib.optionalAttrs (cfg.tools != { }) {
      tools = cfg.tools;
    };

  miseRuntimeBins = lib.makeBinPath [
    pkgs.coreutils
    pkgs.curl
    pkgs.gnutar
    pkgs.gzip
    pkgs.bzip2
    pkgs.xz
    pkgs.zstd
    pkgs.unzip
    pkgs.git
  ];

  miseUpgrade = pkgs.writeShellApplication {
    name = "mise-auto-upgrade";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.gnutar
      pkgs.gzip
      pkgs.bzip2
      pkgs.xz
      pkgs.zstd
      pkgs.unzip
      pkgs.git
    ];
    text = ''
      if [ ! -x ${lib.escapeShellArg miseBin} ]; then
        exit 0
      fi
      export PATH="${shimsDir}:$PATH"
      if [ -z "''${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
        GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"
        export GITHUB_TOKEN
      fi
      ${lib.escapeShellArg miseBin} self-update -y || true
      ${lib.escapeShellArg miseBin} upgrade --yes
    '';
  };
in
{
  # Linux で mise 経由で導入する CLI ツールを宣言する。
  # 実体は ~/.config/mise/config.toml に書き出し、activation で未導入分をインストール、
  # 日次タイマーで自己更新とツール更新を行う。
  options.mymodule.mise.tools = lib.mkOption {
    default = { };
    type = lib.types.attrsOf lib.types.str;
    description = "グローバルの mise config.toml の [tools] に登録するツールとバージョン指定";
  };

  config = lib.mkIf ((appCfg.enable || cfg.tools != { }) && isLinux) {
    # nixpkgs 版は自己更新が無効かつ更新が遅れるため、公式インストーラで ~/.local/bin/mise に入れる。
    mymodule.nativeInstall.mise = {
      binary = "mise";
      install = "MISE_INSTALL_PATH=\"$HOME/.local/bin/mise\" curl -fsSL https://mise.run | sh";
    };

    home.sessionPath = [ shimsDir ];
    xdg.configFile."fish/conf.d/mise-path.fish".text =
      "fish_add_path --path --move ${lib.escapeShellArg shimsDir}";
    # systemd user サービス（T3 Code 等）からも mise 管理の CLI を参照できるようにする。
    xdg.configFile."environment.d/20-mise-path.conf".text = ''
      PATH=${shimsDir}:''${PATH}
    '';

    # NixOS では既定で python などをソースからビルドするため、上流のバイナリを nix-ld で動かす。
    xdg.configFile."mise/config.toml".source = tomlFormat.generate "mise-config.toml" miseConfig;

    home.activation.miseInstall = lib.mkIf (cfg.tools != { }) (
      lib.hm.dag.entryAfter [ "nativeInstall-mise" ] ''
        if [ -x ${lib.escapeShellArg miseBin} ]; then
          verboseEcho "Installing mise tools"
          run env PATH="${miseRuntimeBins}:$PATH" ${lib.escapeShellArg miseBin} install --yes
        fi
      ''
    );

    systemd.user.services.mise-upgrade = {
      Unit.Description = "Update mise and globally declared mise tools";
      Service = {
        Type = "oneshot";
        ExecStart = "${miseUpgrade}/bin/mise-auto-upgrade";
      };
    };

    systemd.user.timers.mise-upgrade = {
      Unit.Description = "Daily update for mise and declared tools";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "30m";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
