{ pkgs, lib }:
pkgs.stdenv.mkDerivation rec {
  pname = "obsidian-livesync";
  version = "1.0.54";
  src = null;
  dontUnpack = true;

  installPhase = ''
    mkdir -p $out
    cp ${
      pkgs.fetchurl {
        url = "https://github.com/vrtmrz/obsidian-livesync/releases/download/${version}/main.js";
        sha256 = "sha256-RPk8L4f5A8Hl+e1t4kAY/QWbdzKTiePIrpbFI2ySJhQ=";
      }
    } $out/main.js

    cp ${
      pkgs.fetchurl {
        url = "https://github.com/vrtmrz/obsidian-livesync/releases/download/${version}/manifest.json";
        sha256 = "sha256-9RcFE5IPHGPUNUC77tpD101ghCfjGPwBJjaxWGssYBM=";
      }
    } $out/manifest.json

    cp ${
      pkgs.fetchurl {
        url = "https://github.com/vrtmrz/obsidian-livesync/releases/download/${version}/styles.css";
        sha256 = "sha256-6Pm1iBxPAEinMkW6hnnVxP2X67GCyr40XXWwbjP2jtQ=";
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
