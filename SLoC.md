# Codebase SLoC Summary (Antigravity-CachedRAMBuild)

Measured directly from repository source, test, and documentation files via Update-RepoSlocDoc.ps1.

## Measurement Scope

- Included code languages: PowerShell (ps1, psm1, psd1), JavaScript/ESM (js, mjs), Python (py), C# (cs), HTML (html), CSS (css), and YAML (yml, yaml).
- Excluded paths and non-code assets: .git, dist, node_modules, Python caches, shared submodule when includeShared is false, configured excludePaths, SLoC.md itself, and non-code config/data/binary assets (json, toml, svg, png, LICENSE, .gitignore, .gitmodules).
- Comment stripping: PowerShell uses the PowerShell AST Parser tokenizer, Python uses stdlib tokenize.generate_tokens with a state-machine fallback, and JavaScript/ESM, C#, CSS, HTML, and YAML use deterministic character-level state machines (preserving string literals, template interpolations, regex literals, and YAML block scalars).
- Documentation metrics: physical lines and full-text word tokens across included Markdown files (excluding SLoC.md).

## Overview

| Category | Files | SLoC (with comments) | SLoC (without comments) | Lines | Words |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Implementation | 73 | 34571 | 34013 | — | — |
| Tests | 43 | 27248 | 26581 | — | — |
| Documentation | 7 | — | — | 850 | 12118 |

## Per-Feature Breakdown

| Feature / Module | Implementation Files | Implementation SLoC (with comments) | Tests Files | Tests SLoC (with comments) |
| :--- | ---: | ---: | ---: | ---: |
| CLI Wrappers, Junctions, Caching & RAMDisk Tools | 16 | 6378 | 8 | 3530 |
| High-IL AIM Provisioner & Release Builder | 9 | 10117 | 9 | 5328 |
| Sidecar Manager Backend, PS Worker & IPC | 35 | 11917 | 8 | 10434 |
| Sidecar Web UI & Screenshots | 9 | 5874 | 3 | 4660 |
| Plugin Registration, AgentTooling, Synergy & Runner | 4 | 285 | 15 | 3296 |
