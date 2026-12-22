{
  description = "Flox webapp, API, inference, simulator and Celery services";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";
  inputs.bun2nix.url = "github:nix-community/bun2nix/0f2a1f0b6f42cebe3b149bf62d38754c5e0e9729";
  inputs.bun2nix.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, bun2nix, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      b2n = bun2nix.packages.${system}.default;
      inherit (pkgs.lib) fileset;
      source =
        paths:
        fileset.toSource {
          root = ./.;
          fileset = fileset.unions paths;
        };
      pythonFiles = fileset.fileFilter (
        file: file.hasExt "py" && !(pkgs.lib.hasPrefix "test_" file.name)
      );
      shared = pythonFiles ./shacklib;
      dataset = ./ml/data/anomaly_dataset.csv;
      api = source [
        shared
        dataset
        (pythonFiles ./apps/backend/fastapi)
        (pythonFiles ./packages/ml/src)
      ];
      inference = source [
        (pythonFiles ./packages/ml/src)
        (fileset.fileFilter (
          file: file.hasExt "pt" || file.hasExt "pkl" || pkgs.lib.hasSuffix "_metrics.json" file.name
        ) ./ml/models/weights)
      ];
      simulator = source [
        shared
        dataset
        ./apps/simulator/run.py
      ];
      worker = source [
        shared
        ./apps/worker/worker.py
      ];

      service =
        {
          name,
          dependencies,
          pythonPath,
          setup ? "",
          command,
        }:
        let
          python = pkgs.python3.withPackages dependencies;
        in
        pkgs.writeShellApplication {
          inherit name;
          text = ''
            export PYTHONPATH=${pythonPath}
            ${setup}
            exec ${python}/bin/python -BsuP ${command} "$@"
          '';
        };
      celeryService =
        name: role:
        service {
          inherit name;
          dependencies =
            ps: with ps; [
              celery
              psycopg
              python-dotenv
              redis
            ];
          pythonPath = "${worker}:${worker}/apps";
          command = "-m celery -A worker.worker:app ${role} --loglevel=info";
        };

      manifests =
        map (workspace: ./. + "/${workspace}/package.json")
          (builtins.fromJSON (builtins.readFile ./package.json)).workspaces;
      web = source (
        with fileset;
        manifests
        ++ [
          ./bun.lock
          ./package.json
          ./apps/webapp/index.html
          ./apps/webapp/postcss.config.js
          ./apps/webapp/tailwind.config.ts
          ./apps/webapp/vite.config.ts
          ./apps/webapp/tsconfig.json
          ./apps/webapp/tsconfig.app.json
          ./apps/webapp/tsconfig.node.json
          (fileFilter (file: file.hasExt "ts" || file.hasExt "tsx" || file.hasExt "css") ./apps/webapp/src)
          (fileFilter (
            file:
            builtins.any file.hasExt [
              "ico"
              "svg"
              "json"
              "txt"
            ]
          ) ./apps/webapp/public)
        ]
      );
    in
    {
      formatter.${system} = pkgs.nixfmt-tree;
      packages.${system} = {
        bun2nix = b2n;
        backend = service {
          name = "backend";
          dependencies =
            ps: with ps; [
              anthropic
              elevenlabs
              fastapi
              numpy
              pandas
              psycopg
              pydantic
              pymupdf
              python-dotenv
              python-multipart
              requests
              uvicorn
            ];
          pythonPath = "${api}:${api}/packages/ml/src";
          command = ''-m uvicorn server:app --app-dir ${api}/apps/backend/fastapi --port "''${PORT:-5000}"'';
        };

        ml = service {
          name = "ml";
          dependencies =
            ps: with ps; [
              fastapi
              numpy
              pydantic
              scikit-learn
              torch
              uvicorn
              xgboost
            ];
          pythonPath = "${inference}/packages/ml/src";
          setup = ''
            # Store timestamps cannot select the documented default checkpoint.
            if [[ -z "''${ML_MODEL_FILE:-}" && -z "''${ML_LATEST_WEIGHTS_PATH:-}" ]]; then
              export ML_MODEL_FILE=${inference}/ml/models/weights/synthetic_benchmark/xgboost_multiclass.pkl
            fi
          '';
          command = ''-m uvicorn ml.inference:app --app-dir ${inference}/packages/ml/src --port "''${PORT:-8000}"'';
        };

        simulator = service {
          name = "simulator";
          dependencies = ps: [
            ps.numpy
            ps.pandas
          ];
          pythonPath = "${simulator}";
          command = "${simulator}/apps/simulator/run.py";
        };
        worker = celeryService "worker" "worker";
        classifier = celeryService "classifier" "beat";

        webapp = pkgs.stdenvNoCC.mkDerivation {
          name = "flox-webapp";
          src = web;
          nativeBuildInputs = [ b2n.hook ];
          bunDeps = b2n.fetchBunDeps {
            # Bun links the filtered workspaces from src. Don't copy entire workspace trees into the cache.
            bunNix =
              { fetchurl, ... }:
              pkgs.lib.filterAttrs (_: dep: dep != null) (
                pkgs.callPackage ./bun.nix {
                  inherit fetchurl;
                  copyPathToStore = _: null;
                }
              );
          };
          dontRunLifecycleScripts = true;
          bunInstallFlags = [
            "--offline"
            "--frozen-lockfile"
            "--backend=copyfile"
            "--linker=hoisted"
          ];
          VITE_BACKEND_URL = "https://api.flox.danielkumlin.com";
          buildPhase = ''
            runHook preBuild
            (cd apps/webapp && bun --bun run build)
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mv apps/webapp/dist "$out"
            runHook postInstall
          '';
        };
      };
    };
}
