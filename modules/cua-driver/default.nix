{ lib, ... }:
{
  options.mymodule.apps.cua-driver = {
    enable = lib.mkEnableOption "Cua Driver";
  };
}
