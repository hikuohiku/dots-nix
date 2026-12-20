{ config, lib, ... }:
let
  cfg = config.mymodule.apps.claude-desktop;
in
{
  config = lib.mkIf cfg.enable {
    # Claude Desktop の Cowork ローカル VM が /dev/vhost-vsock を使うため起動時に読み込む。
    boot.kernelModules = [ "vhost_vsock" ];
  };
}
