{ config, lib, ... }:
{
  config = lib.mkIf config.mymodule.apps.t3code.enable {
    homebrew.casks = [ "t3-code" ];
  };
}
