{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.shojiwm;
  normalUsers = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser) config.users.users);
  primaryUser = lib.head normalUsers;
  primaryHome = config.users.users.${primaryUser}.home or "/home/${primaryUser}";
  installDir = "${primaryHome}/.local/share/shojiwm";

  # ShojiWM / shoji-bar-4 のビルドおよび実行に必要なシステムライブラリ群（単一 nixpkgs から供給）。
  buildLibs = with pkgs; [
    wayland
    wayland-protocols
    libxcb
    xcb-util-cursor
    libxkbcommon
    systemd
    libinput
    mesa
    libglvnd
    libgbm
    pixman
    seatd
    pipewire
    libdrm
    lcms2
    libdisplay-info
    fontconfig
    freetype
    expat
    zlib
    bzip2
    libpng
    brotli
    libxau
    libxdmcp
    xorgproto
    linux-pam
    vulkan-loader
  ];

  runtimeLibs = with pkgs; [
    wayland
    libxcb
    xcb-util-cursor
    libxkbcommon
    systemd
    libinput
    mesa
    libglvnd
    libgbm
    pixman
    seatd
    pipewire
    libdrm
    lcms2
    libdisplay-info
    fontconfig
    freetype
    expat
    zlib
    bzip2
    libpng
    brotli
    libxau
    libxdmcp
    linux-pam
    vulkan-loader
    stdenv.cc.cc.lib
  ];

  runtimeLibraryPath = lib.concatStringsSep ":" [
    "${pkgs.addDriverRunpath.driverLink}/lib"
    (lib.makeLibraryPath runtimeLibs)
  ];

  driverSearchPath =
    subdir:
    lib.concatStringsSep ":" [
      "${pkgs.addDriverRunpath.driverLink}/${subdir}"
      "${pkgs.mesa}/${subdir}"
    ];

  gbmBackendsPath = driverSearchPath "lib/gbm";
  driDriversPath = driverSearchPath "lib/dri";
  eglVendorLibraryDirs = driverSearchPath "share/glvnd/egl_vendor.d";

  pkgConfigPath = lib.concatStringsSep ":" [
    (lib.makeSearchPath "lib/pkgconfig" (map lib.getDev buildLibs))
    (lib.makeSearchPath "share/pkgconfig" (map lib.getDev buildLibs))
  ];

  buildLibraryPath = lib.makeLibraryPath (map lib.getLib buildLibs);
  buildIncludePath = lib.makeSearchPath "include" (map lib.getDev buildLibs);
  bindgenClangArgs = lib.concatStringsSep " " (
    [ "-isystem ${pkgs.glibc.dev}/include" ]
    ++ map (p: "-isystem ${lib.getDev p}/include") buildLibs
  );

  niceWrapper = "shoji_wm-nice";

  # ローカルで ShojiWM と shoji-bar-4 を cargo ビルドし、~/.local/share/shojiwm と ~/.local/bin へ配置する。
  # Nix の評価・ビルドからソースビルドを切り離しつつ、インクリメンタルビルドを活かす。
  shojiwmBuild = pkgs.writeShellApplication {
    name = "shojiwm-build";
    runtimeInputs = [
      pkgs.cargo
      pkgs.rustc
      pkgs.stdenv.cc
      pkgs.clang
      pkgs.pkg-config
      pkgs.patchelf
      pkgs.git
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
    ];
    text = ''
      set -euo pipefail

      build_shoji=1
      build_bar=1
      do_pull=1

      for arg in "$@"; do
        case "$arg" in
          --shojiwm-only) build_bar=0 ;;
          --bar-only) build_shoji=0 ;;
          --no-pull) do_pull=0 ;;
          -h|--help)
            echo "Usage: shojiwm-build [--shojiwm-only | --bar-only] [--no-pull]"
            exit 0
            ;;
          *)
            echo "shojiwm-build: unknown option: $arg" >&2
            exit 1
            ;;
        esac
      done

      src_root="$HOME/.local/src"
      install_dir="$HOME/.local/share/shojiwm"
      local_bin="$HOME/.local/bin"
      mkdir -p "$src_root" "$install_dir/bin" "$install_dir/lib/shojiwm" "$local_bin"

      export PKG_CONFIG_PATH=${lib.escapeShellArg pkgConfigPath}"''${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
      export LIBCLANG_PATH=${lib.escapeShellArg "${pkgs.llvmPackages.libclang.lib}/lib"}
      export LIBRARY_PATH=${lib.escapeShellArg buildLibraryPath}"''${LIBRARY_PATH:+:$LIBRARY_PATH}"
      export C_INCLUDE_PATH=${lib.escapeShellArg buildIncludePath}"''${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
      export BINDGEN_EXTRA_CLANG_ARGS=${lib.escapeShellArg bindgenClangArgs}

      sync_repo() {
        local dir="$1"
        local url="$2"
        if [ ! -d "$dir/.git" ]; then
          git clone "$url" "$dir"
        elif [ "$do_pull" = "1" ]; then
          if git -C "$dir" diff --quiet && git -C "$dir" diff --cached --quiet; then
            git -C "$dir" pull --ff-only
          else
            echo "shojiwm-build: $dir に未コミット変更があるため pull をスキップします" >&2
          fi
        fi
      }

      if [ "$build_shoji" = "1" ]; then
        shoji_src="$src_root/ShojiWM"
        sync_repo "$shoji_src" "https://github.com/bea4dev/ShojiWM.git"

        echo "==> Building ShojiWM..."
        (cd "$shoji_src" && cargo build --release -p shoji_wm -p xdg-desktop-portal-shojiwm)

        for bin in shoji_wm xdg-desktop-portal-shojiwm; do
          tmp="$install_dir/bin/.$bin.new"
          install -Dm755 "$shoji_src/target/release/$bin" "$tmp"
          patchelf --set-rpath ${lib.escapeShellArg runtimeLibraryPath} "$tmp"
          mv -f "$tmp" "$install_dir/bin/$bin"
        done

        rm -rf "$install_dir/lib/shojiwm.new"
        mkdir -p "$install_dir/lib/shojiwm.new/packages" "$install_dir/lib/shojiwm.new/tools"
        cp -R "$shoji_src/packages/shoji_wm" "$install_dir/lib/shojiwm.new/packages/"
        cp "$shoji_src/tools/decoration-runtime.ts" "$install_dir/lib/shojiwm.new/tools/"
        rm -rf "$install_dir/lib/shojiwm"
        mv "$install_dir/lib/shojiwm.new" "$install_dir/lib/shojiwm"

        # ユーザー設定ディレクトリの node_modules/shoji_wm を新しいランタイムへ向ける。
        cfg_dir="''${XDG_CONFIG_HOME:-$HOME/.config}/shojiwm"
        if [ ! -e "$cfg_dir/src/index.tsx" ]; then
          mkdir -p "$cfg_dir"
          cp -R "$shoji_src/packages/config/." "$cfg_dir/"
          chmod -R u+w "$cfg_dir"
        fi
        mkdir -p "$cfg_dir/node_modules"
        ln -sfn "$install_dir/lib/shojiwm/packages/shoji_wm" "$cfg_dir/node_modules/shoji_wm"
        echo "==> Installed ShojiWM to $install_dir"
      fi

      if [ "$build_bar" = "1" ]; then
        bar_src="$src_root/shoji-bar-4"
        sync_repo "$bar_src" "https://github.com/bea4dev/shoji-bar-4.git"

        echo "==> Building shoji-bar-4..."
        (cd "$bar_src" && cargo build --release)

        tmp="$local_bin/.shoji-bar-4.new"
        install -Dm755 "$bar_src/target/release/shoji-bar-4" "$tmp"
        patchelf --set-rpath ${lib.escapeShellArg runtimeLibraryPath} "$tmp"
        mv -f "$tmp" "$local_bin/shoji-bar-4"
        echo "==> Installed shoji-bar-4 to $local_bin/shoji-bar-4"
      fi
    '';
  };

  shojiRuntimeEnv = ''
    export SHOJI_RUNTIME_DIR="''${SHOJI_RUNTIME_DIR:-${installDir}/lib/shojiwm}"
    export SHOJI_DECORATION_RUNTIME="''${SHOJI_DECORATION_RUNTIME:-${installDir}/lib/shojiwm/tools/decoration-runtime.ts}"
    export PATH="${
      lib.makeBinPath [
        pkgs.dbus
        pkgs.xwayland
      ]
    }:$PATH"
    export GBM_BACKENDS_PATH="''${GBM_BACKENDS_PATH:+$GBM_BACKENDS_PATH:}${gbmBackendsPath}"
    export LIBGL_DRIVERS_PATH="''${LIBGL_DRIVERS_PATH:+$LIBGL_DRIVERS_PATH:}${driDriversPath}"
    export __EGL_VENDOR_LIBRARY_DIRS="''${__EGL_VENDOR_LIBRARY_DIRS:+$__EGL_VENDOR_LIBRARY_DIRS:}${eglVendorLibraryDirs}"
  '';

  shojiSessionScript = pkgs.writeShellScript "shojiwm-session" ''
    set -euo pipefail
    ${shojiRuntimeEnv}
    # CAP_SYS_NICE 経由で起動すると AT_SECURE により消される変数を SHOJI_RESTORE_ENV_* に退避する。
    for name in \
      GCONV_PATH GETCONF_DIR GLIBC_TUNABLES HOSTALIASES \
      LD_AUDIT LD_BIND_NOT LD_BIND_NOW LD_DEBUG LD_DEBUG_OUTPUT LD_DYNAMIC_WEAK \
      LD_LIBRARY_PATH LD_ORIGIN_PATH LD_PRELOAD LD_PROFILE LD_SHOW_AUXV \
      LOCALDOMAIN LOCPATH \
      MALLOC_ARENA_MAX MALLOC_ARENA_TEST MALLOC_CHECK_ MALLOC_MMAP_MAX_ \
      MALLOC_MMAP_THRESHOLD_ MALLOC_PERTURB_ MALLOC_TOP_PAD_ MALLOC_TRACE \
      MALLOC_TRIM_THRESHOLD_ \
      NIS_PATH NLSPATH RESOLV_HOST_CONF RES_OPTIONS TMPDIR TZDIR
    do
      value="''${!name-}"
      if [ -n "$value" ]; then
        export "SHOJI_RESTORE_ENV_$name=$value"
      fi
    done
    exec ${config.security.wrapperDir}/${niceWrapper} --tty "$@"
  '';

  shojiWmScript = pkgs.writeShellScript "shoji_wm" ''
    ${shojiRuntimeEnv}
    exec ${lib.escapeShellArg "${installDir}/bin/shoji_wm"} "$@"
  '';

  shojiPortalScript = pkgs.writeShellScript "xdg-desktop-portal-shojiwm" ''
    ${shojiRuntimeEnv}
    exec ${lib.escapeShellArg "${installDir}/bin/xdg-desktop-portal-shojiwm"} "$@"
  '';

  shojiPortalFile = pkgs.writeText "shojiwm.portal" ''
    [portal]
    DBusName=org.freedesktop.impl.portal.desktop.shojiwm
    Interfaces=org.freedesktop.impl.portal.ScreenCast;org.freedesktop.impl.portal.Screenshot;
    UseIn=ShojiWM
  '';

  # security.wrappers の整合性チェックは /nix/store 内の ELF バイナリを要求するため、
  # ローカルビルドの shoji_wm を execv する極小の ELF ランチャーを挟む。
  # wrapper.c が cap_sys_nice を Ambient に載せるため execv 後も権限が引き継がれる。
  shojiNiceLauncher = pkgs.runCommand "shoji_wm-local-launcher" {
    nativeBuildInputs = [ pkgs.stdenv.cc ];
  } ''
    mkdir -p "$out/bin"
    cat > launcher.c <<'EOF'
    #include <stdio.h>
    #include <unistd.h>
    int main(int argc, char **argv) {
      (void)argc;
      const char *target = "${installDir}/bin/shoji_wm";
      argv[0] = (char *)target;
      execv(target, argv);
      perror(target);
      return 127;
    }
    EOF
    $CC -O2 -Wall -Wextra -o "$out/bin/shoji_wm" launcher.c
  '';

  # ShojiWM セッション・ポータル・D-Bus 統合パッケージ（実体バイナリはローカルビルドを参照する）。
  shojiwmIntegration = pkgs.runCommand "shojiwm-local-integration" {
    passthru.providedSessions = [ "shojiwm" ];
  } ''
    install -Dm755 ${shojiSessionScript} "$out/bin/shojiwm-session"
    install -Dm755 ${shojiWmScript} "$out/bin/shoji_wm"
    install -Dm755 ${shojiPortalScript} "$out/bin/xdg-desktop-portal-shojiwm"
    install -Dm644 ${shojiPortalFile} "$out/share/xdg-desktop-portal/portals/shojiwm.portal"

    install -Dm644 /dev/stdin "$out/share/wayland-sessions/shojiwm.desktop" <<EOF
    [Desktop Entry]
    Name=ShojiWM
    Comment=Start the ShojiWM Wayland compositor
    Exec=$out/bin/shojiwm-session
    Type=Application
    DesktopNames=ShojiWM
    EOF
    sed -i 's/^    //' "$out/share/wayland-sessions/shojiwm.desktop"

    install -Dm644 /dev/stdin "$out/share/dbus-1/services/org.freedesktop.impl.portal.desktop.shojiwm.service" <<EOF
    [D-BUS Service]
    Name=org.freedesktop.impl.portal.desktop.shojiwm
    Exec=$out/bin/xdg-desktop-portal-shojiwm
    SystemdService=xdg-desktop-portal-shojiwm.service
    EOF
    sed -i 's/^    //' "$out/share/dbus-1/services/org.freedesktop.impl.portal.desktop.shojiwm.service"

    install -Dm644 /dev/stdin "$out/share/systemd/user/xdg-desktop-portal-shojiwm.service" <<EOF
    [Unit]
    Description=Portal service (ShojiWM implementation)
    PartOf=graphical-session.target
    After=graphical-session.target

    [Service]
    Type=dbus
    BusName=org.freedesktop.impl.portal.desktop.shojiwm
    ExecStart=$out/bin/xdg-desktop-portal-shojiwm
    Restart=always
    RestartSec=500ms
    TimeoutStopSec=10
    EOF
    sed -i 's/^    //' "$out/share/systemd/user/xdg-desktop-portal-shojiwm.service"
  '';

  polkitGnomeAgent = pkgs.writeShellScriptBin "polkit-gnome-authentication-agent-1" ''
    exec ${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1 "$@"
  '';
in
{
  config = lib.mkIf cfg.enable {
    hardware.graphics.enable = true;

    # shoji_wm の描画スレッド優先度確保のため CAP_SYS_NICE を付与する。
    security.wrappers.${niceWrapper} = {
      owner = "root";
      group = "root";
      capabilities = "cap_sys_nice+ep";
      source = "${shojiNiceLauncher}/bin/shoji_wm";
    };

    services.displayManager.sessionPackages = [ shojiwmIntegration ];

    xdg.portal = {
      enable = true;
      extraPortals = [
        shojiwmIntegration
        pkgs.xdg-desktop-portal-gtk
      ];
      config.shojiwm = {
        "org.freedesktop.impl.portal.ScreenCast" = [ "shojiwm" ];
        "org.freedesktop.impl.portal.Screenshot" = [ "shojiwm" ];
        default = [ "gtk" ];
      };
    };

    systemd.user.services.xdg-desktop-portal-shojiwm = {
      overrideStrategy = "asDropin";
      enableDefaultPath = false;
    };

    # shoji-bar-4 のバッテリー・電源プロファイル連携に必要なサービス。
    services.upower.enable = true;
    services.power-profiles-daemon.enable = true;

    # shoji-bar-4 の時計アニメーションおよび md3e ウィンドウフレームが参照する可変フォント。
    fonts.packages = [ pkgs.roboto-flex ];

    environment.systemPackages = with pkgs; [
      shojiwmIntegration
      shojiwmBuild
      xwayland
      cliphist
      wl-clipboard
      playerctl
      grim
      slurp
      swappy
      zenity
      polkitGnomeAgent
    ];
  };
}
