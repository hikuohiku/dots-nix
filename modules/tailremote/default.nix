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

    singleDisplayOnConnect = {
      enable = lib.mkEnableOption "TailRemote 接続中のみメインモニタ 1 画面へ集約し、切断後に元へ戻す";
      primaryOutput = lib.mkOption {
        type = lib.types.str;
        default = "HDMI-A-1";
        description = "接続中に残すメイン出力のコネクタ名（ShojiWM / niri）";
      };
      primaryModel = lib.mkOption {
        type = lib.types.str;
        default = "DELL S2725QC";
        description = "コネクタ名が変わった場合にメイン出力を判定するモデル名（niri 用）";
      };
      restoreDelaySec = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 8;
        description = "全セッション切断後にサブモニタを再有効化するまでの猶予秒数";
      };
    };
  };
}
