# Direnv

Home Manager and NixOS share the [stdlib](stdlib.nix) and
[settings](default.nix). This policy applies to ordinary host shells too.

Before direnv runs `.envrc`, it checks all tracked files in the Git
repository, including initialized submodules. This applies when you
enter a subdirectory. Any tracked edit can require approval. Large
repositories take longer to check.

Use `require_allowed environment.json` for untracked inputs and projects
outside Git. Review changes before `direnv allow`. Approve `.envrc`
first, then its inputs. Restore missing files or stage their removal.
Direnv approval does not authorize or block a separate system rebuild.
Approval does not freeze files; stop writers before host execution.
This uses upstream [`require_allowed`](https://github.com/direnv/direnv/pull/1530)
from direnv 2.38, with checker errors made fatal and parent-relative inputs
supported.
Approvals remain tied to the active `.envrc`.

Approval messages show a bounded preview (up to three paths) and the remaining
count. Run `direnv status --required` in the affected shell for the full pending
list, with quoted paths relative to the active `.envrc`. This only reads the
shell's pending list; it does not execute the environment or approve anything.
`direnv allow` also summarizes its output. Every pending file still needs approval,
including files omitted from the preview.

All storage using `direnv_layout_dir` lives under
`${XDG_DATA_HOME:-~/.local/share}/direnv/layouts/<project-path-hash>`, outside
worktrees. This includes nix-direnv's cached environments, profiles, GC roots
and reload helper, plus the standard Python, Go, Perl and Ruby layout storage.
It applies globally after applying the configuration, including outside the
agent sandbox. Different worktrees have separate directories.

The [shared persistence list](../../preservation-paths.nix) already preserves
`~/.local/share/direnv`, including approvals and layout caches, under `/persist`.
A custom `XDG_DATA_HOME` needs a corresponding persistence entry.

Existing project `.direnv` directories are ignored; environments rebuild in
the new location. Old executable caches are not imported. This does not move
package-manager directories such as `node_modules` or a separately managed
`.venv`, nor paths explicitly overridden by `.envrc`.
Custom cache paths and uncovered inputs remain the project's responsibility.
