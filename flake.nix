{
  description = "SQLBin";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      utils,
    }:
    utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };

        prismVer = "1.29.0";
        prismCdn = "https://cdnjs.cloudflare.com/ajax/libs/prism/${prismVer}";
        prismJs = pkgs.fetchurl {
          url = "${prismCdn}/prism.min.js";
          hash = "sha256-57iL3cbHV7L8jLET4kaYAasUp47BqPraTWOR41c/X58=";
        };
        prismSqlJs = pkgs.fetchurl {
          url = "${prismCdn}/components/prism-sql.min.js";
          hash = "sha256-P8X4zmmVDsc63JcvBh30Kq6nj6pIZHCRNOoq3Ag/OjM=";
        };

        gnuplotVersion = "6.0.4";
        gnuplotDir = "gnuplot-${gnuplotVersion}";
        gnuplotArchive = "${gnuplotDir}.tar.gz";
        gnuplotDownload = pkgs.fetchurl {
          url = "https://downloads.sourceforge.net/project/gnuplot/gnuplot/${gnuplotVersion}/${gnuplotArchive}";
          hash = "sha256-RY2UdpYl5z1fYjJQD0nLrcsrGDOA1D0iZqD5cBrrnFs=";
        };
        gnuplotSqlbin =
          (pkgs.gnuplot.override {
            withQt = false;
            withWxGTK = false;
            withLua = false;
            withCaca = false;
            withTeXLive = false;
            libx11 = null;
            aquaterm = false;
          }).overrideAttrs
            (oldAttrs: {
              src = gnuplotDownload;
              configureFlags = [
                "--disable-plugins"
                "--disable-history-file"
                "--disable-wxwidgets"
                "--disable-x11-mbfonts"
                "--disable-x11-external"
                "--without-libcerf"
                "--without-cairo"
                "--without-gd"
                "--without-latex"
                "--without-lua"
                "--without-qt"
                "--without-tektronix"
                "--without-x"
              ];
              patches =
                (oldAttrs.patches or [ ])
                ++ pkgs.lib.fileset.toList (pkgs.lib.fileset.fileFilter (file: file.hasExt "patch") ./gnuplot);
              buildInputs = (oldAttrs.buildInputs or [ ]) ++ [
                pkgs.libseccomp
              ];
              preBuild = (oldAttrs.preBuild or "") + ''
                export NIX_CFLAGS_LINK="$NIX_CFLAGS_LINK $(pkg-config --libs libseccomp)"
              '';
            });

        sqlbin = pkgs.crystal.buildCrystalPackage {
          pname = "sqlbin";
          version = "0.0.1";
          src = ./.;

          nativeBuildInputs = [ pkgs.makeWrapper ];
          buildInputs = [
            pkgs.sqlite
            gnuplotSqlbin
          ];

          format = "shards";
          shardsFile = ./shards.nix;

          preBuild = ''
              mkdir -p lib
              cp ${prismJs} lib/prism-${prismVer}.min.js
              cp ${prismSqlJs} lib/prism-${prismVer}-sql.min.js
              (\
            		echo '// @license magnet:?xt=urn:btih:d3d9a9a6595521f9666a5e94cc830dab83b65699&dn=expat.txt Expat';\
            		echo '// @source: https://github.com/PrismJS/prism';\
            		cat lib/prism-${prismVer}.min.js;\
            		echo;\
            		cat lib/prism-${prismVer}-sql.min.js;\
            		echo;\
            		cat script.js;\
            		echo '// @license-end';\
             	) >lib/script.js
          '';

          postInstall = ''
            wrapProgram $out/bin/sqlbin \
            --prefix PATH : ${gnuplotSqlbin}/bin
          '';
        };
      in
      {
        packages.default = sqlbin;

        packages.docker = pkgs.dockerTools.buildImage {
          name = "sqlbin-docker";
          tag = "latest";

          copyToRoot = [
            sqlbin
            pkgs.fontconfig.out
          ];

          extraCommands = ''
            mkdir -p -m 0777 tmp
          '';

          config = {
            Cmd = [ "${sqlbin}/bin/sqlbin" ];
            Env = [
              "FONTCONFIG_FILE=${pkgs.fontconfig.out}/etc/fonts/fonts.conf"
              "XDG_CACHE_HOME=/tmp"
            ];
            WorkingDir = "/data";
            Volumes = {
              "/data" = { };
            };
          };
        };

        devShells.default = pkgs.mkShell {
          inputsFrom = [ self.packages.${system}.default ];
          nativeBuildInputs = [ pkgs.pkg-config ];
        };
      }
    );
}
