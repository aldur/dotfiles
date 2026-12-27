---
name: writing-efficient-nixos-tests
description: Write, review, or speed up NixOS VM tests and Nix flake checks. Diagnose slow evaluation, unnecessary rebuilds, guest startup, and test waits while preserving coverage.
---

# Write efficient NixOS tests

Identify the failure each case must detect. Keep the negative cases,
isolation, and persistence checks that expose it. When practical, confirm
that the test fails with the fault present.

## Choose where to test

- Check module options and package selection at evaluation time. If the
  test must catch errors in lazy branches, force the relevant derivation.
  For example, evaluate `config.system.build.toplevel.drvPath` to check
  that Nix can construct the system build.
- Test CLI behavior and file contents in a build with a disposable fixture.
  Batch cases that can share process startup. Give concurrent cases separate
  homes and worktrees. Collect every exit status.
- Use `pkgs.testers.runNixOSTest` for service ordering, kernel behavior,
  reboots, or other behavior that requires a running system. Import the
  production module. Keep test settings in the test nodes.

## Reduce guest startup work

Use `defaults` only for settings that apply to every guest. For example,
a disposable client can use a temporary root while a server keeps its disk
for a persistence test.

```nix
nodes.client = {
  virtualisation.diskImage = null;
  nix.enable = false;
};
```

- A temporary root uses guest RAM. Keep a disk when the test depends on
  the disk layout or on files that must survive a reboot.
- Keep Nix enabled if the guest uses the daemon or queries the store
  database, for example with `nix-store -qR`.
- Try `networking.useDHCP = false;` when static addresses or loopback
  suffice. Check for implicit dependencies on routes or DNS. A faster
  boot can introduce repeated timeouts later in the test.
- Check the shared test harness first. Reuse its settings for documentation,
  temporary files, and console output. Preserve journal logs and any
  console messages that the test reads.
- On x86-64 guests that require KVM, read
  `/sys/devices/system/clocksource/clocksource0/current_clocksource`.
  If it contains `acpi_pm`, try
  `boot.kernelParams = lib.mkAfter [ "clocksource=kvm-clock" ];`.
  Verify the active clock and measure CPU time. Keep the default for
  emulation and tests that depend on clock behavior.
- If store access dominates, measure a read-only virtiofs mount with a
  private writable overlay. Check that the builder supports it.

Count all guests in each check. Add their configured RAM and vCPUs before
you choose the job limit. Measure actual memory use separately. Try a
smaller default for light guests. Keep explicit limits for heavy guests.
Run the peak workload and check the journal for memory pressure.

## Wait for the behavior under test

Start independent guests together. Wait for the service and probe it from
the client that needs it. A boot target alone cannot prove reachability.

```python
start_all()
server.wait_for_unit("api.service")
client.wait_until_succeeds("curl -fsS --max-time 2 http://server:8080/health")
```

Wait for process exit or a readiness signal. If you control both processes,
use a pipe to tell the parent when the child is ready. Set one time limit
for the test to catch hangs. Use a separate limit for a step only if the
test checks timing or must recover from a stalled operation.

If no signal is available, issue the command once and poll for its effect.
Retry only safe probes. In a custom loop, probe immediately, then back off.
Keep a bounded timeout and report the last failure. Repeated delays of the
same length can indicate an unanswered request.

Check the retry interval in the pinned driver. A one-second interval can
dominate short waits. For a local file, use a bounded guest probe such as
`timeout 10 bash -c 'until test -s /run/ready; do sleep 0.05; done'`.
For expiry, verify access first. Then wait for the exact rejection.
A connection error must fail the test.

Reuse a boot across subtests when earlier state cannot mask a failure.
Keep any reboot needed to verify persistence. Shut down independent
guests together and wait for each shutdown before restart.
Overlap independent work only when each result remains observable.
For example, playback and recording can run together if both must stay
active for the full interval.
Run a disconnect case last if it leaves a device that times out on the
next request. Verify that each case still works in isolation.

Time fixture setup separately. If data creation dominates, try two
writers with separate work directories. Keep the paths and identities
that affect grouping. Check both exit codes and the full record count.
Include extra guest memory and cores in the cost.

Stream large fixtures in bounded chunks. For an image layer, verify the
compressed size and digest. Hash the decompressed bytes as you write a
temporary file. Check the digest before extraction. Measure peak memory
during setup and during the test.

## Keep evaluation and rebuilds small

Use `extendModules` to derive cases from a common configuration. It can
still evaluate each case separately. Share package sets only when the
platform, overlays, and package settings match. Compare derivation paths
before and after a refactor that should preserve outputs.

Keep expensive inputs lazy. Access to a launcher test through `passthru`
should not force a guest image. Limit each build to its actual inputs.
Embedding the Git revision in a generated script invalidates dependent
checks on every commit. Use a script hash if the version only needs to
identify that script.

## Separate evaluation time from test time

For a Git flake, use `.#` and make sure Git knows about new source files.
An explicit `path:.` can include ignored build output and Git data.
Use the repository's test runner and cache policy. For related targets,
try small batches with `nix path-info --derivation`. Pass each resulting
`"$drv^*"` to one `nix build --no-link` command after the evaluator exits.
Reuse paths from change detection. Report evaluation failures even if
other targets build. Measure peak memory as you increase the batch size.
For large suites, use a memory-limited evaluator such as `nix-eval-jobs`.

Time an unchanged repeat and a run after an unrelated edit. Compare
`drvPath` values from `nix build --json`. A slow run with identical paths
and no builds points to evaluation. Record downloads and dependency
builds separately. Use `nix-store -qR "$drv"` to find which checks depend
on a slow build. A closure size test needs the real package outputs.
Named builds alone do not validate all flake outputs.

If forced rebuilds are allowed, use this example to time one check.
Replace the example target with a check from the flake.
The first build prepares the dependencies. Each timed run rebuilds the
check directly from its derivation. Run this Bash example with `jq`
before and after the change to get the correct derivation each time.

```bash
target='.#checks.x86_64-linux.api'
drv=$(nix build --no-link --json "$target" | jq -er '.[0].drvPath') || exit 1
for run in 1 2 3; do
  time nix build --no-link --rebuild -L "$drv^*" || exit 1
done
```

Compare median elapsed times on the same machine with similar load and
the same VM acceleration. Use driver timestamps to separate boot, subtests,
and shutdown. Check CPU use and peak memory before increasing parallelism.
Measure the build processes too. Client statistics omit work in the Nix
daemon and its guests.

Keep a baseline for frequent local commands. Record the revision, cache
state, job limits, and slowest phases. Investigate repeated increases
under comparable load before you change a timeout or add parallel jobs.
