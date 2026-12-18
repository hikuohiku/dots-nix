{ lib, ... }:
{
  options.mymodule.apps.t3code = {
    enable = lib.mkEnableOption "T3 Code agent control plane";
  };
}
