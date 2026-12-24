{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.tailremote;
in
{
  config = lib.mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isDarwin) {
    # macOS 版は Homebrew Cask が無くアプリ自身が自動更新（`tailremote update` / アプリ内更新）を
    # 持つため、初回のみ署名済みリリースを /Applications/TailRemote.app に配置して CLI をリンクする。
    mymodule.nativeInstall.tailremote = {
      binary = "tailremote";
      install = ''
        tmp="$(mktemp -d)"
        trap 'rm -rf "$tmp"' EXIT
        base="https://github.com/LewisOrton/tailremote/releases/latest/download"
        curl -fsSL "$base/TailRemote-arm64.tar.xz" -o "$tmp/TailRemote-arm64.tar.xz"
        curl -fsSL "$base/TailRemote-arm64.tar.xz.sha256" -o "$tmp/TailRemote-arm64.tar.xz.sha256"
        expected="$(awk '{print $1}' "$tmp/TailRemote-arm64.tar.xz.sha256" | tr 'A-F' 'a-f')"
        actual="$(/usr/bin/shasum -a 256 "$tmp/TailRemote-arm64.tar.xz" | awk '{print $1}' | tr 'A-F' 'a-f')"
        if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
          echo "TailRemote SHA-256 verification failed: expected $expected, got $actual" >&2
          exit 1
        fi
        /usr/bin/tar -xJf "$tmp/TailRemote-arm64.tar.xz" -C "$tmp"
        /usr/bin/codesign --verify --deep --strict "$tmp/TailRemote.app"
        rm -rf /Applications/TailRemote.app
        /usr/bin/ditto "$tmp/TailRemote.app" /Applications/TailRemote.app
        ln -sfn /Applications/TailRemote.app/Contents/MacOS/TailRemote "$HOME/.local/bin/tailremote"
      '';
    };
  };
}
