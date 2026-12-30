{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.t3-discord-relay;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;

  configDir = "${config.xdg.configHome}/t3-discord-relay";
  dataDir = "${config.xdg.dataHome}/t3-discord-relay";
  configFile = "${configDir}/config.json";
  fnoxConfig = "${configDir}/fnox.toml";
  mcpFnoxConfig = "${configDir}/mcp-fnox.toml";
  stateFile = "${dataDir}/state.json";

  relayConfigJson = builtins.toJSON {
    project =
      if cfg.project != null then cfg.project else "${config.home.homeDirectory}/.t3/scratch";
    threadMode = cfg.threadMode;
    fixedThreadId = cfg.fixedThreadId;
    fixedThreadTitle = cfg.fixedThreadTitle;
    provider = cfg.provider;
    model = cfg.model;
    modelOptions = cfg.modelOptions;
    allowedGuildIds = cfg.allowedGuildIds;
    allowedUserIds = cfg.allowedUserIds;
    allowedChannelIds = cfg.allowedChannelIds;
    contextMessages = cfg.contextMessages;
    typingIntervalMs = cfg.typingIntervalMs;
    turnTimeoutMs = cfg.turnTimeoutMs;
    autoSnooze = cfg.autoSnooze;
    activeWindowMs = cfg.activeWindowMs;
    maxActiveWindowMs = cfg.maxActiveWindowMs;
    passiveDebounceMs = cfg.passiveDebounceMs;
    maxConsecutiveBotReplies = cfg.maxConsecutiveBotReplies;
  };

  relayBin = pkgs.writeShellScriptBin "t3-discord-relay" ''
    set -euo pipefail
    export PATH="${config.home.homeDirectory}/.local/share/mise/shims:${config.home.homeDirectory}/.local/bin:${config.home.profileDirectory}/bin:/etc/profiles/per-user/${config.home.username}/bin:${
      lib.makeBinPath [
        pkgs.nodejs
        pkgs.coreutils
      ]
    }:$PATH"
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
    export T3CODE_HOME="''${T3CODE_HOME:-${config.home.homeDirectory}/.t3}"
    export T3_DISCORD_RELAY_CONFIG="''${T3_DISCORD_RELAY_CONFIG:-${configFile}}"
    export T3_DISCORD_RELAY_STATE="''${T3_DISCORD_RELAY_STATE:-${stateFile}}"
    export T3_DISCORD_RELAY_SCHEMA="''${T3_DISCORD_RELAY_SCHEMA:-${dataDir}/reply-schema.json}"

    mkdir -p "${dataDir}"
    exec fnox -c "${fnoxConfig}" exec -- "${pkgs.nodejs}/bin/node" "${dataDir}/relay.mjs" "$@"
  '';

  mcpBin = pkgs.writeShellScriptBin "t3-discord-mcp" ''
    set -euo pipefail
    export PATH="${config.home.homeDirectory}/.local/share/mise/shims:${config.home.profileDirectory}/bin:/etc/profiles/per-user/${config.home.username}/bin:${
      lib.makeBinPath [
        pkgs.nodejs
        pkgs.coreutils
      ]
    }:$PATH"
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
    export DISCORD_MCP_URL="''${DISCORD_MCP_URL:-https://discord-mcp.tailae6c2.ts.net/mcp}"

    exec fnox -c "${mcpFnoxConfig}" exec -- "${pkgs.nodejs}/bin/node" "${dataDir}/mcp-bridge.mjs" "$@"
  '';
in
{
  config = lib.mkIf (cfg.enable && isLinux) {
    home.packages = [
      relayBin
      mcpBin
    ];

    xdg.configFile = {
      "t3-discord-relay/fnox.toml".source = ./fnox.toml;
      "t3-discord-relay/mcp-fnox.toml".source = ./mcp-fnox.toml;
      "t3-discord-relay/config.json".text = relayConfigJson;
    };

    xdg.dataFile = {
      "t3-discord-relay/relay.mjs".source = ./relay.mjs;
      "t3-discord-relay/reply-schema.json".source = ./reply-schema.json;
      "t3-discord-relay/mcp-bridge.mjs".source = ./mcp-bridge.mjs;
    };

    systemd.user.services.t3-discord-relay = {
      Unit = {
        Description = "Discord Gateway relay forwarding mentions to T3 Code threads";
        Wants = [
          "network-online.target"
          "t3code.service"
        ];
        After = [
          "network-online.target"
          "t3code.service"
        ];
      };
      Service = {
        Type = "simple";
        ExecStart = "${relayBin}/bin/t3-discord-relay";
        Restart = "always";
        RestartSec = 5;
      };
      Install = {
        WantedBy = [ "default.target" ];
      };
    };
  };
}
