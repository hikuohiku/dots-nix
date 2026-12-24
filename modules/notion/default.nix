{ lib, ... }:
{
  options.mymodule.apps.notion = {
    enable = lib.mkEnableOption "Notion desktop app";
  };
}
