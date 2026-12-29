{ lib, ... }:
{
  options.mymodule.apps.t3-discord-relay = {
    enable = lib.mkEnableOption "Discord Gateway relay that forwards mentions to T3 Code threads";

    project = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "メンションから作成する T3 Code スレッドの所属プロジェクト ID またはパス（null のときは ~/.t3/scratch を使用）";
    };

    provider = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "使用する T3 Code プロバイダー ID（null のときはプロジェクトの既定設定を使用）";
    };

    model = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "使用するモデル slug（provider と組み合わせて指定。null のときは既定モデルを使用）";
    };

    allowedGuildIds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "1066628903717847050" ];
      description = "メンションに応答する Discord サーバー ID の許可リスト（既定は carrot🥕 のみ）";
    };

    allowedUserIds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "687679509310341178" ];
      description = "メンションを許可する Discord ユーザー ID の許可リスト（空の場合は誰も許可しない）";
    };

    allowedChannelIds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "メンションを許可するチャンネル ID のリスト（空の場合は許可サーバー内の全テキストチャンネル・スレッドを許可）";
    };

    contextMessages = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 10;
      description = "T3 スレッドへ参考文脈として添える直前メッセージ件数";
    };

    typingIntervalMs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8000;
      description = "処理中に Discord の入力中表示（typing indicator）を再送する間隔（ミリ秒）";
    };

    turnTimeoutMs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600000;
      description = "T3 Code の 1 ターン完了待ちタイムアウト（ミリ秒）";
    };
  };
}
