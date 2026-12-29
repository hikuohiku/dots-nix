{ lib, ... }:
{
  options.mymodule.apps.grok = {
    enable = lib.mkEnableOption "Grok Build CLI";
  };
}
