{
  config,
  lib,
  pkgs,
  ...
}:
{
  config = lib.mkIf config.mymodule.apps.cua-driver.enable {
    # 公式スタンドアロン版を入れ、更新は `cua-driver update --apply` に任せる。
    # macOS では /Applications/CuaDriver.app も同時に配置され、TCC の許可が維持される。
    # MCP 登録とスキル配置は T3 Code / dots-skills 側で一元管理するため --no-connect とする。
    # NixOS には /bin/bash が無いため、install.sh 内の /bin/bash 呼び出しを PATH 上の bash に置換する。
    mymodule.nativeInstall.cua-driver = {
      binary = "cua-driver";
      install = "curl -fsSL https://cua.ai/driver/install.sh | sed 's|/bin/bash|bash|g' | bash -s -- --no-modify-path --no-connect --no-test";
    };

    # Codex は MCP 子プロセスの環境変数を空にして起動するため、systemd user session から
    # 現在の Wayland / niri / D-Bus 環境変数を引き継いで前面操作モードで起動するラッパを置く。
    home.packages = lib.optional pkgs.stdenv.hostPlatform.isLinux (
      pkgs.writeShellScriptBin "cua-driver-linux-mcp" ''
        export PATH="/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:${config.home.homeDirectory}/.local/bin:$PATH"
        export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
        if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
          while IFS='=' read -r k v; do
            case "$k" in
              WAYLAND_DISPLAY|DISPLAY|NIRI_SOCKET|XDG_CURRENT_DESKTOP|XDG_SESSION_TYPE|AT_SPI_BUS)
                export "$k=$v"
                ;;
            esac
          done < <(/run/current-system/sw/bin/systemctl --user show-environment 2>/dev/null || true)
        fi
        export CUA_DRIVER_PERMISSION_MODE=standard
        export CUA_DRIVER_RS_ENABLE_WAYLAND=1
        exec "${config.home.homeDirectory}/.local/bin/cua-driver" mcp --foreground "$@"
      ''
    );
  };
}
