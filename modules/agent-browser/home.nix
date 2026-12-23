{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.agent-browser;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;

  dataDir = "${config.xdg.dataHome}/agent-browser";
  runtimeDir = "${dataDir}/runtime";
  scriptsDir = "${dataDir}/scripts";
  chromeProfileDir = "${dataDir}/chrome-profile";
  camoucatProfileDir = "${dataDir}/camoucat-profile";

  display = ":${toString cfg.displayNumber}";
  vncPort = 5900 + cfg.displayNumber;
  websockifyPython = pkgs.python3.withPackages (ps: [ ps.websockify ]);

  runtimeEnsure = pkgs.writeShellScriptBin "agent-browser-runtime-ensure" ''
    set -euo pipefail
    export PATH="${
      lib.makeBinPath [
        pkgs.nodejs
        pkgs.coreutils
        pkgs.util-linux
        pkgs.bash
      ]
    }:$PATH"

    mkdir -p "${runtimeDir}" "${chromeProfileDir}" "${camoucatProfileDir}"
    lock="${runtimeDir}/.install.lock"

    exec 9>"$lock"
    flock 9

    if ! cmp -s "${scriptsDir}/package.json" "${runtimeDir}/package.json" 2>/dev/null || [ ! -d "${runtimeDir}/node_modules/patchright-core" ] || [ ! -d "${runtimeDir}/node_modules/camoucat" ]; then
      cp -f "${scriptsDir}/package.json" "${runtimeDir}/package.json"
      chmod 644 "${runtimeDir}/package.json"
      (cd "${runtimeDir}" && npm install --no-audit --no-fund --loglevel=error >&2)
    fi

    for f in patchright-mcp.mjs camoucat-mcp.mjs vault-auth-mcp.mjs; do
      if ! cmp -s "${scriptsDir}/$f" "${runtimeDir}/$f" 2>/dev/null; then
        cp -f "${scriptsDir}/$f" "${runtimeDir}/$f"
        chmod 644 "${runtimeDir}/$f"
      fi
    done
  '';

  runtimeUpdate = pkgs.writeShellScriptBin "agent-browser-runtime-update" ''
    set -euo pipefail
    export PATH="${
      lib.makeBinPath [
        pkgs.nodejs
        pkgs.coreutils
        pkgs.util-linux
        pkgs.bash
      ]
    }:$PATH"

    mkdir -p "${runtimeDir}"
    for f in package.json patchright-mcp.mjs camoucat-mcp.mjs vault-auth-mcp.mjs; do
      cp -f "${scriptsDir}/$f" "${runtimeDir}/$f"
      chmod 644 "${runtimeDir}/$f"
    done
    (
      cd "${runtimeDir}"
      npm update --no-audit --no-fund >&2
      node ./node_modules/camoucat/cli.js fetch >&2
    )
  '';

  patchrightMcp = pkgs.writeShellScriptBin "agent-patchright-mcp" ''
    set -euo pipefail
    "${runtimeEnsure}/bin/agent-browser-runtime-ensure"
    export AGENT_BROWSER_CDP_ENDPOINT="http://127.0.0.1:${toString cfg.cdpPort}"
    exec "${pkgs.nodejs}/bin/node" "${runtimeDir}/patchright-mcp.mjs" "$@"
  '';

  camoucatMcp = pkgs.writeShellScriptBin "agent-camoucat-mcp" ''
    set -euo pipefail
    "${runtimeEnsure}/bin/agent-browser-runtime-ensure"
    export DISPLAY="${display}"
    unset WAYLAND_DISPLAY NIXOS_OZONE_WL
    export AGENT_BROWSER_DATA_DIR="${dataDir}"
    export AGENT_CAMOUCAT_PROFILE_DIR="${camoucatProfileDir}"
    exec "${pkgs.nodejs}/bin/node" "${runtimeDir}/camoucat-mcp.mjs" "$@"
  '';

  vaultPinentry = pkgs.writeShellScriptBin "agent-vault-pinentry" ''
    set -eu
    export PATH="${
      lib.makeBinPath [
        pkgs.libsecret
        pkgs.coreutils
      ]
    }:$PATH"
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"

    printf 'OK Pleased to meet you\n'
    desc=""
    prompt=""

    while IFS= read -r line; do
      line="''${line%$'\r'}"
      cmd="''${line%% *}"
      rest=""
      if [ "$cmd" != "$line" ]; then
        rest="''${line#* }"
      fi

      case "$cmd" in
        SETDESC)
          desc="$rest"
          printf 'OK\n'
          ;;
        SETPROMPT)
          prompt="$rest"
          printf 'OK\n'
          ;;
        GETPIN)
          account="master-password"
          case "$desc $prompt" in
            *client_secret*|*API*key*|*api*key*|*Client*Secret*)
              account="client-secret"
              ;;
          esac
          if secret="$(secret-tool lookup service agent-vault account "$account" 2>/dev/null)" && [ -n "$secret" ]; then
            encoded="''${secret//%/%25}"
            encoded="''${encoded//$'\r'/%0D}"
            encoded="''${encoded//$'\n'/%0A}"
            printf 'D %s\nOK\n' "$encoded"
          else
            printf 'ERR 83886179 Secret not found in gnome-keyring (service=agent-vault, account=%s)\n' "$account"
          fi
          ;;
        BYE)
          printf 'OK closing connection\n'
          exit 0
          ;;
        *)
          printf 'OK\n'
          ;;
      esac
    done
  '';

  vaultAuthMcp = pkgs.writeShellScriptBin "agent-vault-auth-mcp" ''
    set -euo pipefail
    "${runtimeEnsure}/bin/agent-browser-runtime-ensure"
    export PATH="${
      lib.makeBinPath [
        pkgs.rbw
        pkgs.libsecret
        pkgs.nodejs
        pkgs.coreutils
      ]
    }:$PATH"
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
    export NODE_PATH="${runtimeDir}/node_modules"
    export RBW_PROFILE="agent"
    export RBW_BIN="${pkgs.rbw}/bin/rbw"
    export AGENT_BROWSER_CDP_ENDPOINT="http://127.0.0.1:${toString cfg.cdpPort}"
    export AGENT_BROWSER_LIVE_VIEW_LOCAL="http://127.0.0.1:${toString cfg.novncPort}/vnc.html?autoconnect=1&resize=scale"
    export AGENT_BROWSER_LIVE_VIEW_TAILNET="https://hikuo-desktop.tailae6c2.ts.net:${toString cfg.tailscaleHttpsPort}/vnc.html?autoconnect=1&resize=scale"
    exec "${pkgs.nodejs}/bin/node" "${runtimeDir}/vault-auth-mcp.mjs" "$@"
  '';

  vaultSetup = pkgs.writeShellScriptBin "agent-vault-setup" ''
    set -euo pipefail
    export PATH="${
      lib.makeBinPath [
        pkgs.rbw
        pkgs.libsecret
        pkgs.coreutils
      ]
    }:$PATH"
    export RBW_PROFILE="agent"

    echo "=== Agent Vaultwarden セットアップ (RBW_PROFILE=agent) ==="
    echo "個人用メイン Vault とは分離されたエージェント専用アカウントを設定します。"
    echo "接続先 Vaultwarden: ${cfg.vaultwardenUrl}"
    echo

    read -r -p "エージェント専用 Vaultwarden メールアドレス: " email
    if [ -z "$email" ]; then
      echo "メールアドレスが空のため中断しました。" >&2
      exit 1
    fi

    rbw config set base_url "${cfg.vaultwardenUrl}"
    rbw config set email "$email"
    rbw config set pinentry "${vaultPinentry}/bin/agent-vault-pinentry"
    rbw config set lock_timeout 86400

    echo
    echo "gnome-keyring へエージェント専用アカウントのマスターパスワードを保存します（端末には表示されません）:"
    secret-tool store --label="Agent Vaultwarden Master Password" service agent-vault account master-password

    read -r -p "API キー (client_id) を使う場合は入力（不要なら空のまま Enter）: " client_id
    if [ -n "$client_id" ]; then
      rbw config set client_id "$client_id"
      echo "gnome-keyring へ API client_secret を保存します:"
      secret-tool store --label="Agent Vaultwarden Client Secret" service agent-vault account client-secret
      rbw register
    fi

    rbw stop-agent >/dev/null 2>&1 || true
    rbw login
    rbw sync
    count="$(rbw list --fields id | wc -l)"
    echo
    echo "セットアップ完了: ロック解除・同期に成功しました（現在の登録アイテム数: $count 件）。"
  '';

  chromeLaunch = pkgs.writeShellScript "agent-browser-chrome-launch" ''
    set -euo pipefail
    mkdir -p "${chromeProfileDir}"

    # 電源断などで古いホスト名・消滅済み PID の SingletonLock が残っている場合のみ安全に掃除する
    if [ -L "${chromeProfileDir}/SingletonLock" ]; then
      target="$(readlink "${chromeProfileDir}/SingletonLock" || true)"
      pid="''${target##*-}"
      host="''${target%-*}"
      cur_host="$(${pkgs.nettools}/bin/hostname)"
      if [ "$host" != "$cur_host" ] || { [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; }; then
        rm -f "${chromeProfileDir}/SingletonLock" "${chromeProfileDir}/SingletonCookie" "${chromeProfileDir}/SingletonSocket"
      fi
    fi

    export DISPLAY="${display}"
    unset WAYLAND_DISPLAY NIXOS_OZONE_WL
    export LANG="ja_JP.UTF-8"
    export TZ="Asia/Tokyo"

    exec "${pkgs.google-chrome}/bin/google-chrome-stable" \
      --ozone-platform=x11 \
      --user-data-dir="${chromeProfileDir}" \
      --remote-debugging-address=127.0.0.1 \
      --remote-debugging-port=${toString cfg.cdpPort} \
      --password-store=basic \
      --no-first-run \
      --no-default-browser-check \
      --disable-session-crashed-bubble \
      --hide-crash-restore-bubble \
      --window-position=0,0 \
      --window-size=1440,900 \
      about:blank
  '';
in
{
  config = lib.mkIf (cfg.enable && isLinux) {
    home.packages = [
      pkgs.agent-browser
      pkgs.rbw
      pkgs.libsecret
      runtimeEnsure
      runtimeUpdate
      patchrightMcp
      camoucatMcp
      vaultPinentry
      vaultAuthMcp
      vaultSetup
    ];

    xdg.dataFile = {
      "agent-browser/scripts/package.json".source = ./runtime-package.json;
      "agent-browser/scripts/patchright-mcp.mjs".source = ./patchright-mcp.mjs;
      "agent-browser/scripts/camoucat-mcp.mjs".source = ./camoucat-mcp.mjs;
      "agent-browser/scripts/vault-auth-mcp.mjs".source = ./vault-auth-mcp.mjs;
    };

    systemd.user.services = {
      agent-browser-xvnc = {
        Unit = {
          Description = "Virtual X11/VNC display (${display}) for AI agent browsers";
        };
        Service = {
          Type = "simple";
          ExecStart = "${pkgs.tigervnc}/bin/Xvnc ${display} -geometry 1440x900 -depth 24 -rfbport ${toString vncPort} -localhost -nolisten tcp -SecurityTypes None -AlwaysShared -AcceptSetDesktopSize=1";
          Restart = "always";
          RestartSec = 2;
        };
        Install = {
          WantedBy = [ "default.target" ];
        };
      };

      agent-browser-wm = {
        Unit = {
          Description = "Openbox window manager for AI agent virtual display (${display})";
          Wants = [ "agent-browser-xvnc.service" ];
          After = [ "agent-browser-xvnc.service" ];
          BindsTo = [ "agent-browser-xvnc.service" ];
        };
        Service = {
          Type = "simple";
          Environment = [ "DISPLAY=${display}" ];
          ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 30); do [ -S /tmp/.X11-unix/X${toString cfg.displayNumber} ] && exit 0; sleep 0.2; done; exit 1'";
          ExecStart = "${pkgs.openbox}/bin/openbox";
          Restart = "always";
          RestartSec = 2;
        };
        Install = {
          WantedBy = [ "default.target" ];
        };
      };

      agent-browser-chrome = {
        Unit = {
          Description = "Persistent headed Google Chrome for AI agents (CDP 127.0.0.1:${toString cfg.cdpPort})";
          Wants = [
            "agent-browser-xvnc.service"
            "agent-browser-wm.service"
          ];
          After = [
            "agent-browser-xvnc.service"
            "agent-browser-wm.service"
          ];
          BindsTo = [ "agent-browser-xvnc.service" ];
        };
        Service = {
          Type = "simple";
          ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 30); do [ -S /tmp/.X11-unix/X${toString cfg.displayNumber} ] && exit 0; sleep 0.2; done; exit 1'";
          ExecStart = "${chromeLaunch}";
          Restart = "always";
          RestartSec = 3;
        };
        Install = {
          WantedBy = [ "default.target" ];
        };
      };

      agent-browser-novnc = {
        Unit = {
          Description = "noVNC Live View for AI agent browsers (127.0.0.1:${toString cfg.novncPort} & Tailnet HTTPS :${toString cfg.tailscaleHttpsPort})";
          Wants = [ "agent-browser-xvnc.service" ];
          After = [ "agent-browser-xvnc.service" ];
          BindsTo = [ "agent-browser-xvnc.service" ];
        };
        Service = {
          Type = "simple";
          ExecStart = "${websockifyPython}/bin/websockify --web ${pkgs.novnc}/share/webapps/novnc 127.0.0.1:${toString cfg.novncPort} 127.0.0.1:${toString vncPort}";
          ExecStartPost = "-${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString cfg.tailscaleHttpsPort} http://127.0.0.1:${toString cfg.novncPort}";
          Restart = "always";
          RestartSec = 2;
        };
        Install = {
          WantedBy = [ "default.target" ];
        };
      };
    };
  };
}
