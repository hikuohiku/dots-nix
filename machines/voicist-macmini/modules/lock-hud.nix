{ pkgs, ... }:
let
  src = ./lock-hud.swift;
  hash = builtins.substring 0 12 (builtins.hashFile "sha256" src);
  bin = "/usr/local/libexec/voicist-lock-hud-${hash}";

  launch = pkgs.writeShellScript "voicist-lock-hud-launch" ''
    if [ "$(/usr/bin/id -un)" != "agent" ]; then
      exit 0
    fi
    exec ${bin}
  '';
in
{
  # /tmp/voicist-device.lock の状態をメニューバーに常時表示する軽量 HUD。
  # TailRemote 接続時に AI エージェントや他メンバーが作業中か一目で判別でき、手動ロックの取得・解除もできる。
  system.activationScripts.postActivation.text = ''
    if [ ! -x ${bin} ]; then
      /usr/bin/install -d -m 0755 -o root -g wheel /usr/local/libexec
      /usr/bin/xcrun swiftc -O -framework Cocoa ${src} -o ${bin}.tmp
      /usr/sbin/chown root:wheel ${bin}.tmp
      /bin/chmod 0755 ${bin}.tmp
      /bin/mv -f ${bin}.tmp ${bin}
      /usr/bin/find /usr/local/libexec -maxdepth 1 -name 'voicist-lock-hud-*' ! -name "$(/usr/bin/basename ${bin})" -delete || true
    fi
  '';

  launchd.agents.voicist-lock-hud.serviceConfig = {
    ProgramArguments = [ "${launch}" ];
    RunAtLoad = true;
    KeepAlive = {
      SuccessfulExit = false;
    };
    LimitLoadToSessionType = "Aqua";
  };
}
