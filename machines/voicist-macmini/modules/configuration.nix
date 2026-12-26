{
  inputs,
  inputs',
  ...
}:
{
  imports = [
    ./host.nix
    ./check-host.nix
    ./peekaboo.nix
    ./check-tools.nix
    ./lock-hud.nix
    ./signing.nix
    ./apps.nix
    ../../hikuo-macbook/modules/cacert.nix
  ];

  home-manager.useGlobalPkgs = true;
  home-manager.useUserPackages = true;
  home-manager.users.hikuo = {
    imports = [
      ./home.nix
      inputs.my.homeManagerModules.default
      ./apps.nix
    ];
  };

  home-manager.extraSpecialArgs = {
    inherit inputs inputs';
    userInfo = {
      username = "hikuo";
      wallpaperPath = null;
    };
  };
}
