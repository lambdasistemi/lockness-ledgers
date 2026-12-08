{
  description = "Sizing of the version-one Lockness ledger provider";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/117cc7f94e8072499b0a7aa4c52084fa4e11cc9b";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      mkdocs-terminal = pkgs.python3Packages.buildPythonPackage {
        pname = "mkdocs-terminal";
        version = "4.8.0";
        format = "wheel";
        src = pkgs.fetchurl {
          url = "https://files.pythonhosted.org/packages/cd/21/7eb37356eeeaa87be873c806ea84794b3b81285e49a6c7c4a250c66729a6/mkdocs_terminal-4.8.0-py3-none-any.whl";
          sha256 = "86af80cc7152aa61e9058db0a84eefae56e769222e81eb5291ad87e89d3f2922";
        };
        dependencies = with pkgs.python3Packages; [
          jinja2
          markdown
          mkdocs
          pygments
          pymdown-extensions
        ];
      };

      docsPython = pkgs.python3.withPackages (ps: [
        ps.mkdocs
        ps.pymdown-extensions
        mkdocs-terminal
      ]);

      site = pkgs.runCommand "lockness-ledgers-site" { nativeBuildInputs = [ docsPython ]; } ''
        cd ${self}
        mkdocs build --strict --site-dir $out
      '';

      checks = import ./nix/checks.nix {
        inherit pkgs site;
        src = self;
      };
    in
    {
      checks.${system} = builtins.removeAttrs checks [ "apps" ];

      packages.${system}.site = site;

      apps.${system} = builtins.mapAttrs
        (_: app: {
          type = "app";
          program = pkgs.lib.getExe app;
        })
        checks.apps;

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.just
          pkgs.jq
          pkgs.curl
          pkgs.coreutils
          pkgs.gawk
          pkgs.git
          pkgs.shellcheck
          pkgs.gnuplot
          docsPython
        ];
      };
    };
}
