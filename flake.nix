{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs?ref=nixos-26.05";
    foundrix = {
      url = "git+https://codeberg.org/xdevs23/foundrix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      foundrix,
      ...
    }@flakeArgs:
    let
      lib = nixpkgs.lib;
      foundrixLib = foundrix.lib;
      forAllSystems = lib.genAttrs lib.systems.flakeExposed;
    in
    foundrix.nixosModules.pluggedInTo flakeArgs rec {
      nixosConfigurations = {
        "nixos-headless@int" = lib.nixosSystem {
          specialArgs = self.nixosModules.foundrixSpecialArgs;
          modules = [
            ./configuration.nix
            ./environments/int.nix
          ];
        };
        "nixos-headless@prod" = lib.nixosSystem {
          specialArgs = self.nixosModules.foundrixSpecialArgs;
          modules = [
            ./configuration.nix
            ./environments/prod.nix
          ];
        };
      }
      // foundrixLib.deviceFramework.mkDeviceSpecificConfigurations {
        xos-core-infra-int = {
          nixosConfiguration = nixosConfigurations."nixos-headless@int";
          deviceConfiguration = ./devices/hetzner;
          platformModule = foundrix.nixosModules.hardware.platform.x86_64;
        };
        xos-core-infra-prod = {
          nixosConfiguration = nixosConfigurations."nixos-headless@prod";
          deviceConfiguration = ./devices/hetzner;
          platformModule = foundrix.nixosModules.hardware.platform.x86_64;
        };
      };
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          # The scripts are run by hand, so nothing in a system closure carries
          # their dependencies. Wrapping them means the tools come with the
          # tool rather than having to be present on whichever machine runs it.
          script =
            {
              name,
              file,
              runtimeInputs,
              permissions,
            }:
            pkgs.writeShellApplication {
              inherit name runtimeInputs;
              text = ''
                exec deno run ${lib.concatStringsSep " " permissions} ${file} "$@"
              '';
            };
        in
        {
          migrate-imap = script {
            name = "migrate-imap";
            file = ./scripts/migrate-imap.ts;
            runtimeInputs = [
              pkgs.deno
              pkgs.imapsync
            ];
            permissions = [
              "--allow-read"
              "--allow-write"
              "--allow-env"
              "--allow-run"
              "--allow-net"
            ];
          };
          setup-dns = script {
            name = "setup-dns";
            file = ./scripts/setup-dns.ts;
            runtimeInputs = [ pkgs.deno ];
            permissions = [
              "--allow-net"
              "--allow-env"
              "--allow-read"
              "--allow-write"
            ];
          };
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);
    };
}
