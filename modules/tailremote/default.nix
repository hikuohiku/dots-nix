{ lib, ... }:
{
  options.mymodule.apps.tailremote = {
    enable = lib.mkEnableOption "TailRemote P2P WebRTC remote desktop host";
  };
}
