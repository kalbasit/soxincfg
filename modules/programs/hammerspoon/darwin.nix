{ config, lib, ... }:

{
  imports = [ ./options.nix ];

  config = lib.mkIf config.soxincfg.programs.hammerspoon.enable {
    homebrew.casks = [ "hammerspoon" ];
  };
}
