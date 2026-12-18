{ config, lib, ... }:
{
  config = lib.mkIf config.mymodule.apps.t3code.enable {
    # 公式スタンドアロン CLI を入れ、更新は `t3 update` に任せる。
    # Linux では常駐ホスト（`t3 up` / `t3 service install`）、macOS では
    # Homebrew Cask のデスクトップアプリと併用できる。
    mymodule.nativeInstall.t3code = {
      binary = "t3";
      install = "curl -fsSL https://t3.codes/install.sh | sh";
    };
  };
}
