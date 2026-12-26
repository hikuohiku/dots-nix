{ lib, ... }:
{
  options.mymodule.apps.tailremote = {
    enable = lib.mkEnableOption "TailRemote P2P WebRTC remote desktop host";

    guiUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "macOS で TailRemote を起動する GUI ユーザー。null のときは system.primaryUser 向けの launchd.user.agents を使う。";
    };

    redirectHttps443 = {
      enable = lib.mkEnableOption "tailscale serve の :443 から :7443 へ 302 リダイレクトする";
      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "リダイレクト先の Tailscale MagicDNS ホスト名（例: voicist-macmini.tail182602.ts.net）";
      };
      localPort = lib.mkOption {
        type = lib.types.port;
        default = 17582;
        description = "302 リダイレクト用ローカル HTTP サーバーの待受ポート";
      };
    };
  };
}
