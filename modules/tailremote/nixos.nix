{
  config,
  lib,
  pkgs,
  ...
}:
let
  dynamicLinker = pkgs.stdenv.cc.bintools.dynamicLinker;

  runtimeLibPath = "/run/opengl-driver/lib:${
    lib.makeLibraryPath [
      pkgs.cairo
      pkgs.curl.out
      pkgs.glib.out
      pkgs.libei
      pkgs.libgbm
      pkgs.libva
      pkgs.libxkbcommon
      pkgs.openssl
      pkgs.pango.out
      pkgs.pipewire
      pkgs.systemdLibs
      pkgs.wayland
      pkgs.x264
    ]
  }";

  runtimeBinPath = lib.makeBinPath [
    pkgs.curl
    pkgs.libnotify
    pkgs.wl-clipboard
    pkgs.xdg-utils
  ];

  # TailRemote Linux 版は /var/lib/dpkg/status の読取可否で linux-deb-amd64 と判定し、
  # Web UI / パネルからのリモート更新（POST /api/update/install）を有効化する。
  # ホストの /var/lib を汚さず tailremote プロセス内でのみ判定を通す。
  dpkgShim =
    pkgs.runCommandCC "tailremote-dpkg-shim"
      {
        shimSrc = ''
          #define _GNU_SOURCE
          #include <dlfcn.h>
          #include <string.h>
          #include <unistd.h>

          int access(const char *pathname, int mode) {
            if (pathname && strcmp(pathname, "/var/lib/dpkg/status") == 0) {
              return 0;
            }
            int (*real_access)(const char *, int) = dlsym(RTLD_NEXT, "access");
            return real_access(pathname, mode);
          }

          int faccessat(int dirfd, const char *pathname, int mode, int flags) {
            if (pathname && strcmp(pathname, "/var/lib/dpkg/status") == 0) {
              return 0;
            }
            int (*real_faccessat)(int, const char *, int, int) = dlsym(RTLD_NEXT, "faccessat");
            return real_faccessat(dirfd, pathname, mode, flags);
          }
        '';
        passAsFile = [ "shimSrc" ];
      }
      ''
        mkdir -p $out/lib
        $CC -shared -fPIC -O2 -x c "$shimSrcPath" -o $out/lib/libtailremote-dpkg-shim.so -ldl
      '';

  # nix-collect-garbage 後に古い glibc / 共有ライブラリが消えても起動できるよう、
  # 現在の世代の dynamicLinker と runtimeLibPath へ atomic に張り替える（実行中 inode の ETXTBSY も回避）。
  tailremoteEnsurePatched = pkgs.writeShellApplication {
    name = "tailremote-ensure-patched";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.patchelf
    ];
    text = ''
      unset LD_PRELOAD
      bin="$1"
      [ -f "$bin" ] || exit 1
      expected_interp=${lib.escapeShellArg dynamicLinker}
      expected_rpath=${lib.escapeShellArg runtimeLibPath}
      cur_interp="$(patchelf --print-interpreter "$bin" 2>/dev/null || true)"
      cur_rpath="$(patchelf --print-rpath "$bin" 2>/dev/null || true)"
      if [ "$cur_interp" != "$expected_interp" ] || [ "$cur_rpath" != "$expected_rpath" ]; then
        tmp="$bin.patchelf.$$"
        cp -f "$bin" "$tmp"
        chmod 0755 "$tmp"
        patchelf --set-interpreter "$expected_interp" --set-rpath "$expected_rpath" "$tmp"
        mv -f "$tmp" "$bin"
      fi
    '';
  };

  # 公式マニフェスト（https://updates.tailremote.com/latest.json）から linux-deb-amd64 を取得し、
  # SHA-256 検証・展開・patchelf を行った上で ~/.local/share/tailremote/current を切り替える。
  tailremoteSelfUpdate = pkgs.writeShellApplication {
    name = "tailremote-self-update";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.dpkg
      pkgs.gnugrep
      pkgs.gawk
      pkgs.jq
      pkgs.patchelf
      pkgs.systemd
      pkgs.util-linux
    ];
    text = ''
      unset LD_PRELOAD
      ensure_only=0
      check_only=0
      do_restart=0
      force=0
      for arg in "$@"; do
        case "$arg" in
          --ensure) ensure_only=1 ;;
          --check|-c) check_only=1 ;;
          --restart) do_restart=1 ;;
          --force) force=1 ;;
          *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
        esac
      done

      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      state_dir="$data_home/tailremote"
      mkdir -p "$state_dir/versions"
      cur_bin="$state_dir/current/usr/bin/tailremote"

      if [ "$ensure_only" -eq 1 ] && [ -x "$cur_bin" ]; then
        exit 0
      fi

      exec 9>"$state_dir/update.lock"
      if [ "$ensure_only" -eq 1 ] || [ "$check_only" -eq 1 ]; then
        flock 9
      else
        flock -n 9 || exit 0
      fi

      if [ "$ensure_only" -eq 1 ] && [ -x "$cur_bin" ]; then
        exit 0
      fi

      cur_ver=""
      if [ -x "$cur_bin" ]; then
        ${lib.getExe tailremoteEnsurePatched} "$cur_bin" || true
        cur_ver="$("$cur_bin" --version 2>/dev/null | awk 'NR==1 {print $2}')"
      fi

      manifest_url="''${TAILREMOTE_UPDATE_URL:-https://updates.tailremote.com/latest.json}"
      manifest="$(curl -fsSL --max-time 15 --connect-timeout 5 -H 'Cache-Control: no-cache' "$manifest_url")"
      latest_ver="$(jq -r '.platforms["linux-deb-amd64"].version // .version // empty' <<<"$manifest")"
      pkg_url="$(jq -r '.platforms["linux-deb-amd64"].urls[0] // .platforms["linux-deb-amd64"].url // empty' <<<"$manifest")"
      sha256="$(jq -r '.platforms["linux-deb-amd64"].sha256 // empty' <<<"$manifest" | tr 'A-F' 'a-f')"

      if ! grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' <<<"$latest_ver"; then
        echo "Invalid latest version in manifest: $latest_ver" >&2
        exit 1
      fi
      if [ -z "$pkg_url" ]; then
        pkg_url="https://github.com/LewisOrton/tailremote/releases/download/v$latest_ver/tailremote_''${latest_ver}_amd64.deb"
      fi
      if ! grep -Eq '^https://(github\.com/LewisOrton/tailremote/releases/download/|dl\.tailremote\.com/|updates\.tailremote\.com/)' <<<"$pkg_url"; then
        echo "Untrusted package URL: $pkg_url" >&2
        exit 1
      fi
      if ! grep -Eq '^[0-9a-f]{64}$' <<<"$sha256"; then
        echo "Missing or invalid SHA-256 in manifest" >&2
        exit 1
      fi

      if [ "$check_only" -eq 1 ]; then
        echo "Current:  ''${cur_ver:-none}"
        echo "Latest:   $latest_ver"
        echo "Package:  $pkg_url"
        exit 0
      fi

      if [ "$force" -eq 0 ] && [ -n "$cur_ver" ] && [ "$cur_ver" = "$latest_ver" ]; then
        echo "Up to date ($cur_ver)."
        exit 0
      fi

      echo "Updating TailRemote ''${cur_ver:-none} -> $latest_ver..."
      tmp="$(mktemp -d)"
      trap 'rm -rf "$tmp"' EXIT

      deb="$tmp/tailremote.deb"
      curl -fsSL --max-time 120 --connect-timeout 10 -o "$deb" "$pkg_url"
      printf '%s  %s\n' "$sha256" "$deb" | sha256sum -c - >/dev/null

      stage="$tmp/stage"
      mkdir -p "$stage"
      dpkg-deb -x "$deb" "$stage"
      ${lib.getExe tailremoteEnsurePatched} "$stage/usr/bin/tailremote"
      "$stage/usr/bin/tailremote" --version >/dev/null

      target="$state_dir/versions/$latest_ver"
      rm -rf "$target"
      mv "$stage" "$target"
      ln -sfn "versions/$latest_ver" "$state_dir/current.tmp"
      mv -Tf "$state_dir/current.tmp" "$state_dir/current"

      mkdir -p "$data_home/applications" "$data_home/icons/hicolor/scalable/apps"
      if [ -f "$state_dir/current/usr/share/applications/tailremote.desktop" ]; then
        sed 's|/usr/bin/tailremote|tailremote|g' \
          "$state_dir/current/usr/share/applications/tailremote.desktop" \
          >"$data_home/applications/tailremote.desktop.tmp"
        mv -f "$data_home/applications/tailremote.desktop.tmp" "$data_home/applications/tailremote.desktop"
      fi
      if [ -f "$state_dir/current/usr/share/tailremote/web/icon.svg" ]; then
        ln -sfn "$state_dir/current/usr/share/tailremote/web/icon.svg" \
          "$data_home/icons/hicolor/scalable/apps/tailremote.svg"
      fi

      for old in "$state_dir/versions"/*; do
        [ -d "$old" ] || continue
        base="$(basename "$old")"
        if [ "$base" != "$latest_ver" ] && [ "$base" != "$cur_ver" ]; then
          rm -rf "$old"
        fi
      done

      if [ "$do_restart" -eq 1 ]; then
        if systemctl --user is-active --quiet tailremote-host.service || \
           systemctl --user is-enabled --quiet tailremote-host.service; then
          systemctl --user restart tailremote-host.service
        fi
      fi
      echo "Updated TailRemote to $latest_ver."
    '';
  };

  # TailRemote の tr_update_launch_terminal が最優先で探すエントリ名。
  # tailremote プロセス専用の PATH にのみ入れ、ターミナル画面を開かず別 systemd unit で裏更新する。
  tailremoteUpdateHook = pkgs.writeShellApplication {
    name = "omarchy-launch-floating-terminal-with-presentation";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      unset LD_PRELOAD
      exec systemd-run --user --no-block --collect \
        --unit="tailremote-self-update-$(date +%s%N)" \
        ${lib.getExe tailremoteSelfUpdate} --restart
    '';
  };

  tailremoteCli = pkgs.writeShellApplication {
    name = "tailremote";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [ "''${1:-}" = "update" ]; then
        shift
        for arg in "$@"; do
          case "$arg" in
            --check|-c) exec ${lib.getExe tailremoteSelfUpdate} --check ;;
          esac
        done
        exec ${lib.getExe tailremoteSelfUpdate} --restart "$@"
      fi

      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      bin="$data_home/tailremote/current/usr/bin/tailremote"
      if [ ! -x "$bin" ]; then
        ${lib.getExe tailremoteSelfUpdate} --ensure
      fi
      ${lib.getExe tailremoteEnsurePatched} "$bin"
      export LD_PRELOAD="${dpkgShim}/lib/libtailremote-dpkg-shim.so"
      export PATH="${tailremoteUpdateHook}/bin:${runtimeBinPath}:$PATH"
      exec "$bin" "$@"
    '';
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

      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      cur="$data_home/tailremote/current"
      bin="$cur/usr/bin/tailremote"
      if [ ! -x "$bin" ]; then
        ${lib.getExe tailremoteSelfUpdate} --ensure
      fi
      ${lib.getExe tailremoteEnsurePatched} "$bin"
      export LD_PRELOAD="${dpkgShim}/lib/libtailremote-dpkg-shim.so"
      export PATH="${tailremoteUpdateHook}/bin:${runtimeBinPath}:$PATH"
      exec "$bin" up --web-dir "$cur/usr/share/tailremote/web"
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
    environment.systemPackages = [ tailremoteCli ];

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
