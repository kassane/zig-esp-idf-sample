{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    esp-idf.url = "github:mirrexagon/nixpkgs-esp-dev";
  };

  outputs = { self, nixpkgs, flake-utils, esp-idf, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [
            esp-idf.overlays.default
          ];
        };

        # Determine architecture-specific properties
        platformSrc = if system == "x86_64-linux" then
          {
            url = "https://github.com/kassane/zig-espressif-bootstrap/releases/download/0.18.0-xtensa-dev/zig-relsafe-x86_64-linux-musl-baseline.tar.xz";
            sha256 = "sha256-PLbzQYpl2j8iCRHF+q8IPL+f/waN9qeKB2mx9s1x59w==";
          }
        else if system == "aarch64-linux" then
          {
            url = "https://github.com/kassane/zig-espressif-bootstrap/releases/download/0.18.0-xtensa-dev/zig-relsafe-aarch64-linux-musl-baseline.tar.xz";
            sha256 = "sha256-BVVQs99TOkMpiP5JIAM0+kigUiZaRzS43K2zxD57uow==";
          }
        else if system == "aarch64-darwin" then
          {
            url = "https://github.com/kassane/zig-espressif-bootstrap/releases/download/0.18.0-xtensa-dev/zig-relsafe-aarch64-macos-baseline.tar.xz";
            sha256 = "sha256-35VniAw1AdWt144JDZc5Ar+pup6171cW2FK2a/37C6A==";
          }
        else
          throw "Unsupported platform: ${system}";

      in
      with pkgs;
      {
        formatter = nixpkgs.legacyPackages.x86_64-linux.nixpkgs-fmt;
        devShells.default = mkShell {
          buildInputs = [
            bashInteractive

            (pkgs.stdenv.mkDerivation {
              pname = "zig-espressif-bootstrap";
              version = "0.17.0-xtensa";
              src = pkgs.fetchurl platformSrc;
              dontConfigure = true;
              dontBuild = true;
              dontFixup = true;
              installPhase = ''
                mkdir -p $out/{doc,bin,lib}
                cp -r doc/* $out/doc
                cp -r lib/* $out/lib
                cp zig $out/bin/zig
              '';
            })

            pkgs.zls

            esp-idf-full
          ];
        };
      }
    );
}
