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
          ./tests/fixtures/model.json ./tests/checks.d ./tests/vm/kernel_probe.d
          ./tests/replay.d ./tests/sidecar.d ./tests/scantest.d ./tests/namebench.d
          ./tests/hostbench.d ./tests/latency.d ./tests/machine.d
        ];
      };
      dubLock = ./dub-lock.json;
      # From dub.sdl. nixpkgs' default, release, drops asserts and bounds checks.
      dubBuildType = "checked";
      buildInputs = [ pkgs.ncurses pkgs.zlib ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu "$out/bin/ncmu"
        runHook postInstall
      '';
      meta.license = pkgs.lib.licenses.gpl2Only;
    };
    ncmu = pkgs.buildDubPackage build;
    # Fails to report its failed checks if the build drops them.
    checkProbe = pkgs.buildDubPackage (build // {
      pname = "ncmu-checks";
      dubFlags = [ "--config=checks" ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu-checks "$out/bin/ncmu-checks"
        runHook postInstall
      '';
    });
    # ncmu with a collector that tests drive; the package does not install it.
    scripted = pkgs.buildDubPackage (build // {
      pname = "ncmu-scripted";
      buildPhase = let
        dependency = name: "$DUB_HOME/packages/${name}/${(builtins.fromJSON
          (builtins.readFile ./dub-lock.json)).dependencies.${name}.version}";
      in ''
        runHook preBuild
        # The optimisation and checks of the "checked" build type.
        ldc2 -O3 -enable-inlining -i -Isource -I"${dependency "ae"}" \
          -I"${dependency "ncurses"}/ncurses/source" -L-lncursesw -L-lz -L--wrap=wgetch \
          -L--wrap=clock_gettime \
          ${./tests/scripted-collector.d} -of=scripted-collector
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        install -Dm755 scripted-collector "$out/bin/scripted-collector"
        runHook postInstall
      '';
    });
    hostBench = pkgs.buildDubPackage (build // {
      pname = "ncmu-hostbench";
      dubFlags = [ "--config=hostbench" ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu-hostbench "$out/bin/ncmu-hostbench"
        runHook postInstall
      '';
    });
    # What tests/vm/kernel-reader.nix runs; no package installs it.
    kernelProbe = pkgs.buildDubPackage (build // {
      pname = "ncmu-kernel-probe";
      dubFlags = [ "--config=kernel-probe" ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu-kernel-probe "$out/bin/ncmu-kernel-probe"
        runHook postInstall
      '';
    });
    # Runs the full scan's reduction on a recorded snapshot; no package
    # installs it.
    replay = pkgs.buildDubPackage (build // {
      pname = "ncmu-replay";
      dubFlags = [ "--config=replay" ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu-replay "$out/bin/ncmu-replay"
        runHook postInstall
      '';
    });
    # Time and memory of naming the files of a large synthetic machine; no
    # package installs it.
    nameBench = pkgs.buildDubPackage (build // {
      pname = "ncmu-namebench";
      dubFlags = [ "--config=namebench" ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu-namebench "$out/bin/ncmu-namebench"
        runHook postInstall
      '';
    });
    # What tests/vm/scan.nix runs beside ncmu; no package installs it.
    scanTest = pkgs.buildDubPackage (build // {
      pname = "ncmu-scantest";
      dubFlags = [ "--config=scantest" ];
      installPhase = ''
        runHook preInstall
        install -Dm755 ncmu-scantest "$out/bin/ncmu-scantest"
        runHook postInstall
      '';
    });
    python = pkgs.python3.withPackages (ps: [ ps.pyte ps.numpy ]);
  in {
    packages.${system}.default = ncmu;
    legacyPackages.${system} = { inherit kernelProbe nameBench ncmu scanTest; };
    checks.${system} = {
      unittests = pkgs.buildDubPackage (build // {
        pname = "ncmu-unittests";
        nativeBuildInputs = [ pkgs.python3 ];
        buildPhase = ''
          runHook preBuild
          ${checkProbe}/bin/ncmu-checks
          dub test --skip-registry=all
          ldc2 -i -Isource -I"$DUB_HOME/packages/ae/${(builtins.fromJSON (builtins.readFile ./dub-lock.json)).dependencies.ae.version}" -L-lz \
            ${./tests/write-model.d} -of=write-model
          ./write-model tests/fixtures/model.json written-model.json.gz
          cp ${./tools/memory-model/model_schema.py} model_schema.py
          python3 - <<'PY'
          import gzip
          import json
          import subprocess
          from model_schema import check_model, load_model

          def check_written():
              with gzip.open("written-model.json.gz", "rt", encoding="utf-8") as stream:
                  model = load_model(stream)
              check_model(model)
              assert "diagnostics" not in model

          check_written()
          # Lowered rows of a factor of type and file, in both orders.
          for order in (slice(None), slice(None, None, -1)):
              with open("tests/fixtures/model.json") as stream:
                  document = json.load(stream)
              factor = document["blocks"][1]["factors"][1]
              assert factor["dimensions"] == ["type", "file"]
              for name in ("dimensions", "columns"):
                  factor[name] = factor[name][order]
              factor["reduced"] = [7] + [0] * (len(factor["fair"]) - 1)
              with open("lowered-model.json", "w") as stream:
                  json.dump(document, stream)
              subprocess.run(["./write-model", "lowered-model.json", "written-model.json.gz"], check=True)
              check_written()
          PY
          PYTHONPATH="$PWD" python3 ${./tests/save_scan.py} ${scripted}/bin/scripted-collector \
            tests/fixtures/model.json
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
        gzip -n -c ${./tests/fixtures/model.json} > model.json.gz
        python ${./tests/pty_smoke.py} ${ncmu}/bin/ncmu model.json.gz
        python ${./tests}/pty_scan.py ${scripted}/bin/scripted-collector \
          ${./tests/fixtures/model.json} ${./source}
        NCMU_TEST_SOURCE=${./source} NCMU_TEST_HOSTBENCH=${hostBench}/bin/ncmu-hostbench \
          python ${./tests}/test_pty_latency.py -v
        touch "$out"
      '';
      # A synthetic snapshot through the full scan's reduction and through
      # build-model.py, compared row by row.
      replay = pkgs.runCommand "ncmu-replay-check" { nativeBuildInputs = [ python ]; } ''
        export PYTHONPATH=${./tools/memory-model}
        # Mapped huge pages can only be compared at threshold 0.
        python3 -B ${./tests/make_snapshot.py} snapshot
        python3 -B ${./tests/make_snapshot.py} --no-mapped-huge collapsing
        for run in "0 snapshot" "1048576 collapsing"; do
          read -r threshold directory <<< "$run"
          python3 -B ${./tools/memory-model}/build-model.py --threshold $threshold \
            $directory reference.json.gz
          ${replay}/bin/ncmu-replay --threshold=$threshold --refs=refs.jsonl $directory native.json.gz
          python3 -B ${./tests/compare_models.py} reference.json.gz native.json.gz --refs refs.jsonl
        done
        python3 -B ${./tests}/replay_cases.py ${replay}/bin/ncmu-replay \
          ${./tools/memory-model}/build-model.py
        # What the VM tests require of a scan, against invented wrong ones.
        PYTHONPATH=$PYTHONPATH:${./tests} python3 -B ${./tests}/vm/scan/check_test.py
        touch "$out"
      '';
    };
    devShells.${system}.default = pkgs.mkShell {
      packages = [ pkgs.ldc pkgs.dub pkgs.ncurses pkgs.zlib pkgs.time python ];
    };
  };
}
