{
  config,
  pkgs,
  systemInfo,
  ...
}:
let
  repo = "${config.users.users.hikuo.home}/ghq/github.com/hikuohiku/dots-nix";
  machine = "machines/${systemInfo.hostname}";

  # flake 入力を更新し、ビルドが通れば flake.lock を main に push して次回起動の世代にする。
  # 作業中の checkout を巻き込まないよう、origin/main を専用 worktree に取り出して行う。
  autoUpdate = pkgs.writeShellApplication {
    name = "dots-nix-auto-update";
    runtimeInputs = [
      config.nix.package
      pkgs.git
      pkgs.jq
      pkgs.coreutils
      pkgs.libnotify
    ];
    text = ''
      wt="''${XDG_CACHE_HOME:-$HOME/.cache}/dots-nix-auto-update"
      git -C ${repo} fetch origin main
      if [ ! -e "$wt" ]; then
        git -C ${repo} worktree add --detach "$wt" origin/main
      fi
      git -C "$wt" checkout --detach --force origin/main

      cd "$wt/${machine}"
      # ソースビルドのみの上流入力は日次更新の対象外とし、手動更新時だけビルドする。
      mapfile -t update_inputs < <(
        jq -r '.nodes[.root].inputs | keys[] | select(. != "shojiwm" and . != "shoji-bar-4" and . != "nixpkgs-shojiwm" and . != "my")' flake.lock
      )
      nix flake update "''${update_inputs[@]}"
      if git diff --quiet -- flake.lock; then
        echo "flake 入力に更新なし"
        exit 0
      fi

      # nixos-rebuild build は cwd に result を作るので、worktree の外で実行する。
      out=$(mktemp -d)
      (cd "$out" && /run/current-system/sw/bin/nixos-rebuild build --flake "$wt/${machine}")

      # 無人で動くため、保管庫のロック状態に左右される SSH 署名はしない。
      git -c commit.gpgsign=false commit -m "${systemInfo.hostname}: flake 入力を更新する" -- flake.lock
      git push origin HEAD:main

      # 使用中のセッション（niri, NVIDIA）を差し替えないよう switch ではなく boot にする。
      # sudoers の NOPASSWD はこのパスに限っている（claude-rebuild.nix）。
      # root には private な flake 入力を取得する資格情報がないため、再評価せず --store-path でビルド済み世代を渡す。
      /run/wrappers/bin/sudo /run/current-system/sw/bin/nixos-rebuild boot --store-path "$(readlink -f "$out/result")"
      notify-send "dots-nix auto-update" "flake 入力を更新しました。次回起動で反映されます"
    '';
  };

  # 失敗した本体は実行中のため自分を再起動できない。OnFailure から別ユニットで通知し、
  # 本体が failed になった後にボタンから起動し直す。
  notifyFailure = pkgs.writeShellApplication {
    name = "dots-nix-auto-update-failed";
    runtimeInputs = [
      pkgs.libnotify
      config.systemd.package
    ];
    text = ''
      action=$(notify-send -u critical -A rerun=再実行 "dots-nix auto-update" "失敗しました: journalctl --user -u dots-nix-auto-update")
      if [ "$action" = rerun ]; then
        systemctl --user start --no-block dots-nix-auto-update.service
      fi
    '';
  };
in
{
  systemd.user.services.dots-nix-auto-update = {
    description = "Update flake inputs and stage the next boot generation";
    unitConfig = {
      ConditionUser = "hikuo";
      OnFailure = "dots-nix-auto-update-failed.service";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${autoUpdate}/bin/dots-nix-auto-update";
    };
  };

  systemd.user.services.dots-nix-auto-update-failed = {
    description = "Notify dots-nix auto-update failure with a rerun action";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${notifyFailure}/bin/dots-nix-auto-update-failed";
    };
  };

  systemd.user.timers.dots-nix-auto-update = {
    wantedBy = [ "timers.target" ];
    unitConfig.ConditionUser = "hikuo";
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true; # 電源オフで逃した分はログイン後に走らせる
      RandomizedDelaySec = "30m";
    };
  };
}
