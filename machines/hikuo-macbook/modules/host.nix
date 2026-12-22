{ pkgs, ... }:
{
  imports = [
    ./claude-rebuild.nix # Claude Code 用 darwin-rebuild NOPASSWD
  ];

  system.primaryUser = "hikuo";
  users.knownUsers = [ "hikuo" ];
  users.users.hikuo.uid = 501;
  users.users.hikuo.shell = pkgs.fish;
  # hikuo-desktop から Cua Driver / Codex Computer Use の MCP サーバーだけを起動する制限付き鍵。
  users.users.hikuo.openssh.authorizedKeys.keys = [
    ''command="/usr/bin/env CUA_DRIVER_PERMISSION_MODE=standard /Users/hikuo/.local/bin/cua-driver mcp",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEonadkvHLCYdELvqm9gNJzLum6AD7hyYRc4PdNvtXRP cua-driver@hikuo-desktop''
    ''command="/etc/profiles/per-user/hikuo/bin/codex-cu-mac-mcp",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwKM3fK8Xl9iUbaJqpGYnjU5lvhI9A747pB9iqs1UJS codex-cu@hikuo-desktop''
  ];

  homebrew = {
    enable = true;
    onActivation = {
      autoUpdate = true;
      upgrade = true;
      cleanup = "uninstall";
    };
    brews = [
      "mas"
    ];
  };

  # Enable alternative shell support in nix-darwin.
  programs.fish.enable = true;

  # Set Git commit hash for darwin-version.
  # system.configurationRevision = self.rev or self.dirtyRev or null;
  system.configurationRevision = null;

  # Used for backwards compatibility, please read the changelog before changing.
  # $ darwin-rebuild changelog
  system.stateVersion = 6;

  # The platform the configuration will be used on.
  nixpkgs.hostPlatform = "aarch64-darwin";
  nixpkgs.config = {
    allowUnfree = true;
  };
}
