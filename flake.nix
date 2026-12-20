{
  description = "Terminal memory usage browser";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/2fb006b87f04c4d3bdf08cfdbc7fab9c13d94a15";

  outputs = { nixpkgs, ... }: let
    system = "x86_64-linux";
    pkgs = nixpkgs.legacyPackages.${system};
    build = {
      pname = "ncmu";
      version = "0";
      src = pkgs.lib.fileset.toSource {
        root = ./.;
        fileset = pkgs.lib.fileset.unions [
          ./source ./dub.sdl ./dub-lock.json ./dub.selections.json
          ./tests/fixtures/model.json
          ./tests/fixtures/model-v2.json
        ];
      };
      dubLock = ./dub-lock.json;
      buildInputs = [ pkgs.ncurses pkgs.zlib ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu "$out/bin/ncmu"
        runHook postInstall
      '';
      meta.license = pkgs.lib.licenses.gpl2Only;
    };
    ncmu = pkgs.buildDubPackage build;
    python = pkgs.python3.withPackages (ps: [ ps.pyte ps.numpy ]);
  in {
    packages.${system}.default = ncmu;
    checks.${system} = {
      unittests = pkgs.buildDubPackage (build // {
        pname = "ncmu-unittests";
        buildPhase = ''
          runHook preBuild
          dub test --skip-registry=all
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          touch "$out"
          runHook postInstall
        '';
      });
      pty = pkgs.runCommand "ncmu-pty" {
        nativeBuildInputs = [ python pkgs.gzip ];
        TERMINFO = "${pkgs.ncurses}/share/terminfo";
      } ''
        gzip -n -c ${./tests/fixtures/model-v2.json} > model.json.gz
        python ${./tests/pty_smoke.py} ${ncmu}/bin/ncmu model.json.gz
        touch "$out"
      '';
    };
    devShells.${system}.default = pkgs.mkShell {
      packages = [ pkgs.ldc pkgs.dub pkgs.ncurses pkgs.zlib pkgs.time python ];
    };
  };
}
