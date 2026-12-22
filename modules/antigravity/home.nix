{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.antigravity;
  dotsSkills = "${config.home.homeDirectory}/ghq/github.com/hikuohiku/dots-skills";
in
{
  config = lib.mkIf cfg.enable {
    # macOS ではアプリ（brew cask）に同梱の agy を使うため、Linux のみ公式インストーラで入れる。
    # 更新は agy 自身のバックグラウンド更新に任せる。
    mymodule.nativeInstall = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      agy = {
        binary = "agy";
        install = "curl -fsSL https://antigravity.google/cli/install.sh | bash";
      };
    };

    # 個人スキルと共通グローバル指示を Claude / Codex と同じ dots-skills から共有する。
    home.file.".gemini/config/skills".source =
      config.lib.file.mkOutOfStoreSymlink "${dotsSkills}/skills";
    home.file.".gemini/config/GEMINI.md".source =
      config.lib.file.mkOutOfStoreSymlink "${dotsSkills}/AGENTS.md";
  };
}
