{
  callPackage,
  lib,
  stdenv,
  ...
}:

let
  inherit (lib) findSingle filterAttrs;

  pkgs = {
    unbound-cache-exporter = callPackage ./unbound-cache-exporter { };
  };

  hasElement = list: elem: (findSingle (x: x == elem) "none" "multiple" list) != "none";
in
filterAttrs (_name: pkg: hasElement pkg.meta.platforms stdenv.hostPlatform.system) pkgs
