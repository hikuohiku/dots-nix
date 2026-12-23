{ lib, ... }:
{
  options.mymodule.apps.agent-browser = {
    enable = lib.mkEnableOption "Agent browser automation stack (persistent Chrome + Patchright + Camoucat + Vaultwarden auth MCP + noVNC Live View)";

    displayNumber = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 99;
      description = "常駐仮想 X11/VNC ディスプレイ番号（:99 -> VNC 127.0.0.1:5999）";
    };

    cdpPort = lib.mkOption {
      type = lib.types.port;
      default = 9222;
      description = "常駐 Chrome の loopback 専用 CDP ポート";
    };

    novncPort = lib.mkOption {
      type = lib.types.port;
      default = 6080;
      description = "人間引き継ぎ用 Live View (noVNC) の loopback ポート";
    };

    tailscaleHttpsPort = lib.mkOption {
      type = lib.types.port;
      default = 6443;
      description = "Tailnet 内限定で Live View を HTTPS 公開する tailscale serve ポート";
    };

    vaultwardenUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://vaultwarden.tailae6c2.ts.net";
      description = "エージェント専用アカウントが接続する Vaultwarden URL";
    };
  };
}
