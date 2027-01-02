# Development Guide (`Antigravity-CachedRAMBuild`)

Developer setup, worktree registration, verification, and documentation workflows for source checkouts of **Antigravity-CachedRAMBuild** (`cached-ram-build`). This file stays in the Git repository and is omitted from release archives and installed plugin bundles.

## Setup & Dev Registration

Clone recursively so the `shared/` submodule (`Antigravity-PluginCommon`) is populated before running tests or registering from source:

```powershell
git clone --recurse-submodules -b dev https://github.com/Adam5Wu/Antigravity-CachedRAMBuild.git
cd Antigravity-CachedRAMBuild
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-Plugin.ps1 -LinkSource
```

If an existing checkout is missing submodule contents under `shared/`, run `git submodule update --init --recursive` before registering.

```powershell
# Active worktree install (links sidecar entrypoint and junctions tools/ + shared/)
.\Register-Plugin.ps1 -LinkSource

# Isolated test provisioner targeting %LOCALAPPDATA%\CachedRamBuild-Test\ (never modifies Program Files)
.\Register-Plugin.ps1 -LinkSource -TestOnlyTrustSource
```

| Flag | Default | Purpose |
| :--- | :--- | :--- |
| `-PluginRoot` | `$HOME\.gemini\config\plugins\cached-ram-build` | Target Antigravity plugin installation directory. |
| `-LinkSource` | Off | Points sidecar manifest at repo source, prunes stale sidecar copies, and junctions tools and shared folders. |
| `-TestOnlyTrustSource` | Off | Requires `-LinkSource` and a `-PluginRoot` distinct from the source repository; activates isolated test provisioner mode targeting `%LOCALAPPDATA%\CachedRamBuild-Test\` with a Click-1 warning banner. |
| `-Force` | Off | Overrides non-empty target directory safety check outside the default plugins folder. |

## Testing

Follow [shared/TESTING_STANDARDS.md](shared/TESTING_STANDARDS.md) for the shared test runner contract, randomized ordering, RAMDisk scratch retention, performance budgets, and verification policy.

- **Targeted local runs**: For routine edits touching at most half of repository modules without changes to the shared submodule, test runner, registration, or release packaging, run targeted groups or suites via `-Only` covering the affected areas plus `EncodingAndSyntax` and any affected host-only (`CiSafe = $false`) suites, relying on GitHub Actions CI for full `-CiOnly` and lint coverage.
- **Mandatory full runs**: Run the full parallel shuffled matrix whenever more than half of modules change, when updating the shared submodule, `Register-Plugin.ps1`, or test runner infrastructure, or before cutting a release.

```powershell
# Targeted example (sidecar backend/UI + encoding/docs checks)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-ProgrammaticChecks.ps1 -Only ManagerSidecar,EncodingAndSyntax -QuietPass

# Full parallel shuffled verification matrix (skip redundant -CiOnly locally)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-ProgrammaticChecks.ps1 -QuietPass
```

Available groups and standalone suites in [tests/Run-ProgrammaticChecks.ps1](tests/Run-ProgrammaticChecks.ps1):

| Group / Suite | CI-Safe | Coverage |
| :--- | :---: | :--- |
| `ManagerSidecar` | Yes | 10 Node sidecar suites (`SidecarStateAndLocks`, `SidecarBootAndAclDrift`, `SidecarActionsCore`, `SidecarMigrationAndTrust`, `SidecarActionsCleanup`, `SidecarSecurity`, `SidecarInstaller`, `SidecarUi`, `BrowserUi`, `ScreenshotCheck`) |
| `EncodingAndSyntax` | Yes | Encoding, BOM, PowerShell AST, JS/Python syntax, manifest parity, and documentation hygiene |
| `Registration`, `BuildProvisionerRelease` | Yes | Copy-mode and `-LinkSource` registration, standalone release zip smoke checks, and High-IL provisioner bundle builder |
| `ProvisionerContract` | Yes | 7 High-IL provisioner self-update, trust catalog, volume ACL, and migration contract suites |
| `ProjectKeyingAndJunctions`, `BuildEnvAndWarmup` | Yes | 8 PowerShell build-wrapper, project keying, lock liveness, temp/ccache, and CLI suites |
| `AgentToolingWorkflow` | No | 5 host-dependent `AgentTooling` worktree lifecycle and ephemeral completion suites |
| `CrossPluginSynergy` | No | 3 sibling-repo integration suites with `Antigravity-ESPRemoteSerial` (skip with `-SkipCrossPlugin`) |

Common runner flags: `-Only <name[]>`, `-MaxWorkers <int>` (0 auto-tunes to CPU and drive quota), `-Order <shuffle|reverse|canonical>`, `-OrderSeed <int>`, `-NoRamTemp`, `-AlwaysClean`, `-JsonReport <path>`, `-QuietPass`, `-FailFast`, `-SkipCrossPlugin`, `-Sequential` (failure triage only), and `-CiOnly` (reserved for GitHub Actions CI). Automated test harnesses also support three test-only environment overrides: `CACHED_RAM_BUILD_DATA_DIR` (sidecar data directory), `ANTIGRAVITY_TEST_BROWSER` (Chromium executable path), and `AGENT_TOOLING_DIR` (host `AgentTooling` directory for `AgentToolingWorkflow` suites). Run linters locally when needed via `shared/test/Invoke-PluginLint.ps1`.

## Screenshots & Docs Hygiene

- Follow [shared/DOCS_STYLE.md](shared/DOCS_STYLE.md) when updating repository documentation: keep end-user installation and usage in [README.md](README.md), keep contributor workflows in this file, and avoid relative links from shipped docs to files omitted from release archives.
- Regenerate or dry-run deterministic dark and light panel screenshots following [scripts/screenshots/README.md](scripts/screenshots/README.md).
- Continuous integration (`.github/workflows/ci.yml` and `.github/workflows/release.yml`) delegates linting, docs checks, `-CiOnly` tests, and release bundling (with `shared_include` for `ps/TestRamScratch.ps1` and `ps/VmMemoryWarmup.ps1`) to `Antigravity-PluginCommon`. Refresh `SLoC.md` (configured by `sloc.config.json`) via `shared/test/Update-RepoSlocDoc.ps1` before cutting a release.
