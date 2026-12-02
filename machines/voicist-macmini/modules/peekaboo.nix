{ pkgs, ... }:
let
  version = "4.9.10";
  # brew の formula は Command Line Tools の版を理由に導入できないため、release の実行ファイルを使う。
  peekaboo = pkgs.runCommand "peekaboo-${version}" {
    src = pkgs.fetchurl {
      url = "https://github.com/openclaw/Peekaboo/releases/download/v${version}/peekaboo-macos-arm64.tar.gz";
      sha256 = "ebd37b07edc9c6f7f526086ec762ce9f50efd508db713e1c0bf2b36f69714037";
    };
  } ''
    mkdir -p $out/libexec/peekaboo $out/bin
    tar xzf $src --strip-components=1 -C $out/libexec/peekaboo
    ln -s $out/libexec/peekaboo/peekaboo $out/bin/peekaboo
  '';

  # 常駐プロセスを、確認用の herdr の pane で起動する。
  #
  # アクセシビリティと画面収録の許可は voicist-check-host に付いていて、その子孫だけが引き継ぐ。
  # herdr の server はその子なので、pane で起動した常駐プロセスは許可を持つ。常駐プロセスが動いていれば、
  # SSH 直下の `peekaboo` もそこへ接続して同じ許可で動く。動いていないと SSH の側で起動してしまい、
  # 許可のないまま動くので、止まらないよう manual で起動しておく。
  start = pkgs.writeShellScript "peekaboo-daemon-start" ''
    export PATH=/opt/homebrew/bin:/usr/bin:/bin
    herdr() { command herdr --session voicist-check "$@"; }
    until herdr status server 2>/dev/null | grep -q 'status: running'; do sleep 2; done
    # 再起動前の workspace が残るので、同じ label のものを閉じてから作る。
    herdr workspace list | ${pkgs.jq}/bin/jq -r '.result.workspaces[] | select(.label == "peekaboo-daemon") | .workspace_id' \
      | while read -r w; do herdr workspace close "$w"; done
    pane=$(herdr workspace create --label peekaboo-daemon --cwd "$HOME" --no-focus | ${pkgs.jq}/bin/jq -r .result.root_pane.pane_id)
    herdr pane run "$pane" "exec ${peekaboo}/bin/peekaboo daemon run --mode manual"
  '';
in
{
  # 画面の操作（要素の読み取り、クリック、キー入力）に使う。agent は SSH から CLI か MCP サーバーとして呼ぶ。
  environment.systemPackages = [ peekaboo ];

  launchd.agents.peekaboo-daemon.serviceConfig = {
    ProgramArguments = [ "${start}" ];
    RunAtLoad = true;
    LimitLoadToSessionType = "Aqua";
  };
}
