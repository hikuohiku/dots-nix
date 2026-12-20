{ lib, ... }:
{
  options.mymodule.apps.claude-desktop = {
    enable = lib.mkEnableOption "Claude Desktop (Anthropic 公式 Linux .deb の Nix パッケージ)";
  };
}
