{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    mkIf
    optionalAttrs
    ;

  cfg = config.soxincfg.programs.iterm2;

  generatedPrefs = pkgs.writeText "iterm2-generated-prefs.json" (
    builtins.toJSON (
      optionalAttrs (cfg.urlHandlerCommand != null) {
        UrlHandlerCommand = cfg.urlHandlerCommand;
      }
    )
  );
in
{
  config = mkIf cfg.enable {
    home.activation.iterm2Prefs = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      run ${pkgs.python3}/bin/python3 -I ${./merge-prefs.py} ${./prefs.plist} ${generatedPrefs}
    '';
  };
}
