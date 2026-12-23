{
  description = "Dev shell for sabrsorensen.github.io (Jekyll / GitHub Pages)";

  inputs.nixpkgs.url = "https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          # Jekyll and its plugins come from the `github-pages` gem (see Gemfile)
          # so local builds match what GitHub Pages runs. nixpkgs' jekyll lacks
          # Pages-default plugins such as jekyll-remote-theme and
          # jekyll-titles-from-headings.
          packages = with pkgs; [
            ruby
            bundler
            pkg-config
            libffi
            libyaml
            openssl
            zlib
          ];

          shellHook = ''
            # Native gems must be rebuilt when the Nix Ruby derivation changes.
            export BUNDLE_PATH="$PWD/vendor/bundle/${builtins.baseNameOf pkgs.ruby.outPath}"

            if ! bundle check >/dev/null 2>&1; then
              echo "Run 'nix run .#install' to install Jekyll and the GitHub Pages plugins."
            fi
            echo "Serve locally with: nix run"
          '';
        };
      });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          meta.description = "Serve the site locally with live reload";
          program = pkgs.lib.getExe (
            pkgs.writeShellApplication {
              name = "serve";
              runtimeInputs = with pkgs; [
                ruby
                bundler
                git
              ];
              text = ''
                cd "$(git rev-parse --show-toplevel)"
                export BUNDLE_PATH="$PWD/vendor/bundle/${builtins.baseNameOf pkgs.ruby.outPath}"

                if ! bundle check >/dev/null 2>&1; then
                  echo "Gems are missing. Run: nix run .#install" >&2
                  exit 1
                fi
                exec bundle exec jekyll serve --livereload "$@"
              '';
            }
          );
        };

        install = {
          type = "app";
          meta.description = "Install Jekyll and the GitHub Pages gems";
          program = pkgs.lib.getExe (
            pkgs.writeShellApplication {
              name = "install-gems";
              runtimeInputs = [ pkgs.git ];
              # Runs in the dev shell so native extensions find its compiler and libraries.
              text = ''
                cd "$(git rev-parse --show-toplevel)"
                exec nix develop -c bundle install "$@"
              '';
            }
          );
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
