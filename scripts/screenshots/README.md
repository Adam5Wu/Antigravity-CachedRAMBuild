# Panel Screenshots

This folder generates and verifies the dark and light panel screenshots for Cached RAM Build without modifying live user data or RAMDisk volumes.

## Regenerate Screenshots

Run the capture script from the repository root with the mock sidecar loader so both side-by-side PNG assets are refreshed deterministically:

```powershell
node --import=./shared/test/mockSidecarLoader.mjs scripts/screenshots/capture-screenshots.mjs
```

Supported flags let you control theme selection (`--theme` dark, light, or both), output folder (`--out-dir`), and device scale factor (`--scale`).

## Dry-Run Verification

Pass `--check` to launch the local browser against the mock sidecar, assert layout, version badge, theme switching, and fixture text in memory, and verify PNG encoding without writing files to disk. The programmatic test runner executes this verification as `ScreenshotCheck`.

## Editing Mock Fixtures

Update `mock-data.json` when new dashboard sections, build locks, test runs, or settings controls are added to the side pane. Keep all project names, paths, and user keys generic and free of local machine identifiers, then re-run the capture script and inspect both generated images.
