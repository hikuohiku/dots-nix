{
  config,
  lib,
  pkgs,
  upstream,
  ...
}:
let
  cfg = config.mymodule.apps.cli-tools;
  enabled = category: cfg.enable || category.enable;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  # Linux のみパッケージを含めるヘルパー。macOS では nix 固有でないツールを brew(./darwin.nix) で導入する。
  linuxOnly = lib.optionals isLinux;
in
{
  config = lib.mkMerge [
    (lib.mkIf (enabled cfg.base) {
      home.packages =
        with pkgs;
        [
          nix-output-monitor
        ]
        ++ linuxOnly [
          tree
          gomi
          unzip
          wget
          httpie
        ];

      mymodule.mise.tools = lib.mkIf isLinux {
        gh = "latest";
        ripgrep = "latest";
        fd = "latest";
        sd = "latest";
        yq = "latest";
        jq = "latest";
        btop = "latest";
        dive = "latest";
        just = "latest";
      };

      home.sessionVariables.PAGER = "bat";
    })

    (lib.mkIf (enabled cfg.development) {
      home.packages =
        with pkgs;
        [
          devenv
          nixfmt
        ]
        ++ linuxOnly [
          treefmt
          # T3 Code / Antigravity / MCP など常駐サービスが起動時の PATH から参照する基盤ランタイムのため単一 nixpkgs に残す
          nodejs
        ];

      mymodule.mise.tools = lib.mkIf isLinux {
        tree-sitter = "latest";
        # omp (oh-my-pi) の plugin install は bun 依存
        bun = "latest";
      };

      programs = {
        direnv = {
          enable = true;
          nix-direnv.enable = true;
        };
        rbenv.enable = isLinux;
        fish.interactiveShellInit = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin ''
          rbenv init - fish | source
        '';
      };
    })

    (lib.mkIf (enabled cfg.infrastructure) {
      home.packages = with pkgs; [
        cachix
      ];

      mymodule.mise.tools = lib.mkIf isLinux {
        terraform = "latest";
        kubectl = "latest";
        helm = "latest";
      };
    })

    (lib.mkIf (enabled cfg.automation) {
      home.packages = linuxOnly (
        with pkgs;
        [
          ansible
          ansible-lint
        ]
      );
    })

    (lib.mkIf (enabled cfg.documents) {
      home.packages = linuxOnly [
        (pkgs.texlive.withPackages (
          ps: with ps; [
            latexindent
            chktex
          ]
        ))
      ];
    })

    (lib.mkIf (enabled cfg.secrets) {
      # bws は Bitwarden Secrets Manager 用 CLI（bitwarden-cli とは別物）。
      # macOS でも Homebrew に formula がなく、nixpkgs 版もキャッシュがなくソースビルドになるため、
      # 例外的に nix 側で上流の静的バイナリ（upstream.bws）を取得して導入する。
      home.packages = [
        (pkgs.runCommand "bws-${upstream.bws.version}" { nativeBuildInputs = [ pkgs.unzip ]; } ''
          unzip ${upstream.bws.src} bws
          install -Dm755 bws $out/bin/bws
        '')
      ]
      ++ linuxOnly [
        pkgs.bitwarden-cli
      ];

      mymodule.mise.tools = lib.mkIf isLinux {
        fnox = "latest";
      };

      # fnox.toml のあるディレクトリに入ると secret を読み込み、出ると外す
      programs.fish.interactiveShellInit = ''
        fnox activate fish | source
      '';
    })
  ];
}
