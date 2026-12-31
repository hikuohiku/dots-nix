{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.appimage;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  appimageDir = "${config.home.homeDirectory}/.local/share/appimages";

  syncOne = pkgs.writeShellApplication {
    name = "appimage-sync";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      name="$1"
      repo="$2"
      asset_regex="$3"

      dir=${lib.escapeShellArg appimageDir}
      target="$dir/$name.AppImage"
      ver_file="$dir/$name.version"
      icon_file="$dir/$name.icon"
      mkdir -p "$dir"

      release_json=$(curl -fsSL -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$repo/releases/latest")
      tag=$(printf '%s' "$release_json" | jq -r '.tag_name')
      url=$(printf '%s' "$release_json" | jq -r --arg re "$asset_regex" '[.assets[] | select(.name | test($re))][0].browser_download_url // empty')

      if [ -z "$url" ]; then
        echo "appimage-sync: $repo ($tag) に $asset_regex へ一致するアセットが無い" >&2
        exit 1
      fi

      if [ -x "$target" ] && [ -f "$ver_file" ] && [ "$(cat "$ver_file")" = "$tag" ]; then
        exit 0
      fi

      tmp=$(mktemp "$dir/$name.AppImage.XXXXXX")
      trap 'rm -f "$tmp"' EXIT
      curl -fsSL -o "$tmp" "$url"
      chmod 0755 "$tmp"
      mv -f "$tmp" "$target"
      printf '%s\n' "$tag" > "$ver_file"

      # ランチャー用に AppImage 内の .DirIcon を抽出する（失敗しても起動には影響しない）。
      extract_dir=$(mktemp -d)
      if (cd "$extract_dir" && "$target" --appimage-extract .DirIcon >/dev/null 2>&1); then
        if [ -f "$extract_dir/squashfs-root/.DirIcon" ]; then
          cp -L "$extract_dir/squashfs-root/.DirIcon" "$icon_file" 2>/dev/null || true
        fi
      fi
      rm -rf "$extract_dir"
    '';
  };

  updateAll = pkgs.writeShellApplication {
    name = "appimage-update";
    text = lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        name: app:
        "${syncOne}/bin/appimage-sync ${lib.escapeShellArg name} ${lib.escapeShellArg app.repo} ${lib.escapeShellArg app.assetRegex} || true"
      ) cfg
    );
  };

  wrappers = lib.mapAttrsToList (
    name: app:
    let
      extraArgsStr = lib.escapeShellArgs app.extraArgs;
      envLines = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") app.env
      );
    in
    pkgs.writeShellScriptBin app.binary ''
      ${envLines}
      exec ${lib.escapeShellArg "${appimageDir}/${name}.AppImage"} ${extraArgsStr} "$@"
    ''
  ) cfg;

  desktopEntries = lib.filterAttrs (_: v: v != null) (
    lib.mapAttrs (
      name: app:
      if app.desktop == null then
        null
      else
        {
          inherit (app.desktop) name categories mimeType;
          exec = "${app.binary} ${app.desktop.execArgs}";
          icon = "${appimageDir}/${name}.icon";
          terminal = false;
          type = "Application";
        }
        // lib.optionalAttrs (app.desktop.comment != null) {
          inherit (app.desktop) comment;
        }
        // lib.optionalAttrs (app.desktop.startupWMClass != null) {
          settings.StartupWMClass = app.desktop.startupWMClass;
        }
    ) cfg
  );
in
{
  # GitHub Releases で AppImage を配布する Linux GUI アプリを宣言する。
  # programs.appimage.binfmt = true 前提で、未導入時のみ取得し日次タイマーで更新する。
  options.mymodule.appimage = lib.mkOption {
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          options = {
            repo = lib.mkOption {
              type = lib.types.str;
              description = "GitHub リポジトリ（owner/repo）";
            };
            assetRegex = lib.mkOption {
              type = lib.types.str;
              description = "AppImage アセット名に一致する jq 正規表現";
            };
            binary = lib.mkOption {
              type = lib.types.str;
              default = name;
              description = "PATH に配置するラッパーコマンド名";
            };
            extraArgs = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "AppImage 実行時に付与する既定引数";
            };
            env = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "AppImage 実行時に設定する環境変数";
            };
            desktop = lib.mkOption {
              default = null;
              type = lib.types.nullOr (
                lib.types.submodule {
                  options = {
                    name = lib.mkOption { type = lib.types.str; };
                    comment = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = null;
                    };
                    execArgs = lib.mkOption {
                      type = lib.types.str;
                      default = "%U";
                    };
                    categories = lib.mkOption {
                      type = lib.types.listOf lib.types.str;
                      default = [ ];
                    };
                    mimeType = lib.mkOption {
                      type = lib.types.listOf lib.types.str;
                      default = [ ];
                    };
                    startupWMClass = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = null;
                    };
                  };
                }
              );
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (isLinux && cfg != { }) {
    home.packages = wrappers ++ [ updateAll ];

    xdg.desktopEntries = desktopEntries;

    home.activation = lib.mapAttrs' (
      name: app:
      let
        target = "${appimageDir}/${name}.AppImage";
      in
      lib.nameValuePair "appimage-${name}" (
        lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          if [ ! -x ${lib.escapeShellArg target} ]; then
            verboseEcho ${lib.escapeShellArg "Installing AppImage ${name}"}
            run ${syncOne}/bin/appimage-sync ${lib.escapeShellArg name} ${lib.escapeShellArg app.repo} ${lib.escapeShellArg app.assetRegex}
          fi
        ''
      )
    ) cfg;

    systemd.user.services.appimage-update = {
      Unit.Description = "Update declared AppImage applications";
      Service = {
        Type = "oneshot";
        ExecStart = "${updateAll}/bin/appimage-update";
      };
    };

    systemd.user.timers.appimage-update = {
      Unit.Description = "Daily update for declared AppImage applications";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "30m";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
