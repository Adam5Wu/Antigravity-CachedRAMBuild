# Codebase SLoC Summary (Antigravity-CachedRAMBuild)

Measured directly from repository source, test, and documentation files via shared/test/Update-RepoSlocDoc.ps1 (or test/Update-RepoSlocDoc.ps1 in PluginCommon).

## Measurement Scope

- Included code languages: PowerShell (ps1, psm1, psd1), JavaScript/ESM (js, mjs), Python (py), C# (cs), HTML (html), CSS (css), and YAML (yml, yaml).
- Excluded paths and non-code assets: .git, dist, node_modules, Python caches, shared submodule in consumer repositories, SLoC.md itself, and non-code config/data/binary assets (json, toml, svg, png, LICENSE, .gitignore, .gitmodules).
- Comment stripping: PowerShell uses the PowerShell AST Parser tokenizer, Python uses stdlib tokenize.generate_tokens with a state-machine fallback, and JavaScript/ESM, C#, CSS, HTML, and YAML use deterministic character-level state machines (preserving string literals, template interpolations, regex literals, and YAML block scalars).
- Documentation metrics: physical lines and full-text word tokens across included Markdown files (excluding SLoC.md).

## Overview

| Category | Files | SLoC (with comments) | SLoC (without comments) | Lines | Words |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Implementation | 73 | 35562 | 35025 | — | — |
| Tests | 45 | 27858 | 27185 | — | — |
| Documentation | 7 | — | — | 845 | 11856 |

## Per-Feature Breakdown

| Feature / Module | Implementation Files | Implementation SLoC (with comments) | Tests Files | Tests SLoC (with comments) |
| :--- | ---: | ---: | ---: | ---: |
| CLI Wrappers, Junctions, Caching & RAMDisk Tools | 17 | 6796 | 8 | 3728 |
| High-IL AIM Provisioner & Release Builder | 9 | 10138 | 9 | 5303 |
| Sidecar Manager Backend, PS Worker & IPC | 34 | 12196 | 8 | 10238 |
| Sidecar Web UI & Screenshots | 9 | 6036 | 3 | 4697 |
| Plugin Registration, AgentTooling, Synergy & Runner | 4 | 396 | 17 | 3892 |
