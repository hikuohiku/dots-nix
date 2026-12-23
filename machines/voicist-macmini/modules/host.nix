{ pkgs, lib, ... }:
let
  # agent 専用ユーザー。自動ログインし、GUI セッションを持つ。
  # パスワードは nix-darwin では設定できないので、作成後に `sudo sysadminctl -resetPasswordFor <name>` で与える。
  agents = {
    agent = 601;
  };

  hikuoKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIF5jLBJpZl06VbrlF+3XWsP70+oLqYzSnlQXVk0k8oBh"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPR2+k7cQdqvFW5CMljb6aeC8LFJD6C+glquCvR28np9"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEfLGEb7HAURZ5R8TECcPSpj/yZwsJYCWTipgzJ5sZmX"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIRxazfSRduUgIbFhcssvjkb4EGqw3mJ98ZHal8C4ioS"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL4S2N2p2y0UzkeNl83VOIzvtAnIzvhIatnbnMWy2BOL"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJg/MMOF0+qe87GS70AubMcSClcFmsRmbhx9vyd4uSMb hikuo@hikuo-desktop"
  ];
in
{
  imports = [
    ../../hikuo-macbook/modules/claude-rebuild.nix # Claude Code 用 darwin-rebuild NOPASSWD
  ];

  networking.hostName = "voicist-macmini";
  networking.computerName = "voicist-macmini";
  networking.localHostName = "voicist-macmini";

  system.primaryUser = "hikuo";
  users.knownUsers = [ "hikuo" ] ++ lib.attrNames agents;
  users.users = {
    hikuo = {
      uid = 501;
      shell = pkgs.fish;
      openssh.authorizedKeys.keys = hikuoKeys;
    };
  }
  // lib.mapAttrs (name: uid: {
    inherit uid;
    gid = 20; # staff
    home = "/Users/${name}";
    createHome = true;
    # 既定では隠しユーザーになり、ログイン画面と自動ログインの候補に出ない。
    isHidden = false;
    shell = "/bin/zsh";
    # agent は hikuo の鍵で入る。
    openssh.authorizedKeys.keys = hikuoKeys;
  }) agents;

  # ログイン前から tailnet に繋がるよう、GUI 版ではなく tailscaled を動かす。
  services.tailscale.enable = true;
  services.openssh.enable = true;

  # 画面なしで常時動かす。
  power.sleep.computer = "never";
  power.sleep.display = "never";
  power.sleep.harddisk = "never";
  power.restartAfterPowerFailure = true;
  power.restartAfterFreeze = true;
  system.defaults.screensaver.askForPassword = false;
  # 録音できるのは画面上の session だけなので、agent を自動ログインに設定する。
  # 自動ログインにはパスワードの保存（/etc/kcpassword）も要る。初回だけ「システム設定 > ユーザとグループ」で有効にする。
  system.defaults.loginwindow.autoLoginUser = "agent";

  # 非対話の xcodebuild は、build plugin と macro の信頼確認で止まる。voicist のリポジトリだけを build する
  # 機械なので、CI と同じく確認を省く。全ユーザーに効かせるため /Library/Preferences に置く（domain 名だけだと root の設定に入る）。
  system.defaults.CustomSystemPreferences."/Library/Preferences/com.apple.dt.Xcode" = {
    IDESkipPackagePluginFingerprintValidatation = true;
    IDESkipMacroFingerprintValidation = true;
  };

  # SSH から入った非対話の shell でも、homebrew で入れた道具（herdr、mise、jq など）を PATH に載せる。
  environment.systemPath = [ "/opt/homebrew/bin" ];

  homebrew = {
    enable = true;
    onActivation = {
      autoUpdate = true;
      upgrade = true;
      cleanup = "uninstall";
    };
    # voicist の build に使うもの。全ユーザーが /opt/homebrew から使う。
    brews = [
      "xcodes"
      "aria2"
      "swift-protobuf"
      "protoc-gen-grpc-swift"
      "buf"
      "ffmpeg"
    ];
    casks = [
      "blackhole-2ch" # mini にはマイクが無い。合成音声を Voim の入力へ流す仮想の音声デバイス。
      "chatgpt" # codex-cu が同梱の cua_repl を使う。
    ];
  };

  programs.fish.enable = true;

  # Xcode は Apple ID が要るので `xcodes install` で手で入れる。入っていれば選択し、ライセンスと初回の構成を済ませる。
  system.activationScripts.postActivation.text = ''
    xcode=$(/bin/ls -d /Applications/Xcode*.app 2>/dev/null | /usr/bin/tail -1)
    if [ -n "$xcode" ] && [ "$(/usr/bin/xcode-select -p)" != "$xcode/Contents/Developer" ]; then
      /usr/bin/xcode-select -s "$xcode"
      /usr/bin/xcodebuild -license accept
      /usr/bin/xcodebuild -runFirstLaunch
    fi
  '';

  system.configurationRevision = null;
  system.stateVersion = 6;

  nixpkgs.hostPlatform = "aarch64-darwin";
  nixpkgs.config.allowUnfree = true;
}
