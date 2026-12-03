{
  pkgs ? import <nixpkgs> { },
}:
let
  mimir = pkgs.callPackage ./package.nix { };
in
pkgs.mkShell {
  inputsFrom = [ mimir ];
}
