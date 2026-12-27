{
  config,
  inputs',
  pkgs,
  systemInfo,
  ...
}:
{
  imports = [
    ./hardware.nix # ハードウェア設定
    ./nvidia.nix # NVIDIA固有の設定
    ./remotebuild.nix
    ./claude-rebuild.nix # Claude Code 用 nixos-rebuild NOPASSWD
    ./auto-update.nix # flake 入力の日次自動更新
  ];

  nix = {
    settings = {
      auto-optimise-store = true;
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      substituters = [
        "https://oh-my-pi.cachix.org"
        "https://hyprland.cachix.org"
        "https://vicinae.cachix.org"
        "https://nix-community.cachix.org" # other community packages
        "https://wvhulle.cachix.org"
      ];
      trusted-public-keys = [
        "oh-my-pi.cachix.org-1:FRLFzcZnCIB2GfSpDkgHsl8uGa1zDrx1F+bBlVIy7Wo="
        "hyprland.cachix.org-1:a7pgxzMz7+chwVL3/pzj6jIBMioiJM7ypFP8PwtkuGc="
        "vicinae.cachix.org-1:1kDrfienkGHPYbkpNj1mWTr7Fm1+zcenzgTizIcI3oc="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        "wvhulle.cachix.org-1:heXx8DZMiRsKUx6l1TxNoF+Nmtmz66QEdsonQzc1ir0="
      ];
    };
  };

  # `nh os switch` で適用する（Claude は NOPASSWD の nixos-rebuild を引き続き使う）。
  programs.nh = {
    enable = true;
    flake = "${config.users.users.hikuo.home}/ghq/github.com/hikuohiku/dots-nix/machines/${systemInfo.hostname}";
    clean = {
      enable = true;
      dates = "weekly";
      extraArgs = "--keep-since 7d";
    };
  };

  nixpkgs.config = {
    allowUnfree = true;
    allowBroken = true;
  };

  programs.nix-ld.enable = true;
  # 公式インストーラや上流のバイナリで入れる GUI アプリ（Herdr アプリ、Sheprd など GPUI 製）が使うライブラリ。
  programs.nix-ld.libraries = with pkgs; [
    libxcb
    libxkbcommon
    wayland
    vulkan-loader
    libGL
    fontconfig
    freetype
    alsa-lib
    # T3 Code の内蔵ブラウザ（chrome-headless-shell）
    glib
    nspr
    nss
    atk
    at-spi2-atk
    at-spi2-core
    dbus
    libx11
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxrandr
    libgbm
    expat
  ];

  hardware.i2c.enable = true;

  networking = {
    hostName = systemInfo.hostname;
    networkmanager.enable = true;
  };

  environment.sessionVariables.NIXOS_OZONE_WL = "1";

  boot.loader = {
    grub = {
      enable = true;
      # os-prober は VM 起動中に rebuild すると VM 用 NVMe が vfio 側にあって見えず、
      # 項目が消える。VM と共用の Windows（VM 用 NVMe の ESP）は固定で載せる。
      useOSProber = false;
      extraEntries = ''
        menuentry "Windows (hikuo-vwin)" {
          insmod part_gpt
          insmod fat
          insmod chain
          search --no-floppy --fs-uuid --set=root 4C98-B50E
          chainloader /EFI/Microsoft/Boot/bootmgfw.efi
        }
      '';
      efiSupport = true;
      device = "nodev";
    };
    efi.canTouchEfiVariables = true;
  };

  time.timeZone = "Asia/Tokyo";
  i18n = {
    defaultLocale = "ja_JP.UTF-8";
    extraLocaleSettings = {
      LC_ADDRESS = "ja_JP.UTF-8";
      LC_IDENTIFICATION = "ja_JP.UTF-8";
      LC_MEASUREMENT = "ja_JP.UTF-8";
      LC_MONETARY = "ja_JP.UTF-8";
      LC_NAME = "ja_JP.UTF-8";
      LC_NUMERIC = "ja_JP.UTF-8";
      LC_PAPER = "ja_JP.UTF-8";
      LC_TELEPHONE = "ja_JP.UTF-8";
      LC_TIME = "ja_JP.UTF-8";
    };
  };

  services.tailscale.enable = true;
  services.printing.enable = true;

  virtualisation = {
    containers.enable = true;
    podman = {
      enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };
  };

  systemd.tmpfiles.rules = [
    "d /mnt/vm-shared 0755 hikuo users -"
  ];

  environment.systemPackages = with pkgs; [
    dive
    podman-tui
    docker-compose
    # macOS のようにシステム既定の python3 を置く。前提にするスクリプトがある
    # (herdr のエージェント連携フックは無いと黙って抜け、会話が復元されない)
    # diagram-design の PNG 書き出し用に Playwright を同梱する。
    # PLAYWRIGHT_BROWSERS_PATH を全体に設定すると、バージョンの異なる
    # プロジェクトローカルの Playwright も参照して壊れるため、python3 内に限定して渡す。
    (python3.buildEnv.override {
      extraLibs = [ python3.pkgs.playwright ];
      makeWrapperArgs = [
        "--set-default"
        "PLAYWRIGHT_BROWSERS_PATH"
        "${playwright-driver.browsers.override {
          withFirefox = false;
          withWebkit = false;
          withFfmpeg = false;
        }}"
      ];
    })
    # アイコンとカーソルのテーマ。どれを使うかは DMS の設定で選ぶ。
    papirus-icon-theme
    bibata-cursors
  ];

  users.users.hikuo = {
    isNormalUser = true;
    description = "hikuo";
    extraGroups = [
      "networkmanager"
      "wheel"
      "docker"
      "i2c" # DDC/CI によるモニター制御に必要
      "uinput" # Sunshine の仮想マウス入力 (/dev/uinput) に必要
      "kvm"
      "libvirtd"
    ];
    shell = pkgs.fish;
  };
  programs.fish.enable = true;

  system.stateVersion = "24.05";

  # Input method configuration
  i18n.inputMethod = {
    type = "fcitx5";
    enable = true;
    fcitx5.addons = with pkgs; [
      fcitx5-mozc
      fcitx5-gtk
      fcitx5-skk
    ];
    fcitx5.waylandFrontend = true;
    fcitx5.settings.globalOptions = (import ./fcitx.nix);
  };
  # https://fcitx-im.org/wiki/Using_Fcitx_5_on_Wayland
  environment.sessionVariables = {
    XMODIFIERS = "@im=fcitx";
    QT_IM_MODULE = "fcitx";
    QT_IM_MODULES = "wayland;fcitx";
  };

  # Wake on LAN
  networking.interfaces.enp2s0.wakeOnLan.enable = true;

  # Audio configuration with PipeWire
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # If you want to use JACK applications, uncomment this
    #jack.enable = true;
  };

  services.bootvine = {
    enable = true;
    package = inputs'.bootvine.packages.default;
  };

  # Desktop environments
  # ログイン画面は DMS の greeter。テーマや壁紙はユーザーの DMS 設定から写す。
  services.displayManager.dux-greeter = {
    enable = true;
    compositor.name = "niri";
    configHome = config.users.users.hikuo.home;
  };
  # greeter の niri 設定に重ねる。セッション一覧は名前順で Steam が先頭になるため、
  # 前回のユーザーとセッションを記憶させる。モニタ配置はセッションの niri と共有する。
  environment.etc."greetd/niri_overrides.kdl".text = ''
    environment {
        DMS_GREET_REMEMBER_LAST_SESSION "1"
        DMS_GREET_REMEMBER_LAST_USER "1"
    }
  ''
  + builtins.readFile ./niri-outputs.kdl;

  services.xserver = {
    enable = true;
    xkb = {
      layout = "us";
      variant = "";
    };
  };
  services.displayManager.defaultSession = "niri";
  # 鍵の保管は gnome-keyring に一本化している。中身は Seahorse で見る。
  programs.seahorse.enable = true;
  # cua-driver がアプリの UI 要素を読むのに使う。
  services.gnome.at-spi2-core.enable = true;

  # Flatpak support
  services.flatpak.enable = true;
  xdg.portal = {
    extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
    config = {
      common = {
        default = "gtk";
        # GTK 4 の Nautilus のダイアログを使う。gtk のものは GTK 3 で見た目が古い。
        "org.freedesktop.impl.portal.FileChooser" = "gnome";
      };
      # ShojiWM は shojiwm-portals.conf を使うため common へフォールバックしない。
      shojiwm."org.freedesktop.impl.portal.FileChooser" = "gnome";
    };
  };
}
