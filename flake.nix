{
  description = "Flox webapp, API, inference, simulator and Celery services";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";

  outputs =
    { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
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

      manifests = source (
        [
          ./bun.lock
          ./package.json
        ]
        ++
          map (workspace: ./. + "/${workspace}/package.json")
            (builtins.fromJSON (builtins.readFile ./package.json)).workspaces
      );
      webDeps =
        pkgs.runCommand "flox-web-dependencies"
          {
            nativeBuildInputs = [
              pkgs.bun
              pkgs.cacert
            ];
            outputHashMode = "recursive";
            outputHash = "sha256-Co67AcgyBbLoPlHBpEBOX1oseDuEYQugNaenM3r+/hM=";
          }
          ''
            export HOME="$TMPDIR"
            cp -r ${manifests} "$out"
            chmod -R u+w "$out"
            cd "$out"
            bun install --frozen-lockfile --ignore-scripts --linker=hoisted --backend=copyfile
          '';
      web = source (
        with fileset;
        [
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

        webapp =
          pkgs.runCommand "flox-webapp"
            {
              nativeBuildInputs = [ pkgs.nodejs ];
              VITE_BACKEND_URL = "https://api.flox.danielkumlin.com";
            }
            ''
              cp -r ${webDeps} workspace
              chmod -R u+w workspace
              cp -r ${web}/apps/webapp/. workspace/apps/webapp/
              cd workspace/apps/webapp
              node ../../node_modules/vite/bin/vite.js build
              mv dist "$out"
            '';
      };
    };
}
