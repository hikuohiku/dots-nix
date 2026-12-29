{
  config,
  lib,
  pkgs,
  upstream,
  ...
}:
let
  # OpenSSL 3 リンク済みの公式 Ubuntu/Debian パッケージを展開し、dlopen される GPU・UI 系ライブラリを補う。
  tailremote = pkgs.stdenv.mkDerivation {
    pname = "tailremote";
    inherit (upstream.tailremote) version src;

    nativeBuildInputs = [
      pkgs.autoPatchelfHook
      pkgs.dpkg
      pkgs.makeWrapper
    ];

    buildInputs = [
      pkgs.libei
      pkgs.openssl
      pkgs.pipewire
      pkgs.systemdLibs
      pkgs.wayland
    ];

    unpackPhase = ''
      runHook preUnpack
      dpkg-deb -x $src .
      runHook postUnpack
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 usr/bin/tailremote $out/bin/tailremote
      mkdir -p $out/share/tailremote
      cp -a usr/share/tailremote/web $out/share/tailremote/web
      install -Dm644 usr/share/applications/tailremote.desktop $out/share/applications/tailremote.desktop
      substituteInPlace $out/share/applications/tailremote.desktop \
        --replace-fail "/usr/bin/tailremote" "$out/bin/tailremote"
      install -dm755 $out/share/icons/hicolor/scalable/apps
      ln -s $out/share/tailremote/web/icon.svg $out/share/icons/hicolor/scalable/apps/tailremote.svg
      runHook postInstall
    '';

    postFixup = ''
      wrapProgram $out/bin/tailremote \
        --prefix LD_LIBRARY_PATH : "/run/opengl-driver/lib:${
          lib.makeLibraryPath [
            pkgs.cairo
            pkgs.curl.out
            pkgs.glib.out
            pkgs.libgbm
            pkgs.libva
            pkgs.libxkbcommon
            pkgs.pango.out
            pkgs.wayland
            pkgs.x264
          ]
        }" \
        --suffix PATH : "${
          lib.makeBinPath [
            pkgs.curl
            pkgs.libnotify
            pkgs.wl-clipboard
            pkgs.xdg-utils
          ]
        }"
    '';

    meta.mainProgram = "tailremote";
  };

  tailremoteStart = pkgs.writeShellApplication {
    name = "tailremote-host-start";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # ブート直後は tailscaled より先に起動しうるため、最大 30 秒まで準備を待つ。
      for _ in $(seq 1 15); do
        if timeout 2 /usr/local/bin/tailscale status >/dev/null 2>&1; then
          break
        fi
        sleep 2
      done

      # WAYLAND_DISPLAY が未設定または無効な場合、$XDG_RUNTIME_DIR から最新のソケットを補完する。
      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      if [ -z "''${WAYLAND_DISPLAY:-}" ] || [ ! -S "$runtime_dir/$WAYLAND_DISPLAY" ]; then
        latest_socket=""
        latest_mtime=0
        for sock in "$runtime_dir"/wayland-[0-9]*; do
          [ -S "$sock" ] || continue
          name="$(basename "$sock")"
          suffix="''${name#wayland-}"
          case "$suffix" in
            *[!0-9]*|"") continue ;;
          esac
          mtime="$(stat -c %Y "$sock" 2>/dev/null || echo 0)"
          if [ "$mtime" -ge "$latest_mtime" ]; then
            latest_mtime="$mtime"
            latest_socket="$name"
          fi
        done
        if [ -n "$latest_socket" ]; then
          export WAYLAND_DISPLAY="$latest_socket"
        fi
      fi

      exec ${lib.getExe tailremote} up --web-dir ${tailremote}/share/tailremote/web
    '';
  };

  tailremoteWaylandRefresh = pkgs.writeShellApplication {
    name = "tailremote-host-wayland-refresh";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      # コンポジタの環境変数 publish 完了を待ってから最新のセッションへ切り替える。
      sleep 1
      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      for sock in "$runtime_dir"/wayland-[0-9]*; do
        [ -S "$sock" ] || continue
        name="$(basename "$sock")"
        suffix="''${name#wayland-}"
        case "$suffix" in
          *[!0-9]*|"") continue ;;
        esac
        exec systemctl --user restart tailremote-host.service
      done
    '';
  };
in
{
  config = lib.mkIf config.mymodule.apps.tailremote.enable {
    environment.systemPackages = [ tailremote ];

    # Web UI は tailscale serve (tcp:7443)、WebRTC メディアは tailscale0 上のエフェメラル UDP を使う。
    networking.firewall.trustedInterfaces = [ "tailscale0" ];

    # tailremote は /usr/local/bin/tailscale 等の realpath と全親ディレクトリが root 所有かつ
    # グループ書込不可 (mode & 0022 == 0) か検証する。1775 (root:nixbld) の /nix/store への
    # symlink は弾かれるため、実体ファイルのラッパを配置する。
    system.activationScripts.tailremoteTailscaleWrapper.text = ''
      install -d -m 0755 -o root -g root /usr/local /usr/local/bin
      cat > /usr/local/bin/tailscale.tmp <<'EOF'
      #!/bin/sh
      exec /run/current-system/sw/bin/tailscale "$@"
      EOF
      chown root:root /usr/local/bin/tailscale.tmp
      chmod 0755 /usr/local/bin/tailscale.tmp
      mv -f /usr/local/bin/tailscale.tmp /usr/local/bin/tailscale
    '';

    # graphical-session.target を上げないコンポジタ（ShojiWM 等）やセッション切替でも
    # 止まらないよう default.target で常駐させ、リトライ上限を外して継続復帰させる。
    systemd.user.services.tailremote-host = {
      description = "TailRemote Host";
      documentation = [ "https://github.com/LewisOrton/tailremote" ];
      wantedBy = [ "default.target" ];
      after = [
        "pipewire.service"
        "wireplumber.service"
      ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "simple";
        ExecStart = lib.getExe tailremoteStart;
        Restart = "always";
        RestartSec = 5;
        TimeoutStopSec = 5;
        NoNewPrivileges = true;
      };
    };

    # コンポジタの起動・切替で Wayland ソケットが作成されたときに tailremote-host を再起動し、
    # 最新の WAYLAND_DISPLAY 環境変数を引き継ぐ。
    systemd.user.paths.tailremote-host-wayland = {
      description = "Watch Wayland sockets for TailRemote Host";
      wantedBy = [ "default.target" ];
      pathConfig = {
        PathChanged = [
          "%t/wayland-0"
          "%t/wayland-1"
          "%t/wayland-2"
        ];
        Unit = "tailremote-host-wayland-refresh.service";
      };
    };

    systemd.user.services.tailremote-host-wayland-refresh = {
      description = "Restart TailRemote Host when a Wayland session appears";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe tailremoteWaylandRefresh;
        NoNewPrivileges = true;
      };
    };
  };
}
