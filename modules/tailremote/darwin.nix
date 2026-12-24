{ config, lib, ... }:
{
  config = lib.mkIf config.mymodule.apps.tailremote.enable {
    # Aqua セッションのログイン時にバックグラウンドで起動する。
    # アプリ内更新（終了→バンドル差し替え→再起動）と競合しないよう KeepAlive は有効にしない。
    launchd.user.agents.tailremote.serviceConfig = {
      ProgramArguments = [
        "/usr/bin/open"
        "-g"
        "-a"
        "/Applications/TailRemote.app"
        "--args"
        "--headless"
      ];
      LimitLoadToSessionType = "Aqua";
      RunAtLoad = true;
    };
  };
}
