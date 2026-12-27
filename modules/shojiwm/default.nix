{ lib, ... }:
{
  options.mymodule.apps.shojiwm = {
    enable = lib.mkEnableOption "ShojiWM Wayland compositor";
  };
}
