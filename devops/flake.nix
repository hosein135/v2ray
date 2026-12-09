# SPDX-License-Identifier: MIT
# Development environment for the VLESS/VMess proxy manager (CLI + GUI).
# Pattern follows ../librelane/devops: Nixpkgs 25.05, flake apps, cached shell.
{
  description = "VLESS / VMess proxy manager (xray-core) with CLI and GUI";

  inputs = {
    # Same NixOS 25.05 revision as ../librelane/devops/.tack (pin by commit).
    nixpkgs.url = "github:NixOS/nixpkgs/ac62194c3917d5f474c1a844b6fd6da2db95077d";
  };

  outputs =
    { self, nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      projectRoot = toString ../.;
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = false;
          };
          app = import ./app-shell.nix {
            inherit pkgs;
            lib = pkgs.lib;
            inherit projectRoot;
          };
        in
        {
          default = app.shell;
        }
      );

      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = false;
          };
          app = import ./app-shell.nix {
            inherit pkgs;
            lib = pkgs.lib;
            inherit projectRoot;
          };
        in
        {
          inherit (app) proxyctl proxy-gui;
          default = app.proxy-gui;
        }
      );

      apps = forAllSystems (
        system:
        let
          gui = self.packages.${system}.proxy-gui;
          cli = self.packages.${system}.proxyctl;
        in
        {
          default = {
            type = "app";
            program = "${gui}/bin/proxy-gui";
          };
          gui = {
            type = "app";
            program = "${gui}/bin/proxy-gui";
          };
          cli = {
            type = "app";
            program = "${cli}/bin/proxyctl";
          };
        }
      );

      formatter = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        pkgs.nixfmt-rfc-style
      );
    };
}
