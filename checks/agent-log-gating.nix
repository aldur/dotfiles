{
  lib,
  writeText,
  self,
  system,
}:

let
  standalone = self.legacyPackages.${system}.homeConfiguration;
  # Only the agent options change. Reuse the workstation package sets.
  withPrograms =
    programs:
    standalone.extendModules {
      modules = [ { inherit programs; } ];
      specialArgs = { inherit (standalone._module.args) pkgs pkgsUnstable; };
    };
  installed =
    home:
    lib.any (package: (package.pname or package.name or "") == "agent-log") home.config.home.packages;
in
assert !installed standalone;
assert
  !installed (withPrograms {
    llm.enable = true;
  });
assert installed (withPrograms {
  pi.enable = true;
});
assert installed (withPrograms {
  aldur.claude-code.enable = true;
});
assert installed (withPrograms {
  aldur.codex.enable = true;
});
assert installed (withPrograms {
  aldur.antigravity.enable = true;
});
writeText "agent-log-gating" "agent-log is installed only with an agent."
