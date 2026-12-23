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

  vaultAuthMcp = pkgs.writeShellScriptBin "agent-vault-auth-mcp" ''
    set -euo pipefail
    "${runtimeEnsure}/bin/agent-browser-runtime-ensure"
    export PATH="/run/wrappers/bin:${
      lib.makeBinPath [
        pkgs.libsecret
        pkgs.nodejs
        pkgs.coreutils
      ]
    }:$PATH"
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
    export SECRET_TOOL_BIN="${pkgs.libsecret}/bin/secret-tool"
    export AGENT_OP_VAULT="${cfg.onePasswordVault}"
    export AGENT_BROWSER_CDP_ENDPOINT="http://127.0.0.1:${toString cfg.cdpPort}"
    export AGENT_BROWSER_LIVE_VIEW_LOCAL="http://127.0.0.1:${toString cfg.novncPort}/vnc.html?autoconnect=1&resize=scale"
    export AGENT_BROWSER_LIVE_VIEW_TAILNET="https://hikuo-desktop.tailae6c2.ts.net:${toString cfg.tailscaleHttpsPort}/vnc.html?autoconnect=1&resize=scale"
    exec "${pkgs.nodejs}/bin/node" "${runtimeDir}/vault-auth-mcp.mjs" "$@"
  '';

  vaultSetup = pkgs.writeShellScriptBin "agent-vault-setup" ''
    set -euo pipefail
    export PATH="/run/wrappers/bin:${
      lib.makeBinPath [
        pkgs.libsecret
        pkgs.jq
        pkgs.coreutils
      ]
    }:$PATH"

    OP_CMD="/run/wrappers/bin/op"
    if [ ! -x "$OP_CMD" ]; then
      OP_CMD="op"
    fi

    echo "=== 1Password Agent Vault セットアップ (Vault: ${cfg.onePasswordVault}) ==="
    echo "1. 1Password で専用 Vault「${cfg.onePasswordVault}」を作成し、エージェントに渡すログイン項目だけを入れます。"
    echo "2. 1Password (Developer -> Service Accounts) で「${cfg.onePasswordVault}」Vault のみ Read-Only 権限を持つ Service Account を作成します。"
    echo "3. 発行された Service Account Token (ops_...) を下に入力すると gnome-keyring へ安全に保管されます（端末には表示されません）。"
    echo

    secret-tool store \
      --label="1Password Agent Service Account Token (${cfg.onePasswordVault})" \
      service agent-1password \
      account service-account-token

    token="$(secret-tool lookup service agent-1password account service-account-token)"
    if [ -z "$token" ]; then
      echo "トークンが空のため中断しました。" >&2
      exit 1
    fi

    count="$(OP_SERVICE_ACCOUNT_TOKEN="$token" "$OP_CMD" item list --vault "${cfg.onePasswordVault}" --categories Login --format json | jq 'length')"
    unset token
    echo
    echo "セットアップ完了: 1Password Vault「${cfg.onePasswordVault}」への接続に成功しました（現在の Login アイテム数: ''${count} 件）。"
  '';

  chromeLaunch = pkgs.writeShellScript "agent-browser-chrome-launch" ''
    set -euo pipefail
    mkdir -p "${chromeProfileDir}"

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
      pkgs.libsecret
      runtimeEnsure
      runtimeUpdate
      patchrightMcp
      camoucatMcp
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
