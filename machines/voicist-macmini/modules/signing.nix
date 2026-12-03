{ pkgs, ... }:
let
  # Debug の署名に使う Apple Development の証明書。
  #
  # Apple が発行した証明書で署名すると、macOS はアプリを開発チームで識別する。build し直しても同じアプリとして扱われるので、
  # アクセシビリティなどの許可と、キーチェーンの項目を読む許可が残る。自己署名の証明書では build のたびに別のアプリになり、
  # 起動のたびにキーチェーンのパスワードを聞かれる。
  #
  # 秘密鍵はこの機械で作り、外へ出さない。証明書は developer.apple.com で CSR から発行し、鍵と組にした p12 を
  # `~/.voicist-signing/apple-development.p12` に置く。nix では管理しない。
  #
  # 守るものの無いパスワード。p12 とキーチェーンの形式が空のパスワードを嫌うので付けている。
  password = "voicist";

  # 自分のキーチェーンに署名用の証明書を入れ、解錠する。
  setup = pkgs.writeShellScriptBin "voicist-signing-setup" ''
    set -euo pipefail
    kc="$HOME/Library/Keychains/voicist-signing.keychain-db"
    if [ ! -f "$kc" ]; then
      /usr/bin/security create-keychain -p ${password} "$kc"
      # 時間経過とスリープで施錠しない。
      /usr/bin/security set-keychain-settings "$kc"
      /usr/bin/security unlock-keychain -p ${password} "$kc"
      /usr/bin/security import "$HOME/.voicist-signing/apple-development.p12" -k "$kc" -P ${password} -T /usr/bin/codesign
      /usr/bin/security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k ${password} "$kc" >/dev/null
      # shellcheck disable=SC2046
      /usr/bin/security list-keychains -d user -s "$kc" $(/usr/bin/security list-keychains -d user | /usr/bin/tr -d '"')
    fi
    /usr/bin/security unlock-keychain -p ${password} "$kc"
  '';
in
{
  environment.systemPackages = [ setup ];

  # キーチェーンの解錠は SSH の接続ごとに分かれているため、接続のたびに署名用のキーチェーンを解錠する。施錠されたまま署名すると、パスワードの入力画面が出て build が止まる。
  programs.zsh.shellInit = ''
    if [ -n "''${SSH_CONNECTION-}" ] && [ -f "$HOME/Library/Keychains/voicist-signing.keychain-db" ]; then
      /usr/bin/security unlock-keychain -p ${password} "$HOME/Library/Keychains/voicist-signing.keychain-db" 2>/dev/null
    fi
  '';

  # 署名用のキーチェーンは再起動で施錠されるので、ログインのたびに解錠する。
  launchd.agents.voicist-signing-setup.serviceConfig = {
    ProgramArguments = [ "${setup}/bin/voicist-signing-setup" ];
    RunAtLoad = true;
    LimitLoadToSessionType = "Aqua";
  };
}
