{ config, lib, ... }:
{
  config = lib.mkIf config.mymodule.apps.grok.enable {
    # 公式インストーラで Grok Build の CLI を入れ、更新は `grok` 自身の自動更新に任せる。
    mymodule.nativeInstall.grok = {
      binary = "grok";
      install = "curl -fsSL https://x.ai/cli/unified/install.sh | bash";
    };
  };
}
