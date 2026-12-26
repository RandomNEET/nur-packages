{ pkgs, lib }:
pkgs.stdenv.mkDerivation rec {
  pname = "obsidian-livesync";
  version = "1.0.58";
  src = null;
  dontUnpack = true;

  installPhase = ''
    mkdir -p $out
    cp ${
      pkgs.fetchurl {
        url = "https://github.com/vrtmrz/obsidian-livesync/releases/download/${version}/main.js";
        sha256 = "sha256-1j5fAgwQi4OPtJOTVCHSq3KlzHMty1LeGNcx42qmBqY=";
      }
    } $out/main.js

    cp ${
      pkgs.fetchurl {
        url = "https://github.com/vrtmrz/obsidian-livesync/releases/download/${version}/manifest.json";
        sha256 = "sha256-MTECh7zgk7JPJvumgVEDKI9i1xrR952zlkeXSg6UgoU=";
      }
    } $out/manifest.json

    cp ${
      pkgs.fetchurl {
        url = "https://github.com/vrtmrz/obsidian-livesync/releases/download/${version}/styles.css";
        sha256 = "sha256-z5aHKT35Ih3Kj0jylHXB9/eWe17cWOU0mTFUECSGfNI=";
      }
    } $out/styles.css
  '';

  meta = with lib; {
    description = "Self-hosted LiveSync is a community-developed synchronisation plug-in available on all Obsidian-compatible platforms.";
    homepage = "https://github.com/vrtmrz/obsidian-livesync";
    license = licenses.mit;
    platforms = platforms.linux;
  };
}
