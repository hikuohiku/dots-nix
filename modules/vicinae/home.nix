{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.vicinae;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;

  # 外部 flake を使わず単一 nixpkgs の pkgs.vicinae を使い、
  # settings.json が保存処理で上書きされないよう VICINAE_OVERRIDES で読み込む。
  wrappedVicinae = pkgs.symlinkJoin {
    name = "${pkgs.vicinae.name}-configured";
    paths = [ pkgs.vicinae ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/vicinae \
        --set VICINAE_OVERRIDES "${./settings.json}"
    '';
  };

  monitorsInput = pkgs.writeShellApplication {
    name = "monitors-input";
    runtimeInputs = [ pkgs.ddcutil ];
    text = builtins.readFile ./monitors-input;
  };

  # 共有モニタの入力を切り替える vicinae のスクリプトコマンドを生成する。
  monitorsInputCommand =
    {
      name,
      label,
      input,
      keywords,
    }:
    pkgs.writeShellScript "vicinae-monitors-${name}" ''
      # @vicinae.schemaVersion 1
      # @vicinae.title Monitors: ${label}
      # @vicinae.mode compact
      # @vicinae.keywords ${
        builtins.toJSON (
          [
            "monitor"
            "display"
            "ddc"
            "ddc/ci"
          ]
          ++ keywords
        )
      }

      ${monitorsInput}/bin/monitors-input ${input}
    '';
in
{
  config = lib.mkIf (cfg.enable && isLinux) {
    home.packages = [ wrappedVicinae ];

    systemd.user.services.vicinae = {
      Unit = {
        Description = "Vicinae server daemon";
        After = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
      };
      Service = {
        Type = "simple";
        Environment = [ "USE_LAYER_SHELL=1" ];
        ExecStart = "${lib.getExe' wrappedVicinae "vicinae"} server";
        Restart = "always";
        RestartSec = 5;
        KillMode = "process";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    xdg.dataFile."vicinae/themes/sequoia.toml" = {
      source = ./themes/sequoia.toml;
    };

    home.file = {
      ".local/share/vicinae/scripts/monitors-hdmi1".source = monitorsInputCommand {
        name = "hdmi1";
        label = "HDMI1";
        input = "17";
        keywords = [ "hdmi" ];
      };
      ".local/share/vicinae/scripts/monitors-usbc".source = monitorsInputCommand {
        name = "usbc";
        label = "USB-C";
        input = "27";
        keywords = [
          "usb-c"
          "usbc"
          "type-c"
        ];
      };
    };
  };
}
