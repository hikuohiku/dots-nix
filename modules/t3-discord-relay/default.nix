{ lib, ... }:
{
  options.mymodule.apps.t3-discord-relay = {
    enable = lib.mkEnableOption "Discord Gateway relay that forwards mentions to T3 Code threads";

    service.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "常駐リレーの systemd ユーザーサービスを有効にする（homelab 等で動かす場合は false にして t3-discord-mcp ブリッジのみ残す）";
    };

    project = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "メンションから作成する T3 Code スレッドの所属プロジェクト ID またはパス（null のときは ~/.t3/scratch を使用）";
    };

    threadMode = lib.mkOption {
      type = lib.types.enum [
        "fixed"
        "per-channel"
      ];
      default = "fixed";
      description = "T3 スレッドの割り当て方式（fixed: 単一の固定スレッドへ集約、per-channel: Discord チャンネルごとに個別スレッドを作成）";
    };

    fixedThreadId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "固定先の T3 スレッド ID を明示指定する場合に設定（null で threadMode = fixed のときは state.json の単一スレッドを再利用）";
    };

    fixedThreadTitle = lib.mkOption {
      type = lib.types.str;
      default = "Discord Relay (hiro-agent)";
      description = "threadMode = fixed で新規スレッドを作成するときのタイトル";
    };

    provider = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "antigravity";
      description = "使用する T3 Code プロバイダー ID（null のときはプロジェクトの既定設定を使用）";
    };

    model = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "gemini-helium";
      description = "使用するモデル slug（provider と組み合わせて指定。null のときは既定モデルを使用）";
    };

    modelOptions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "thought_level=low" ];
      description = "t3 thread start に渡す --option id=value の一覧";
    };

    allowedGuildIds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "メンションに応答する Discord サーバー ID の許可リスト（空の場合は bot が所属する全サーバーを許可）";
    };

    allowedUserIds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "メンションを許可する Discord ユーザー ID の許可リスト（空の場合は許可サーバー内の全メンバーを許可）";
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

    autoSnooze = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "毎ターンの完了前に t3_thread_organize(action=\"snooze\") でスレッドを再スヌーズするよう指示する";
    };

    activeWindowMs = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 600000;
      description = "直接メンションまたは返信のあと、メンション無しでも反応判断する既定ウィンドウ時間（ミリ秒、既定 10 分、0 で無効）";
    };

    maxActiveWindowMs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7200000;
      description = "エージェントの判断でアクティブ会話ウィンドウを延長できる上限時間（ミリ秒、既定 120 分）";
    };

    passiveDebounceMs = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 2000;
      description = "メンション不要モード中の短時間連投を 1 ターンにまとめる待機時間（ミリ秒）";
    };
  };
}
