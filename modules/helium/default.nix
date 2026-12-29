{ lib, ... }:
{
  options.mymodule.apps.helium = {
    enable = lib.mkEnableOption "Helium Browser";
  };
}
