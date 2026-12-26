{
  mymodule.apps.bat.enable = true;
  mymodule.apps.claude.enable = true;
  # Debug build の接続先（dev）は Cloudflare Access の登録端末からしか開けない。
  mymodule.apps.cloudflare-warp.enable = true;
  mymodule.apps.codex.enable = true;
  mymodule.apps.cli-tools.base.enable = true;
  mymodule.apps.cli-tools.development.enable = true;
  mymodule.apps.cli-tools.secrets.enable = true;
  mymodule.apps.core.enable = true;
  mymodule.apps.eza.enable = true;
  mymodule.apps.fish.enable = true;
  mymodule.apps.fzf.enable = true;
  mymodule.apps.git.enable = true;
  mymodule.apps.go.enable = true;
  mymodule.apps.herdr.enable = true;
  mymodule.apps.lazygit.enable = true;
  mymodule.apps.mise.enable = true;
  mymodule.apps.neovim.enable = true;
  mymodule.apps.nix.enable = true;
  mymodule.apps.pnpm.enable = true;
  mymodule.apps.tailremote = {
    enable = true;
    guiUser = "agent";
    redirectHttps443 = {
      enable = true;
      host = "voicist-macmini.tail182602.ts.net";
    };
  };
  mymodule.apps.tmux.enable = true;
  mymodule.apps.zellij.enable = true;
}
