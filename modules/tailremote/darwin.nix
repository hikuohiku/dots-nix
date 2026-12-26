{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.tailremote;

  # nixpkgs の wrapProgram は実体バイナリを `.tailscaled-wrapped` に改名するため、
  # macOS の proc_pidpath が `.tailscaled-wrapped` を返し、TailRemote の TailscaleProxyPeer
  # （lastPathComponent == "tailscaled" && uid == 0）に 403 で拒否される。
  # 実体ファイルを libexec/tailscaled に配置し、ラッパーから起動することでファイル名を維持する。
  tailscaleForTailRemote = pkgs.runCommand "tailscale-${pkgs.tailscale.version}-tailremote" { } ''
    mkdir -p $out/bin $out/libexec
    ln -s ${pkgs.tailscale}/bin/tailscale $out/bin/tailscale
    cp -a ${pkgs.tailscale}/bin/.tailscaled-wrapped $out/libexec/tailscaled
    sed "s|${pkgs.tailscale}/bin/\\.tailscaled-wrapped|$out/libexec/tailscaled|g" \
      ${pkgs.tailscale}/bin/tailscaled > $out/bin/tailscaled
    chmod +x $out/bin/tailscaled
  '';

  # system.primaryUser 以外の GUI ユーザー（例: 自動ログインの agent）でのみ起動するためのラッパー。
  launchForUser = pkgs.writeShellScript "tailremote-launch" ''
    if [ "$(/usr/bin/id -un)" != ${lib.escapeShellArg cfg.guiUser} ]; then
      exit 0
    fi
    # SMAppService の自動ログイン項目登録による二重起動を抑える。
    /usr/bin/defaults write com.reddawn.tailremote ConfiguredLoginItem -bool true
    exec /usr/bin/open -g -a /Applications/TailRemote.app --args --headless
  '';

  # TailRemote 本体は Host ヘッダが :7443 一致を要求するため、:443 からのアクセスを
  # HTTP 302 で :7443 へ転送する。file path ではなくローカル HTTP プロキシとすることで、
  # 非 root の Tailscale operator ユーザーによる :7443 の serve 更新（#164）を阻害しない。
  redirectScript = pkgs.writeText "tailremote-https-redirect.py" ''
    import http.server
    import sys

    TARGET_BASE = sys.argv[1].rstrip("/")
    PORT = int(sys.argv[2])


    class RedirectHandler(http.server.BaseHTTPRequestHandler):
        def _redirect(self):
            path = self.path if self.path.startswith("/") else "/"
            path = path.replace("\r", "").replace("\n", "")
            self.send_response(302)
            self.send_header("Location", f"{TARGET_BASE}{path}")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self):
            self._redirect()

        def do_HEAD(self):
            self._redirect()

        def log_message(self, format, *args):
            pass


    class Server(http.server.ThreadingHTTPServer):
        allow_reuse_address = True


    if __name__ == "__main__":
        with Server(("127.0.0.1", PORT), RedirectHandler) as httpd:
            httpd.serve_forever()
  '';
in
{
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.redirectHttps443.enable || cfg.redirectHttps443.host != "";
        message = "mymodule.apps.tailremote.redirectHttps443.host must be set when redirectHttps443.enable is true.";
      }
    ];

    # Nix 管理の tailscaled のバイナリ名を `tailscaled` に保ち、TailscaleProxyPeer の検証を通す。
    services.tailscale.package = lib.mkIf config.services.tailscale.enable tailscaleForTailRemote;

    # Nix 管理の tailscaled を使う環境では /run/current-system/sw/bin/tailscale が
    # TailRemote の候補パス外かつ /nix/store (1775 root:nixbld) 検証で弾かれるため、
    # /usr/local/bin/tailscale に root:wheel 0755 の実体ラッパーを配置する。
    system.activationScripts.postActivation.text = lib.concatStringsSep "\n" (
      lib.optional config.services.tailscale.enable ''
        /usr/bin/install -d -m 0755 -o root -g wheel /usr/local/bin
        /bin/cat > /usr/local/bin/tailscale.tmp <<'EOF'
        #!/bin/sh
        exec /run/current-system/sw/bin/tailscale "$@"
        EOF
        /usr/sbin/chown root:wheel /usr/local/bin/tailscale.tmp
        /bin/chmod 0755 /usr/local/bin/tailscale.tmp
        /bin/mv -f /usr/local/bin/tailscale.tmp /usr/local/bin/tailscale
        /bin/ln -sfn /Applications/TailRemote.app/Contents/MacOS/TailRemote /usr/local/bin/tailremote
      ''
      ++ lib.optional (config.services.tailscale.enable && cfg.guiUser != null) ''
        if [ -S /var/run/tailscaled.socket ]; then
          /run/current-system/sw/bin/tailscale set --operator=${lib.escapeShellArg cfg.guiUser} || true
        fi
      ''
      ++ lib.optional (config.services.tailscale.enable && cfg.redirectHttps443.enable) ''
        if [ -S /var/run/tailscaled.socket ]; then
          /run/current-system/sw/bin/tailscale serve --bg --https=443 http://127.0.0.1:${toString cfg.redirectHttps443.localPort} || true
        fi
      ''
    );

    # Aqua セッションのログイン時にバックグラウンドで起動する。
    # アプリ内更新（終了→バンドル差し替え→再起動）と競合しないよう KeepAlive は有効にしない。
    launchd.user.agents.tailremote = lib.mkIf (cfg.guiUser == null) {
      serviceConfig = {
        ProgramArguments = [
          "/usr/bin/open"
          "-g"
          "-a"
          "/Applications/TailRemote.app"
          "--args"
          "--headless"
        ];
        LimitLoadToSessionType = "Aqua";
        RunAtLoad = true;
      };
    };

    launchd.agents.tailremote = lib.mkIf (cfg.guiUser != null) {
      serviceConfig = {
        ProgramArguments = [ "${launchForUser}" ];
        LimitLoadToSessionType = "Aqua";
        RunAtLoad = true;
      };
    };

    launchd.daemons.tailremote-https-redirect = lib.mkIf cfg.redirectHttps443.enable {
      serviceConfig = {
        # 起動直後は /nix/store (APFS ボリューム) が未マウントのため wait4path で待つ。
        ProgramArguments = [
          "/bin/sh"
          "-c"
          "/bin/wait4path /nix/store && exec ${pkgs.python3}/bin/python3 ${redirectScript} ${lib.escapeShellArg "https://${cfg.redirectHttps443.host}:7443"} ${toString cfg.redirectHttps443.localPort}"
        ];
        RunAtLoad = true;
        KeepAlive = true;
      };
    };
  };
}
