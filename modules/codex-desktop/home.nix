{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.codex-desktop;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  baseUrl = "https://persistent.oaistatic.com/codex-app-prod/linux/deb";
  installDir = "${config.home.homeDirectory}/.local/share/codex-desktop";

  runtimeLibraryPath = lib.makeLibraryPath (
    with pkgs;
    [
      alsa-lib
      atk
      at-spi2-atk
      at-spi2-core
      cairo
      cups
      dbus
      expat
      fontconfig
      freetype
      gdk-pixbuf
      glib
      gtk3
      libdrm
      libgbm
      libglvnd
      libnotify
      libpulseaudio
      libxkbcommon
      mesa
      nspr
      nss
      openssl
      pango
      pipewire
      stdenv.cc.cc.lib
      systemd
      wayland
      libx11
      libxcomposite
      libxcursor
      libxdamage
      libxext
      libxfixes
      libxi
      libxrandr
      libxscrnsaver
      libxtst
      libxcb
      zlib
    ]
  );

  syncScript = pkgs.writeShellApplication {
    name = "codex-desktop-sync";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.dpkg
      pkgs.findutils
      pkgs.gawk
    ];
    text = ''
      dir=${lib.escapeShellArg installDir}
      ver_file="$dir/version"
      mkdir -p "$dir"

      packages_txt=$(curl -fsSL "${baseUrl}/dists/stable/main/binary-amd64/Packages")
      version=$(printf '%s\n' "$packages_txt" | awk '/^Version: /{print $2; exit}')
      filename=$(printf '%s\n' "$packages_txt" | awk '/^Filename: /{print $2; exit}')

      if [ -z "$version" ] || [ -z "$filename" ]; then
        echo "codex-desktop-sync: 公式 APT メタデータから最新パッケージを取得できない" >&2
        exit 1
      fi

      if [ -d "$dir/app" ] && [ -f "$ver_file" ] && [ "$(cat "$ver_file")" = "$version" ]; then
        exit 0
      fi

      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT
      curl -fsSL -o "$tmp/pkg.deb" "${baseUrl}/$filename"
      dpkg-deb -x "$tmp/pkg.deb" "$tmp/root"

      rm -rf "$dir/app.new"
      mv "$tmp/root" "$dir/app.new"
      rm -rf "$dir/app"
      mv "$dir/app.new" "$dir/app"
      printf '%s\n' "$version" > "$ver_file"

      icon=""
      if [ -f "$dir/app/usr/share/pixmaps/chatgpt.png" ]; then
        icon="$dir/app/usr/share/pixmaps/chatgpt.png"
      else
        icon=$(find "$dir/app/usr/share/icons" -name '*.png' 2>/dev/null | sort -V | tail -n 1 || true)
      fi
      if [ -n "$icon" ]; then
        cp "$icon" "$dir/icon.png"
      fi
    '';
  };

  launcher = pkgs.writeShellScriptBin "codex-desktop" ''
    app_root=${lib.escapeShellArg "${installDir}/app"}
    exe=""
    for candidate in \
      "$app_root/usr/lib/chatgpt/ChatGPT" \
      "$app_root/usr/bin/chatgpt" \
      "$app_root/opt/ChatGPT/chatgpt" \
      "$app_root/opt/Codex/codex"; do
      if [ -x "$candidate" ]; then
        exe="$candidate"
        break
      fi
    done
    if [ -z "$exe" ]; then
      echo "codex-desktop: 実行ファイルが見つかりません（codex-desktop-sync を実行してください）" >&2
      exit 1
    fi
    export LD_LIBRARY_PATH="/run/opengl-driver/lib:${runtimeLibraryPath}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    exec "$exe" --no-sandbox "$@"
  '';
in
{
  # Linux 専用（macOS は Homebrew 側で管理）。
  # OpenAI 公式の Linux APT リポジトリから直接 .deb を展開し、日次タイマーで最新に追従する。
  config = lib.mkIf (cfg.enable && isLinux) {
    home.packages = [
      launcher
      syncScript
    ];

    xdg.desktopEntries.codex-desktop = {
      name = "Codex";
      comment = "OpenAI Codex Desktop";
      exec = "codex-desktop %U";
      icon = "${installDir}/icon.png";
      terminal = false;
      type = "Application";
      categories = [
        "Development"
        "Utility"
      ];
    };

    home.activation.installCodexDesktop = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if [ ! -d ${lib.escapeShellArg "${installDir}/app"} ]; then
        verboseEcho "Installing Codex Desktop (official Linux .deb)"
        run ${syncScript}/bin/codex-desktop-sync
      fi
    '';

    systemd.user.services.codex-desktop-update = {
      Unit.Description = "Update Codex Desktop from official Linux deb feed";
      Service = {
        Type = "oneshot";
        ExecStart = "${syncScript}/bin/codex-desktop-sync";
      };
    };

    systemd.user.timers.codex-desktop-update = {
      Unit.Description = "Daily update for Codex Desktop";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "30m";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
