{ pkgs, ... }:
let
  # 確認用の herdr の pane で command を実行し、終わるまで待って出力と終了コードを返す。
  # pane の process は画面の session と許可を引き継ぐため、`screencapture` やキー入力の実行に使う。
  pane = pkgs.writeShellScriptBin "voicist-pane" ''
    set -euo pipefail
    [ $# -ge 2 ] || { echo "usage: voicist-pane <label> <command>..." >&2; exit 2; }
    label=$1; shift
    herdr() { /opt/homebrew/bin/herdr --session voicist-check "$@"; }
    jq=${pkgs.jq}/bin/jq
    ws=$(herdr workspace list | $jq -r --arg l "$label" '[.result.workspaces[] | select(.label == $l)][0].workspace_id // empty')
    if [ -z "$ws" ]; then
      ws=$(herdr workspace create --label "$label" --cwd "$PWD" --no-focus | $jq -r .result.workspace.workspace_id)
    fi
    id=$(herdr pane list | $jq -r --arg w "$ws" '[.result.panes[] | select(.workspace_id == $w)][0].pane_id')
    d=$(mktemp -d "/tmp/$label.pane.XXXXXX")
    printf 'cd %q\n%s\n' "$PWD" "$*" > "$d/cmd.sh"
    herdr pane run "$id" "bash -c 'bash $d/cmd.sh > $d/out.log 2>&1; echo \$? > $d/exit'" >/dev/null
    limit=''${VOICIST_PANE_TIMEOUT:-900}
    for _ in $(seq $((limit * 10))); do [ -f "$d/exit" ] && break; sleep 0.1; done
    cat "$d/out.log" 2>/dev/null || true
    [ -f "$d/exit" ] || { echo "voicist-pane: $limit 秒で終わらなかった（$d）" >&2; exit 124; }
    code=$(cat "$d/exit"); rm -rf "$d"; exit "$code"
  '';

  # Swift の source を初回実行時に build し、確認用の pane で実行する。画面の session と許可が必要なため、pane を通して実行する。
  keyTool = name: src: pkgs.writeShellScriptBin "voicist-${name}" ''
    set -euo pipefail
    [ $# -ge 1 ] || { echo "usage: voicist-${name} <label> $(sed -n 's|^// usage: [a-z]* *||p' ${src})" >&2; exit 2; }
    label=$1; shift
    bin=$HOME/.cache/voicist-check/${name}-${builtins.hashFile "sha256" src}
    [ -x "$bin" ] || { mkdir -p "$(dirname "$bin")"; xcrun swiftc -O ${src} -o "$bin"; }
    exec ${pane}/bin/voicist-pane "$label" "$bin $*"
  '';
  fn = keyTool "fn" ./fn.swift;
  key = keyTool "key" ./key.swift;

  # `voicist-ui.py` の command を 1 つずつ呼ぶ入口。要素の読み取りとクリックは Peekaboo の常駐プロセスが行うので、SSH 直下から呼べる。
  ui = name: pkgs.writeShellScriptBin "voicist-${name}" ''
    exec ${pkgs.python3}/bin/python3 ${./voicist-ui.py} ${name} "$@"
  '';

  # 画面全体を実際の解像度で撮り、agent が読むための縮小画像を `<名前>.preview.png` に保存して、その path を出力する。
  shot = pkgs.writeShellScriptBin "voicist-shot" ''
    set -euo pipefail
    [ $# -eq 2 ] || { echo "usage: voicist-shot <label> <path.png>" >&2; exit 2; }
    out=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
    ${pane}/bin/voicist-pane "$1" "screencapture -x '$out'" >/dev/null
    sips -Z 1600 "$out" --out "''${out%.png}.preview.png" >/dev/null
    echo "''${out%.png}.preview.png"
  '';

  # fn で音声入力を始め、マイクが開いてから合成音声を BlackHole へ流し、黙ってから fn で確定して、その間のログを出力する。
  # 合成音声が学習データとして送られないよう、データ共有がオフの場合のみ流す。
  speak = pkgs.writeShellScriptBin "voicist-speak" ''
    set -euo pipefail
    [ $# -ge 3 ] || { echo "usage: voicist-speak <label> <Voim|Voim Dev> <文> [黙る秒]" >&2; exit 2; }
    case $2 in Voim) cfg=$HOME/.config/voim/config.json ;; "Voim Dev") cfg=$HOME/.config/voim-dev/config.json ;; *) echo "voicist-speak: app は Voim か Voim Dev を指定する" >&2; exit 2 ;; esac
    ${pkgs.jq}/bin/jq -e '.shareRecordings == false' "$cfg" >/dev/null || { echo "voicist-speak: $cfg の shareRecordings が false でない" >&2; exit 1; }
    log=$(ls "$HOME/Library/Logs/$2"/frontend-*.jsonl | tail -1); from=$(wc -l < "$log" | tr -d ' ')
    ${fn}/bin/voicist-fn "$1" 0.1 >/dev/null
    ${ui "log"}/bin/voicist-log "$2" "$from" ' mic\.start ' 10 >/dev/null
    say -a "BlackHole 2ch" "$3"
    sleep "''${4:-2.5}"
    ${fn}/bin/voicist-fn "$1" 0.1 >/dev/null
    ${ui "log"}/bin/voicist-log "$2" "$from" ' session\.(metrics|end) ' 30 >/dev/null || true
    ${ui "log"}/bin/voicist-log "$2" "$from"
  '';

  # Voim Dev を終了させ、終了を待つ。
  quit = ''
    app="$HOME/Applications/Voim Dev.app"
    data="$HOME/Library/Application Support/Voim Dev"
    quit() {
      /run/current-system/sw/bin/peekaboo app quit --app jp.voim.Voim.debug >/dev/null 2>&1 || true
      for _ in $(seq 60); do pgrep -f "^$app/" >/dev/null || return 0; sleep 0.5; done
      echo "Voim Dev が終了しない" >&2; exit 1
    }
    # 退避の対象（config file とデータ）の hash の一覧を出す。
    hashes() { (cd "$1" && find config appsupport -type f -print0 | sort -z | xargs -0 shasum -a 256); }
    apphashes() { (cd "$1" && find "Voim Dev.app" -type f -print0 | sort -z | xargs -0 shasum -a 256); }
    sign() { codesign -dvv "$1" 2>&1 | grep -E '^Authority=Apple Dev|^CDHash|^Signed Time' || true; }
  '';

  # Voim Dev の `.app`、config file、データ、defaults、クリップボードを `~/voicist-backup/<label>` へ退避する。
  backup = pkgs.writeShellScriptBin "voicist-backup" ''
    set -euo pipefail
    [ $# -eq 1 ] || { echo "usage: voicist-backup <label>" >&2; exit 2; }
    b="$HOME/voicist-backup/$1"
    ${quit}
    quit
    rm -rf "$b"; mkdir -p "$b/app"
    ditto "$app" "$b/app/Voim Dev.app"
    cp -Rp "$HOME/.config/voim-dev" "$b/config"
    rsync -a --exclude engine.sock "$data/" "$b/appsupport/"
    defaults export jp.voim.Voim.debug "$b/defaults.plist"
    pbpaste > "$b/clipboard"
    hashes "$b" > "$b/hashes.txt"
    apphashes "$b/app" > "$b/app-hashes.txt"
    sign "$b/app/Voim Dev.app" > "$b/app-codesign.txt"
    echo "BACKUP-OK $b（Voim Dev は終了したまま）"
  '';

  # `voicist-backup` の退避先から戻し、hash を照合して Voim Dev を起動する。すべて一致したら退避先を消す。
  restore = pkgs.writeShellScriptBin "voicist-restore" ''
    set -euo pipefail
    [ $# -eq 1 ] || { echo "usage: voicist-restore <label>" >&2; exit 2; }
    b="$HOME/voicist-backup/$1"
    [ -f "$b/hashes.txt" ] || { echo "$b に退避が無い" >&2; exit 1; }
    ${quit}
    quit
    rm -rf "$app"; ditto "$b/app/Voim Dev.app" "$app"
    rsync -a --delete "$b/config/" "$HOME/.config/voim-dev/"
    rsync -a --delete --exclude engine.sock "$b/appsupport/" "$data/"
    defaults import jp.voim.Voim.debug "$b/defaults.plist"
    pbcopy < "$b/clipboard"
    cmp=$(mktemp -d); trap 'rm -rf "$cmp"' EXIT
    cp -Rp "$HOME/.config/voim-dev" "$cmp/config"
    rsync -a --exclude engine.sock "$data/" "$cmp/appsupport/"
    ok=1
    check() { if "$@" >/dev/null; then echo "$name-OK"; else echo "$name-NG"; ok=0; fi; }
    name=DATA-HASH check diff <(hashes "$cmp") "$b/hashes.txt"
    name=APP-HASH check diff <(apphashes "$HOME/Applications") "$b/app-hashes.txt"
    name=CODESIGN check diff <(sign "$app") "$b/app-codesign.txt"
    name=CLIPBOARD check cmp <(pbpaste) "$b/clipboard"
    log="$HOME/Library/Logs/Voim Dev/frontend-$(date -u +%F).jsonl"
    from=$(wc -c < "$log" 2>/dev/null || echo 0)
    open "$app"
    launched() { for _ in $(seq 60); do tail -c +$((from + 1)) "$log" 2>/dev/null | grep -q session.hotkey.installed && return 0; sleep 0.5; done; return 1; }
    name=LAUNCH check launched
    [ $ok = 1 ] || { echo "一致しないものがある。退避先 $b は残した" >&2; exit 1; }
    rm -rf "$b"
    echo "RESTORE-OK"
  '';
  # build した app を、mini の Apple Development の証明書で内側から外側へ署名し直す。
  # ad-hoc 署名は build のたびに TCC の許可が外れる。証明書で署名すれば、bundle ID ごとに 1 度付けた許可が次の build にも効く。
  resign = pkgs.writeShellScriptBin "voicist-resign" ''
    set -euo pipefail
    [ $# -eq 1 ] || { echo "usage: voicist-resign <app>" >&2; exit 2; }
    app=$1
    id=$(/usr/bin/security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)
    [ -n "$id" ] || { echo "voicist-resign: Apple Development の証明書が無い" >&2; exit 1; }
    voicist-signing-setup
    sign() { /usr/bin/codesign --force --sign "$id" "$@" 2>/dev/null; }
    find "$app/Contents" -type f -perm -u+x -not -path '*/MacOS/*' -not -path '*.framework/*' -print0 |
      while IFS= read -r -d "" p; do /usr/bin/file -b "$p" | grep -q Mach-O && sign "$p"; done
    find "$app/Contents" -depth \( -name '*.xpc' -o -name '*.dylib' -o -name '*.app' -o -name Autoupdate -o -name '*.framework' \) -not -type l -print0 |
      while IFS= read -r -d "" p; do sign "$p"; done
    sign "$app"
    /usr/bin/codesign --verify --deep --strict "$app"
    echo RESIGN-OK
  '';
in
{
  # 実機確認のたびに agent が書き直していた手順を、command として置く。
  environment.systemPackages = [ pane backup restore resign (ui "see") (ui "click") (ui "log") shot speak fn key pkgs.tart ];
}
