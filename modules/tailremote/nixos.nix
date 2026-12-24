{
  config,
  lib,
  pkgs,
  upstream,
  ...
}:
let
  # OpenSSL 3 リンク済みの公式 Ubuntu/Debian パッケージを展開し、dlopen される GPU・UI 系ライブラリを補う。
  tailremote = pkgs.stdenv.mkDerivation {
    pname = "tailremote";
    inherit (upstream.tailremote) version src;

    nativeBuildInputs = [
      pkgs.autoPatchelfHook
      pkgs.dpkg
      pkgs.makeWrapper
    ];

    buildInputs = [
      pkgs.libei
      pkgs.openssl
      pkgs.pipewire
      pkgs.systemdLibs
      pkgs.wayland
    ];

    unpackPhase = ''
      runHook preUnpack
      dpkg-deb -x $src .
      runHook postUnpack
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 usr/bin/tailremote $out/bin/tailremote
      mkdir -p $out/share/tailremote
      cp -a usr/share/tailremote/web $out/share/tailremote/web
      install -Dm644 usr/share/applications/tailremote.desktop $out/share/applications/tailremote.desktop
      substituteInPlace $out/share/applications/tailremote.desktop \
        --replace-fail "/usr/bin/tailremote" "$out/bin/tailremote"
      install -dm755 $out/share/icons/hicolor/scalable/apps
      ln -s $out/share/tailremote/web/icon.svg $out/share/icons/hicolor/scalable/apps/tailremote.svg
      runHook postInstall
    '';

    postFixup = ''
      wrapProgram $out/bin/tailremote \
        --prefix LD_LIBRARY_PATH : "/run/opengl-driver/lib:${
          lib.makeLibraryPath [
            pkgs.cairo
            pkgs.curl.out
            pkgs.glib.out
            pkgs.libgbm
            pkgs.libva
            pkgs.libxkbcommon
            pkgs.pango.out
            pkgs.wayland
            pkgs.x264
          ]
        }" \
        --suffix PATH : "${
          lib.makeBinPath [
            pkgs.curl
            pkgs.libnotify
            pkgs.wl-clipboard
            pkgs.xdg-utils
          ]
        }"
    '';

    meta.mainProgram = "tailremote";
  };
in
{
  config = lib.mkIf config.mymodule.apps.tailremote.enable {
    environment.systemPackages = [ tailremote ];

    # Web UI は tailscale serve (tcp:7443)、WebRTC メディアは tailscale0 上のエフェメラル UDP を使う。
    networking.firewall.trustedInterfaces = [ "tailscale0" ];

    # tailremote は /usr/local/bin/tailscale 等の realpath と全親ディレクトリが root 所有かつ
    # グループ書込不可 (mode & 0022 == 0) か検証する。1775 (root:nixbld) の /nix/store への
    # symlink は弾かれるため、実体ファイルのラッパを配置する。
    system.activationScripts.tailremoteTailscaleWrapper.text = ''
      install -d -m 0755 -o root -g root /usr/local /usr/local/bin
      cat > /usr/local/bin/tailscale.tmp <<'EOF'
      #!/bin/sh
      exec /run/current-system/sw/bin/tailscale "$@"
      EOF
      chown root:root /usr/local/bin/tailscale.tmp
      chmod 0755 /usr/local/bin/tailscale.tmp
      mv -f /usr/local/bin/tailscale.tmp /usr/local/bin/tailscale
    '';

    systemd.user.services.tailremote-host = {
      description = "TailRemote Host";
      documentation = [ "https://github.com/LewisOrton/tailremote" ];
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      after = [
        "graphical-session.target"
        "pipewire.service"
        "wireplumber.service"
      ];
      startLimitIntervalSec = 60;
      startLimitBurst = 10;
      serviceConfig = {
        Type = "simple";
        ExecStart = "${lib.getExe tailremote} up --web-dir ${tailremote}/share/tailremote/web";
        Restart = "on-failure";
        RestartSec = 3;
        TimeoutStopSec = 5;
        NoNewPrivileges = true;
      };
    };
  };
}
