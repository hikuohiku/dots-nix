{ config, lib, ... }:
{
  # 組織への登録は、入れた後に Cloudflare One Client の画面からログインして行う。
  config = lib.mkIf config.mymodule.apps.cloudflare-warp.enable {
    homebrew.casks = [ "cloudflare-warp" ];
  };
}
