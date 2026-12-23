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
    # macOS 側には ChatGPT.app 同梱 cua_repl（codex-cu）を安全に SSH 越し公開するためのラッパを置く。
    home.packages =
      lib.optional pkgs.stdenv.hostPlatform.isLinux (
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
      )
      ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
        # node_repl の非信頼 JS カーネル (kernel.js) のみ Node --permission + Seatbelt で隔離し、
        # ユーザーファイル読み書き・child_process（シェル実行）・ネットワーク通信を遮断する。
        (pkgs.writeShellScriptBin "codex-cu-node-wrapper" ''
          set -eu
          REAL_NODE="/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node"

          is_kernel=0
          kernel_dir=""
          # MCP クライアントの sandboxCwd で読取許可が広がらないよう、作業ディレクトリは常に空のディレクトリへ固定する。
          work_dir="/private/tmp/codex-cu-empty"
          for arg in "$@"; do
            case "$arg" in
              */kernel.js)
                is_kernel=1
                kernel_dir="$(cd "$(dirname "$arg")" && pwd -P)"
                break
                ;;
            esac
          done

          if [ "$is_kernel" -eq 1 ]; then
            argc=$#
            prev=""
            for arg in "$@"; do
              if [ "$prev" = "--working-dir" ]; then
                set -- "$@" "$work_dir"
              else
                case "$arg" in
                  */kernel.js) set -- "$@" "$kernel_dir/kernel.js" ;;
                  *) set -- "$@" "$arg" ;;
                esac
              fi
              prev="$arg"
            done
            shift "$argc"

            # スクリーンショットの保存先だけを読取許可する。Node は symlink を解決せずに照合するため、
            # /var と /private/var の両表記が要る。末尾の /* は起動時に未作成でも配下を許可するため。
            user_tmp="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)"
            case "$user_tmp" in
              /var/folders/*/T/) ;;
              *) echo "codex-cu-node-wrapper: unexpected DARWIN_USER_TEMP_DIR: $user_tmp" >&2; exit 1 ;;
            esac
            shot_dir="''${user_tmp}com.openai.sky.CUAService"

            exec /usr/bin/sandbox-exec -p '(version 1)
          (allow default)
          (deny network*)
          (deny file-write*)
          (deny file-read-data (subpath "${config.home.homeDirectory}"))
          (deny process-exec (with no-log) (subpath "/bin") (subpath "/usr/bin") (subpath "/sbin") (subpath "/usr/sbin") (subpath "/opt") (subpath "/nix") (subpath "/run"))
          ' "$REAL_NODE" \
              --permission \
              --allow-fs-read=/Applications/ChatGPT.app/Contents/Resources/cua_node \
              --allow-fs-read="$kernel_dir" \
              --allow-fs-read="$work_dir" \
              --allow-fs-read="$shot_dir/*" \
              --allow-fs-read="/private$shot_dir/*" \
              "$@"
          else
            exec "$REAL_NODE" "$@"
          fi
        '')
        # Codex CLI が送る codex/sandbox-state による外部 codex ヘルパー起動を抑止し、
        # kernel.js は常に codex-cu-node-wrapper（Seatbelt + Node --permission）経由で起動する。
        (pkgs.writeShellScriptBin "codex-cu-node-repl-shim" ''
          exec /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --disable-sandbox "$@"
        '')
        (pkgs.writeShellScriptBin "codex-cu-mac-mcp" ''
          set -eu
          EMPTY_CWD="/private/tmp/codex-cu-empty"
          TMP_BASE="/private/tmp/codex-cu-tmp"
          /bin/mkdir -p "$EMPTY_CWD" "$TMP_BASE"
          /bin/chmod 0500 "$EMPTY_CWD"
          /bin/chmod 0700 "$TMP_BASE"
          cd "$EMPTY_CWD"

          export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
          export HOME="${config.home.homeDirectory}"
          export TMPDIR="$TMP_BASE"
          export CODEX_HOME="${config.home.homeDirectory}/.codex"
          export CUA_REPL_NODE_REPL_PATH="/etc/profiles/per-user/${config.home.username}/bin/codex-cu-node-repl-shim"
          export CUA_REPL_ENABLED_SURFACES="computer"
          export SKY_CUA_SERVICE_PATH="${config.home.homeDirectory}/.codex/computer-use/Codex Computer Use.app"
          export NODE_REPL_NODE_MODULE_DIRS="/Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules"
          export NODE_REPL_TRUSTED_CODE_PATHS="/Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules"
          export NODE_REPL_NODE_PATH="/etc/profiles/per-user/${config.home.username}/bin/codex-cu-node-wrapper"

          exec /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node \
            /Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua-repl/bin/cua-repl.mjs
        '')
      ];
  };
}
